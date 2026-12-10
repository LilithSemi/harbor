import 'dart:math';

import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';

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

  /// When true, `ext_irq_*` comes from a flop. Every change of the output
  /// is then one cycle later. The interrupt rises one cycle later. It also
  /// stays high one cycle longer after a claim read, after a write that
  /// clears an enable bit, after a write that raises a threshold, and after
  /// a write that lowers a priority to the threshold. A hart can read a
  /// claim of 0 in that cycle. A claim of 0 is legal and means no source is
  /// pending.
  final bool registeredOutput;

  late final List<Logic> externalInterrupt;
  late final List<Logic> sourceInterrupt;

  /// Bus slave port.
  late final BusSlavePort bus;

  HarborPlic({
    required this.baseAddress,
    this.sources = 32,
    this.contexts = 1,
    this.priorityBits = 3,
    this.registeredOutput = false,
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
           if (registeredOutput) 'rq',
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
    final addr = bus.addr.getRange(0, 26);
    final ack = bus.ack;
    final stb = bus.stb;
    final we = bus.we;

    // Byte-lane decode. The bus carries whole 32-bit words side by side, and a
    // master puts a word-aligned address on ADR with the data and SEL shifted
    // into the byte lane of the access (River MMU wbAdr/wbDatMosi/wbSel, and
    // the debug SBA). So a register at byte offset X answers at bus address
    // X & ~(busBytes - 1) in word lane (X % busBytes) / 4. On a 32-bit bus
    // every register is in lane 0 and this is the identity. On a 64-bit bus the
    // claim/complete register shares a bus word with the threshold register,
    // and odd-numbered source priorities share a word with the even ones.
    final dataWidth = bus.dataIn.width;
    final busBytes = dataWidth ~/ 8;
    final laneCount = dataWidth ~/ 32;
    final datOut = List.generate(
      laneCount,
      (l) => Logic(name: 'plic_dat_out_$l', width: 32),
    );
    bus.dataOut <= datOut.rconcat();

    int laneOf(int off) => (off % busBytes) ~/ 4;
    Logic addrHit(int off) => addr.eq(Const(off - (off % busBytes), width: 26));
    // A lane takes a write only when the master selects one of its bytes.
    Logic laneSel(int off) =>
        bus.sel.getRange(laneOf(off) * 4, laneOf(off) * 4 + 4).or();
    Logic wrData(int off) =>
        bus.dataIn.getRange(laneOf(off) * 32, laneOf(off) * 32 + 32);

    sourceInterrupt = List.generate(sources, (i) {
      createPort('src_irq_$i', PortDirection.input);
      return input('src_irq_$i');
    });

    externalInterrupt = List.generate(contexts, (i) => addOutput('ext_irq_$i'));

    final priority = List.generate(
      sources,
      (i) => Logic(name: 'priority_$i', width: priorityBits),
    );
    final pending = List.generate(sources, (i) => Logic(name: 'pending_$i'));
    final claimed = List.generate(sources, (i) => Logic(name: 'claimed_$i'));
    final enable = List.generate(
      contexts,
      (ctx) =>
          List.generate(sources, (src) => Logic(name: 'enable_${ctx}_$src')),
    );
    final threshold = List.generate(
      contexts,
      (i) => Logic(name: 'threshold_$i', width: priorityBits),
    );

    // The source a claim of each context takes: the highest priority over the
    // threshold, and the lowest id of equal priorities. Source 0 does not
    // exist and never takes part. The winner is a balanced tree, and the right
    // child wins only with a strictly higher priority.
    final idWidth = max(1, (sources - 1).bitLength);
    final winner = <Logic>[];
    final winnerValid = <Logic>[];
    final claimHit = <List<Logic>>[];
    for (var ctx = 0; ctx < contexts; ctx++) {
      final leaves = <_PlicNode>[
        for (var src = 1; src < sources; src++)
          _PlicNode(
            pending[src] &
                enable[ctx][src] &
                ~claimed[src] &
                priority[src].gt(threshold[ctx]),
            priority[src],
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
      winnerValid.add(valid);
      claimHit.add([
        for (var src = 0; src < sources; src++)
          src == 0 ? Const(0) : valid & id.eq(Const(src, width: idWidth)),
      ]);
      if (registeredOutput) {
        final irq = Logic(name: 'ext_irq_q_$ctx');
        Sequential(clk, [irq < mux(reset, Const(0), anyPending)]);
        externalInterrupt[ctx] <= irq;
      } else {
        externalInterrupt[ctx] <= anyPending;
      }
    }

    Sequential(clk, [
      If(
        reset,
        then: [
          for (var i = 0; i < sources; i++) ...[
            priority[i] < Const(0, width: priorityBits),
            pending[i] < Const(0),
            claimed[i] < Const(0),
          ],
          for (var ctx = 0; ctx < contexts; ctx++) ...[
            threshold[ctx] < Const(0, width: priorityBits),
            for (var src = 0; src < sources; src++) enable[ctx][src] < Const(0),
          ],
          ack < Const(0),
          for (var l = 0; l < laneCount; l++) datOut[l] < Const(0, width: 32),
        ],
        orElse: [
          for (var i = 0; i < sources; i++)
            If(sourceInterrupt[i] & ~claimed[i], then: [pending[i] < Const(1)]),

          ack < Const(0),
          for (var l = 0; l < laneCount; l++) datOut[l] < Const(0, width: 32),

          If(
            stb & ~ack,
            then: [
              ack < Const(1),

              // A byte store keeps the bytes SEL does not select, so a
              // partial store to this slot cannot pull in unselected (stale
              // MOSI) bits from the rest of the word.
              for (var src = 0; src < sources; src++)
                If(
                  addrHit(src * 4),
                  then: [
                    If(
                      we,
                      then: [
                        priority[src] < bus.selMerge(priority[src], src * 4),
                      ],
                      orElse: [
                        datOut[laneOf(src * 4)] < priority[src].zeroExtend(32),
                      ],
                    ),
                  ],
                ),

              If(
                addrHit(0x1000),
                then: [
                  datOut[laneOf(0x1000)] <
                      [
                        for (
                          var src = (sources > 32 ? 31 : sources - 1);
                          src >= 0;
                          src--
                        )
                          pending[src],
                      ].concat().zeroExtend(32),
                ],
              ),

              for (var ctx = 0; ctx < contexts; ctx++)
                If(
                  addrHit(0x2000 + ctx * 0x80),
                  then: [
                    If(
                      we,
                      then: [
                        // A bit whose byte SEL does not select keeps its
                        // old value: a byte store only reaches the sources
                        // in the bytes it selects.
                        for (var src = 0; src < sources && src < 32; src++)
                          If(
                            bus.sel[laneOf(0x2000 + ctx * 0x80) * 4 + src ~/ 8],
                            then: [
                              enable[ctx][src] <
                                  wrData(0x2000 + ctx * 0x80)[src],
                            ],
                          ),
                      ],
                    ),
                    If(
                      ~we,
                      then: [
                        datOut[laneOf(0x2000 + ctx * 0x80)] <
                            [
                              for (
                                var src = (sources > 32 ? 31 : sources - 1);
                                src >= 0;
                                src--
                              )
                                enable[ctx][src],
                            ].concat().zeroExtend(32),
                      ],
                    ),
                  ],
                ),

              for (var ctx = 0; ctx < contexts; ctx++)
                If(
                  addrHit(0x200000 + ctx * 0x1000),
                  then: [
                    If(
                      we,
                      then: [
                        threshold[ctx] <
                            bus.selMerge(
                              threshold[ctx],
                              0x200000 + ctx * 0x1000,
                            ),
                      ],
                      orElse: [
                        datOut[laneOf(0x200000 + ctx * 0x1000)] <
                            threshold[ctx].zeroExtend(32),
                      ],
                    ),
                  ],
                ),

              for (var ctx = 0; ctx < contexts; ctx++)
                // A claim READ has a side effect: it masks the source. So the
                // read arm is gated by SEL too, or a master that reads only the
                // threshold half of the same bus word would eat an interrupt.
                // A claim WRITE (complete) is gated by SEL over only the bytes
                // the source id occupies, so a store that misses those bytes
                // cannot complete a source from stale, unselected MOSI bits.
                If(
                  addrHit(0x200004 + ctx * 0x1000),
                  then: [
                    If(
                      we,
                      then: [
                        If(
                          bus.selAny(
                            0x200004 + ctx * 0x1000,
                            (sources.bitLength + 7) ~/ 8,
                          ),
                          then: [
                            for (var src = 0; src < sources; src++)
                              If(
                                wrData(0x200004 + ctx * 0x1000)
                                    .getRange(0, sources.bitLength)
                                    .eq(Const(src, width: sources.bitLength)),
                                then: [
                                  claimed[src] < Const(0),
                                  pending[src] < Const(0),
                                ],
                              ),
                          ],
                        ),
                      ],
                      orElse: [
                        If(
                          laneSel(0x200004 + ctx * 0x1000),
                          then: [
                            datOut[laneOf(0x200004 + ctx * 0x1000)] <
                                winner[ctx],
                            for (var src = 0; src < sources; src++)
                              If(
                                claimHit[ctx][src],
                                then: [claimed[src] < Const(1)],
                              ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
            ],
          ),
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
  );
}
