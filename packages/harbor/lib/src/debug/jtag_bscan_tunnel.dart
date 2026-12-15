import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../blackbox/cyclone4/cyclone4.dart';
import '../blackbox/ecp5/ecp5.dart';
import '../blackbox/xilinx/xilinx.dart';
import '../soc/target.dart';
import 'debug_transport.dart';
import 'jtag_cyclone_front_end.dart';

/// SiFive-style JTAG BSCAN tunnel (NESTED_TAP variant): lets OpenOCD reach an
/// inner RISC-V debug module over the FPGA config JTAG (ECP5 `JTAGG` ER1 user
/// register, Xilinx `BSCANE2` USER4 or Cyclone IV `cycloneive_jtag` USER1)
/// instead of a separate GPIO TAP. The inner debug module keeps its full
/// standard TAP. This module reconstructs that TAP's `tck/tms/tdi` from a
/// framed config-JTAG DR scan and returns its `tdo` on `jtdo1`. Any inner
/// standard-TAP DM drops in behind it, for example River's RiverDebugModule.
///
/// Frame (one config-JTAG DR scan, LSB-first), matching riscv-openocd's
/// `BSCAN_TUNNEL_NESTED_TAP` frame (sel + width lead the Shift-DR window):
///   [1 bit]  sel    : 1 = inner DR scan, 0 = inner IR scan
///   [7 bits] width  : inner scan length N, LSB first
///   [N]      payload: inner TDI. A DR scan has one more bit, the one-TCK
///                     in/out skew that OpenOCD compensates by right-shifting
///                     the captured field
///   [3 bits] idle   : zeros; carry the inner TAP Exit1 -> Update -> Run/Idle
/// Total frame = N + 12 bits for DR and N + 11 bits for IR.
///
/// OpenOCD selects this tunnel with `riscv use_bscan_tunnel <irwidth> 0` (0 =
/// nested-tap; irwidth = inner DM IR width = 5). Hardware-proven on the Arty S7:
/// OpenOCD examines the RISC-V DM and reads DDR over SBA through this.
///
/// TCK (~1 MHz) is asynchronous to the system clock, so every config-JTAG level is
/// passed through a 2-FF synchronizer before the frame FSM edge-detects `jtck` or
/// samples `jtdi`/drives the inner TMS, so a level in flight at a system clock edge
/// can't be latched metastable. The inner TAP is clocked only during the Shift-DR
/// window (`jce1 & jshift`) so it advances once per frame bit and is frozen between
/// frames; the FSM synthesizes a full inner TAP walk inside that window:
///   sel=1 (DR): RTI -> Select-DR -> Capture-DR -> Shift-DR(N) -> Exit1 -> Update
///   sel=0 (IR): RTI -> Select-DR -> Select-IR -> Capture-IR -> Shift-IR(N) -> ...
///
/// The frame counter is restarted by the `~active` edge reset (a config-JTAG
/// edge outside the Shift-DR window), which anchors each scan to its Capture-DR.
/// An earlier BSCANE2-CAPTURE anchor input was tried and removed: CAPTURE held
/// wider than one Capture-DR state on silicon and pinned the counter, killing the
/// tunnel. Framing + inner-TAP walk are sim-tested against a real DM (see
/// river_hdl's jtag_tunnel_dm_test.dart); the config-JTAG primitive is an
/// unsimulatable blackbox and the async synchronizers only matter on silicon.
class JtagBscanTunnel extends Module {
  /// Whether the inner TAP runs on the system clock. The tunnel then has no
  /// `inner_tck` output. It gives `inner_tck_en` instead, which is high for
  /// one system clock cycle at each inner TCK rising edge, with `inner_tms`
  /// and `inner_tdi` valid in that cycle. The DTM uses it as a clock enable.
  ///
  /// This variant also takes `jtms`. A mirror of the outer TAP state follows
  /// `jtms` at each synchronized TCK rising edge, and a frame bit counts only
  /// when the mirror is in Shift-DR and `jce1` is high. The `jshift` and
  /// `jupdate` inputs are not used, so their timing near TCK does not matter.
  ///
  /// The hard TAP has no TDO stage on the user path, so the host reads
  /// `tdouser` at the next rising TCK edge after a flop that updates on the
  /// sampled falling edge. The data settles at most k + 2 system clock edges
  /// after the rising TCK edge, with k synchronizer stages and one edge for
  /// metastability. The flop changes at most k + 2 edges after the falling
  /// edge. Both must fit in a TCK level, so TCK must stay below
  /// f_sys / (2 * (k + 2)), which is f_sys / 8. The rate of a USB-Blaster byte
  /// shift is about 6 MHz, so the system clock must be at least
  /// [minSampledClockHz].
  final bool sampledInner;

  /// Whether the sampled tunnel takes the events of a shared
  /// [JtagCycloneFrontEnd] on its `fe_*` ports, in place of the raw config
  /// JTAG ports. Without it, the tunnel has a front end of its own. It needs
  /// [sampledInner].
  final bool sharedFrontEnd;

  /// The lowest system clock frequency that a sampled tunnel supports, from a
  /// TCK of 6 MHz and eight system clock cycles per TCK cycle.
  static const minSampledClockHz = 48000000;

  JtagBscanTunnel({
    this.sampledInner = false,
    this.sharedFrontEnd = false,
    super.name = 'jtag_bscan_tunnel',
  }) : super(
         definitionName: sharedFrontEnd
             ? 'JtagBscanTunnelShared'
             : sampledInner
             ? 'JtagBscanTunnelSampled'
             : 'JtagBscanTunnel',
       ) {
    if (sharedFrontEnd && !sampledInner) {
      throw ArgumentError('sharedFrontEnd needs sampledInner.');
    }
    final clk = addInput('clk', Logic());
    final reset = addInput('reset', Logic());

    // Config-JTAG user-register side (from Ecp5Jtagg, XilinxBscane2 or
    // Cyclone4Jtag).
    Logic? jtck, jtdi, jshift, jce1, jrstn, jtms, por;
    if (!sharedFrontEnd) {
      jtck = addInput('jtck', Logic());
      jtdi = addInput('jtdi', Logic());
      jshift = addInput('jshift', Logic());
      // UPDATE is part of the config-JTAG port set but the FSM anchors on the
      // jce1/jshift Shift-DR window instead, so the port is kept (interface)
      // with no local binding.
      addInput('jupdate', Logic());
      jce1 = addInput('jce1', Logic());
      jrstn = addInput('jrstn', Logic());
      if (sampledInner) {
        jtms = addInput('jtms', Logic());
        por = addInput('por', Logic());
      }
    }
    final innerTdo = addInput('inner_tdo', Logic());

    final jtdo1 = addOutput('jtdo1');
    final innerTck = addOutput(sampledInner ? 'inner_tck_en' : 'inner_tck');
    final innerTms = addOutput('inner_tms');
    final innerTdi = addOutput('inner_tdi');
    final innerTrstN = addOutput('inner_trst_n');

    // The default variant has 2-FF synchronizers for the asynchronous
    // config-JTAG inputs. Bit 0 is the metastability-catcher, bit 1 the
    // synchronized level the FSM consumes. The sampled variant gets the same
    // levels and a one cycle pulse at each TCK rise from a front end.
    late final jtckSync = Logic(name: 'jtck_sync', width: 2);
    late final jtdiSync = Logic(name: 'jtdi_sync', width: 2);
    late final jshiftSync = Logic(name: 'jshift_sync', width: 2);
    late final jce1Sync = Logic(name: 'jce1_sync', width: 2);
    late final jrstnSync = Logic(name: 'jrstn_sync', width: 2);
    late final jtckPrev = Logic(name: 'jtck_prev');

    // The 7-bit width field allows N up to 127, so a frame is at most 139
    // bits. The counter stops at its top value and does not wrap.
    const cntW = 8;
    final cnt = Logic(name: 'bit_cnt', width: cntW); // frame bit index
    final sel = Logic(name: 'sel'); // 1=DR, 0=IR
    final width = Logic(name: 'width', width: 7); // inner scan length N
    final tdoCap = Logic(name: 'tdo_cap'); // registered inner tdo for jtdo1

    final Logic jtckRise, jtdiS, jce1S, jrstnS, shifting;
    Logic fallS = Const(0);
    if (sampledInner) {
      // The sampled variant follows the outer TAP itself. The state before
      // the update is the state that the hard TAP has at the rising edge.
      final Logic tapState;
      if (sharedFrontEnd) {
        jtckRise = addInput('fe_rise', Logic());
        tapState = addInput('fe_state', Logic(width: 4), width: 4);
        jtdiS = addInput('fe_tdi', Logic());
        jce1S = addInput('fe_usr1', Logic());
        jrstnS = addInput('fe_rstn', Logic());
      } else {
        final fe = JtagCycloneFrontEnd();
        fe.input('clk').srcConnection! <= clk;
        fe.input('jtck').srcConnection! <= jtck!;
        fe.input('jtms').srcConnection! <= jtms!;
        fe.input('jtdi').srcConnection! <= jtdi!;
        fe.input('jshift').srcConnection! <= jshift!;
        fe.input('jce1').srcConnection! <= jce1!;
        fe.input('jrstn').srcConnection! <= jrstn!;
        fe.input('por').srcConnection! <= por!;
        jtckRise = fe.rise;
        fallS = fe.fall;
        tapState = fe.state;
        jtdiS = fe.tdi;
        jce1S = fe.usr1;
        jrstnS = fe.rstn;
      }
      shifting = tapState.eq(Const(jtagTapShDr, width: 4));
    } else {
      jtckRise = (jtckSync[1] & ~jtckPrev).named('jtck_rise');
      jtdiS = jtdiSync[1];
      jce1S = jce1Sync[1];
      jrstnS = jrstnSync[1];
      shifting = jshiftSync[1];
    }
    late final jtckS = jtckSync[1];
    final active = (jce1S & shifting).named('tunnel_active');

    // Header is 8 bits (sel + 7 width). The inner Shift window is bits
    // 8 .. 8+N-1; OpenOCD's extra payload bit is the one-TCK TDO skew.
    final headerBits = 8;
    final shiftStart = Const(headerBits, width: cntW);
    Logic lastOf(Logic w) =>
        Const(headerBits - 1, width: cntW) + w.zeroExtend(cntW);
    // The sampled variant registers the end counts when the last width bit
    // arrives, so no adder is in the path from the width to the inner pins.
    final lastShiftReg = Logic(name: 'last_shift_reg', width: cntW);
    final exitReg = Logic(name: 'exit_first_reg', width: cntW);
    final lastShift = sampledInner
        ? lastShiftReg
        : (Const(headerBits, width: cntW) +
                  width.zeroExtend(cntW) -
                  Const(1, width: cntW))
              .named('last_shift');
    final exitAt = sampledInner ? exitReg : lastShift + Const(1, width: cntW);

    final inShift = (cnt.gte(shiftStart) & cnt.lte(lastShift)).named(
      'in_shift',
    );
    final atLastShift = cnt.eq(lastShift).named('at_last_shift');

    // TMS schedule by frame bit. Inner TAP starts each frame in Run-Test/Idle.
    //   DR walk: tms=1 at bit 5 (RTI->Sel-DR); bits 6,7 tms=0 (Capture, Shift).
    //   IR walk: tms=1 at bits 4,5 (Sel-DR, Sel-IR); bits 6,7 tms=0.
    // Then N shift bits 8..lastShift (tms=0); last asserts tms=1 (Shift->Exit1),
    // bit lastShift+1 tms=1 (Exit1->Update), trailing bits tms=0 (Update->RTI).
    final w4 = cnt.eq(Const(4, width: cntW));
    final w5 = cnt.eq(Const(5, width: cntW));
    final exitFirst = cnt.eq(exitAt);

    // Decode the header and exit pulses in parallel. lastShift is 7 or more,
    // so header bits 4 and 5 are never an exit pulse. With a width of 0 there
    // is no last shift bit, and the guard on bit 8 keeps that frame correct.
    final tmsVal =
        ((cnt.gte(shiftStart) & atLastShift) | exitFirst | w5 | (~sel & w4))
            .named('inner_tms_val');

    Sequential(
      clk,
      reset: reset,
      resetValues: {
        if (sampledInner) ...{
          lastShiftReg: Const(headerBits - 1, width: cntW),
          exitReg: Const(headerBits, width: cntW),
        },
      },
      [
        // Advance the input synchronizers every system clock.
        if (!sampledInner) ...[
          jtckSync < [jtckSync[0], jtck!].concat(),
          jtdiSync < [jtdiSync[0], jtdi!].concat(),
          jshiftSync < [jshiftSync[0], jshift!].concat(),
          jce1Sync < [jce1Sync[0], jce1!].concat(),
          jrstnSync < [jrstnSync[0], jrstn!].concat(),
          jtckPrev < jtckS,
        ],
        If(
          ~jrstnS,
          then: [cnt < Const(0, width: cntW)],
          orElse: [
            If(
              jtckRise,
              then: [
                If(
                  active,
                  then: [
                    cnt < mux(cnt.eq(Const(255, width: cntW)), cnt, cnt + 1),
                    If(cnt.eq(Const(0, width: cntW)), then: [sel < jtdiS]),
                    // Shift width in LSB-first across bits 1..7.
                    If(
                      cnt.gte(Const(1, width: cntW)) &
                          cnt.lte(Const(7, width: cntW)),
                      then: [
                        width < [jtdiS, width.getRange(1, 7)].concat(),
                      ],
                    ),
                    if (sampledInner)
                      If(
                        cnt.eq(Const(7, width: cntW)),
                        then: [
                          lastShiftReg <
                              lastOf([jtdiS, width.getRange(1, 7)].concat()),
                          exitReg <
                              lastOf([jtdiS, width.getRange(1, 7)].concat()) +
                                  Const(1, width: cntW),
                        ],
                      ),
                    // Capture inner tdo while shifting (registered, +1 skew).
                    If(inShift, then: [tdoCap < innerTdo]),
                  ],
                  orElse: [
                    // Between scans (outer Capture-DR / Update / idle): restart
                    // the frame index so the next Shift-DR window begins clean.
                    cnt < Const(0, width: cntW),
                  ],
                ),
              ],
            ),
          ],
        ),
      ],
    );

    // Inner TAP drive. Clock the inner TAP ONLY inside the Shift-DR window so it
    // advances once per frame bit; tms/tdi are combinational per bit.
    innerTck <= (sampledInner ? jtckRise & active : jtckS & active);
    innerTrstN <= jrstnS;
    innerTms <= tmsVal;
    innerTdi <= mux(inShift, jtdiS, Const(0));
    if (sampledInner && !sharedFrontEnd) {
      // The hard TAP has no TDO stage on the user path, so a flop on the
      // TCK falling edge gives the 1149.1 skew.
      final tdoFall = Logic(name: 'tdo_fall');
      Sequential(clk, [
        If(fallS, then: [tdoFall < tdoCap]),
      ]);
      jtdo1 <= tdoFall;
    } else {
      jtdo1 <= tdoCap;
    }
  }
}

/// Throws when the sampled config JTAG front end cannot work at [hz], the
/// frequency of the clock that samples it.
void checkSampledClock(int? hz) {
  if (hz == null || hz < JtagBscanTunnel.minSampledClockHz) {
    throw ArgumentError(
      'The Cyclone IV config JTAG is sampled on the system clock. That '
      'clock must be at least ${JtagBscanTunnel.minSampledClockHz} Hz, which '
      'is 8 times the 6 MHz TCK of a USB-Blaster, and tunnelClockHz is '
      '$hz.',
    );
  }
}

/// Throws when [por] is a constant. A constant folds the reset of the TAP
/// mirror away.
void checkPowerOnReset(Logic por) {
  if (por is Const) {
    throw ArgumentError(
      'The power-on reset of the Cyclone IV JTAG front end cannot be a '
      'constant.',
    );
  }
}

/// Creates the config-JTAG user-register primitive of [target] and connects it
/// to [tunnel]. Xilinx 7-series uses `BSCANE2` on USER4, ECP5 uses `JTAGG` and
/// Cyclone IV uses `cycloneive_jtag` on USER1. The primitive is returned so
/// the caller can add it to a hierarchy.
///
/// Cyclone IV has no reset output, so `jrstn` is tied high and the tunnel
/// takes [powerOnReset] for its TAP mirror. A constant throws. The tunnel only
/// reacts while `usr1user` is high, so USER0 scans pass by. It needs a tunnel
/// made with [JtagBscanTunnel.sampledInner]. [tunnelClockHz] is the
/// frequency of the tunnel clock in Hz. Cyclone IV needs it, and it must be at
/// least [JtagBscanTunnel.minSampledClockHz].
BridgeModule connectConfigJtag(
  JtagBscanTunnel tunnel,
  HarborFpgaTarget target, {
  int? tunnelClockHz,
  Logic? powerOnReset,
}) {
  Logic pin(String name) => tunnel.input(name).srcConnection!;
  switch (target.vendor) {
    case HarborFpgaVendor.vivado:
    case HarborFpgaVendor.openXc7:
      final bscan = XilinxBscane2(jtagChain: 4);
      pin('jtck') <= bscan.output('TCK');
      pin('jtdi') <= bscan.output('TDI');
      pin('jshift') <= bscan.output('SHIFT');
      pin('jupdate') <= bscan.output('UPDATE');
      pin('jce1') <= bscan.output('SEL');
      pin('jrstn') <= ~bscan.output('RESET');
      bscan.input('TDO').srcConnection! <= tunnel.output('jtdo1');
      return bscan;
    case HarborFpgaVendor.ecp5:
      final jtagg = Ecp5Jtagg();
      pin('jtck') <= jtagg.output('JTCK');
      pin('jtdi') <= jtagg.output('JTDI');
      pin('jshift') <= jtagg.output('JSHIFT');
      pin('jupdate') <= jtagg.output('JUPDATE');
      pin('jce1') <= jtagg.output('JCE1');
      pin('jrstn') <= jtagg.output('JRSTN');
      jtagg.input('JTDO1').srcConnection! <= tunnel.output('jtdo1');
      jtagg.input('JTDO2').srcConnection! <= Const(0);
      return jtagg;
    case HarborFpgaVendor.cyclone4:
      if (!tunnel.sampledInner) {
        throw ArgumentError(
          'Cyclone IV needs a tunnel with sampledInner, because logic made '
          'clocks do not route there yet.',
        );
      }
      if (tunnel.sharedFrontEnd) {
        throw ArgumentError(
          'A tunnel with a shared front end connects through '
          'connectCycloneJtag.',
        );
      }
      checkSampledClock(tunnelClockHz);
      if (powerOnReset == null) {
        throw ArgumentError('Cyclone IV needs powerOnReset.');
      }
      checkPowerOnReset(powerOnReset);
      final jtag = Cyclone4Jtag();
      pin('jtms') <= jtag.output('tmsutap');
      pin('jtck') <= jtag.output('tckutap');
      pin('jtdi') <= jtag.output('tdiutap');
      pin('jshift') <= jtag.output('shiftuser');
      pin('jupdate') <= jtag.output('updateuser');
      pin('jce1') <= jtag.output('usr1user');
      pin('jrstn') <= Const(1);
      pin('por') <= powerOnReset;
      jtag.input('tdouser').srcConnection! <= tunnel.output('jtdo1');
      return jtag;
    case HarborFpgaVendor.ice40:
      throw UnsupportedError(
        'iCE40 has no config-JTAG user register for the debug tunnel.',
      );
  }
}
