import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_master_port.dart';
import '../bus/bus_slave_port.dart';
import '../bus/port/port_cdc.dart' show HarborFabricClock;
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import '../soc/target.dart' show HarborSystemResetInputs;
import 'imsic.dart';

/// How an APLIC domain signals interrupts to harts (AIA 4.5.1, domaincfg.DM).
enum HarborAplicDelivery {
  /// Wires to the harts, with IDC structures.
  direct,

  /// MSI writes to the IMSIC files of the harts.
  msi,
}

/// The privilege level of an APLIC interrupt domain.
enum HarborAplicLevel {
  /// The root domain at machine level.
  machine,

  /// A supervisor level domain. Its MSIs go to the supervisor files.
  supervisor,
}

/// The MSI address layout of an APLIC in MSI delivery mode (AIA 4.9.1).
///
/// The APLIC has a machine root domain and, when [sBasePpn] is set, one
/// supervisor child domain. The fields have the names of the mmsiaddrcfgh
/// and smsiaddrcfgh fields. The machine MSI address of hart index `h` is
/// `(basePpn | (g << (hhxs + 12)) | (i << lhxs)) << 12`, with
/// `g = (h >> lhxw) & (2^hhxw - 1)` and `i = h & (2^lhxw - 1)`. A supervisor
/// address uses [sBasePpn] and [sLhxs] in place of [basePpn] and [lhxs]. The
/// guest index is always 0, and the two domains use the same hart indices.
class HarborAplicMsiConfig {
  /// Base PPN of the machine files, the address of the file of hart index 0
  /// shifted right by 12.
  final int basePpn;

  /// LHXW, the hart index bits in a group.
  final int lhxw;

  /// HHXW, the group index bits.
  final int hhxw;

  /// HHXS, the group index address bit minus 24.
  final int hhxs;

  /// LHXS of the machine files, the hart index address bit minus 12.
  final int lhxs;

  /// Base PPN of the supervisor files, or null for no supervisor domain.
  final int? sBasePpn;

  /// LHXS of the supervisor files.
  final int sLhxs;

  /// Implemented EIID bits, 1 to 11.
  final int eiidBits;

  /// When true, mmsiaddrcfgh.L is 1 from reset and all fields are read-only.
  /// When false, L is 0 from system reset and software can change the two
  /// Base PPN values until it writes L as 1. The other fields are read-only
  /// in the two cases.
  final bool locked;

  /// When true, each source is delegated to the supervisor domain at reset,
  /// so the OS gets its interrupts also when the machine firmware does not
  /// delegate them. Machine software can take a source back. It has no
  /// effect without a supervisor domain.
  final bool resetDelegated;

  /// Width of the MSI master address.
  final int addressWidth;

  /// The label of the machine IMSIC device tree node, for `msi-parent`.
  final String msiParentLabel;

  /// The label of the supervisor IMSIC device tree node.
  final String? sMsiParentLabel;

  const HarborAplicMsiConfig({
    required this.basePpn,
    required this.msiParentLabel,
    this.lhxw = 0,
    this.hhxw = 0,
    this.hhxs = 0,
    this.lhxs = 0,
    this.sBasePpn,
    this.sLhxs = 0,
    this.sMsiParentLabel,
    this.eiidBits = 11,
    this.locked = true,
    this.addressWidth = 32,
    this.resetDelegated = true,
  });

  /// The layout of the files of [imsic] (AIA 3.6 and 4.9.1). The IMSIC must
  /// have machine files for the root domain. With [supervisor], the APLIC
  /// also has a supervisor domain for the supervisor files.
  factory HarborAplicMsiConfig.forImsic(
    HarborImsic imsic, {
    bool supervisor = true,
    bool locked = true,
    bool resetDelegated = true,
  }) {
    if (!imsic.hasMachine) {
      throw ArgumentError.value(
        imsic.levels,
        'imsic',
        'has no machine files for the machine root domain of the APLIC',
      );
    }
    if (imsic.groupIndexBits > 0 && imsic.groupIndexShift < 24) {
      throw ArgumentError.value(
        imsic.groupIndexShift,
        'imsic',
        'the group index shift must be 24 or more for an APLIC',
      );
    }
    return HarborAplicMsiConfig(
      basePpn: imsic.mBase! >> 12,
      lhxw: imsic.hartIndexBits,
      hhxw: imsic.groupIndexBits,
      hhxs: imsic.groupIndexBits > 0 ? imsic.groupIndexShift - 24 : 0,
      sBasePpn: supervisor ? imsic.sBase >> 12 : null,
      sLhxs: imsic.guestIndexBits,
      eiidBits: imsic.idWidth,
      locked: locked,
      resetDelegated: resetDelegated,
      addressWidth: imsic.fabricAddressWidth,
      msiParentLabel: harborDeviceTreeLabel('${imsic.name}_m'),
      sMsiParentLabel: supervisor
          ? harborDeviceTreeLabel('${imsic.name}_s')
          : null,
    );
  }

  /// True when the APLIC has a supervisor domain.
  bool get hasSupervisor => sBasePpn != null;

  /// The MSI address of [hartIndex] at [level].
  int address(
    int hartIndex, [
    HarborAplicLevel level = HarborAplicLevel.machine,
  ]) {
    final s = level == HarborAplicLevel.supervisor;
    final g = (hartIndex >> lhxw) & ((1 << hhxw) - 1);
    final i = hartIndex & ((1 << lhxw) - 1);
    return ((s ? sBasePpn! : basePpn) |
            (g << (hhxs + 12)) |
            (i << (s ? sLhxs : lhxs))) <<
        12;
  }

  /// The mmsiaddrcfgh fields other than L and High Base PPN.
  int get mmsiaddrcfghFields =>
      (hhxs << 24) | (lhxs << 20) | (hhxw << 16) | (lhxw << 12);

  /// Null when the MSIs of [harts] harts reach the files of [imsic] at each
  /// level of the APLIC. Otherwise the reason that they do not.
  String? mismatch(HarborImsic imsic, int harts) {
    if (!imsic.hasMachine) return 'the IMSIC has no machine files';
    if (eiidBits < imsic.idWidth) {
      return 'EIID has $eiidBits bits, but the IMSIC has ${imsic.identities} '
          'identities';
    }
    final perGroup = 1 << imsic.hartIndexBits;
    for (final level in [
      HarborAplicLevel.machine,
      if (hasSupervisor) HarborAplicLevel.supervisor,
    ]) {
      final machine = level == HarborAplicLevel.machine;
      final stride = machine ? HarborImsic.mStrideBits : imsic.sStrideBits;
      final base = machine ? imsic.mBase! : imsic.sBase;
      for (var h = 0; h < harts; h++) {
        final page =
            base |
            ((h ~/ perGroup) << imsic.groupIndexShift) |
            ((h % perGroup) << stride);
        if (address(h, level) != page) {
          return 'the ${level.name} MSI address '
              '0x${address(h, level).toRadixString(16)} of hart $h is not its '
              'IMSIC file 0x${page.toRadixString(16)}';
        }
      }
    }
    return null;
  }

  List<String> get _nameParts => [
    'msi',
    'b${basePpn.toRadixString(16)}',
    'lw$lhxw',
    'hw$hhxw',
    'hs$hhxs',
    'ls$lhxs',
    if (sBasePpn case final s?) ...['sb${s.toRadixString(16)}', 'sls$sLhxs'],
    'e$eiidBits',
    if (!locked) 'u',
    if (hasSupervisor && !resetDelegated) 'nd',
    'a$addressWidth',
  ];

  void _check(int harts) {
    if (addressWidth < 13 || addressWidth > 56) {
      throw RangeError.range(addressWidth, 13, 56, 'addressWidth');
    }
    if (eiidBits < 1 || eiidBits > 11) {
      throw RangeError.range(eiidBits, 1, 11, 'eiidBits');
    }
    if (lhxw < 0 || lhxw > 15) throw RangeError.range(lhxw, 0, 15, 'lhxw');
    if (hhxw < 0 || hhxw > 7) throw RangeError.range(hhxw, 0, 7, 'hhxw');
    if (hhxs < 0 || hhxs > 31) throw RangeError.range(hhxs, 0, 31, 'hhxs');
    if (lhxs < 0 || lhxs > 7) throw RangeError.range(lhxs, 0, 7, 'lhxs');
    if (sLhxs < 0 || sLhxs > 7) throw RangeError.range(sLhxs, 0, 7, 'sLhxs');
    for (final (name, ppn) in [('basePpn', basePpn), ('sBasePpn', sBasePpn)]) {
      if (ppn != null && (ppn < 0 || ppn >= 1 << (addressWidth - 12))) {
        throw RangeError.value(
          ppn,
          name,
          'does not fit the $addressWidth-bit MSI address',
        );
      }
    }
    if (hasSupervisor && sMsiParentLabel == null) {
      throw ArgumentError.value(
        sMsiParentLabel,
        'sMsiParentLabel',
        'is necessary with a supervisor domain',
      );
    }
    if (harts > 1 << (lhxw + hhxw)) {
      throw RangeError.value(
        harts,
        'harts',
        'needs more than $lhxw hart and $hhxw group index bits',
      );
    }
    for (final level in [
      HarborAplicLevel.machine,
      if (hasSupervisor) HarborAplicLevel.supervisor,
    ]) {
      if (address(harts - 1, level) >= 1 << addressWidth) {
        throw RangeError.value(
          harts,
          'harts',
          'the ${level.name} MSI address of the last hart does not fit '
              '$addressWidth bits',
        );
      }
    }
  }
}

/// RISC-V Advanced Platform-Level Interrupt Controller (APLIC).
///
/// Part of the RISC-V Advanced Interrupt Architecture (AIA) spec.
/// Supports direct interrupt delivery mode.
///
/// Register map (RISC-V AIA APLIC spec):
/// - `domaincfg`:     0x0000
/// - `sourcecfg[i]`:  0x0004 + (i-1)*4
/// - `setip`:         0x1C00       (set pending bitmap)
/// - `clrip`:         0x1D00       (clear pending bitmap)
/// - `setie`:         0x1E00       (set enable bitmap)
/// - `clrie`:         0x1F00       (clear enable bitmap)
/// - `target[i]`:     0x3004 + (i-1)*4
/// - IDC per hart:    0x4000 + hart*32
///   - `idelivery` +0x00, `iforce` +0x04, `ithreshold` +0x08, `claimi` +0x1C
///
/// With [delivery] set to [HarborAplicDelivery.msi], the APLIC has a machine
/// root domain at [baseAddress] and, when [msi] has a supervisor layout, a
/// supervisor child domain at `baseAddress + 0x4000`. Each domain has the
/// AIA 4.5 register map and no IDC structures. The root domain delegates a
/// source to the child with sourcecfg.D. Source `i` is `src_irq_i`, for `i`
/// from 1 to `sources - 1`. domaincfg.DM reads 1 and is fixed. A pending and
/// enabled source sends one 32-bit MSI write of its EIID on the `msi` master
/// port. Add that port to the SoC with `HarborInterruptRouting.addMsiMaster`.
/// One MSI is open at a time, the next starts after the ack, and the sources
/// take turns. `msi_error_count` counts the MSI writes that ended with a bus
/// error.
class HarborAplic extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborSecondarySlaveProvider,
        HarborNarrowSlaveOk
    implements HarborSystemResetInputs {
  final int sources;
  final int harts;
  final int priorityBits;
  final int baseAddress;

  /// The delivery mode of the domains.
  final HarborAplicDelivery delivery;

  /// The MSI layout, or null in direct mode.
  final HarborAplicMsiConfig? msi;

  late final List<Logic> externalInterrupt;
  late final List<Logic> sourceInterrupt;

  /// Bus slave port.
  late final BusSlavePort bus;

  /// The MSI master port, or null in direct mode.
  late final BusMasterPort? msiBus;

  /// Count of MSI writes with a bus error, saturating at 65535. Null in
  /// direct mode.
  Logic? get msiErrorCount =>
      delivery == HarborAplicDelivery.msi ? output('msi_error_count') : null;

  /// The input that resets the MSI address registers. It exists only when
  /// they are not locked from reset. The SoC drives it with the system reset.
  static const systemResetPort = 'system_reset';

  @override
  List<String> get systemResetInputs =>
      msi != null && !msi!.locked ? const [systemResetPort] : const [];

  /// The size of the register region.
  int get regionSize => switch (msi) {
    null => 0x8000,
    final m => m.hasSupervisor ? 0x8000 : 0x4000,
  };

  /// The machine domain region.
  BusAddressRange get machineRange => BusAddressRange(
    baseAddress,
    delivery == HarborAplicDelivery.msi ? 0x4000 : 0x8000,
  );

  /// The supervisor domain region, or null without a supervisor domain.
  BusAddressRange? get supervisorRange => msi?.hasSupervisor ?? false
      ? BusAddressRange(baseAddress + 0x4000, 0x4000)
      : null;

  @override
  List<({String busInterfaceName, BusAddressRange range})>
  get secondarySlaves => const [];

  @override
  BusAddressRange get busRange => BusAddressRange(baseAddress, regionSize);

  HarborAplic({
    required this.baseAddress,
    this.sources = 32,
    this.harts = 1,
    this.priorityBits = 8,
    this.delivery = HarborAplicDelivery.direct,
    this.msi,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborAplic', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: 16,
             dataWidth: 32,
             cross: crossFabricClock,
           ),
           's$sources',
           'h$harts',
           'p$priorityBits',
           if (delivery == HarborAplicDelivery.msi && msi != null)
             ...msi._nameParts,
         ]),
         name: name ?? 'aplic',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);

    final fabricClock = BusSlavePort.fabricClockInputs(
      this,
      cross: crossFabricClock,
    );
    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: 16,
      dataWidth: 32,
      fabricClock: fabricClock,
    );

    if (delivery == HarborAplicDelivery.msi) {
      final cfg = msi;
      if (cfg == null) {
        throw ArgumentError.value(msi, 'msi', 'is necessary in MSI mode');
      }
      _buildMsi(cfg, fabricKind, fabricClock);
      return;
    }
    if (msi != null) {
      throw ArgumentError.value(msi, 'msi', 'must be null in direct mode');
    }
    msiBus = null;

    final clk = input('clk');
    final reset = bus.reset;
    // Decode only the bits of the 0x8000 window, so absolute and relative
    // addresses both work.
    final addr = bus.windowAddr(0x8000);
    final datIn = bus.dataIn;
    final datOut = bus.dataOut;
    final ack = bus.ack;
    final stb = bus.stb;
    final we = bus.we;

    sourceInterrupt = List.generate(sources, (i) {
      createPort('src_irq_$i', PortDirection.input);
      return input('src_irq_$i');
    });

    externalInterrupt = List.generate(harts, (i) => addOutput('ext_irq_$i'));

    final domaincfg = Logic(name: 'domaincfg', width: 32);
    final sourcecfg = List.generate(
      sources,
      (i) => Logic(name: 'sourcecfg_$i', width: 10),
    );
    final pending = List.generate(sources, (i) => Logic(name: 'pending_$i'));
    final enabled = List.generate(sources, (i) => Logic(name: 'enabled_$i'));
    final target = List.generate(
      sources,
      (i) => Logic(name: 'target_$i', width: 32),
    );

    final idelivery = List.generate(harts, (i) => Logic(name: 'idelivery_$i'));
    final iforce = List.generate(harts, (i) => Logic(name: 'iforce_$i'));
    final ithreshold = List.generate(
      harts,
      (i) => Logic(name: 'ithreshold_$i', width: priorityBits),
    );

    final hartIdWidth = harts.bitLength.clamp(1, 18);

    // Interrupt delivery
    for (var h = 0; h < harts; h++) {
      Logic anyActive = iforce[h];
      for (var src = 0; src < sources; src++) {
        final targetHart = target[src].getRange(0, hartIdWidth);
        final targetPri = target[src].getRange(18, 18 + priorityBits);
        final active =
            pending[src] &
            enabled[src] &
            idelivery[h] &
            targetHart.eq(Const(h, width: hartIdWidth)) &
            targetPri.gt(ithreshold[h]);
        anyActive = anyActive | active;
      }
      externalInterrupt[h] <= anyActive;
    }

    Sequential(clk, [
      If(
        reset,
        then: [
          domaincfg < Const(0, width: 32),
          for (var i = 0; i < sources; i++) ...[
            sourcecfg[i] < Const(0, width: 10),
            pending[i] < Const(0),
            enabled[i] < Const(0),
            target[i] < Const(0, width: 32),
          ],
          for (var h = 0; h < harts; h++) ...[
            idelivery[h] < Const(0),
            iforce[h] < Const(0),
            ithreshold[h] < Const(0, width: priorityBits),
          ],
          ack < Const(0),
          datOut < Const(0, width: 32),
        ],
        orElse: [
          for (var i = 0; i < sources; i++)
            If(sourceInterrupt[i], then: [pending[i] < Const(1)]),

          ack < Const(0),
          datOut < Const(0, width: 32),

          If(
            stb & ~ack,
            then: [
              ack < Const(1),

              // domaincfg
              If(
                addr.eq(Const(0x0000, width: 15)),
                then: [
                  If(
                    we,
                    then: [domaincfg < bus.selMerge(domaincfg, 0x0000)],
                    orElse: [datOut < domaincfg],
                  ),
                ],
              ),

              // sourcecfg
              for (var i = 0; i < sources; i++)
                If(
                  addr.eq(Const(0x0004 + i * 4, width: 15)),
                  then: [
                    If(
                      we,
                      then: [
                        sourcecfg[i] <
                            bus.selMerge(sourcecfg[i], 0x0004 + i * 4),
                      ],
                      orElse: [datOut < sourcecfg[i].zeroExtend(32)],
                    ),
                  ],
                ),

              // setip
              If(
                addr.eq(Const(0x1C00, width: 15)),
                then: [
                  If(
                    we,
                    then: [
                      // A bit whose byte SEL does not select stays as it
                      // was: a byte store only reaches the sources in the
                      // bytes it selects.
                      for (var i = 0; i < sources && i < 32; i++)
                        If(
                          datIn[i] & bus.sel[i ~/ 8],
                          then: [pending[i] < Const(1)],
                        ),
                    ],
                    orElse: [
                      datOut <
                          [
                            for (
                              var i = (sources > 32 ? 31 : sources - 1);
                              i >= 0;
                              i--
                            )
                              pending[i],
                          ].concat().zeroExtend(32),
                    ],
                  ),
                ],
              ),

              // clrip
              If(
                addr.eq(Const(0x1D00, width: 15)),
                then: [
                  If(
                    we,
                    then: [
                      for (var i = 0; i < sources && i < 32; i++)
                        If(
                          datIn[i] & bus.sel[i ~/ 8],
                          then: [pending[i] < Const(0)],
                        ),
                    ],
                  ),
                ],
              ),

              // setie
              If(
                addr.eq(Const(0x1E00, width: 15)),
                then: [
                  If(
                    we,
                    then: [
                      for (var i = 0; i < sources && i < 32; i++)
                        If(
                          datIn[i] & bus.sel[i ~/ 8],
                          then: [enabled[i] < Const(1)],
                        ),
                    ],
                    orElse: [
                      datOut <
                          [
                            for (
                              var i = (sources > 32 ? 31 : sources - 1);
                              i >= 0;
                              i--
                            )
                              enabled[i],
                          ].concat().zeroExtend(32),
                    ],
                  ),
                ],
              ),

              // clrie
              If(
                addr.eq(Const(0x1F00, width: 15)),
                then: [
                  If(
                    we,
                    then: [
                      for (var i = 0; i < sources && i < 32; i++)
                        If(
                          datIn[i] & bus.sel[i ~/ 8],
                          then: [enabled[i] < Const(0)],
                        ),
                    ],
                  ),
                ],
              ),

              // target
              for (var i = 0; i < sources; i++)
                If(
                  addr.eq(Const(0x3004 + i * 4, width: 15)),
                  then: [
                    If(
                      we,
                      then: [
                        target[i] < bus.selMerge(target[i], 0x3004 + i * 4),
                      ],
                      orElse: [datOut < target[i]],
                    ),
                  ],
                ),

              // IDC per hart
              for (var h = 0; h < harts; h++) ...[
                If(
                  addr.eq(Const(0x4000 + h * 32, width: 15)),
                  then: [
                    If(
                      we & bus.selAny(0x4000 + h * 32, 1),
                      then: [idelivery[h] < datIn[0]],
                      orElse: [datOut < idelivery[h].zeroExtend(32)],
                    ),
                  ],
                ),
                If(
                  addr.eq(Const(0x4000 + h * 32 + 4, width: 15)),
                  then: [
                    If(
                      we & bus.selAny(0x4000 + h * 32 + 4, 1),
                      then: [iforce[h] < datIn[0]],
                      orElse: [datOut < iforce[h].zeroExtend(32)],
                    ),
                  ],
                ),
                If(
                  addr.eq(Const(0x4000 + h * 32 + 8, width: 15)),
                  then: [
                    If(
                      we,
                      then: [
                        ithreshold[h] <
                            bus.selMerge(ithreshold[h], 0x4000 + h * 32 + 8),
                      ],
                      orElse: [datOut < ithreshold[h].zeroExtend(32)],
                    ),
                  ],
                ),
                // claimi
                If(
                  addr.eq(Const(0x4000 + h * 32 + 0x1C, width: 15)),
                  then: [
                    for (var src = 0; src < sources; src++)
                      If(
                        pending[src] &
                            enabled[src] &
                            target[src]
                                .getRange(0, hartIdWidth)
                                .eq(Const(h, width: hartIdWidth)),
                        then: [
                          datOut < Const(src, width: 32),
                          pending[src] < Const(0),
                        ],
                      ),
                  ],
                ),
              ],
            ],
          ),
        ],
      ),
    ]);
  }

  void _buildMsi(
    HarborAplicMsiConfig cfg,
    HarborFabricKind fabricKind,
    HarborFabricClock? fabricClock,
  ) {
    if (sources < 2 || sources > 1024) {
      throw RangeError.range(sources, 2, 1024, 'sources');
    }
    if (harts < 1 || harts > 1 << 14) {
      throw RangeError.range(harts, 1, 1 << 14, 'harts');
    }
    cfg._check(harts);

    final clk = input('clk');
    final reset = bus.reset;
    final hasS = cfg.hasSupervisor;
    final a = bus.windowAddr(regionSize);
    final off = hasS ? a.getRange(0, 14) : a;
    final dom = hasS ? a[14] : Const(0);
    final d = bus.dataIn;
    final datOut = bus.dataOut;
    final ack = bus.ack;

    sourceInterrupt = List.generate(sources, (i) {
      createPort('src_irq_$i', PortDirection.input);
      return input('src_irq_$i');
    });
    externalInterrupt = const [];
    if (!cfg.locked) createPort(systemResetPort, PortDirection.input);

    final aw = cfg.addressWidth;
    final m = BusMasterPort.create(
      module: this,
      name: 'msi',
      kind: fabricKind,
      addressWidth: aw,
      dataWidth: 32,
      clk: clk,
      reset: input('reset'),
      useErr: true,
      fabricClock: fabricClock,
    );
    msiBus = m;
    final errCount = addOutput('msi_error_count', width: 16);

    final n = sources - 1;
    final words = (sources + 31) ~/ 32;
    final hw = (harts - 1).bitLength;
    final hs = hw == 0 ? 1 : hw;
    final k = cfg.eiidBits;
    final ppnBits = aw - 12;
    final doms = hasS ? 2 : 1;
    String dn(int x) => x == 0 ? 'm' : 's';

    final fire = bus.stb & ~ack;
    final wr = (fire & bus.we & bus.sel.and() & ~reset).named('reg_write');
    Logic at(int o) => off.eq(Const(o, width: 14));
    Logic wrAny(int o) => wr & at(o);
    Logic wrM(int o) => wr & ~dom & at(o);
    Logic wrS(int o) => wr & dom & at(o);
    Logic wrDom(int x, int o) => x == 0 ? wrM(o) : wrS(o);
    // Hart Index is WLRL. A write of an index above harts - 1 keeps the old
    // index.
    final hartOk = d
        .getRange(18)
        .lte(Const(harts - 1, width: 14))
        .named('hart_ok');
    Logic hartOf(Logic v) => v.getRange(18, 18 + hw);

    final ie = [for (var x = 0; x < doms; x++) Logic(name: 'ie_${dn(x)}')];
    final genBusy = [
      for (var x = 0; x < doms; x++) Logic(name: 'genmsi_busy_${dn(x)}'),
    ];
    final genHart = [
      for (var x = 0; x < doms; x++)
        Logic(name: 'genmsi_hart_${dn(x)}', width: hs),
    ];
    final genEiid = [
      for (var x = 0; x < doms; x++)
        Logic(name: 'genmsi_eiid_${dn(x)}', width: k),
    ];

    final sm = [for (var i = 1; i <= n; i++) Logic(name: 'sm_$i', width: 3)];
    // D of the root domain sourcecfg. The supervisor domain owns the source
    // while it is 1.
    final dl = [
      for (var i = 1; i <= n; i++)
        hasS ? Logic(name: 'delegated_$i') : Const(0),
    ];
    final pend = [for (var i = 1; i <= n; i++) Logic(name: 'pending_$i')];
    final en = [for (var i = 1; i <= n; i++) Logic(name: 'enabled_$i')];
    final prev = [for (var i = 1; i <= n; i++) Logic(name: 'wire_q_$i')];
    final tHart = [
      for (var i = 1; i <= n; i++) Logic(name: 'target_hart_$i', width: hs),
    ];
    final tEiid = [
      for (var i = 1; i <= n; i++) Logic(name: 'target_eiid_$i', width: k),
    ];

    final mStb = Logic(name: 'msi_stb');
    final mGen = Logic(name: 'msi_gen');
    final mS = hasS ? Logic(name: 'msi_supervisor') : Const(0);
    final mHart = Logic(name: 'msi_hart', width: hs);
    final mEiid = Logic(name: 'msi_eiid', width: k);
    final errs = Logic(name: 'msi_errors', width: 16);
    errCount <= errs;
    // After an extempore MSI ends with a bus error, the sources and the
    // other domain go first once.
    final genYield = Logic(name: 'genmsi_yield');
    final sFirst = hasS ? Logic(name: 'genmsi_s_first') : Const(0);
    final pw = (n - 1).bitLength;
    final ptr = pw == 0 ? null : Logic(name: 'msi_next', width: pw);

    // The Base PPN values are registers only while they can change.
    final ppn = cfg.locked ? null : Logic(name: 'base_ppn', width: ppnBits);
    final sPpn = cfg.locked || !hasS
        ? null
        : Logic(name: 's_base_ppn', width: ppnBits);
    final lock = cfg.locked ? Const(1) : Logic(name: 'msiaddrcfg_lock');

    final active = <Logic>[];
    final isLevel = <Logic>[];
    final rect = <Logic>[];
    final inv = <Logic>[];
    for (var j = 0; j < n; j++) {
      final s = sm[j];
      final i = j + 1;
      final edge = (s[2] & ~s[1]).named('edge_$i');
      final level = (s[2] & s[1]).named('level_$i');
      active.add(s.neq(0).named('active_$i'));
      isLevel.add(level);
      inv.add((s[2] & s[0]).named('inverted_$i'));
      rect.add(
        ((edge | level) & (sourceInterrupt[i] ^ inv[j])).named('rect_$i'),
      );
    }

    final cand = [
      for (var j = 0; j < n; j++)
        pend[j] & en[j] & (hasS ? mux(dl[j], ie[1], ie[0]) : ie[0]),
    ].rconcat().named('msi_cand');
    // Round robin: the first candidate at or after [ptr], else the first.
    final (anyCand, firstIdx) = _firstSet(cand);
    Logic pick = firstIdx;
    if (ptr != null) {
      final upper = [
        for (var j = 0; j < n; j++) ptr.lte(Const(j, width: pw)),
      ].rconcat();
      final (anyUpper, upperIdx) = _firstSet(cand & upper);
      pick = mux(anyUpper, upperIdx, firstIdx);
    }
    pick = pick.named('msi_pick');
    final idle = ~mStb;
    final noYield = ~(genYield & anyCand);
    final startGenM = (idle & genBusy[0] & noYield & ~(sFirst & genBusy.last))
        .named('msi_start_gen_m');
    final startGenS = hasS
        ? (idle & genBusy[1] & noYield & ~startGenM).named('msi_start_gen_s')
        : Const(0);
    final startSrc = (idle & anyCand & ~startGenM & ~startGenS).named(
      'msi_start_src',
    );
    Logic pickOf(List<Logic> l) => l.length == 1 ? l.first : pick.selectFrom(l);

    final numHigh = d.getRange(10).eq(0);
    final num = d.getRange(0, 10);
    final setNumWr = wrAny(0x1CDC) | wrAny(0x2000);

    final pendNext = <Logic>[];
    final enNext = <Logic>[];
    for (var j = 0; j < n; j++) {
      final i = j + 1;
      final w = i ~/ 32;
      final b = i % 32;
      // A register write reaches the source only in the domain that owns it.
      final own = hasS ? ~(dom ^ dl[j]) : Const(1);
      final numIs = (numHigh & num.eq(Const(i, width: 10))).named('num_$i');
      final swSet = own & ((wrAny(0x1C00 + 4 * w) & d[b]) | (setNumWr & numIs));
      final swClr =
          own & ((wrAny(0x1D00 + 4 * w) & d[b]) | (wrAny(0x1DDC) & numIs));
      final ieSet =
          own & ((wrAny(0x1E00 + 4 * w) & d[b]) | (wrAny(0x1EDC) & numIs));
      final ieClr =
          own & ((wrAny(0x1F00 + 4 * w) & d[b]) | (wrAny(0x1FDC) & numIs));
      final r = rect[j];
      // The edge comes from the wire, so a mode change makes no edge.
      final rise = r & ~(prev[j] ^ inv[j]);
      // AIA 4.7: a level source takes a setip write only while its
      // rectified input is high, and its pending bit is 0 while it is low.
      final set = (sm[j][2] & rise) | (swSet & active[j] & (~isLevel[j] | r));
      final fwd = startSrc & pick.eq(Const(j, width: pick.width));
      final clr = swClr | fwd;
      // AIA 4.5.2: a source that moves to the other domain is inactive there
      // before, so its pending and enable bits start at 0.
      final move = hasS ? wrM(4 * i) & (d[10] ^ dl[j]) : Const(0);
      pendNext.add(
        (active[j] & ~move & ~(isLevel[j] & ~r) & (set | (pend[j] & ~clr)))
            .named('pending_next_$i'),
      );
      enNext.add(
        (active[j] & ~move & (ieSet | (en[j] & ~ieClr))).named(
          'enabled_next_$i',
        ),
      );
    }

    Logic bits(List<Logic> perSource, int w) => [
      for (var b = 31; b >= 0; b--)
        if (w * 32 + b >= 1 && w * 32 + b <= n)
          perSource[w * 32 + b - 1]
        else
          Const(0),
    ].concat();

    Logic field(Logic hart, Logic eiid) => [
      if (hw > 0) hart.getRange(0, hw).zeroExtend(14) else Const(0, width: 14),
      Const(0, width: 18 - k),
      eiid,
    ].concat();

    Logic ppnLow(Logic? reg, int value) => reg == null
        ? Const(value & 0xFFFFFFFF, width: 32)
        : (ppnBits >= 32 ? reg.getRange(0, 32) : reg.zeroExtend(32));
    Logic ppnHigh(Logic? reg, int value) => reg == null
        ? Const((value >> 32) & 0xFFF, width: 12)
        : (ppnBits > 32
              ? reg.getRange(32).zeroExtend(12)
              : Const(0, width: 12));
    final mmHigh = [
      lock,
      Const(cfg.mmsiaddrcfghFields >> 12, width: 19),
      ppnHigh(ppn, cfg.basePpn),
    ].concat();
    final smHigh = hasS
        ? [
            Const(cfg.sLhxs << 8, width: 20),
            ppnHigh(sPpn, cfg.sBasePpn!),
          ].concat()
        : null;

    Logic readDomain(int x) {
      final s = x == 1;
      Logic owns(int j) => hasS ? (s ? dl[j] : ~dl[j]) : Const(1);
      List<Logic> view(List<Logic> l) =>
          hasS ? [for (var j = 0; j < n; j++) l[j] & owns(j)] : l;
      final rd = Logic(name: 'reg_read_${dn(x)}', width: 32);
      Combinational([
        Case(
          off,
          [
            CaseItem(Const(0x0000, width: 14), [
              rd <
                  [
                    Const(0x80, width: 8),
                    Const(0, width: 15),
                    ie[x],
                    Const(4, width: 8),
                  ].concat(),
            ]),
            for (var j = 0; j < n; j++)
              CaseItem(Const(4 * (j + 1), width: 14), [
                rd <
                    (!hasS
                        ? sm[j].zeroExtend(32)
                        : s
                        ? mux(dl[j], sm[j].zeroExtend(32), Const(0, width: 32))
                        : mux(
                            dl[j],
                            Const(0x400, width: 32),
                            sm[j].zeroExtend(32),
                          )),
              ]),
            if (!s) ...[
              CaseItem(Const(0x1BC0, width: 14), [
                rd < ppnLow(ppn, cfg.basePpn),
              ]),
              CaseItem(Const(0x1BC4, width: 14), [rd < mmHigh]),
              if (hasS) ...[
                CaseItem(Const(0x1BC8, width: 14), [
                  rd < ppnLow(sPpn, cfg.sBasePpn!),
                ]),
                CaseItem(Const(0x1BCC, width: 14), [rd < smHigh!]),
              ],
            ],
            for (var w = 0; w < words; w++) ...[
              CaseItem(Const(0x1C00 + 4 * w, width: 14), [
                rd < bits(view(pend), w),
              ]),
              CaseItem(Const(0x1D00 + 4 * w, width: 14), [
                rd < bits(view(rect), w),
              ]),
              CaseItem(Const(0x1E00 + 4 * w, width: 14), [
                rd < bits(view(en), w),
              ]),
            ],
            CaseItem(Const(0x3000, width: 14), [
              rd <
                  (field(genHart[x], genEiid[x]) |
                      (genBusy[x].zeroExtend(32) << 12)),
            ]),
            for (var j = 0; j < n; j++)
              CaseItem(Const(0x3000 + 4 * (j + 1), width: 14), [
                rd <
                    mux(
                      active[j] & owns(j),
                      field(tHart[j], tEiid[j]),
                      Const(0, width: 32),
                    ),
              ]),
          ],
          defaultItem: [rd < Const(0, width: 32)],
        ),
      ]);
      return rd;
    }

    final rd = hasS ? mux(dom, readDomain(1), readDomain(0)) : readDomain(0);

    // AIA 4.5.2: SM values 2 and 3 are reserved and become Inactive, and a
    // leaf domain sets the full register to 0 for a write with D set.
    final smIn = d.getRange(0, 3);
    final smWrite = mux(
      ~d[10] & (smIn.eq(1) | smIn[2]),
      smIn,
      Const(0, width: 3),
    ).named('sm_write');

    Sequential(clk, [
      If(
        reset,
        then: [
          for (var x = 0; x < doms; x++) ...[
            ie[x] < 0,
            genBusy[x] < 0,
            genHart[x] < 0,
            genEiid[x] < 0,
          ],
          for (var j = 0; j < n; j++) ...[
            sm[j] < 0,
            if (hasS) dl[j] < (cfg.resetDelegated ? 1 : 0),
            pend[j] < 0,
            en[j] < 0,
            prev[j] < 0,
            tHart[j] < 0,
            tEiid[j] < 0,
          ],
          mStb < 0,
          mGen < 0,
          if (hasS) mS < 0,
          mHart < 0,
          mEiid < 0,
          errs < 0,
          genYield < 0,
          if (hasS) sFirst < 0,
          if (ptr != null) ptr < 0,
          ack < 0,
          datOut < 0,
        ],
        orElse: [
          ack < fire,
          datOut < mux(fire & ~bus.we, rd, Const(0, width: 32)),
          for (var x = 0; x < doms; x++) ...[
            If(wrDom(x, 0x0000), then: [ie[x] < d[8]]),
            If(
              wrDom(x, 0x3000) & ~genBusy[x],
              then: [
                genBusy[x] < 1,
                if (hw > 0)
                  If(hartOk, then: [genHart[x] < hartOf(d).zeroExtend(hs)]),
                genEiid[x] < d.getRange(0, k),
              ],
            ),
          ],
          for (var j = 0; j < n; j++) ...[
            pend[j] < pendNext[j],
            en[j] < enNext[j],
            prev[j] < sourceInterrupt[j + 1],
            If(
              wrM(4 * (j + 1)),
              then: [
                if (hasS) dl[j] < d[10],
                // AIA 4.5.2: a write that keeps the source delegated keeps the
                // state of the child.
                sm[j] < (hasS ? mux(d[10] & dl[j], sm[j], smWrite) : smWrite),
              ],
            ),
            if (hasS) If(wrS(4 * (j + 1)) & dl[j], then: [sm[j] < smWrite]),
            If(
              wrAny(0x3000 + 4 * (j + 1)) &
                  active[j] &
                  (hasS ? ~(dom ^ dl[j]) : Const(1)),
              then: [
                if (hw > 0)
                  If(hartOk, then: [tHart[j] < hartOf(d).zeroExtend(hs)]),
                tEiid[j] < d.getRange(0, k),
              ],
            ),
          ],
          If(
            startGenM,
            then: [
              mStb < 1,
              mGen < 1,
              if (hasS) mS < 0,
              mHart < genHart[0],
              mEiid < genEiid[0],
            ],
            orElse: [
              if (hasS)
                If(
                  startGenS,
                  then: [
                    mStb < 1,
                    mGen < 1,
                    mS < 1,
                    mHart < genHart[1],
                    mEiid < genEiid[1],
                    sFirst < 0,
                  ],
                ),
              If(
                startSrc,
                then: [
                  mStb < 1,
                  mGen < 0,
                  if (hasS) mS < pickOf(dl),
                  mHart < pickOf(tHart),
                  mEiid < pickOf(tEiid),
                  genYield < 0,
                  if (ptr != null)
                    ptr <
                        mux(
                          pick.eq(Const(n - 1, width: pick.width)),
                          Const(0, width: pw),
                          pick.getRange(0, pw) + 1,
                        ),
                ],
              ),
            ],
          ),
          If(
            mStb & m.ack,
            then: [
              mStb < 0,
              If(m.err & ~errs.and(), then: [errs < errs + 1]),
              // AIA 4.9.3: Busy clears only when the extempore MSI reached the
              // IMSIC. After a bus error the APLIC sends it again.
              If(
                mGen,
                then: [
                  If(
                    m.err,
                    then: [
                      genYield < 1,
                      if (hasS) If(~mS, then: [sFirst < 1]),
                    ],
                    orElse: [
                      if (hasS)
                        If(mS, then: [genBusy[1] < 0], orElse: [genBusy[0] < 0])
                      else
                        genBusy[0] < 0,
                    ],
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    ]);

    // AIA 4.5.3: only the system reset clears L, so a local reset of the
    // APLIC cannot unlock the MSI addresses.
    if (!cfg.locked) {
      Sequential(clk, [
        If(
          input(systemResetPort),
          then: [
            ppn! < Const(cfg.basePpn, width: ppnBits),
            if (sPpn != null) sPpn < Const(cfg.sBasePpn!, width: ppnBits),
            lock < 0,
          ],
          orElse: [
            If(
              ~lock,
              then: [
                for (final (reg, lo, hi) in [
                  (ppn, 0x1BC0, 0x1BC4),
                  if (sPpn != null) (sPpn, 0x1BC8, 0x1BCC),
                ]) ...[
                  If(
                    wrM(lo),
                    then: [
                      if (ppnBits <= 32)
                        reg < d.getRange(0, ppnBits)
                      else
                        reg < [reg.getRange(32), d].concat(),
                    ],
                  ),
                  if (ppnBits > 32)
                    If(
                      wrM(hi),
                      then: [
                        reg <
                            [
                              d.getRange(0, ppnBits - 32),
                              reg.getRange(0, 32),
                            ].concat(),
                      ],
                    ),
                ],
                If(wrM(0x1BC4), then: [lock < d[31]]),
              ],
            ),
          ],
        ),
      ]);
    }

    // AIA 4.9.1 with guest index 0.
    Logic msiAddr(Logic? reg, int value, int lhxs) {
      Logic addr = reg == null
          ? Const(value << 12, width: aw)
          : [reg, Const(0, width: 12)].concat();
      if (cfg.lhxw > 0 && hw > 0) {
        final w = hw < cfg.lhxw ? hw : cfg.lhxw;
        addr = addr | (mHart.getRange(0, w).zeroExtend(aw) << (lhxs + 12));
      }
      if (cfg.hhxw > 0 && hw > cfg.lhxw) {
        final top = hw < cfg.lhxw + cfg.hhxw ? hw : cfg.lhxw + cfg.hhxw;
        addr =
            addr |
            (mHart.getRange(cfg.lhxw, top).zeroExtend(aw) << (cfg.hhxs + 24));
      }
      return addr;
    }

    final mAddr = msiAddr(ppn, cfg.basePpn, cfg.lhxs);
    m.addr <=
        (hasS ? mux(mS, msiAddr(sPpn, cfg.sBasePpn!, cfg.sLhxs), mAddr) : mAddr)
            .named('msi_addr');
    m.dataOut <= mEiid.zeroExtend(32);
    m.stb <= mStb;
    m.we <= Const(1);
    m.sel <= Const(0xF, width: 4);
    m.lock <= Const(0);
  }

  // The lowest set bit of [v]: a valid flag and its index.
  static (Logic, Logic) _firstSet(Logic v) {
    if (v.width == 1) return (v, Const(0));
    var w = 2;
    while (w < v.width) {
      w <<= 1;
    }
    return _ffs(v.width == w ? v : v.zeroExtend(w));
  }

  static (Logic, Logic) _ffs(Logic v) {
    if (v.width == 2) return (v[0] | v[1], ~v[0]);
    final half = v.width ~/ 2;
    final (loAny, loIdx) = _ffs(v.getRange(0, half));
    final (hiAny, hiIdx) = _ffs(v.getRange(half));
    return (
      loAny | hiAny,
      mux(loAny, [Const(0), loIdx].concat(), [Const(1), hiIdx].concat()),
    );
  }

  @override
  HarborDeviceTreeNode get dtNode {
    final cfg = msi;
    if (cfg == null) {
      return HarborDeviceTreeNode(
        compatible: const ['harbor,aplic', 'riscv,aplic'],
        reg: BusAddressRange(baseAddress, 0x8000),
        interruptController: true,
        interruptCells: 2,
        properties: {'riscv,num-sources': sources},
      );
    }
    // The devices of the SoC take the supervisor domain as their interrupt
    // parent when it exists, because the OS owns that domain.
    return cfg.hasSupervisor ? _supervisorNode(cfg) : _machineNode(cfg);
  }

  @override
  List<HarborDeviceTreeNode> get extraDtNodes => [
    if (msi case final cfg? when cfg.hasSupervisor) _machineNode(cfg),
  ];

  String get _machineLabel => harborDeviceTreeLabel('${name}_m');
  String get _supervisorLabel => harborDeviceTreeLabel('${name}_s');

  HarborDeviceTreeNode _machineNode(HarborAplicMsiConfig cfg) {
    final s = cfg.hasSupervisor;
    return HarborDeviceTreeNode(
      compatible: const ['harbor,aplic', 'riscv,aplic'],
      name: 'interrupt-controller',
      label: _machineLabel,
      reg: machineRange,
      interruptController: !s,
      interruptCells: 2,
      msiDelivery: true,
      properties: {
        if (s) ...{'interrupt-controller': true, '#interrupt-cells': 2},
        'riscv,num-sources': sources - 1,
        'msi-parent': HarborDeviceTreeRef(cfg.msiParentLabel),
        if (s) ...{
          'riscv,children': HarborDeviceTreeRef(_supervisorLabel),
          'riscv,delegation': HarborDeviceTreeCells([
            HarborDeviceTreeRef(_supervisorLabel),
            1,
            sources - 1,
          ]),
        },
      },
    );
  }

  HarborDeviceTreeNode _supervisorNode(HarborAplicMsiConfig cfg) =>
      HarborDeviceTreeNode(
        compatible: const ['harbor,aplic', 'riscv,aplic'],
        name: 'interrupt-controller',
        label: _supervisorLabel,
        reg: supervisorRange!,
        interruptController: true,
        interruptCells: 2,
        msiDelivery: true,
        properties: {
          'riscv,num-sources': sources - 1,
          'msi-parent': HarborDeviceTreeRef(cfg.sMsiParentLabel!),
        },
      );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    // Same reasoning as the PLIC: ACPI matches a real _HID, not the PRP0001
    // device-tree shim. Linux matches `RSCV0002`
    // (drivers/irqchip/irq-riscv-aplic-main.c) and enumerates it with
    // `acpi_get_devices("RSCV0002", ...)` in drivers/acpi/riscv/irq.c, taking
    // gsi_base/id/nr_irqs from the MADT rather than from _DSD. The device-tree
    // form is unaffected, see [dtNode] above.
    hid: 'RSCV0002',
    uid: 0,
    memory: [BusAddressRange(baseAddress, regionSize)],
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'APLIC',
    groupName: 'APLIC',
    description: 'RISC-V Advanced Platform-Level Interrupt Controller',
    baseAddress: baseAddress,
    size: regionSize,
  );
}
