import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../clock/cdc.dart';
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';

/// The privilege levels that have an interrupt file in each hart.
enum HarborImsicLevels {
  /// Supervisor level only.
  supervisor,

  /// Supervisor and machine level.
  supervisorAndMachine,
}

/// The operation of a CSR port request. [code] is the value on `req_op`.
enum HarborImsicCsrOp {
  /// Read the selected register.
  read,

  /// Write the full register. The response has the old value.
  write,

  /// Set the bits of `wdata`. The response has the old value.
  set,

  /// Clear the bits of `wdata`. The response has the old value.
  clear,

  /// Read the topei value.
  topeiRead,

  /// Read the topei value and clear that pending bit in the same cycle.
  topeiClaim;

  int get code => index;
}

/// RISC-V AIA Incoming MSI Controller (IMSIC) for [harts] harts.
///
/// Each hart has a supervisor interrupt file, and a machine interrupt file
/// when [levels] has machine level. Guest interrupt files are not
/// implemented. [guestIndexBits] only sets the page stride of the
/// supervisor files, and the guest pages read 0.
///
/// The supervisor files are behind the `bus` port at [sBase]. The machine
/// files are behind the `mbus` port at [mBase]. The page of hart `h` is at
/// `base | (g << groupIndexShift) | (i << stride)`, with group
/// `g = h >> hartIndexBits`, index `i = h % (1 << hartIndexBits)`, and stride
/// 12 for machine files or `12 + guestIndexBits` for supervisor files
/// (AIA 3.6). Each page has seteipnum_le at 0x000 and seteipnum_be at 0x004.
/// All other words read 0 and ignore writes. A write response leaves after
/// the pending bit is set.
///
/// Hart `h` has the CSR port `csr<h>_*`, for the hart with hart ID `h`. A
/// request has `req_level` (0 for supervisor, 1 for machine), `req_op`
/// ([HarborImsicCsrOp.code]), `req_isel` and `req_wdata`. A response has
/// `resp_rdata` and `resp_illegal`. Both sides use valid and ready, and one
/// request at a time is open. The port is on `core_clk` and crosses to `clk`
/// through [HarborCdcSync] chains, unless [sameClock] is set. Then it is on
/// `clk`.
///
/// `csr<h>_core_reset` resets the core side of one port, on the port clock.
/// A reset of one side never stops the other side for ever:
/// - While the IMSIC side is in reset, `req_ready` is low.
/// - A request that the IMSIC side dropped in a reset does not run. If the
///   core side still waits, it gets a response with `resp_illegal` set.
/// - A core reset in the middle of a request does not stop the IMSIC side.
///   The request does not run, or it runs in full and its response is lost.
///   A claim that ran puts its identity back in eip, so no claim is lost.
///   A write that ran keeps its effect.
///
/// The counts have 16 bits and saturate. `ignored_msi_count`,
/// `illegal_csr_count`, `aborted_csr_count` and `put_back_count` are on `clk`
/// and reset with `reset`. `csr<h>_dropped_count` counts the requests of hart
/// `h` that an IMSIC reset dropped. It is on the port clock and resets with
/// `csr<h>_core_reset`.
///
/// `seip` and `meip` have one bit for each hart. A bit is high while
/// eidelivery is 1 and topei is not 0. With more than 255 identities the
/// priority encoder has one flop stage, see [topeiLatency].
class HarborImsic extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborSecondarySlaveProvider,
        HarborNarrowSlaveOk {
  /// Number of harts.
  final int harts;

  /// The levels that have an interrupt file.
  final HarborImsicLevels levels;

  /// Number of interrupt identities N in each file. Identities 1 to N are
  /// valid.
  final int identities;

  /// Width of the CSR port data, 32 or 64.
  final int xlen;

  /// Bits of the hart index in a group.
  final int hartIndexBits;

  /// Bits of the group index.
  final int groupIndexBits;

  /// Address bit of the group index.
  final int groupIndexShift;

  /// Bits of the guest index in the supervisor page address.
  final int guestIndexBits;

  /// Base address of the supervisor files.
  final int sBase;

  /// Base address of the machine files, or null without machine level.
  final int? mBase;

  /// The CSR ports are on `clk`, with no crossing.
  final bool sameClock;

  /// Width of the fabric address. Both level windows must fit in it.
  final int fabricAddressWidth;

  /// Supervisor file register slave port.
  late final BusSlavePort bus;

  /// Machine file register slave port, or null without machine level.
  late final BusSlavePort? mBus;

  /// The linux default of [hartIndexBits], from the hart count.
  static int defaultHartIndexBits(int harts) =>
      harts < 2 ? 0 : (harts - 1).bitLength;

  /// The linux default of [groupIndexShift].
  static const defaultGroupIndexShift = 24;

  /// Above this identity count the priority encoder has one flop stage. The
  /// value is an estimate. No route result supports it yet.
  static const pipelineAbove = 255;

  HarborImsic({
    required this.harts,
    required this.sBase,
    this.mBase,
    this.levels = HarborImsicLevels.supervisor,
    this.identities = 63,
    this.xlen = 64,
    int? hartIndexBits,
    this.groupIndexBits = 0,
    this.groupIndexShift = defaultGroupIndexShift,
    this.guestIndexBits = 0,
    this.sameClock = false,
    this.fabricAddressWidth = 32,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : hartIndexBits = hartIndexBits ?? defaultHartIndexBits(harts),
       super(
         harborStableDefinitionName('HarborImsic', [
           fabricKind.name,
           if (crossFabricClock) 'x${BusSlavePort.crossingDepth}',
           'h$harts',
           levels.name,
           'n$identities',
           'x$xlen',
           'hb${hartIndexBits ?? defaultHartIndexBits(harts)}',
           'gb$groupIndexBits',
           'gs$groupIndexShift',
           'vb$guestIndexBits',
           if (sameClock) 'sc',
         ]),
         name: name ?? 'imsic',
       ) {
    _check();
    _build(fabricKind, crossFabricClock);
  }

  /// True when each hart has a machine file.
  bool get hasMachine => levels == HarborImsicLevels.supervisorAndMachine;

  /// Log2 of the page stride of the supervisor files.
  int get sStrideBits => 12 + guestIndexBits;

  /// Log2 of the page stride of the machine files.
  static const mStrideBits = 12;

  int _windowBits(int stride) => groupIndexBits > 0
      ? groupIndexShift + groupIndexBits
      : hartIndexBits + stride;

  /// The address span of the supervisor files.
  BusAddressRange get sRange =>
      BusAddressRange(sBase, 1 << _windowBits(sStrideBits));

  /// The address span of the machine files, or null without machine level.
  BusAddressRange? get mRange => hasMachine
      ? BusAddressRange(mBase!, 1 << _windowBits(mStrideBits))
      : null;

  /// Width of eithreshold and of an identity.
  int get idWidth => identities.bitLength;

  /// Cycles that the priority encoder adds to topei and to seip and meip.
  int get topeiLatency => identities > pipelineAbove ? 1 : 0;

  /// The supervisor external interrupt of each hart.
  Logic get seip => output('seip');

  /// The machine external interrupt of each hart, or null without machine
  /// level.
  Logic? get meip => hasMachine ? output('meip') : null;

  /// Count of ignored seteipnum writes, saturating at 65535.
  Logic get ignoredMsiCount => output('ignored_msi_count');

  /// Count of illegal CSR requests, saturating at 65535.
  Logic get illegalCsrCount => output('illegal_csr_count');

  /// Count of CSR requests that a core reset aborted, saturating at 65535.
  Logic get abortedCsrCount => output('aborted_csr_count');

  /// Count of claims that went back to eip after a core reset, saturating at
  /// 65535.
  Logic get putBackCount => output('put_back_count');

  void _check() {
    if (harts < 1) {
      throw RangeError.value(harts, 'harts', 'must be 1 or more');
    }
    if (identities < 63 || identities > 2047 || (identities + 1) % 64 != 0) {
      throw RangeError.value(
        identities,
        'identities',
        'must be 63 to 2047 and one less than a multiple of 64',
      );
    }
    if (xlen != 32 && xlen != 64) {
      throw ArgumentError.value(xlen, 'xlen', 'must be 32 or 64');
    }
    if (guestIndexBits < 0 || guestIndexBits > 7) {
      throw RangeError.range(guestIndexBits, 0, 7, 'guestIndexBits');
    }
    if (hartIndexBits < 0 || hartIndexBits > 15) {
      throw RangeError.range(hartIndexBits, 0, 15, 'hartIndexBits');
    }
    if (groupIndexBits < 0 || groupIndexBits > 7) {
      throw RangeError.range(groupIndexBits, 0, 7, 'groupIndexBits');
    }
    if (groupIndexShift < 0 || groupIndexShift > 55) {
      throw RangeError.range(groupIndexShift, 0, 55, 'groupIndexShift');
    }
    if (harts > 1 << (hartIndexBits + groupIndexBits)) {
      throw RangeError.value(
        harts,
        'harts',
        'needs more than $hartIndexBits hart and $groupIndexBits group '
            'index bits',
      );
    }
    // AIA 3.6: E >= k + max(C, D).
    if (groupIndexBits > 0 && groupIndexShift < hartIndexBits + sStrideBits) {
      throw RangeError.value(
        groupIndexShift,
        'groupIndexShift',
        'must be ${hartIndexBits + sStrideBits} or more',
      );
    }
    if (hasMachine && mBase == null) {
      throw ArgumentError.value(
        mBase,
        'mBase',
        'is necessary with machine level',
      );
    }
    if (!hasMachine && mBase != null) {
      throw ArgumentError.value(
        mBase,
        'mBase',
        'must be null without machine level',
      );
    }
    if (fabricAddressWidth < 1 || fabricAddressWidth > 64) {
      throw RangeError.range(fabricAddressWidth, 1, 64, 'fabricAddressWidth');
    }
    for (final (n, r) in [
      ('sBase', sRange),
      if (mRange case final m?) ('mBase', m),
    ]) {
      final bits = r.size.bitLength - 1;
      if (bits > fabricAddressWidth ||
          (fabricAddressWidth < 64 && r.end > 1 << fabricAddressWidth)) {
        throw RangeError.value(
          r.start,
          n,
          'the $bits-bit window at this base does not fit the '
          '$fabricAddressWidth-bit fabric address',
        );
      }
      if (r.start < 0 || r.start % r.size != 0) {
        throw ArgumentError.value(
          r.start,
          n,
          'must be aligned to the region size 0x${r.size.toRadixString(16)}',
        );
      }
    }
    final m = mRange;
    if (m != null && m.start < sRange.end && sRange.start < m.end) {
      throw ArgumentError.value(
        mBase,
        'mBase',
        'the machine region overlaps the supervisor region',
      );
    }
  }

  void _build(HarborFabricKind fabricKind, bool crossFabricClock) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final clk = input('clk');
    final reset = input('reset');

    final fabricClock = BusSlavePort.fabricClockInputs(
      this,
      cross: crossFabricClock,
    );
    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: clk,
      reset: reset,
      addressWidth: _windowBits(sStrideBits),
      dataWidth: 32,
      fabricClock: fabricClock,
    );
    mBus = hasMachine
        ? BusSlavePort.create(
            module: this,
            name: 'mbus',
            kind: fabricKind,
            clk: clk,
            reset: reset,
            addressWidth: _windowBits(mStrideBits),
            dataWidth: 32,
            fabricClock: fabricClock,
          )
        : null;

    final sPort = _msiPort(bus, sStrideBits, clk, 's');
    final mPort = hasMachine ? _msiPort(mBus!, mStrideBits, clk, 'm') : null;

    final units = (identities + 1) ~/ xlen;
    final files = [
      for (var h = 0; h < harts; h++)
        [
          _File(h, 's', units, idWidth, xlen),
          if (hasMachine) _File(h, 'm', units, idWidth, xlen),
        ],
    ];
    for (final f in files.expand((f) => f)) {
      f.buildTopei(clk, reset, topeiLatency);
    }

    final coreClk = sameClock ? clk : _in('core_clk');
    final pulses = [
      for (var h = 0; h < harts; h++)
        _csrPort(h, files[h], [sPort, ?mPort], clk, reset, coreClk, units),
    ];

    final seipOut = addOutput('seip', width: harts);
    final meipOut = hasMachine ? addOutput('meip', width: harts) : null;
    seipOut <= [for (final f in files) f[0].line].rconcat();
    if (meipOut != null) {
      meipOut <= [for (final f in files) f[1].line].rconcat();
    }

    final ignored = Logic(name: 'ignored_msi_q', width: 16);
    final illegal = Logic(name: 'illegal_csr_q', width: 16);
    final aborted = Logic(name: 'aborted_csr_q', width: 16);
    final putBack = Logic(name: 'put_back_q', width: 16);
    Sequential(clk, [
      ignored < _satAdd(ignored, [sPort.ignored, ?mPort?.ignored]),
      illegal < _satAdd(illegal, [for (final p in pulses) p.illegal]),
      aborted < _satAdd(aborted, [for (final p in pulses) p.aborted]),
      putBack < _satAdd(putBack, [for (final p in pulses) p.putBack]),
    ], reset: reset);
    addOutput('ignored_msi_count', width: 16) <= ignored;
    addOutput('illegal_csr_count', width: 16) <= illegal;
    addOutput('aborted_csr_count', width: 16) <= aborted;
    addOutput('put_back_count', width: 16) <= putBack;
  }

  Logic _in(String port, [int width = 1]) {
    createPort(port, PortDirection.input, width: width);
    return input(port);
  }

  static Logic _satAdd(Logic count, List<Logic> pulses) {
    final w = 16 + pulses.length.bitLength;
    var sum = count.zeroExtend(w);
    for (final p in pulses) {
      sum = sum + p.zeroExtend(w);
    }
    return mux(
      sum.gt(Const(0xffff, width: w)),
      Const(0xffff, width: 16),
      sum.getRange(0, 16),
    );
  }

  // The seteipnum decode of one level region. A set is valid for one cycle,
  // at the edge that also raises the ack.
  _MsiPort _msiPort(BusSlavePort p, int stride, Logic clk, String tag) {
    final windowBits = _windowBits(stride);
    final a = p.windowAddr(1 << windowBits);
    final off = a.getRange(0, 12);
    final access = (p.stb & ~p.ack).named('${tag}_access');
    final isLe = off.eq(0);
    final isBe = off.eq(4);
    final word = (access & p.we & p.sel.and() & (isLe | isBe)).named(
      '${tag}_seteipnum_wr',
    );
    final d = p.dataIn;
    final swapped = [
      d.getRange(0, 8),
      d.getRange(8, 16),
      d.getRange(16, 24),
      d.getRange(24, 32),
    ].concat();
    final value = mux(isBe, swapped, d).named('${tag}_seteipnum_value');
    final idOk = (value.neq(0) & value.lte(Const(identities, width: 32))).named(
      '${tag}_id_ok',
    );

    // AIA 3.6: pages in the region that have no interrupt file are read-only
    // zeros. Guest pages are such pages.
    bool inField(int b) =>
        b < 12 ||
        (b >= stride && b < stride + hartIndexBits) ||
        (groupIndexBits > 0 &&
            b >= groupIndexShift &&
            b < groupIndexShift + groupIndexBits);
    final rest = [
      for (var b = 0; b < windowBits; b++)
        if (!inField(b)) a[b],
    ];
    final pageOk = rest.isEmpty ? Const(1) : ~rest.rconcat().or();
    final hartField = hartIndexBits > 0
        ? a.getRange(stride, stride + hartIndexBits)
        : null;
    final groupField = groupIndexBits > 0
        ? a.getRange(groupIndexShift, groupIndexShift + groupIndexBits)
        : null;
    final hits = <Logic>[];
    for (var h = 0; h < harts; h++) {
      var hit = pageOk;
      if (hartField != null) {
        hit = hit & hartField.eq(h & ((1 << hartIndexBits) - 1));
      }
      if (groupField != null) hit = hit & groupField.eq(h >> hartIndexBits);
      hits.add(hit.named('${tag}_hit_$h'));
    }
    final anyHit = hits.length == 1 ? hits[0] : hits.rconcat().or();

    p.dataOut <= Const(0, width: 32);
    Sequential(clk, [p.ack < access], reset: p.reset);
    return _MsiPort(
      set: [for (var h = 0; h < harts; h++) (word & idOk & hits[h])],
      id: value.getRange(0, idWidth),
      ignored: (word & ~idOk & anyHit).named('${tag}_ignored'),
    );
  }

  // One CSR port and its request engine. Returns its event pulses on `clk`.
  //
  // The two sides use a four phase handshake on level flops. The core side
  // holds `req` and the request word until the IMSIC side answers. The IMSIC
  // side holds `done` and the response word until it sees `req` low. Each
  // word is stable while the other side reads it. The synchronizers have no
  // reset, so each side sees the true level of the other in all resets.
  //
  // A core reset does not drop an open request. It sets `abort`. The IMSIC
  // side then skips the request, or puts back the pending bit of a claim
  // that ran, and the core side drops `req` after it sees that.
  ({Logic illegal, Logic aborted, Logic putBack}) _csrPort(
    int h,
    List<_File> hartFiles,
    List<_MsiPort> ports,
    Logic clk,
    Logic reset,
    Logic coreClk,
    int units,
  ) {
    final p = 'csr${h}_';
    final coreReset = _in('${p}core_reset');
    final reqValid = _in('${p}req_valid');
    final reqLevel = _in('${p}req_level');
    final reqOp = _in('${p}req_op', 3);
    final reqIsel = _in('${p}req_isel', 8);
    final reqWdata = _in('${p}req_wdata', xlen);
    final respReady = _in('${p}resp_ready');
    final reqReady = addOutput('${p}req_ready');
    final respValid = addOutput('${p}resp_valid');
    final respRdata = addOutput('${p}resp_rdata', width: xlen);
    final respIllegal = addOutput('${p}resp_illegal');
    final droppedOut = addOutput('${p}dropped_count', width: 16);

    final reqPacked = [reqLevel, reqOp, reqIsel, reqWdata].concat();
    final illegal = Logic(name: '${p}illegal');
    final rdata = Logic(name: '${p}rdata', width: xlen);

    // Core side.
    final req = Logic(name: '${p}req_q');
    final abort = Logic(name: '${p}abort_q');
    final reqWord = Logic(name: '${p}req_word_q', width: reqPacked.width);
    final rv = Logic(name: '${p}resp_valid_q');
    final rvData = Logic(name: '${p}resp_rdata_q', width: xlen);
    final rvIllegal = Logic(name: '${p}resp_illegal_q');

    // IMSIC side.
    final busy = Logic(name: '${p}busy');
    final done = Logic(name: '${p}done_q');
    final armed = Logic(name: '${p}armed_q');
    final claimed = Logic(name: '${p}claimed_q', width: idWidth);
    final claimedM = Logic(name: '${p}claimed_m_q');
    final rLevel = Logic(name: '${p}level_q');
    final rOp = Logic(name: '${p}op_q', width: 3);
    final rIsel = Logic(name: '${p}isel_q', width: 8);
    final rWdata = Logic(name: '${p}wdata_q', width: xlen);
    final doneWord = Logic(name: '${p}done_rdata_q', width: xlen);
    final doneIllegal = Logic(name: '${p}done_illegal_q');

    final Logic reqS;
    final Logic abortS;
    if (sameClock) {
      reqS = req;
      abortS = abort;
    } else {
      final toImsic = HarborCdcSync(
        width: 2,
        powerUpValue: 0,
        name: '${p}req_sync',
      );
      addSubModule(toImsic);
      toImsic.input('dst_clk').srcConnection! <= clk;
      toImsic.input('dst_reset').srcConnection! <= Const(0);
      toImsic.input('async_in').srcConnection! <= [abort, req].concat();
      reqS = toImsic.syncOut[0];
      abortS = toImsic.syncOut[1];
    }
    // Flops for the status that crosses back, so no gate output reaches a
    // synchronizer. An aborted request is closed when it was skipped, or
    // when it ran and any claim of it is back.
    final closed = Logic(name: '${p}closed_q');
    final echo = Logic(name: '${p}echo_q');
    final Logic doneS;
    final Logic echoS;
    final Logic aliveS;
    final Logic closedS;
    if (sameClock) {
      doneS = done;
      echoS = echo;
      aliveS = armed;
      closedS = closed;
    } else {
      final toCore = HarborCdcSync(
        width: 4,
        powerUpValue: 0,
        name: '${p}status_sync',
      );
      addSubModule(toCore);
      toCore.input('dst_clk').srcConnection! <= coreClk;
      toCore.input('dst_reset').srcConnection! <= Const(0);
      toCore.input('async_in').srcConnection! <=
          [closed, armed, echo, done].concat();
      doneS = toCore.syncOut[0];
      echoS = toCore.syncOut[1];
      aliveS = toCore.syncOut[2];
      closedS = toCore.syncOut[3];
    }

    // A new request waits until the IMSIC side is out of reset and has seen
    // the end of the request before it.
    final ready =
        (~coreReset & ~req & ~rv & ~doneS & ~echoS & ~closedS & aliveS).named(
          '${p}ready',
        );
    final take = reqValid & ready;
    reqReady <= ready;
    // The IMSIC side reset and dropped the request, so the core side answers
    // it as illegal. The other branches of the core side are all false then.
    final dropAnswer = (req & ~abort & ~rv & ~doneS & ~aliveS & ~coreReset)
        .named('${p}drop_answer');
    // These flops have no reset term of their own. In a core reset they
    // finish the open request and then stay idle. `reset` must assert with
    // the core resets at power up, so that they start idle.
    Sequential(coreClk, [
      If.block([
        Iff(req & abort & (closedS | ~aliveS), [
          req < Const(0),
          abort < Const(0),
        ]),
        ElseIf(coreReset, [
          req < (req & aliveS),
          abort < (req & aliveS),
          rv < Const(0),
        ]),
        ElseIf(take, [req < Const(1), abort < Const(0)]),
        ElseIf(rv & respReady, [rv < Const(0), req < Const(0)]),
        ElseIf(req & ~abort & ~rv & doneS, [
          rv < Const(1),
          rvData < doneWord,
          rvIllegal < doneIllegal,
        ]),
        ElseIf(dropAnswer, [
          rv < Const(1),
          rvData < Const(0, width: xlen),
          rvIllegal < Const(1),
        ]),
      ]),
    ]);
    harborSimPowerUp(coreClk, [req, abort, rv]);
    final dropped = Logic(name: '${p}dropped_q', width: 16);
    Sequential(coreClk, [
      dropped < _satAdd(dropped, [dropAnswer]),
    ], reset: coreReset);
    droppedOut <= dropped;
    // The request word has no reset, so it cannot change under a request
    // that the IMSIC side still reads.
    Sequential(coreClk, [
      If(take, then: [reqWord < reqPacked]),
    ]);
    respValid <= rv;
    respRdata <= rvData;
    respIllegal <= rvIllegal;

    // After a reset the IMSIC side takes no request until it sees `req` low,
    // so a request that the reset dropped never runs.
    final open = (reqS & ~done & ~busy & armed).named('${p}open');
    final accept = (open & ~abortS).named('${p}accept');
    final exec = busy;
    final claimId = Logic(name: '${p}claim_id', width: idWidth);
    final claimLevel = Logic(name: '${p}claim_level');
    Sequential(clk, [
      busy < accept,
      armed < (armed | ~reqS),
      echo < (reqS | abortS),
      closed < (done & abortS & claimed.eq(0)),
      If.block([
        Iff(exec | (open & abortS), [done < Const(1)]),
        ElseIf(~reqS, [done < Const(0)]),
      ]),
      If.block([
        Iff(exec, [claimed < claimId, claimedM < claimLevel]),
        ElseIf(~reqS | abortS, [claimed < Const(0, width: idWidth)]),
      ]),
      If(
        accept,
        then: [
          rWdata < reqWord.getRange(0, xlen),
          rIsel < reqWord.getRange(xlen, xlen + 8),
          rOp < reqWord.getRange(xlen + 8, xlen + 11),
          rLevel < reqWord[xlen + 11],
        ],
      ),
    ], reset: reset);
    Sequential(clk, [
      If(exec, then: [doneWord < rdata, doneIllegal < illegal]),
    ]);
    // A claim of an aborted request runs out: put its pending bit back.
    final restore = (done & abortS & claimed.neq(0)).named('${p}restore');
    final abortSeen = Logic(name: '${p}abort_seen_q');
    Sequential(clk, [abortSeen < (done & abortS)], reset: reset);

    final isM = hasMachine ? rLevel : Const(0);
    final levelBad = hasMachine ? Const(0) : rLevel;
    final regOp = rOp.lt(4).named('${p}reg_op');
    final opBad = rOp.gte(6);
    final isDeliv = rIsel.eq(0x70);
    final isThr = rIsel.eq(0x72);
    final isEip = rIsel.getRange(6).eq(2);
    final isEie = rIsel.getRange(6).eq(3);
    final k = rIsel.getRange(0, 6);
    // AIA 2.1 and 2.2: isel 0x00 to 0x2F and 0x40 to 0x6F are reserved, and
    // an access raises an illegal instruction exception. The hart keeps the
    // major interrupt priorities at 0x30 to 0x3F, so they are illegal here.
    final iselBad = rIsel.lt(0x70);
    // AIA 3.8.3 and 3.8.4: with XLEN 64 the odd eip and eie registers do not
    // exist and an access raises an illegal instruction exception.
    final oddBad = xlen == 64 ? (isEip | isEie) & k[0] : Const(0);
    illegal <=
        (levelBad | opBad | (regOp & (iselBad | oddBad))).named(
          '${p}illegal_raw',
        );

    // AIA 3.8.3: bits of a valid eip register with no identity are read-only
    // zeros. A register past the last identity is all such bits. AIA 3.7:
    // isel 0x71 and 0x73 to 0x7F read 0 and ignore writes.
    final unitIdx = xlen == 32 ? k : k.getRange(1, 6);
    final unitBits = xlen.bitLength - 1;

    Logic oldOf(_File f) {
      final eip = unitIdx.selectFrom(f.eip);
      final eie = unitIdx.selectFrom(f.eie);
      return mux(
        isDeliv,
        f.deliv.zeroExtend(xlen),
        mux(
          isThr,
          f.thr.zeroExtend(xlen),
          mux(isEip, eip, mux(isEie, eie, Const(0, width: xlen))),
        ),
      );
    }

    Logic topeiWord(_File f) {
      final id = f.topei.zeroExtend(11);
      return [id, Const(0, width: 5), id].concat().zeroExtend(xlen);
    }

    final sFile = hartFiles[0];
    final mFile = hasMachine ? hartFiles[1] : null;
    final old = mFile == null
        ? oldOf(sFile)
        : mux(isM, oldOf(mFile), oldOf(sFile));
    final top = mFile == null
        ? topeiWord(sFile)
        : mux(isM, topeiWord(mFile), topeiWord(sFile));
    final newVal = mux(
      rOp.eq(HarborImsicCsrOp.write.code),
      rWdata,
      mux(rOp.eq(HarborImsicCsrOp.set.code), old | rWdata, old & ~rWdata),
    ).named('${p}new');
    rdata <= mux(illegal, Const(0, width: xlen), mux(regOp, old, top));

    final ok = exec & ~illegal;
    final regWr = (ok & regOp & rOp.neq(HarborImsicCsrOp.read.code)).named(
      '${p}reg_wr',
    );
    final claim = (ok & rOp.eq(HarborImsicCsrOp.topeiClaim.code)).named(
      '${p}claim',
    );
    final topId = mFile == null
        ? sFile.topei
        : mux(isM, mFile.topei, sFile.topei);
    claimId <= mux(claim, topId, Const(0, width: idWidth));
    claimLevel <= isM;
    final (backUnit, backBit) = _split(claimed, unitBits);

    for (final (l, f) in hartFiles.indexed) {
      final here = l == 0 ? ~isM : isM;
      final wr = regWr & here;
      final port = ports[l];
      final (setUnit, setBit) = _split(port.id, unitBits);
      final (claimUnit, claimBit) = _split(f.topei, unitBits);
      final claimHere = (claim & here & f.topei.neq(0)).named('${f.tag}_claim');
      final back = restore & (l == 0 ? ~claimedM : claimedM);
      final one = Const(1, width: xlen);
      final updates = <Conditional>[
        If(wr & isDeliv, then: [f.deliv < newVal[0]]),
        If(wr & isThr, then: [f.thr < newVal.getRange(0, idWidth)]),
      ];
      for (var u = 0; u < units; u++) {
        final unitHit = unitIdx.eq(u);
        final setHit = setUnit?.eq(u) ?? Const(1);
        final claimUnitHit = claimUnit?.eq(u) ?? Const(1);
        final backHit = backUnit?.eq(u) ?? Const(1);
        var eipNext = mux(wr & isEip & unitHit, newVal, f.eip[u]);
        eipNext = mux(
          claimHere & claimUnitHit,
          eipNext & ~(one << claimBit),
          eipNext,
        );
        eipNext = mux(port.set[h] & setHit, eipNext | (one << setBit), eipNext);
        eipNext = mux(back & backHit, eipNext | (one << backBit), eipNext);
        var eieNext = mux(wr & isEie & unitHit, newVal, f.eie[u]);
        if (u == 0) {
          eipNext = eipNext & ~one;
          eieNext = eieNext & ~one;
        }
        updates
          ..add(f.eip[u] < eipNext)
          ..add(f.eie[u] < eieNext);
      }
      Sequential(clk, updates, reset: reset);
    }
    return (
      illegal: (exec & illegal).named('${p}illegal_pulse'),
      aborted: (done & abortS & ~abortSeen).named('${p}aborted_pulse'),
      putBack: restore,
    );
  }

  // The unit index and the bit in the unit of the identity [id]. The unit is
  // null when there is one unit.
  static (Logic?, Logic) _split(Logic id, int unitBits) {
    if (id.width <= unitBits) return (null, id.zeroExtend(unitBits));
    return (id.getRange(unitBits), id.getRange(0, unitBits));
  }

  // AIA 3.6: with groups, each group is a separate span of pages.
  List<BusAddressRange> _regs(int base, int stride) {
    if (groupIndexBits == 0)
      return [BusAddressRange(base, 1 << _windowBits(stride))];
    final perGroup = 1 << hartIndexBits;
    return [
      for (var g = 0; g * perGroup < harts; g++)
        BusAddressRange(
          base | (g << groupIndexShift),
          (harts - g * perGroup).clamp(1, perGroup) << stride,
        ),
    ];
  }

  HarborDeviceTreeNode _node(int base, int stride, int cause, String level) {
    final regs = _regs(base, stride);
    return HarborDeviceTreeNode(
      compatible: const ['harbor,imsics', 'riscv,imsics'],
      name: 'interrupt-controller',
      label: harborDeviceTreeLabel('${name}_$level'),
      reg: regs.first,
      extraReg: regs.skip(1).toList(),
      hartInterrupts: [
        for (var h = 0; h < harts; h++)
          HarborInterruptContext(hartId: h, cause: cause),
      ],
      properties: {
        'interrupt-controller': true,
        '#interrupt-cells': 0,
        'msi-controller': true,
        '#msi-cells': 0,
        'riscv,num-ids': identities,
        if (stride != mStrideBits) 'riscv,guest-index-bits': guestIndexBits,
        if (hartIndexBits != defaultHartIndexBits(harts))
          'riscv,hart-index-bits': hartIndexBits,
        if (groupIndexBits != 0) 'riscv,group-index-bits': groupIndexBits,
        if (groupIndexShift != defaultGroupIndexShift)
          'riscv,group-index-shift': groupIndexShift,
      },
    );
  }

  /// The supervisor node. Its label is the `msi-parent` of PCI host nodes.
  @override
  HarborDeviceTreeNode get dtNode => _node(sBase, sStrideBits, 9, 's');

  /// The machine node, when [levels] has machine level.
  @override
  List<HarborDeviceTreeNode> get extraDtNodes => [
    if (hasMachine) _node(mBase!, mStrideBits, 11, 'm'),
  ];

  /// The full supervisor window. With groups the device tree `reg` has one
  /// entry for each group, and the fabric maps all of them through this.
  @override
  BusAddressRange get busRange => sRange;

  @override
  List<({String busInterfaceName, BusAddressRange range})>
  get secondarySlaves => [
    if (hasMachine) (busInterfaceName: 'mbus', range: mRange!),
  ];

  /// None. Under ACPI the MADT describes the IMSIC.
  @override
  HarborAcpiDevice? get acpiDevice => null;

  /// The address of the supervisor file of hart [h] (AIA 3.6).
  int supervisorFile(int h) {
    final mask = (1 << hartIndexBits) - 1;
    return sBase |
        ((h >> hartIndexBits) << groupIndexShift) |
        ((h & mask) << sStrideBits);
  }

  /// The IMSIC structure of the MADT. ACPI describes no machine files.
  HarborAcpiImsic get acpiImsic => HarborAcpiImsic(
    supervisorIdentities: identities,
    guestIdentities: identities,
    guestIndexBits: guestIndexBits,
    hartIndexBits: hartIndexBits,
    groupIndexBits: groupIndexBits,
    groupIndexShift: groupIndexShift,
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'IMSIC',
    groupName: 'IMSIC',
    description: 'RISC-V Incoming MSI Controller, supervisor files',
    baseAddress: sBase,
    size: sRange.size,
  );
}

class _MsiPort {
  final List<Logic> set;
  final Logic id;
  final Logic ignored;

  _MsiPort({required this.set, required this.id, required this.ignored});
}

// The state of one interrupt file.
class _File {
  final String tag;
  final List<Logic> eip;
  final List<Logic> eie;
  final Logic deliv;
  final Logic thr;
  late final Logic topei;
  late final Logic line;

  _File(int hart, String level, int units, int idWidth, int xlen)
    : tag = 'h${hart}_$level',
      eip = [
        for (var u = 0; u < units; u++)
          Logic(name: 'h${hart}_${level}_eip_$u', width: xlen),
      ],
      eie = [
        for (var u = 0; u < units; u++)
          Logic(name: 'h${hart}_${level}_eie_$u', width: xlen),
      ],
      deliv = Logic(name: 'h${hart}_${level}_eidelivery'),
      thr = Logic(name: 'h${hart}_${level}_eithreshold', width: idWidth);

  // AIA 3.9: topei is the lowest pending and enabled identity. With a
  // nonzero eithreshold P, only identities below P count. Because the lowest
  // identity wins, the threshold applies to the encoder result.
  void buildTopei(Logic clk, Logic reset, int stages) {
    final flat = [
      for (var u = 0; u < eip.length; u++) eip[u] & eie[u],
    ].rconcat().named('${tag}_pe');
    final Logic any;
    final Logic idx;
    if (stages == 0) {
      (any, idx) = _firstSet(flat);
    } else {
      final chunks = flat.width ~/ 64;
      final cAny = [
        for (var c = 0; c < chunks; c++) Logic(name: '${tag}_chunk_any_$c'),
      ];
      final cIdx = [
        for (var c = 0; c < chunks; c++)
          Logic(name: '${tag}_chunk_idx_$c', width: 6),
      ];
      final loads = <Conditional>[];
      for (var c = 0; c < chunks; c++) {
        final (a, i) = _firstSet(flat.getRange(c * 64, c * 64 + 64));
        loads
          ..add(cAny[c] < a)
          ..add(cIdx[c] < i);
      }
      Sequential(clk, loads, reset: reset);
      final (a, ci) = _firstSet(cAny.rconcat());
      any = a;
      idx = [ci, ci.selectFrom(cIdx)].concat();
    }
    final idW = thr.width;
    final id = idx.width >= idW ? idx.getRange(0, idW) : idx.zeroExtend(idW);
    final under = thr.eq(0) | id.lt(thr);
    topei = mux(any & under, id, Const(0, width: idW)).named('${tag}_topei');
    line = Logic(name: '${tag}_eip_q');
    Sequential(clk, [line < (deliv & topei.neq(0))], reset: reset);
  }

  // The lowest set bit of [v]: a valid flag and its index.
  static (Logic, Logic) _firstSet(Logic v) {
    var w = 1;
    while (w < v.width) {
      w <<= 1;
    }
    if (w < 2) w = 2;
    final padded = v.width == w ? v : v.zeroExtend(w);
    return _ffs(padded);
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
}
