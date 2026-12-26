import 'package:rohd/rohd.dart';

/// Drives the 7-series PCIe cfg_interrupt handshake from eight level inputs.
///
/// With MSI on, each rising edge of a pending bit sends one MSI. A bit at or
/// above the granted vector count goes out as vector 0. With MSI off, INTA
/// stays asserted while any bit is set.
/// [irqRequest] is a second set of eight inputs. A high cycle of a bit is one
/// request that does not merge with the level of [irqPending]. With MSI on,
/// it latches like a rising edge. With MSI off, it stays latched until INTA is
/// asserted.
///
/// [minMsiCycles] sets the minimum gap after each accepted MSI. Edges during
/// the gap stay pending, with repeated edges of one vector combined.
class HarborPcieInterrupt extends Module {
  /// The largest [minMsiCycles] the gap counter holds.
  static const int maxMinMsiCycles = (1 << 24) - 1;

  Logic get interruptN => output('interrupt_n');
  Logic get interruptDi => output('interrupt_di');
  Logic get interruptAssertN => output('interrupt_assert_n');

  HarborPcieInterrupt({
    required Logic clk,
    required Logic reset,
    required Logic irqPending,
    required Logic txBusy,
    required Logic msiEnable,
    required Logic mmEnable,
    required Logic busMasterEnable,
    required Logic interruptDisable,
    required Logic interruptRdyN,
    Logic? irqRequest,
    int minMsiCycles = 0,
    super.name = 'pcie_interrupt',
  }) : super(definitionName: 'HarborPcieInterrupt') {
    if (minMsiCycles < 0 || minMsiCycles > maxMinMsiCycles) {
      throw ArgumentError.value(
        minMsiCycles,
        'minMsiCycles',
        'must be 0 to $maxMinMsiCycles',
      );
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    irqPending = addInput('irq_pending', irqPending, width: 8);
    txBusy = addInput('tx_busy', txBusy);
    msiEnable = addInput('msi_enable', msiEnable);
    mmEnable = addInput('mm_enable', mmEnable, width: 3);
    busMasterEnable = addInput('bus_master_enable', busMasterEnable);
    interruptDisable = addInput('interrupt_disable', interruptDisable);
    interruptRdyN = addInput('interrupt_rdy_n', interruptRdyN);
    final request = addInput(
      'irq_request',
      irqRequest ?? Const(0, width: 8),
      width: 8,
    );
    final requestLatch = Logic(name: 'request_latch', width: 8);

    final previous = Logic(name: 'previous', width: 8);
    final latched = Logic(name: 'latched', width: 8);
    final active = Logic(name: 'active');
    final activeMsi = Logic(name: 'active_msi');
    final vector = Logic(name: 'vector', width: 8);
    final assertMessage = Logic(name: 'assert_message');
    final intxAsserted = Logic(name: 'intx_asserted');
    final cooldown = minMsiCycles > 0
        ? Logic(name: 'msi_cooldown', width: minMsiCycles.bitLength)
        : null;

    final grantedMask = mux(
      mmEnable.eq(0),
      Const(0x01, width: 8),
      mux(
        mmEnable.eq(1),
        Const(0x03, width: 8),
        mux<Logic>(
          mmEnable.eq(2),
          Const(0x0f, width: 8),
          Const(0xff, width: 8),
        ),
      ),
    ).named('granted_mask');
    final lowest = (latched & (~latched + 1)).named('lowest');
    final lowestInRange = (lowest & grantedMask & Const(0xfe, width: 8)).or();
    final lowestIndex = [
      for (var bit = 2; bit >= 0; bit--)
        [
          for (var i = 0; i < 8; i++)
            if (i & (1 << bit) != 0) lowest[i],
        ].concat().or(),
    ].concat().named('lowest_index');
    final msiVector = mux(
      lowestInRange,
      lowestIndex.zeroExtend(8),
      Const(0, width: 8),
    );
    final msiClear = mux(
      lowestInRange,
      lowest,
      latched & (~grantedMask | Const(0x01, width: 8)),
    );

    final accepted = (active & ~interruptRdyN).named('accepted');
    final level = (irqPending.or() | requestLatch.or()).named('level');
    final startMsi =
        (~active &
                msiEnable &
                busMasterEnable &
                ~txBusy &
                latched.or() &
                (cooldown?.eq(0) ?? Const(1)))
            .named('start_msi');
    final startAssert =
        (~active &
                ~msiEnable &
                ~interruptDisable &
                ~txBusy &
                level &
                ~intxAsserted)
            .named('start_assert');
    final startDeassert =
        (~active & ~msiEnable & intxAsserted & (~level | interruptDisable))
            .named('start_deassert');
    final edges = (irqPending & ~previous).named('edges');
    // Bits leave the latch when their request starts, so an edge that comes
    // while the request is held starts a new MSI.
    final taken = mux(startMsi, latched & ~msiClear, latched);

    Sequential(clk, [
      If(
        reset,
        then: [
          previous < 0,
          latched < 0,
          requestLatch < 0,
          active < 0,
          activeMsi < 0,
          vector < 0,
          assertMessage < 0,
          intxAsserted < 0,
          if (cooldown != null) cooldown < 0,
        ],
        orElse: [
          if (cooldown != null)
            If(
              accepted & activeMsi,
              then: [cooldown < minMsiCycles - 1],
              orElse: [
                If(cooldown.neq(0), then: [cooldown < cooldown - 1]),
              ],
            ),
          If(
            msiEnable,
            then: [
              previous < irqPending,
              latched < (taken | edges | request),
              requestLatch < 0,
            ],
            orElse: [
              previous < 0,
              latched < 0,
              requestLatch <
                  mux(
                        intxAsserted & ~active |
                            accepted & ~activeMsi & assertMessage,
                        Const(0, width: 8),
                        requestLatch,
                      ) |
                      request,
            ],
          ),
          If.block([
            Iff(accepted, [
              active < 0,
              If(~activeMsi, then: [intxAsserted < assertMessage]),
            ]),
            ElseIf(startMsi, [
              active < 1,
              activeMsi < 1,
              vector < msiVector,
              assertMessage < 0,
            ]),
            ElseIf(startAssert | startDeassert, [
              active < 1,
              activeMsi < 0,
              vector < 0,
              assertMessage < startAssert,
            ]),
            // With MSI on, cfg_interrupt sends an MSI, so no Deassert_INTA
            // can go out. Drivers set Interrupt Disable before MSI Enable.
            ElseIf(~active & msiEnable, [intxAsserted < 0]),
          ]),
        ],
      ),
    ]);

    addOutput('interrupt_n') <= ~active;
    addOutput('interrupt_di', width: 8) <= vector;
    addOutput('interrupt_assert_n') <= ~assertMessage;
  }
}
