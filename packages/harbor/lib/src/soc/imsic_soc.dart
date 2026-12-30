part of 'harbor_soc.dart';

/// Where [HarborSoCImsic.addImsic] puts the CSR ports of the harts.
enum HarborImsicPorts {
  /// SoC top ports, for a bench or a core outside the SoC.
  top,

  /// Nets in the SoC, for a core inside the SoC. See [HarborImsicHart].
  internal,
}

/// The CSR port of one hart of an IMSIC, for a core inside the SoC.
///
/// The core drives [reqValid], [reqLevel], [reqOp], [reqIsel], [reqWdata],
/// [respReady] and [coreReset], and reads [reqReady], [respValid],
/// [respRdata] and [respIllegal]. All are on the port clock. The IMSIC sees
/// [coreReset] ORed with the SoC reset. [seip] and [meip] are the same
/// signals that [HarborInterruptRouting] gives for the hart.
class HarborImsicHart {
  final int hart;
  final Logic reqValid;
  final Logic reqLevel;
  final Logic reqOp;
  final Logic reqIsel;
  final Logic reqWdata;
  final Logic respReady;
  final Logic coreReset;
  final Logic reqReady;
  final Logic respValid;
  final Logic respRdata;
  final Logic respIllegal;
  final Logic seip;

  /// Null without machine level.
  final Logic? meip;

  HarborImsicHart._(HarborImsic imsic, this.hart, String prefix)
    : reqValid = Logic(name: '${prefix}req_valid'),
      reqLevel = Logic(name: '${prefix}req_level'),
      reqOp = Logic(name: '${prefix}req_op', width: 3),
      reqIsel = Logic(name: '${prefix}req_isel', width: 8),
      reqWdata = Logic(name: '${prefix}req_wdata', width: imsic.xlen),
      respReady = Logic(name: '${prefix}resp_ready'),
      coreReset = Logic(name: '${prefix}core_reset'),
      reqReady = Logic(name: '${prefix}req_ready'),
      respValid = Logic(name: '${prefix}resp_valid'),
      respRdata = Logic(name: '${prefix}resp_rdata', width: imsic.xlen),
      respIllegal = Logic(name: '${prefix}resp_illegal'),
      seip = imsic.seip[hart],
      meip = imsic.meip?[hart];

  List<Logic> get _coreDriven => [
    reqValid,
    reqLevel,
    reqOp,
    reqIsel,
    reqWdata,
    respReady,
    coreReset,
  ];

  /// Drives the core side inputs idle, for a hart with no core.
  void tieOff() {
    for (final l in _coreDriven) {
      l <= Const(0, width: l.width);
    }
  }

  void _checkDriven() {
    final open = [
      for (final l in _coreDriven)
        if (l.srcConnection == null) l.name,
    ];
    if (open.isEmpty) return;
    throw StateError(
      'nothing drives ${open.join(', ')} of IMSIC hart $hart. Connect a core '
      'to the hart or call tieOff.',
    );
  }
}

/// An IMSIC in the SoC and, with [HarborImsicPorts.internal], the CSR port of
/// each hart.
class HarborImsicHookup {
  final HarborImsic imsic;

  /// One entry for each hart with internal ports, else empty.
  final List<HarborImsicHart> harts;

  const HarborImsicHookup._(this.imsic, this.harts);
}

extension HarborSoCImsic on HarborSoC {
  /// Adds a [HarborImsic] with the fabric kind and the fabric address width
  /// of the SoC. This is the only way to add an IMSIC to a SoC.
  ///
  /// [fabricAddressWidth] defaults to the width of the first master, so
  /// without it, add a master first. [buildFabric] checks the width.
  ///
  /// The SoC reset also resets the core side of each port, through a
  /// synchronizer on the port clock, so both sides start idle at power up.
  /// The port clock is the fabric clock with [sameClock]. Else it is
  /// [coreClock] with internal ports, or the top input `<name>_core_clk` with
  /// top ports.
  ///
  /// With [HarborImsicPorts.top], hart `h` has these top ports:
  /// - The CSR port, with the names of the IMSIC: `csr<h>_req_valid`,
  ///   `csr<h>_req_ready`, `csr<h>_req_level`, `csr<h>_req_op`,
  ///   `csr<h>_req_isel`, `csr<h>_req_wdata`, `csr<h>_resp_valid`,
  ///   `csr<h>_resp_ready`, `csr<h>_resp_rdata` and `csr<h>_resp_illegal`.
  /// - `csr<h>_core_reset`.
  /// - `csr<h>_seip`, and `csr<h>_meip` with machine level.
  ///
  /// With [HarborImsicPorts.internal], the ports are the nets of
  /// [HarborImsicHookup.harts], and the SoC has no top port for them.
  ///
  /// In both modes the counts are status ports (see [exposeStatus]):
  /// `<name>_ignored_msi_count`, `<name>_illegal_csr_count`,
  /// `<name>_aborted_csr_count`, `<name>_put_back_count` and
  /// `<name>_csr<h>_dropped_count` for each hart.
  /// Call it before `buildFabric`.
  HarborImsicHookup addImsic({
    required int harts,
    required int sBase,
    int? mBase,
    HarborImsicLevels levels = HarborImsicLevels.supervisor,
    int identities = 63,
    int xlen = 64,
    int? hartIndexBits,
    int groupIndexBits = 0,
    int groupIndexShift = HarborImsic.defaultGroupIndexShift,
    int guestIndexBits = 0,
    HarborImsicPorts ports = HarborImsicPorts.top,
    bool sameClock = false,
    Logic? coreClock,
    int? fabricAddressWidth,
    String name = 'imsic',
  }) {
    final internal = ports == HarborImsicPorts.internal;
    if (coreClock != null && (sameClock || !internal)) {
      throw ArgumentError.value(
        coreClock,
        'coreClock',
        'is only for internal ports without sameClock',
      );
    }
    if (coreClock == null && internal && !sameClock) {
      throw ArgumentError.value(
        coreClock,
        'coreClock',
        'is necessary for internal ports without sameClock',
      );
    }
    final width = fabricAddressWidth ?? channelWidths()?.addressWidth;
    if (width == null) {
      throw StateError(
        'add a master before the IMSIC, or give fabricAddressWidth, so that '
        'the IMSIC gets the fabric address width',
      );
    }
    final imsic = HarborImsic(
      harts: harts,
      sBase: sBase,
      mBase: mBase,
      levels: levels,
      identities: identities,
      xlen: xlen,
      hartIndexBits: hartIndexBits,
      groupIndexBits: groupIndexBits,
      groupIndexShift: groupIndexShift,
      guestIndexBits: guestIndexBits,
      sameClock: sameClock,
      fabricAddressWidth: width,
      fabricKind: fabricKind,
      name: name,
    );
    _addingImsic = imsic;
    try {
      addPeripheral(imsic);
    } finally {
      _addingImsic = null;
    }

    final reset = imsic.input('reset').srcConnection!;
    final Logic coreSideReset;
    if (sameClock) {
      coreSideReset = reset;
    } else {
      final Logic clk;
      if (coreClock != null) {
        clk = coreClock;
      } else {
        createPort('${name}_core_clk', PortDirection.input);
        clk = input('${name}_core_clk');
      }
      imsic.input('core_clk').srcConnection! <= clk;
      final sync = HarborCdcSync(powerUpValue: 1, name: '${name}_core_reset');
      addSubModule(sync);
      sync.input('dst_clk').srcConnection! <= clk;
      sync.input('dst_reset').srcConnection! <= Const(0);
      sync.input('async_in').srcConnection! <= reset;
      coreSideReset = sync.syncOut;
    }

    final handles = <HarborImsicHart>[];
    for (var h = 0; h < harts; h++) {
      final p = 'csr${h}_';
      final Logic coreReset;
      if (internal) {
        final hart = HarborImsicHart._(imsic, h, '${name}_$p');
        handles.add(hart);
        _imsicHarts.add(hart);
        for (final (port, net) in [
          ('req_valid', hart.reqValid),
          ('req_level', hart.reqLevel),
          ('req_op', hart.reqOp),
          ('req_isel', hart.reqIsel),
          ('req_wdata', hart.reqWdata),
          ('resp_ready', hart.respReady),
        ]) {
          imsic.input('$p$port').srcConnection! <= net;
        }
        hart.reqReady <= imsic.output('${p}req_ready');
        hart.respValid <= imsic.output('${p}resp_valid');
        hart.respRdata <= imsic.output('${p}resp_rdata');
        hart.respIllegal <= imsic.output('${p}resp_illegal');
        coreReset = hart.coreReset;
      } else {
        createPort('${p}core_reset', PortDirection.input);
        coreReset = input('${p}core_reset');
        for (final port in [
          'req_valid',
          'req_level',
          'req_op',
          'req_isel',
          'req_wdata',
          'resp_ready',
          'req_ready',
          'resp_valid',
          'resp_rdata',
          'resp_illegal',
        ]) {
          pullUpPort(imsic.port('$p$port'), newPortName: '$p$port');
        }
        addOutput('${p}seip') <= imsic.seip[h];
        if (imsic.meip case final m?) addOutput('${p}meip') <= m[h];
      }
      imsic.input('${p}core_reset').srcConnection! <= coreReset | coreSideReset;
      addStatusOutput('${name}_${p}dropped_count', width: 16) <=
          imsic.output('${p}dropped_count');
    }
    for (final c in [
      'ignored_msi_count',
      'illegal_csr_count',
      'aborted_csr_count',
      'put_back_count',
    ]) {
      addStatusOutput('${name}_$c', width: 16) <= imsic.output(c);
    }
    return HarborImsicHookup._(imsic, handles);
  }
}
