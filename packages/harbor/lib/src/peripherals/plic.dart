import 'dart:math';

import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import 'registers/plic_registers.dart';

class _PlicNode {
  final Logic valid;
  final Logic priority;
  final Logic id;

  _PlicNode(this.valid, this.priority, this.id);
}

_PlicNode _plicTree(List<_PlicNode> nodes, int lo, int hi) {
  if (hi - lo == 1) {
    return nodes[lo];
  }
  final mid = lo + (hi - lo) ~/ 2;
  final l = _plicTree(nodes, lo, mid);
  final r = _plicTree(nodes, mid, hi);
  final rightWins = r.valid & (~l.valid | r.priority.gt(l.priority));
  return _PlicNode(
    l.valid | r.valid,
    mux(rightWins, r.priority, l.priority),
    mux(rightWins, r.id, l.id),
  );
}

/// RISC-V Platform-Level Interrupt Controller (PLIC), SiFive-compatible.
///
/// Register map (SiFive PLIC spec):
/// - Priority:       0x000000 + source*4   (4 bytes per source)
/// - Pending:        0x001000              (bitmap, 4 bytes per 32 sources)
/// - Enable:         0x002000 + ctx*0x80   (bitmap per context)
/// - Threshold:      0x200000 + ctx*0x1000 (4 bytes per context)
/// - Claim/Complete: 0x200004 + ctx*0x1000 (4 bytes per context)
///
/// Address space: 64 MB (0x4000000).
class HarborPlic extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider {
  final int? busDataWidth;
  final int sources;
  final int contexts;
  final int priorityBits;
  final int baseAddress;

  /// Each `ext_irq_*` comes from a flop, so a synchronizer on another clock
  /// samples no logic. The interrupt rises one cycle after a source. It also
  /// stays high one cycle longer after a claim read, after a write that
  /// clears an enable bit, after a write that raises a threshold, and after
  /// a write that lowers a priority to the threshold. A hart can read a
  /// claim of 0 in that cycle. A claim of 0 is legal and means no source is
  /// pending.
  late final List<Logic> externalInterrupt;
  late final List<Logic> sourceInterrupt;

  /// Bus slave port.
  late final BusSlavePort bus;

  HarborPlic({
    required this.baseAddress,
    this.sources = 32,
    this.contexts = 1,
    this.priorityBits = 3,
    int? busAddressWidth,
    this.busDataWidth,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborPlic', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: busAddressWidth ?? 26,
             dataWidth: busDataWidth ?? 32,
             cross: crossFabricClock,
           ),
           's$sources',
           'c$contexts',
           'p$priorityBits',
         ]),
         name: name ?? 'plic',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: busAddressWidth ?? 26,
      dataWidth: busDataWidth ?? 32,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );

    final clk = input('clk');
    final reset = bus.reset;

    sourceInterrupt = List.generate(sources, (i) {
      createPort('src_irq_$i', PortDirection.input);
      return input('src_irq_$i');
    });

    externalInterrupt = List.generate(contexts, (i) => addOutput('ext_irq_$i'));

    final pending = List.generate(sources, (i) => Logic(name: 'pending_$i'));
    final claimed = List.generate(sources, (i) => Logic(name: 'claimed_$i'));

    final regs = harborPlicRegisters(
      sources: sources,
      contexts: contexts,
      priorityBits: priorityBits,
    ).build(bus, clk, reset);
    for (var w = 0; w < (sources + 31) ~/ 32; w++) {
      final lo = w * 32;
      final hi = min(sources, lo + 32);
      regs.live('PENDING.PENDING', index: w) <=
          [
            for (var s = hi - 1; s >= lo; s--) pending[s],
          ].concat().zeroExtend(32);
    }

    Logic priority(int src) => src == 0
        ? Const(0, width: priorityBits)
        : regs.field('PRIORITY.PRIORITY', index: src - 1);
    Logic enable(int ctx, int src) => src ~/ 32 < sources ~/ 32
        ? regs.field('ENABLE_C$ctx.ENABLE', index: src ~/ 32)[src % 32]
        : regs.field(
            sources ~/ 32 > 0
                ? 'ENABLE_C${ctx}_LAST.ENABLE'
                : 'ENABLE_C$ctx.ENABLE',
          )[src % 32];

    // The source a claim of each context takes: the highest priority over the
    // threshold, and the lowest id of equal priorities. Source 0 does not
    // exist and never takes part. The winner is a balanced tree, and the right
    // child wins only with a strictly higher priority.
    final idWidth = max(1, (sources - 1).bitLength);
    final winner = <Logic>[];
    final claimHit = <List<Logic>>[];
    for (var ctx = 0; ctx < contexts; ctx++) {
      final threshold = regs.field('THRESHOLD.THRESHOLD', index: ctx);
      final leaves = <_PlicNode>[
        for (var src = 1; src < sources; src++)
          _PlicNode(
            pending[src] &
                enable(ctx, src) &
                ~claimed[src] &
                priority(src).gt(threshold),
            priority(src),
            Const(src, width: idWidth),
          ),
      ];
      final top = leaves.isEmpty
          ? _PlicNode(
              Const(0),
              Const(0, width: priorityBits),
              Const(0, width: idWidth),
            )
          : _plicTree(leaves, 0, leaves.length);
      final anyPending = top.valid;
      final valid = anyPending.named('claim_valid_$ctx');
      final id = mux(
        valid,
        top.id,
        Const(0, width: idWidth),
      ).named('claim_id_$ctx');
      winner.add(id.zeroExtend(32));
      claimHit.add([
        for (var src = 0; src < sources; src++)
          src == 0 ? Const(0) : valid & id.eq(Const(src, width: idWidth)),
      ]);
      final irq = Logic(name: 'ext_irq_q_$ctx');
      Sequential(clk, [irq < mux(reset, Const(0), anyPending)]);
      externalInterrupt[ctx] <= irq;
      regs.live('CLAIM.ID', index: ctx) <= winner[ctx];
    }
    regs.checkDriven();

    // A complete takes effect when a selected byte holds the source id.
    final idBytes = (sources.bitLength + 7) ~/ 8;
    final completes = [
      for (var ctx = 0; ctx < contexts; ctx++)
        [
          for (var k = 0; k < idBytes; k++)
            regs.writeLane('CLAIM', k, index: ctx),
        ].reduce((a, b) => a | b),
    ];
    final completeId = [
      for (var ctx = 0; ctx < contexts; ctx++)
        regs
            .writeData('CLAIM', index: ctx, base: Const(0, width: 32))
            .getRange(0, 32),
    ];

    Sequential(clk, [
      If(
        reset,
        then: [
          for (var i = 0; i < sources; i++) ...[
            pending[i] < Const(0),
            claimed[i] < Const(0),
          ],
        ],
        orElse: [
          // Source 0 is not an interrupt and is never pending.
          for (var i = 1; i < sources; i++)
            If(sourceInterrupt[i] & ~claimed[i], then: [pending[i] < Const(1)]),

          for (var ctx = 0; ctx < contexts; ctx++) ...[
            // A claim read has a side effect, so only a read that selects a
            // byte of the claim register takes the source. The claim clears
            // pending and wins over a set in the same clock.
            If(
              regs.readStrobe('CLAIM', index: ctx),
              then: [
                for (var src = 1; src < sources; src++)
                  If(
                    claimHit[ctx][src],
                    then: [claimed[src] < Const(1), pending[src] < Const(0)],
                  ),
              ],
            ),
            // A complete of an ID that is 0, is not a source, or is not
            // enabled for the context does nothing.
            If(
              completes[ctx],
              then: [
                for (var src = 1; src < sources; src++)
                  If(
                    completeId[ctx].eq(Const(src, width: 32)) &
                        enable(ctx, src),
                    then: [claimed[src] < Const(0)],
                  ),
              ],
            ),
          ],
        ],
      ),
    ]);
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['sifive,plic-1.0.0'],
    reg: BusAddressRange(baseAddress, 0x4000000),
    interruptController: true,
    interruptCells: 1,
    properties: {'riscv,ndev': sources},
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    // ACPI identifies the PLIC by a real _HID, NOT by the PRP0001 device-tree
    // shim. Linux matches `RSCV0001` (drivers/irqchip/irq-sifive-plic.c
    // plic_acpi_match) and builds its GSI map with
    // `acpi_get_devices("RSCV0001", riscv_acpi_create_gsi_map, ...)`
    // (drivers/acpi/riscv/irq.c). With PRP0001 that search finds nothing, the
    // ext_intc_list stays empty, and riscv_acpi_get_gsi_domain_id() then returns
    // NULL for EVERY gsi, so no device can resolve an interrupt.
    //
    // The DT-shim properties are deliberately dropped: under ACPI the driver
    // takes gsi_base, id, nr_irqs and the context count from the MADT via
    // riscv_acpi_get_gsi_info(), not from _DSD. `interrupt-controller` and
    // `#interrupt-cells` are device-tree concepts ACPI has no notion of.
    // The device-tree form is unaffected, see [dtNode] above.
    hid: 'RSCV0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, 0x4000000)],
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'PLIC',
    groupName: 'PLIC',
    description: 'RISC-V Platform-Level Interrupt Controller',
    baseAddress: baseAddress,
    size: 0x4000000,
    registers: harborPlicRegisters(
      sources: sources,
      contexts: contexts,
      priorityBits: priorityBits,
    ),
  );
}
