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

  /// Width of the MSI master data, 32 or more and a power of two. The EIID
  /// is in byte lanes 0 to 3, because each MSI address is page aligned.
  final int dataWidth;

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
    this.dataWidth = 32,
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
    int dataWidth = 32,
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
      dataWidth: dataWidth,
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
    if (dataWidth != 32) 'd$dataWidth',
  ];

  void _check(int harts) {
    if (addressWidth < 13 || addressWidth > 56) {
      throw RangeError.range(addressWidth, 13, 56, 'addressWidth');
    }
    if (dataWidth < 32 || dataWidth & (dataWidth - 1) != 0) {
      throw ArgumentError.value(
        dataWidth,
        'dataWidth',
        'must be a power of two and 32 or more',
      );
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

/// The domain layout of an APLIC in direct delivery mode (AIA 4.8).
class HarborAplicDirectConfig {
  /// When true, the APLIC has a supervisor child domain after the machine
  /// root domain. An OS in supervisor mode needs it. When false, the APLIC
  /// only has the machine domain, for a system with no supervisor mode.
  final bool supervisor;

  /// When true, each source is delegated to the supervisor domain at reset,
  /// so the OS gets its interrupts also when the machine firmware does not
  /// delegate them. To take a source back, machine software writes its
  /// sourcecfg with D = 0 and a source mode. It has no effect without a
  /// supervisor domain.
  final bool resetDelegated;

  const HarborAplicDirectConfig({
    this.supervisor = true,
    this.resetDelegated = true,
  });

  List<String> get _nameParts => [
    'dir',
    if (supervisor) 's',
    if (supervisor && !resetDelegated) 'nd',
  ];
}

/// RISC-V Advanced Platform-Level Interrupt Controller (APLIC, AIA 4).
///
/// Source `i` is `src_irq_i`, for `i` from 1 to `sources - 1`. `src_irq_0`
/// is not a source. The APLIC has a machine root domain at [baseAddress]
/// and, when [hasSupervisor] is true, one supervisor child domain after it.
/// Each domain has the AIA 4.5 register map. The root domain delegates a
/// source to the child with sourcecfg.D. domaincfg.DM is fixed by
/// [delivery], and BE is 0.
///
/// In direct mode each domain is 0x8000 bytes, with one IDC structure for
/// each hart index at offset 0x4000 (AIA 4.8). Bit `h` of `meip` is the
/// external interrupt of hart index `h` from the machine domain, and bit `h`
/// of `seip` is the one from the supervisor domain. topi is a register, so
/// an edge on `src_irq_i` gets to `meip` or `seip` after 2 clock cycles.
/// Each IDC has its own priority tree over all sources, so the logic grows
/// with harts times sources.
///
/// In MSI mode each domain is 0x4000 bytes, with no IDC structures. A
/// pending and enabled source sends one 32-bit MSI write of its EIID on the
/// `msi` master port. Add that port to the SoC with
/// `HarborInterruptRouting.addMsiMaster`. One MSI is open at a time, the
/// next starts after the ack, and the sources take turns.
/// `msi_error_count` counts the MSI writes that ended with a bus error.
class HarborAplic extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborSecondarySlaveProvider,
        HarborNarrowSlaveOk
    implements HarborSystemResetInputs {
  /// The count of `src_irq_` inputs. Source 0 is not a source, so the APLIC
  /// has `sources - 1` sources.
  final int sources;
  final int harts;

  /// IPRIOLEN, the bits of a priority number in direct mode, 1 to 8.
  final int priorityBits;
  final int baseAddress;

  /// The delivery mode of the domains.
  final HarborAplicDelivery delivery;

  /// The MSI layout, or null in direct mode.
  final HarborAplicMsiConfig? msi;

  /// The direct layout, or null in MSI mode.
  final HarborAplicDirectConfig? direct;

  late final List<Logic> sourceInterrupt;

  /// The supervisor external interrupt of each hart index, the bits of
  /// `seip`. It is empty without a supervisor domain and in MSI mode, because
  /// then no line of the APLIC goes to SEIP.
  late final List<Logic> externalInterrupt;

  /// Bus slave port.
  late final BusSlavePort bus;

  /// The MSI master port, or null in direct mode.
  late final BusMasterPort? msiBus;

  /// The most harts in direct mode, so that the IDC structures fit in the
  /// 0x8000 bytes of a domain.
  static const maxDirectHarts = 512;

  /// Count of MSI writes with a bus error, saturating at 65535. Null in
  /// direct mode.
  Logic? get msiErrorCount =>
      delivery == HarborAplicDelivery.msi ? output('msi_error_count') : null;

  /// The machine external interrupt of each hart index in direct mode, or
  /// null in MSI mode.
  Logic? get meip =>
      delivery == HarborAplicDelivery.direct ? output('meip') : null;

  /// The supervisor external interrupt of each hart index in direct mode, or
  /// null without a supervisor domain or in MSI mode.
  Logic? get seip => delivery == HarborAplicDelivery.direct && hasSupervisor
      ? output('seip')
      : null;

  /// The input that resets the MSI address registers. It exists only when
  /// they are not locked from reset. The SoC drives it with the system reset.
  static const systemResetPort = 'system_reset';

  @override
  List<String> get systemResetInputs =>
      msi != null && !msi!.locked ? const [systemResetPort] : const [];

  /// True when the APLIC has a supervisor domain.
  bool get hasSupervisor => msi?.hasSupervisor ?? direct!.supervisor;

  /// The size of the register region of one domain.
  int get domainSize => delivery == HarborAplicDelivery.msi ? 0x4000 : 0x8000;

  /// The size of the register region.
  int get regionSize => hasSupervisor ? 2 * domainSize : domainSize;

  /// The machine domain region.
  BusAddressRange get machineRange => BusAddressRange(baseAddress, domainSize);

  /// The supervisor domain region, or null without a supervisor domain.
  BusAddressRange? get supervisorRange => hasSupervisor
      ? BusAddressRange(baseAddress + domainSize, domainSize)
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
    HarborAplicDirectConfig? direct,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : direct = delivery == HarborAplicDelivery.direct
           ? direct ?? const HarborAplicDirectConfig()
           : direct,
       super(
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
           if (delivery == HarborAplicDelivery.direct)
             ...(direct ?? const HarborAplicDirectConfig())._nameParts,
         ]),
         name: name ?? 'aplic',
       ) {
    final cfg = msi;
    if (delivery == HarborAplicDelivery.msi) {
      if (cfg == null) {
        throw ArgumentError.value(msi, 'msi', 'is necessary in MSI mode');
      }
      if (this.direct != null) {
        throw ArgumentError.value(
          this.direct,
          'direct',
          'must be null in MSI mode',
        );
      }
    } else if (cfg != null) {
      throw ArgumentError.value(msi, 'msi', 'must be null in direct mode');
    }
    if (sources < 2 || sources > 1024) {
      throw RangeError.range(sources, 2, 1024, 'sources');
    }
    final maxHarts = cfg != null ? 1 << 14 : maxDirectHarts;
    if (harts < 1 || harts > maxHarts) {
      throw RangeError.range(harts, 1, maxHarts, 'harts');
    }
    if (cfg == null && (priorityBits < 1 || priorityBits > 8)) {
      throw RangeError.range(priorityBits, 1, 8, 'priorityBits');
    }
    cfg?._check(harts);
    if (baseAddress % regionSize != 0) {
      throw ArgumentError.value(
        baseAddress,
        'baseAddress',
        'must be aligned to the 0x${regionSize.toRadixString(16)} byte '
            'region',
      );
    }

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

    sourceInterrupt = List.generate(sources, (i) {
      createPort('src_irq_$i', PortDirection.input);
      return input('src_irq_$i');
    });

    final b = _Domains(this);
    if (cfg != null) {
      externalInterrupt = const [];
      _buildMsi(cfg, b, fabricKind, fabricClock);
    } else {
      msiBus = null;
      _buildDirect(b);
      final os = seip;
      externalInterrupt = [
        if (os != null)
          for (var h = 0; h < harts; h++) os[h],
      ];
    }
    b.finish();
  }

  void _buildDirect(_Domains b) {
    final n = b.n;
    final hs = b.hs;
    final pb = priorityBits;
    final iw = n.bitLength;
    final d = b.d;
    String dn(int x) => _Domains.dn(x);

    final tHart = [
      for (var i = 1; i <= n; i++) Logic(name: 'target_hart_$i', width: hs),
    ];
    final tPrio = [
      for (var i = 1; i <= n; i++) Logic(name: 'target_iprio_$i', width: pb),
    ];
    List<List<Logic>> perHart(String name, [int width = 1]) => [
      for (var x = 0; x < b.doms; x++)
        [
          for (var h = 0; h < harts; h++)
            Logic(name: '${name}_${dn(x)}_$h', width: width),
        ],
    ];
    final idel = perHart('idelivery');
    final ifrc = perHart('iforce');
    final ithr = perHart('ithreshold', pb);
    final topId = perHart('topi_id', iw);
    final topPrio = perHart('topi_iprio', pb);

    int idc(int h, int o) => 0x4000 + 32 * h + o;
    final read = b.fire & ~bus.we;
    final claim = [
      for (var x = 0; x < b.doms; x++)
        [
          for (var h = 0; h < harts; h++)
            (read & b.domIs(x) & b.at(idc(h, 0x1C))).named('claim_${dn(x)}_$h'),
        ],
    ];

    // AIA 4.8.1.5: a claim clears the pending bit of the source that topi
    // shows. Only one IDC can have the access, so an OR selects its topi.
    final claimed = [
      for (var x = 0; x < b.doms; x++)
        for (var h = 0; h < harts; h++)
          mux(claim[x][h], topId[x][h], Const(0, width: iw)),
    ].reduce((p, q) => p | q).named('claimed_id');
    for (var j = 0; j < n; j++) {
      b.take[j] <= claimed.eq(Const(j + 1, width: iw));
    }

    // AIA 4.8.1.4: the top interrupt has the lowest priority number, and of
    // those the lowest identity. The minimum is the only candidate to check
    // against ithreshold.
    final topIdNext = <List<Logic>>[];
    final topPrioNext = <List<Logic>>[];
    for (var x = 0; x < b.doms; x++) {
      topIdNext.add([]);
      topPrioNext.add([]);
      for (var h = 0; h < harts; h++) {
        var level = <({Logic valid, Logic prio, Logic id})>[
          for (var j = 0; j < n; j++)
            (
              valid:
                  b.pend[j] &
                  b.en[j] &
                  b.owns(x, j) &
                  (b.hw > 0 ? tHart[j].eq(Const(h, width: hs)) : Const(1)),
              prio: tPrio[j],
              id: Const(j + 1, width: iw),
            ),
        ];
        while (level.length > 1) {
          final next = <({Logic valid, Logic prio, Logic id})>[];
          for (var k = 0; k + 1 < level.length; k += 2) {
            final l = level[k];
            final r = level[k + 1];
            final left = l.valid & (~r.valid | l.prio.lte(r.prio));
            next.add((
              valid: l.valid | r.valid,
              prio: mux(left, l.prio, r.prio),
              id: mux(left, l.id, r.id),
            ));
          }
          if (level.length.isOdd) next.add(level.last);
          level = next;
        }
        final top = level.single;
        final thr = ithr[x][h];
        final hit = (top.valid & (thr.eq(0) | top.prio.lt(thr))).named(
          'topi_hit_${dn(x)}_$h',
        );
        topIdNext[x].add(mux(hit, top.id, Const(0, width: iw)));
        topPrioNext[x].add(mux(hit, top.prio, Const(0, width: pb)));
      }
    }

    // AIA 4.8.2.
    for (var x = 0; x < b.doms; x++) {
      final eip = addOutput(x == 0 ? 'meip' : 'seip', width: harts);
      eip <=
          [
            for (var h = 0; h < harts; h++)
              b.ie[x] & idel[x][h] & (ifrc[x][h] | topId[x][h].or()),
          ].rconcat();
    }

    Logic field(int j) => [
      if (b.hw > 0)
        tHart[j].getRange(0, b.hw).zeroExtend(14)
      else
        Const(0, width: 14),
      Const(0, width: 10),
      tPrio[j].zeroExtend(8),
    ].concat();

    for (var x = 0; x < b.doms; x++) {
      Logic topi(int h) => [
        Const(0, width: 6),
        topId[x][h].zeroExtend(10),
        Const(0, width: 8),
        topPrio[x][h].zeroExtend(8),
      ].concat();
      b.items[x].addAll([
        for (var j = 0; j < n; j++)
          CaseItem(b.offset(0x3000 + 4 * (j + 1)), [
            b.rd[x] <
                mux(b.active[j] & b.owns(x, j), field(j), Const(0, width: 32)),
          ]),
        for (var h = 0; h < harts; h++) ...[
          CaseItem(b.offset(idc(h, 0x00)), [
            b.rd[x] < idel[x][h].zeroExtend(32),
          ]),
          CaseItem(b.offset(idc(h, 0x04)), [
            b.rd[x] < ifrc[x][h].zeroExtend(32),
          ]),
          CaseItem(b.offset(idc(h, 0x08)), [
            b.rd[x] < ithr[x][h].zeroExtend(32),
          ]),
          CaseItem(b.offset(idc(h, 0x18)), [b.rd[x] < topi(h)]),
          CaseItem(b.offset(idc(h, 0x1C)), [b.rd[x] < topi(h)]),
        ],
      ]);
    }

    final prioIn = d.getRange(0, pb);
    Sequential(b.clk, [
      If(
        b.reset,
        then: [
          for (var j = 0; j < n; j++) ...[tHart[j] < 0, tPrio[j] < 1],
          for (var x = 0; x < b.doms; x++)
            for (var h = 0; h < harts; h++) ...[
              idel[x][h] < 0,
              ifrc[x][h] < 0,
              ithr[x][h] < 0,
              topId[x][h] < 0,
              topPrio[x][h] < 0,
            ],
        ],
        orElse: [
          for (var j = 0; j < n; j++)
            If(
              b.wrAny(0x3000 + 4 * (j + 1)) & b.active[j] & b.ownsWrite(j),
              then: [
                if (b.hw > 0)
                  If(b.hartOk, then: [tHart[j] < b.hartOf(d).zeroExtend(hs)]),
                // AIA 4.5.16: a write of IPRIO 0 sets 1.
                tPrio[j] < mux(prioIn.eq(0), Const(1, width: pb), prioIn),
              ],
            ),
          for (var x = 0; x < b.doms; x++)
            for (var h = 0; h < harts; h++) ...[
              If(b.wrDom(x, idc(h, 0x00)), then: [idel[x][h] < d[0]]),
              If(
                b.wrDom(x, idc(h, 0x04)),
                then: [ifrc[x][h] < d[0]],
                orElse: [
                  If(claim[x][h] & ~topId[x][h].or(), then: [ifrc[x][h] < 0]),
                ],
              ),
              If(b.wrDom(x, idc(h, 0x08)), then: [ithr[x][h] < prioIn]),
              topId[x][h] < topIdNext[x][h],
              topPrio[x][h] < topPrioNext[x][h],
            ],
        ],
      ),
    ]);
  }

  void _buildMsi(
    HarborAplicMsiConfig cfg,
    _Domains b,
    HarborFabricKind fabricKind,
    HarborFabricClock? fabricClock,
  ) {
    final clk = b.clk;
    final reset = b.reset;
    final hasS = b.hasS;
    final d = b.d;
    final ie = b.ie;
    final dl = b.dl;
    final pend = b.pend;
    final en = b.en;
    String dn(int x) => _Domains.dn(x);

    if (!cfg.locked) createPort(systemResetPort, PortDirection.input);

    final aw = cfg.addressWidth;
    final m = BusMasterPort.create(
      module: this,
      name: 'msi',
      kind: fabricKind,
      addressWidth: aw,
      dataWidth: cfg.dataWidth,
      clk: clk,
      reset: input('reset'),
      useErr: true,
      fabricClock: fabricClock,
    );
    msiBus = m;
    final errCount = addOutput('msi_error_count', width: 16);

    final n = b.n;
    final hw = b.hw;
    final hs = b.hs;
    final k = cfg.eiidBits;
    final ppnBits = aw - 12;
    final doms = b.doms;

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
    for (var j = 0; j < n; j++) {
      b.take[j] <= startSrc & pick.eq(Const(j, width: pick.width));
    }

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

    for (var x = 0; x < doms; x++) {
      final rd = b.rd[x];
      b.items[x].addAll([
        if (x == 0) ...[
          CaseItem(b.offset(0x1BC0), [rd < ppnLow(ppn, cfg.basePpn)]),
          CaseItem(b.offset(0x1BC4), [rd < mmHigh]),
          if (hasS) ...[
            CaseItem(b.offset(0x1BC8), [rd < ppnLow(sPpn, cfg.sBasePpn!)]),
            CaseItem(b.offset(0x1BCC), [rd < smHigh!]),
          ],
        ],
        CaseItem(b.offset(0x3000), [
          rd <
              (field(genHart[x], genEiid[x]) |
                  (genBusy[x].zeroExtend(32) << 12)),
        ]),
        for (var j = 0; j < n; j++)
          CaseItem(b.offset(0x3000 + 4 * (j + 1)), [
            rd <
                mux(
                  b.active[j] & b.owns(x, j),
                  field(tHart[j], tEiid[j]),
                  Const(0, width: 32),
                ),
          ]),
      ]);
    }

    Sequential(clk, [
      If(
        reset,
        then: [
          for (var x = 0; x < doms; x++) ...[
            genBusy[x] < 0,
            genHart[x] < 0,
            genEiid[x] < 0,
          ],
          for (var j = 0; j < n; j++) ...[tHart[j] < 0, tEiid[j] < 0],
          mStb < 0,
          mGen < 0,
          if (hasS) mS < 0,
          mHart < 0,
          mEiid < 0,
          errs < 0,
          genYield < 0,
          if (hasS) sFirst < 0,
          if (ptr != null) ptr < 0,
        ],
        orElse: [
          for (var x = 0; x < doms; x++)
            If(
              b.wrDom(x, 0x3000) & ~genBusy[x],
              then: [
                genBusy[x] < 1,
                if (hw > 0)
                  If(b.hartOk, then: [genHart[x] < b.hartOf(d).zeroExtend(hs)]),
                genEiid[x] < d.getRange(0, k),
              ],
            ),
          for (var j = 0; j < n; j++)
            If(
              b.wrAny(0x3000 + 4 * (j + 1)) & b.active[j] & b.ownsWrite(j),
              then: [
                if (hw > 0)
                  If(b.hartOk, then: [tHart[j] < b.hartOf(d).zeroExtend(hs)]),
                tEiid[j] < d.getRange(0, k),
              ],
            ),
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
                    b.wrM(lo),
                    then: [
                      if (ppnBits <= 32)
                        reg < d.getRange(0, ppnBits)
                      else
                        reg < [reg.getRange(32), d].concat(),
                    ],
                  ),
                  if (ppnBits > 32)
                    If(
                      b.wrM(hi),
                      then: [
                        reg <
                            [
                              d.getRange(0, ppnBits - 32),
                              reg.getRange(0, 32),
                            ].concat(),
                      ],
                    ),
                ],
                If(b.wrM(0x1BC4), then: [lock < d[31]]),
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
    m.dataOut <= mEiid.zeroExtend(cfg.dataWidth);
    m.stb <= mStb;
    m.we <= Const(1);
    m.sel <= Const(0xF, width: cfg.dataWidth ~/ 8);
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

  // The devices of the SoC take the supervisor domain as their interrupt
  // parent when it exists, because the OS owns that domain.
  @override
  HarborDeviceTreeNode get dtNode =>
      hasSupervisor ? _supervisorNode() : _machineNode();

  @override
  List<HarborDeviceTreeNode> get extraDtNodes => [
    if (hasSupervisor) _machineNode(),
  ];

  String get _machineLabel => harborDeviceTreeLabel('${name}_m');
  String get _supervisorLabel => harborDeviceTreeLabel('${name}_s');

  // In direct mode, entry h of `interrupts-extended` is IDC h, and hart
  // index h is hart ID h.
  List<HarborInterruptContext> _hartInterrupts(HarborAplicLevel level) => [
    if (msi == null)
      for (var h = 0; h < harts; h++)
        level == HarborAplicLevel.machine
            ? HarborInterruptContext.machine(h)
            : HarborInterruptContext.supervisor(h),
  ];

  HarborDeviceTreeNode _machineNode() {
    final s = hasSupervisor;
    final cfg = msi;
    return HarborDeviceTreeNode(
      compatible: const ['harbor,aplic', 'riscv,aplic'],
      name: 'interrupt-controller',
      label: _machineLabel,
      reg: machineRange,
      interruptController: !s,
      interruptCells: 2,
      msiDelivery: cfg != null,
      hartInterrupts: _hartInterrupts(HarborAplicLevel.machine),
      properties: {
        if (s) ...{'interrupt-controller': true, '#interrupt-cells': 2},
        'riscv,num-sources': sources - 1,
        if (cfg != null) 'msi-parent': HarborDeviceTreeRef(cfg.msiParentLabel),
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

  HarborDeviceTreeNode _supervisorNode() {
    final cfg = msi;
    return HarborDeviceTreeNode(
      compatible: const ['harbor,aplic', 'riscv,aplic'],
      name: 'interrupt-controller',
      label: _supervisorLabel,
      reg: supervisorRange!,
      interruptController: true,
      interruptCells: 2,
      msiDelivery: cfg != null,
      hartInterrupts: _hartInterrupts(HarborAplicLevel.supervisor),
      properties: {
        'riscv,num-sources': sources - 1,
        if (cfg != null)
          'msi-parent': HarborDeviceTreeRef(cfg.sMsiParentLabel!),
      },
    );
  }

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    // Same reasoning as the PLIC: ACPI matches a real _HID, not the PRP0001
    // device-tree shim. Linux matches `RSCV0002`
    // (drivers/irqchip/irq-riscv-aplic-main.c) and enumerates it with
    // `acpi_get_devices("RSCV0002", ...)` in drivers/acpi/riscv/irq.c, taking
    // gsi_base/id/nr_irqs from the MADT rather than from _DSD. The device-tree
    // form is unaffected, see [dtNode] above. The memory is the domain that
    // the OS owns, the same as the MADT entry.
    hid: 'RSCV0002',
    uid: 0,
    memory: [dtNode.reg],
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

// The parts that the two delivery modes share: the bus decode, domaincfg,
// and the source block of AIA 4.5.2 to 4.5.12 and 4.7. A delivery mode adds
// its read items to [items], and drives [take].
class _Domains {
  final HarborAplic aplic;
  final bool msiMode;
  final bool hasS;

  /// The offset bits of one domain.
  final int ob;

  /// The count of sources.
  final int n;

  /// The hart index bits, and the width of a hart index register.
  final int hw;
  final int hs;
  final int doms;

  late final Logic clk;
  late final Logic reset;
  late final Logic off;
  late final Logic dom;
  late final Logic d;
  late final Logic fire;
  late final Logic wr;

  /// High when the Hart Index of the written value is a hart. Hart Index is
  /// WLRL, so a write of a larger index keeps the old index.
  late final Logic hartOk;

  final ie = <Logic>[];
  final sm = <Logic>[];

  /// D of the root domain sourcecfg. The supervisor domain owns the source
  /// while it is 1.
  final dl = <Logic>[];
  final pend = <Logic>[];
  final en = <Logic>[];
  final prev = <Logic>[];
  final active = <Logic>[];
  final isLevel = <Logic>[];
  final rect = <Logic>[];
  final inv = <Logic>[];

  /// High to clear the pending bit of a source that is not level sensitive:
  /// a forwarded MSI or a claim.
  final take = <Logic>[];

  /// The read value of each domain.
  final rd = <Logic>[];

  /// The read items of each domain that the delivery mode adds.
  final items = <List<CaseItem>>[];

  static String dn(int x) => x == 0 ? 'm' : 's';

  _Domains(this.aplic)
    : msiMode = aplic.delivery == HarborAplicDelivery.msi,
      hasS = aplic.hasSupervisor,
      ob = aplic.domainSize.bitLength - 1,
      n = aplic.sources - 1,
      hw = (aplic.harts - 1).bitLength,
      hs = aplic.harts == 1 ? 1 : (aplic.harts - 1).bitLength,
      doms = aplic.hasSupervisor ? 2 : 1 {
    final bus = aplic.bus;
    clk = aplic.input('clk');
    reset = bus.reset;
    final a = bus.windowAddr(aplic.regionSize);
    off = hasS ? a.getRange(0, ob) : a;
    dom = hasS ? a[ob] : Const(0);
    d = bus.dataIn;
    fire = bus.stb & ~bus.ack;
    wr = (fire & bus.we & bus.sel.and() & ~reset).named('reg_write');
    hartOk = d
        .getRange(18)
        .lte(Const(aplic.harts - 1, width: 14))
        .named('hart_ok');

    for (var x = 0; x < doms; x++) {
      ie.add(Logic(name: 'ie_${dn(x)}'));
      rd.add(Logic(name: 'reg_read_${dn(x)}', width: 32));
      items.add([]);
    }
    for (var i = 1; i <= n; i++) {
      final s = Logic(name: 'sm_$i', width: 3);
      sm.add(s);
      dl.add(hasS ? Logic(name: 'delegated_$i') : Const(0));
      pend.add(Logic(name: 'pending_$i'));
      en.add(Logic(name: 'enabled_$i'));
      prev.add(Logic(name: 'wire_q_$i'));
      take.add(Logic(name: msiMode ? 'msi_take_$i' : 'claim_take_$i'));
      final edge = (s[2] & ~s[1]).named('edge_$i');
      final level = (s[2] & s[1]).named('level_$i');
      active.add(s.neq(0).named('active_$i'));
      isLevel.add(level);
      inv.add((s[2] & s[0]).named('inverted_$i'));
      rect.add(
        ((edge | level) & (aplic.sourceInterrupt[i] ^ inv.last)).named(
          'rect_$i',
        ),
      );
    }
  }

  Const offset(int o) => Const(o, width: ob);
  Logic at(int o) => off.eq(offset(o));
  Logic domIs(int x) => hasS ? (x == 1 ? dom : ~dom) : Const(1);
  Logic wrAny(int o) => wr & at(o);
  Logic wrM(int o) => wr & ~dom & at(o);
  Logic wrS(int o) => wr & dom & at(o);
  Logic wrDom(int x, int o) => x == 0 ? wrM(o) : wrS(o);
  Logic hartOf(Logic v) => v.getRange(18, 18 + hw);

  /// High when domain [x] owns source `j + 1`.
  Logic owns(int x, int j) => hasS ? (x == 1 ? dl[j] : ~dl[j]) : Const(1);

  /// High when the domain of the access owns source `j + 1`.
  Logic ownsWrite(int j) => hasS ? ~(dom ^ dl[j]) : Const(1);

  void finish() {
    final numHigh = d.getRange(10).eq(0);
    final num = d.getRange(0, 10);
    final setNumWr = wrAny(0x1CDC) | wrAny(0x2000);
    final words = (n + 32) ~/ 32;

    final pendNext = <Logic>[];
    final enNext = <Logic>[];
    for (var j = 0; j < n; j++) {
      final i = j + 1;
      final w = i ~/ 32;
      final b = i % 32;
      // A register write reaches the source only in the domain that owns it.
      final own = ownsWrite(j);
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
      final clr = swClr | take[j];
      // AIA 4.5.2: a source that moves to the other domain is inactive there
      // before, so its pending and enable bits start at 0.
      final move = hasS ? wrM(4 * i) & (d[10] ^ dl[j]) : Const(0);
      final Logic next;
      if (msiMode) {
        // AIA 4.7: a level source takes a setip write only while its
        // rectified input is high, and its pending bit is 0 while it is low.
        final set = (sm[j][2] & rise) | (swSet & active[j] & (~isLevel[j] | r));
        next = ~(isLevel[j] & ~r) & (set | (pend[j] & ~clr));
      } else {
        // AIA 4.7: in direct mode the pending bit of a level source is its
        // rectified input.
        final set = (sm[j][2] & rise) | swSet;
        next = mux(isLevel[j], r, set | (pend[j] & ~clr));
      }
      pendNext.add((active[j] & ~move & next).named('pending_next_$i'));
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

    for (var x = 0; x < doms; x++) {
      final s = x == 1;
      List<Logic> view(List<Logic> l) =>
          hasS ? [for (var j = 0; j < n; j++) l[j] & owns(x, j)] : l;
      Combinational([
        Case(
          off,
          [
            CaseItem(offset(0x0000), [
              rd[x] <
                  [
                    Const(0x80, width: 8),
                    Const(0, width: 15),
                    ie[x],
                    Const(msiMode ? 4 : 0, width: 8),
                  ].concat(),
            ]),
            for (var j = 0; j < n; j++)
              CaseItem(offset(4 * (j + 1)), [
                rd[x] <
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
            for (var w = 0; w < words; w++) ...[
              CaseItem(offset(0x1C00 + 4 * w), [rd[x] < bits(view(pend), w)]),
              CaseItem(offset(0x1D00 + 4 * w), [rd[x] < bits(view(rect), w)]),
              CaseItem(offset(0x1E00 + 4 * w), [rd[x] < bits(view(en), w)]),
            ],
            ...items[x],
          ],
          defaultItem: [rd[x] < Const(0, width: 32)],
        ),
      ]);
    }

    final read = hasS ? mux(dom, rd[1], rd[0]) : rd[0];

    // AIA 4.5.2: SM values 2 and 3 are reserved and become Inactive, and a
    // leaf domain sets the full register to 0 for a write with D set.
    final smIn = d.getRange(0, 3);
    final smWrite = mux(
      ~d[10] & (smIn.eq(1) | smIn[2]),
      smIn,
      Const(0, width: 3),
    ).named('sm_write');

    final bus = aplic.bus;
    final resetDelegated =
        aplic.msi?.resetDelegated ?? aplic.direct!.resetDelegated;
    Sequential(clk, [
      If(
        reset,
        then: [
          for (var x = 0; x < doms; x++) ie[x] < 0,
          for (var j = 0; j < n; j++) ...[
            sm[j] < 0,
            if (hasS) dl[j] < (resetDelegated ? 1 : 0),
            pend[j] < 0,
            en[j] < 0,
            prev[j] < 0,
          ],
          bus.ack < 0,
          bus.dataOut < 0,
        ],
        orElse: [
          bus.ack < fire,
          bus.dataOut < mux(fire & ~bus.we, read, Const(0, width: 32)),
          for (var x = 0; x < doms; x++)
            If(wrDom(x, 0x0000), then: [ie[x] < d[8]]),
          for (var j = 0; j < n; j++) ...[
            pend[j] < pendNext[j],
            en[j] < enNext[j],
            prev[j] < aplic.sourceInterrupt[j + 1],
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
          ],
        ],
      ),
    ]);
  }
}
