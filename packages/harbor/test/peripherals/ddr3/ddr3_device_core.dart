/// DDR3 device model for tests: a JESD79-3F command checker and a sparse
/// memory. Cycles count tCK clocks. Rules are checked when a command arrives,
/// so calls must come in cycle order.
library;

import 'dart:collection';
import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';

/// Geometry of one rank.
class Ddr3DeviceGeometry {
  final int banks;
  final int rowWidth;
  final int colWidth;

  /// Data bus width in bits, a multiple of 8.
  final int dataWidth;

  const Ddr3DeviceGeometry({
    this.banks = 8,
    required this.rowWidth,
    required this.colWidth,
    required this.dataWidth,
  });

  factory Ddr3DeviceGeometry.fromConfig(HarborDdrConfig c) =>
      Ddr3DeviceGeometry(
        banks: c.banks,
        rowWidth: c.rowWidth,
        colWidth: c.colWidth,
        dataWidth: c.dataWidth,
      );

  /// Byte lanes, one DQS each.
  int get lanes => dataWidth ~/ 8;
}

enum Ddr3Op {
  nop,
  des,
  act,
  rd,
  rda,
  wr,
  wra,
  pre,
  prea,
  ref,
  mrs,
  zqcl,
  zqcs,
  sre,
  srx,
  pde,
  pdx,
}

/// One command. For MRS, [bank] is the mode register and [row] is the value
/// on the address pins.
class Ddr3Cmd {
  final Ddr3Op op;
  final int rank;
  final int bank;
  final int row;
  final int col;

  /// A12 low on RD or WR. It selects BC4 when MR0 sets on-the-fly bursts.
  final bool bc4;

  const Ddr3Cmd(
    this.op, {
    this.rank = 0,
    this.bank = 0,
    this.row = 0,
    this.col = 0,
    this.bc4 = false,
  });

  const Ddr3Cmd.nop({int rank = 0}) : this(Ddr3Op.nop, rank: rank);

  const Ddr3Cmd.act(int bank, int row, {int rank = 0})
    : this(Ddr3Op.act, rank: rank, bank: bank, row: row);

  const Ddr3Cmd.rd(
    int bank,
    int col, {
    int rank = 0,
    bool bc4 = false,
    bool ap = false,
  }) : this(
         ap ? Ddr3Op.rda : Ddr3Op.rd,
         rank: rank,
         bank: bank,
         col: col,
         bc4: bc4,
       );

  const Ddr3Cmd.wr(
    int bank,
    int col, {
    int rank = 0,
    bool bc4 = false,
    bool ap = false,
  }) : this(
         ap ? Ddr3Op.wra : Ddr3Op.wr,
         rank: rank,
         bank: bank,
         col: col,
         bc4: bc4,
       );

  const Ddr3Cmd.pre(int bank, {int rank = 0})
    : this(Ddr3Op.pre, rank: rank, bank: bank);

  const Ddr3Cmd.prea({int rank = 0}) : this(Ddr3Op.prea, rank: rank);

  const Ddr3Cmd.ref({int rank = 0}) : this(Ddr3Op.ref, rank: rank);

  const Ddr3Cmd.mrs(int mr, int value, {int rank = 0})
    : this(Ddr3Op.mrs, rank: rank, bank: mr, row: value);

  const Ddr3Cmd.zqcl({int rank = 0}) : this(Ddr3Op.zqcl, rank: rank);

  const Ddr3Cmd.zqcs({int rank = 0}) : this(Ddr3Op.zqcs, rank: rank);

  const Ddr3Cmd.sre({int rank = 0}) : this(Ddr3Op.sre, rank: rank);

  const Ddr3Cmd.srx({int rank = 0}) : this(Ddr3Op.srx, rank: rank);

  const Ddr3Cmd.pde({int rank = 0}) : this(Ddr3Op.pde, rank: rank);

  const Ddr3Cmd.pdx({int rank = 0}) : this(Ddr3Op.pdx, rank: rank);

  bool get isRead => op == Ddr3Op.rd || op == Ddr3Op.rda;

  bool get isWrite => op == Ddr3Op.wr || op == Ddr3Op.wra;

  @override
  String toString() => switch (op) {
    Ddr3Op.act => 'ACT r$rank b$bank row 0x${row.toRadixString(16)}',
    Ddr3Op.rd || Ddr3Op.rda || Ddr3Op.wr || Ddr3Op.wra =>
      '${op.name.toUpperCase()} r$rank b$bank col 0x${col.toRadixString(16)}'
          '${bc4 ? ' BC4' : ''}',
    Ddr3Op.pre => 'PRE r$rank b$bank',
    Ddr3Op.mrs => 'MRS r$rank MR$bank 0x${row.toRadixString(16)}',
    _ => '${op.name.toUpperCase()} r$rank',
  };
}

/// A command or signal broke a JESD79-3F rule.
class Ddr3RuleViolation implements Exception {
  final String rule;
  final int cycle;
  final String detail;

  const Ddr3RuleViolation(this.rule, this.cycle, this.detail);

  @override
  String toString() => 'Ddr3RuleViolation($rule at cycle $cycle: $detail)';
}

/// Read data a RD puts on the bus. [cycle] is the first beat, RD plus AL + CL.
class Ddr3ReadBurst {
  final int cycle;
  final int rank;
  final List<int> beats;

  const Ddr3ReadBurst(this.cycle, this.rank, this.beats);
}

/// Write leveling feedback. [bit] is valid on DQ from [cycle], after tWLO.
class Ddr3WlSample {
  final int cycle;
  final int bit;

  const Ddr3WlSample(this.cycle, this.bit);
}

const int _never = -(1 << 50);

int _max(int a, int b) => a > b ? a : b;

class _Bank {
  int? openRow;
  int actAt = _never;
  int lastRdAt = _never;

  /// Precharge start and the rule an early ACT breaks.
  int preAt = _never;
  String preRule = 'tRP';

  /// Earliest PRE after the last write.
  int wrRecoveredAt = _never;
}

enum _Power { active, powerDown, selfRefresh }

class _Rank {
  final List<_Bank> banks;
  final List<int> mr = List.filled(4, 0);

  /// 0 to 3 wait for MR2, MR3, MR1, MR0. 4 waits for ZQCL. 5 is done.
  int initStep = 0;
  bool zqInitDone = false;

  _Power power = _Power.active;
  int powerAt = _never;
  int powerExitAt = _never;
  bool slowExit = false;

  int lastCmdAt = _never;
  int refUntil = _never;
  int zqUntil = _never;
  String zqRule = '';
  int mrdUntil = _never;
  int modUntil = _never;
  int xpUntil = _never;
  int xsUntil = _never;
  int dllReadyAt = _never;
  String dllRule = 'tDLLK';
  int pdenAt = _never;

  final List<int> acts = [];
  int lastColAt = _never;

  /// End of the last write burst inside the device, for tWTR.
  int wrEndAt = _never;

  /// Start of the refresh interval count: the end of tZQinit after the init
  /// ZQCL. It moves on by the time spent in self refresh.
  int refEpoch = 0;
  int refCredit = 0;
  bool refActive = false;
  int srAt = _never;
  final List<int> refTimes = [];
  int initZqEnd = _never;

  int wlAt = _never;

  /// Cycle the controller started to drive DQS in leveling, or null.
  int? wlDqsAt;
  int odtFallAt = _never;

  bool odtHigh = false;
  int odtRiseAt = _never;
  int odtWrAt = _never;
  bool odtWrBl8 = false;

  /// ODT pin changes in cycle order.
  final List<(int, bool)> odtHist = [(_never, false)];

  final Map<int, int> laneSkew = {};

  _Rank(int banks) : banks = List.generate(banks, (_) => _Bank());

  int get cl => _mr0Cl[((mr[0] >> 4) & 7) << 1 | ((mr[0] >> 2) & 1)] ?? 0;
  int get cwl => ((mr[2] >> 3) & 7) + 5;
  int get al => switch ((mr[1] >> 3) & 3) {
    1 => cl - 1,
    2 => cl - 2,
    _ => 0,
  };
  int get rl => al + cl;
  int get wl => al + cwl;
  int get burstMode => mr[0] & 3;
  bool get interleaved => (mr[0] & 8) != 0;
  int get wrClocks => _mr0Wr[(mr[0] >> 9) & 7]!;
  bool get writeLeveling => (mr[1] & 0x80) != 0;
  bool get qoff => (mr[1] & 0x1000) != 0;
  bool get mpr => (mr[3] & 4) != 0;
  bool get rttNom => (mr[1] & 0x244) != 0;
  bool get rttWr => (mr[2] & 0x600) != 0;

  bool odtAt(int x) {
    for (var i = odtHist.length - 1; i >= 0; i--) {
      if (odtHist[i].$1 <= x) return odtHist[i].$2;
    }
    return false;
  }

  bool get allIdle => banks.every((b) => b.openRow == null);
}

/// MR0 CL code (A6 A5 A4 A2) to clocks (JESD79-3F 3.4.2).
const Map<int, int> _mr0Cl = {
  2: 5, 4: 6, 6: 7, 8: 8, 10: 9, 12: 10, 14: 11, 1: 12, 3: 13, 5: 14, //
};

/// MR0 WR code (A11 A10 A9) to clocks.
const Map<int, int> _mr0Wr = {
  1: 5, 2: 6, 3: 7, 4: 8, 5: 10, 6: 12, 7: 14, 0: 16, //
};

class _Burst {
  final int start;
  final int end;
  final int rank;
  final bool write;

  const _Burst(this.start, this.end, this.rank, this.write);
}

class _OdtNeed {
  final int rank;
  final int from;
  final int to;
  final bool high;
  final String what;

  const _OdtNeed(this.rank, this.from, this.to, this.high, this.what);
}

class _PendingWrite {
  final int due;
  final int rank;
  final int bank;
  final int row;
  final int col;
  final bool bc4;

  const _PendingWrite(
    this.due,
    this.rank,
    this.bank,
    this.row,
    this.col,
    this.bc4,
  );
}

/// JESD79-3F DDR3 device: rule checker and memory for one or more ranks that
/// share RESET#, the command bus and the data bus.
class Ddr3DeviceCore {
  final Ddr3DeviceGeometry geo;
  final Ddr3Timings timings;
  final int ranks;

  /// Timing set in clocks.
  final Ddr3Clocks c;

  /// RESET# low time at power up, 200 us by default.
  final int powerUpResetCycles;

  /// RESET# high to CKE high, 500 us by default.
  final int resetToCkeCycles;

  /// Speed bin of the part. It sets tXP and tWLO. Null uses the bin of the
  /// operating clock.
  final Ddr3SpeedBin? speedBin;

  /// Idle clocks on the data bus between bursts of different ranks.
  final int rankSwitchGap;

  /// Checks the ODT pin. A bench without ODT pins turns this off.
  final bool checkOdt;

  /// The ranks share one ZQ resistor, so ZQ calibrations of two ranks must
  /// not overlap (JESD79-3F 5.5.3).
  final bool sharedZq;

  /// Width of the band around a CK edge where write leveling feedback is
  /// random.
  final int wlJitterPs;

  /// Odd ranks have mirrored address lines (JESD21-C Annex K, SPD byte 63
  /// bit 0). A bench that decodes pins swaps A3/A4, A5/A6, A7/A8 and
  /// BA0/BA1 for those ranks before [command].
  bool mirrorOddRanks = false;

  /// MPR reads drive the pattern on DQ0 of each byte lane and 0 on the
  /// other DQ, as Micron parts do (JESD79-3F 4.10.1 allows both).
  bool mprPrimeOnly = false;

  /// Read bursts in the order they appear on the bus.
  final Queue<Ddr3ReadBurst> readData = Queue();

  late List<_Rank> _ranks;
  final Map<int, int> _mem = {};
  final Queue<_PendingWrite> _writes = Queue();
  final List<_Burst> _bursts = [];
  final List<_OdtNeed> _odtNeeds = [];
  final Random _rand;
  int _busCycle = _never;
  Ddr3Cmd? _busCmd;

  bool _resetLow = true;
  bool _powerUp = true;
  int _resetAt = 0;
  int? _releasedAt;
  int? _ckeAt;
  int _lastCycle = _never;

  Ddr3DeviceCore(
    this.geo,
    this.timings, {
    this.ranks = 1,
    int? powerUpResetCycles,
    int? resetToCkeCycles,
    this.speedBin,
    this.rankSwitchGap = 2,
    this.checkOdt = true,
    this.sharedZq = false,
    this.wlJitterPs = 0,
    int wlSeed = 1,
  }) : c = timings.clocks(),
       _rand = Random(wlSeed),
       powerUpResetCycles =
           powerUpResetCycles ?? _ceilDiv(200000000, timings.tCk),
       resetToCkeCycles = resetToCkeCycles ?? _ceilDiv(500000000, timings.tCk) {
    if (geo.dataWidth % 8 != 0 || geo.dataWidth > 64) {
      throw ArgumentError.value(geo.dataWidth, 'dataWidth');
    }
    _ranks = List.generate(ranks, (_) => _Rank(geo.banks));
  }

  static int _ceilDiv(int a, int b) => (a + b - 1) ~/ b;

  int get _rate =>
      speedBin?.dataRate ??
      (timings.tCk < 1500 ? 1600 : (timings.tCk < 1875 ? 1333 : 1066));

  /// Power-down exit to any command (JESD79-3F Table 68).
  int get tXp => _max(3, _ceilDiv(_rate >= 1333 ? 6000 : 7500, c.tCk));

  /// Write leveling output delay, maximum (JESD79-3F Table 68).
  int get tWlo => _ceilDiv(_rate >= 1600 ? 7500 : 9000, c.tCk);

  /// Slow-exit precharge power-down to a command that needs the DLL.
  int get tXpdll => _max(10, _ceilDiv(24000, c.tCk));

  /// Self refresh entry to exit, tCKE + 1.
  int get tCkesr => c.tCke + 1;

  int get _dataMask => geo.dataWidth == 64 ? -1 : (1 << geo.dataWidth) - 1;

  int modeRegister(int index, {int rank = 0}) => _ranks[rank].mr[index];

  /// AL + CL from the mode registers.
  int readLatency({int rank = 0}) => _ranks[rank].rl;

  /// AL + CWL from the mode registers.
  int writeLatency({int rank = 0}) => _ranks[rank].wl;

  bool initDone({int rank = 0}) => _ranks[rank].initStep == 5;

  int _key(int rank, int bank, int row, int col) =>
      (((rank * geo.banks + bank) << geo.rowWidth | row) << geo.colWidth) | col;

  int peek(int bank, int row, int col, {int rank = 0}) =>
      _mem[_key(rank, bank, row, col)] ?? 0;

  void poke(int bank, int row, int col, int value, {int rank = 0}) =>
      _mem[_key(rank, bank, row, col)] = value & _dataMask;

  /// CK arrival at [lane] in ps after a DQS edge launched with no delay.
  void setLaneSkew(int lane, int ps, {int rank = 0}) =>
      _ranks[rank].laneSkew[lane] = ps;

  Never _fail(String rule, int cycle, String detail) =>
      throw Ddr3RuleViolation(rule, cycle, detail);

  void _need(bool ok, String rule, int cycle, String detail) {
    if (!ok) _fail(rule, cycle, detail);
  }

  /// RESET# low.
  void resetAssert(int cycle) {
    _resetLow = true;
    _powerUp = false;
    _resetAt = cycle;
    _releasedAt = null;
    _ckeAt = null;
    _ranks = List.generate(ranks, (_) => _Rank(geo.banks));
    _writes.clear();
    _bursts.clear();
    _odtNeeds.clear();
  }

  /// RESET# high. Power up needs 200 us low, a later reset 100 ns
  /// (JESD79-3F 3.3.1, 3.3.2).
  void resetRelease(int cycle) {
    _need(_resetLow, 'reset', cycle, 'RESET# is not low');
    final low = _powerUp ? powerUpResetCycles : _ceilDiv(100000, c.tCk);
    _need(cycle - _resetAt >= low, 'reset', cycle, 'RESET# low < $low');
    _resetLow = false;
    _releasedAt = cycle;
  }

  /// CKE high after reset. The first command follows after tXPR.
  void ckeHigh(int cycle) {
    final rel = _releasedAt;
    _need(rel != null, 'reset', cycle, 'CKE high with RESET# low');
    _need(
      cycle - rel! >= resetToCkeCycles,
      'reset',
      cycle,
      'CKE high ${cycle - rel} after RESET# release, need $resetToCkeCycles',
    );
    _ckeAt = cycle;
  }

  bool _inInit(_Rank r, int cycle) =>
      _ckeAt != null && (r.initStep < 5 || cycle < r.initZqEnd);

  /// ODT pin of [rank]. ODT stays static during init, low in self refresh,
  /// and meets ODTH4 and ODTH8 (JESD79-3F 3.3.1, Table 68).
  void odt(int cycle, bool high, {int rank = 0}) {
    _settleOdt(cycle);
    final r = _ranks[rank];
    if (high == r.odtHigh) return;
    if (!checkOdt) {
      _setOdt(r, cycle, high);
      return;
    }
    _need(!_inInit(r, cycle), 'ODT', cycle, 'ODT changes during init');
    _need(
      !high || r.power != _Power.selfRefresh,
      'ODT',
      cycle,
      'ODT high in self refresh',
    );
    // ODT is taken tMOD after the MRS that enters leveling (JESD79-3F 4.8.2).
    _need(
      !high || !r.writeLeveling || cycle >= r.wlAt + c.tMod,
      'write leveling',
      cycle,
      'ODT high before tMOD in leveling',
    );
    if (high) {
      r.odtRiseAt = cycle;
      r.odtWrAt = _never;
      r.odtWrBl8 = false;
    } else {
      _need(cycle - r.odtRiseAt >= 4, 'ODTH', cycle, 'ODT high < 4');
      final need = r.odtWrBl8 ? 6 : 4;
      _need(
        cycle - r.odtWrAt >= need,
        'ODTH',
        cycle,
        'ODT low ${cycle - r.odtWrAt} after WR, need $need',
      );
    }
    _setOdt(r, cycle, high);
  }

  void _setOdt(_Rank r, int cycle, bool high) {
    if (high) r.odtRiseAt = cycle;
    if (!high) r.odtFallAt = cycle;
    if (r.odtHist.last.$1 == cycle) r.odtHist.removeLast();
    r.odtHist.add((cycle, high));
    if (r.odtHist.length > 64) r.odtHist.removeAt(0);
    r.odtHigh = high;
  }

  /// Checks ODT windows that end at or before [cycle].
  void _settleOdt(int cycle) {
    for (final n in _odtNeeds.where((n) => n.to <= cycle).toList()) {
      _odtNeeds.remove(n);
      final r = _ranks[n.rank];
      for (var x = n.from; x < n.to; x++) {
        _need(
          r.odtAt(x) == n.high,
          'ODT',
          x,
          'ODT ${n.high ? 'low' : 'high'} at $x for ${n.what}',
        );
      }
    }
  }

  /// The controller starts or stops driving DQS of [rank] in leveling.
  /// DQS starts tWLDQSEN (25 nCK) after the MRS, with the DQS termination
  /// on (JESD79-3F 4.8.2).
  void wlDqs(int cycle, bool on, {int rank = 0}) {
    _settleOdt(cycle);
    final r = _ranks[rank];
    if (!on) {
      r.wlDqsAt = null;
      return;
    }
    _need(r.writeLeveling, 'write leveling', cycle, 'DQS with MR1 A7 0');
    _need(cycle >= r.wlAt + 25, 'tWLDQSEN', cycle, 'DQS < 25 after MRS');
    _need(
      !checkOdt || !r.rttNom || r.odtAt(cycle),
      'ODT',
      cycle,
      'DQS before its termination is on',
    );
    r.wlDqsAt = cycle;
  }

  /// DQ feedback in write leveling mode: CK as sampled by the DQS rising edge
  /// of [lane] launched [dqsDelayPs] after a CK rising edge. Inside
  /// [wlJitterPs] around a CK edge the bit is random.
  Ddr3WlSample writeLevelSample(
    int cycle,
    int lane,
    int dqsDelayPs, {
    int rank = 0,
  }) {
    _settleOdt(cycle);
    final r = _ranks[rank];
    _need(r.writeLeveling, 'write leveling', cycle, 'MR1 A7 is 0');
    _need(!r.qoff, 'write leveling', cycle, 'outputs off (MR1 A12)');
    _need(lane < geo.lanes, 'address', cycle, 'lane $lane');
    // tWLMRD is 40 nCK (JESD79-3F Table 68).
    _need(cycle >= r.wlAt + 40, 'tWLMRD', cycle, 'DQS < 40 after MRS');
    _need(r.wlDqsAt != null, 'write leveling', cycle, 'strobe, DQS not on');
    // The other ranks keep their outputs off (JESD79-3F 4.8.2).
    for (final o in _ranks) {
      if (o == r || o.initStep < 5) continue;
      _need(o.qoff, 'write leveling', cycle, 'other rank outputs on');
    }
    // DQS termination needs ODT high when Rtt_Nom is set (JESD79-3F 4.8.1).
    _need(
      !checkOdt || !r.rttNom || r.odtAt(cycle),
      'ODT',
      cycle,
      'ODT low in write leveling',
    );
    final phase = (dqsDelayPs - (r.laneSkew[lane] ?? 0)) % c.tCk;
    final half = c.tCk ~/ 2;
    final edge = [phase, (phase - half).abs(), c.tCk - phase].reduce(min);
    final bit = edge * 2 < wlJitterPs
        ? _rand.nextInt(2)
        : (phase < half ? 1 : 0);
    return Ddr3WlSample(cycle + tWlo, bit);
  }

  /// Checks refresh debt and missing write data at [cycle].
  void checkAt(int cycle) {
    _settleOdt(cycle);
    _checkWrites(cycle);
    for (var i = 0; i < ranks; i++) {
      _checkRefreshDebt(_ranks[i], cycle);
    }
  }

  /// Ends a run at [cycle]: runs [checkAt], fails on a WR that never got its
  /// data, and checks ODT windows that end after [cycle] with the last ODT
  /// value held.
  void finish(int cycle) {
    checkAt(cycle);
    if (_writes.isNotEmpty) {
      _fail(
        'write data',
        cycle,
        'no data for the WR due at ${_writes.first.due}',
      );
    }
    final end = _odtNeeds.fold(cycle, (m, n) => _max(m, n.to));
    _settleOdt(end);
  }

  // A bench may give the data at the end of its burst, so the data is late
  // only once the burst has passed.
  void _checkWrites(int cycle) {
    final w = _writes.isEmpty ? null : _writes.first;
    if (w != null && w.due + (w.bc4 ? 2 : 4) <= cycle) {
      _fail(
        'write data',
        cycle,
        'no data for the WR due at ${_writes.first.due}',
      );
    }
  }

  int _refDue(_Rank r, int cycle) =>
      cycle < r.refEpoch ? 0 : (cycle - r.refEpoch) ~/ c.tRefi;

  // At most 8 REF postponed, so the next REF is due 9 x tREFI after the
  // regular slot of the last one (JESD79-3F 4.15).
  void _checkRefreshDebt(_Rank r, int cycle) {
    if (!r.refActive || r.power == _Power.selfRefresh) return;
    final limit = r.refEpoch + (r.refCredit + 9) * c.tRefi;
    _need(cycle <= limit, 'tREFI', cycle, 'REF was due by $limit');
  }

  void _needBusIdle(int cycle, Ddr3Cmd cmd) {
    for (final b in _bursts) {
      _need(
        b.rank != cmd.rank || b.end <= cycle,
        'burst in flight',
        cycle,
        '$cmd before the burst ending ${b.end}',
      );
    }
    for (final w in _writes) {
      _need(w.rank != cmd.rank, 'burst in flight', cycle, '$cmd, WR pending');
    }
  }

  /// Write data for the oldest pending WR. [beats] has 8 or 4 (BC4) words,
  /// [masks] one DM value per beat, bit l set keeps byte lane l unchanged.
  void writeData(int cycle, List<int> beats, List<int> masks) {
    _settleOdt(cycle);
    _need(_writes.isNotEmpty, 'write data', cycle, 'no WR pending');
    final w = _writes.first;
    _need(
      cycle == w.due,
      'write data',
      cycle,
      'data at $cycle, WR expects ${w.due}',
    );
    final n = w.bc4 ? 4 : 8;
    _need(
      beats.length == n && masks.length == n,
      'write data',
      cycle,
      '${beats.length} beats, need $n',
    );
    _writes.removeFirst();
    final base = (w.col & ~7) | (w.bc4 ? w.col & 4 : 0);
    for (var i = 0; i < n; i++) {
      final key = _key(w.rank, w.bank, w.row, base + i);
      var keep = 0;
      for (var l = 0; l < geo.lanes; l++) {
        if ((masks[i] >> l) & 1 == 1) keep |= 0xFF << (8 * l);
      }
      final old = _mem[key] ?? 0;
      _mem[key] = ((old & keep) | (beats[i] & ~keep)) & _dataMask;
    }
  }

  /// Registers [cmd] at [cycle] and checks it.
  void command(int cycle, Ddr3Cmd cmd) {
    if (cmd.op == Ddr3Op.nop || cmd.op == Ddr3Op.des) return;
    _need(
      cmd.rank >= 0 && cmd.rank < ranks,
      'address',
      cycle,
      'rank ${cmd.rank}',
    );
    final r = _ranks[cmd.rank];
    _need(
      cycle >= _lastCycle && cycle > r.lastCmdAt,
      'command order',
      cycle,
      '$cmd after cycle $_lastCycle',
    );
    // Ranks share CA, so one cycle carries one command, maybe to many ranks.
    final prev = _busCmd;
    _need(
      cycle != _busCycle || prev == null || _sameCa(prev, cmd),
      'command bus',
      cycle,
      '$cmd and $prev in one cycle',
    );
    _settleOdt(cycle);
    _checkAddress(cycle, cmd);
    final cke = _ckeAt;
    _need(!_resetLow && cke != null, 'reset', cycle, '$cmd in reset');
    _need(cycle >= cke! + c.tXpr, 'tXPR', cycle, '$cmd < tXPR after CKE');
    _checkWrites(cycle);
    _checkPower(cycle, cmd, r);
    _checkBusy(cycle, cmd, r);
    _checkModes(cycle, cmd, r);
    _checkRefreshDebt(r, cycle);

    switch (cmd.op) {
      case Ddr3Op.act:
        _act(cycle, cmd, r);
      case Ddr3Op.rd || Ddr3Op.rda:
        _read(cycle, cmd, r);
      case Ddr3Op.wr || Ddr3Op.wra:
        _write(cycle, cmd, r);
      case Ddr3Op.pre:
        _checkPre(cycle, r, cmd.bank);
        _closeBank(cycle, r, cmd.bank);
        r.pdenAt = _max(r.pdenAt, cycle + 1);
      case Ddr3Op.prea:
        for (var b = 0; b < geo.banks; b++) {
          _checkPre(cycle, r, b);
        }
        for (var b = 0; b < geo.banks; b++) {
          _closeBank(cycle, r, b);
        }
        r.pdenAt = _max(r.pdenAt, cycle + 1);
      case Ddr3Op.ref:
        _needIdle(cycle, cmd, r);
        _needBusIdle(cycle, cmd);
        final t = r.refTimes;
        _need(
          t.length < 16 || cycle - t[t.length - 16] >= 2 * c.tRefi,
          'tREFI',
          cycle,
          'more than 16 REF in 2 x tREFI',
        );
        // A 9th pulled-in REF is legal but earns no credit (JESD79-3F 4.15).
        if (r.refCredit + 1 - _refDue(r, cycle) <= 8) r.refCredit++;
        t.add(cycle);
        if (t.length > 16) t.removeAt(0);
        r.refUntil = cycle + c.tRfc;
        r.pdenAt = _max(r.pdenAt, cycle + 1);
      case Ddr3Op.mrs:
        _mrs(cycle, cmd, r);
      case Ddr3Op.zqcl || Ddr3Op.zqcs:
        _needIdle(cycle, cmd, r);
        if (sharedZq) {
          for (final o in _ranks) {
            if (o == r) continue;
            _need(cycle >= o.zqUntil, o.zqRule, cycle, '$cmd, shared ZQ busy');
          }
        }
        if (cmd.op == Ddr3Op.zqcs) {
          r.zqUntil = cycle + c.tZqCs;
          r.zqRule = 'tZQCS';
        } else if (!r.zqInitDone) {
          r.zqUntil = cycle + c.tZqInit;
          r.zqRule = 'tZQinit';
          r.zqInitDone = true;
          r.initStep = 5;
          r.initZqEnd = r.zqUntil;
          r.refActive = true;
          r.refEpoch = r.zqUntil;
          r.refCredit = 0;
        } else {
          r.zqUntil = cycle + c.tZqOper;
          r.zqRule = 'tZQoper';
        }
      case Ddr3Op.pde:
        _need(cycle >= r.pdenAt, 'PDEN', cycle, 'PDE before ${r.pdenAt}');
        _need(
          cycle >= r.powerExitAt + c.tCke,
          'tCKE',
          cycle,
          'CKE high < tCKE',
        );
        r.slowExit = r.allIdle && (r.mr[0] & 0x1000) == 0;
        r.power = _Power.powerDown;
        r.powerAt = cycle;
      case Ddr3Op.pdx:
        _need(cycle >= r.powerAt + c.tCke, 'tCKE', cycle, 'CKE low < tCKE');
        r.power = _Power.active;
        r.powerExitAt = cycle;
        r.xpUntil = cycle + tXp;
        if (r.slowExit) _dll(r, cycle + tXpdll, 'tXPDLL');
      case Ddr3Op.sre:
        _needIdle(cycle, cmd, r);
        _needBusIdle(cycle, cmd);
        _need(
          !checkOdt || !r.odtAt(cycle),
          'ODT',
          cycle,
          'ODT high at self refresh entry',
        );
        _need(
          cycle >= r.powerExitAt + c.tCke,
          'tCKE',
          cycle,
          'CKE high < tCKE',
        );
        r.srAt = cycle;
        r.power = _Power.selfRefresh;
        r.powerAt = cycle;
      case Ddr3Op.srx:
        _need(cycle >= r.powerAt + tCkesr, 'tCKESR', cycle, 'CKE low < tCKESR');
        r.power = _Power.active;
        r.powerExitAt = cycle;
        // The REF balance holds during self refresh (JESD79-3F 4.15).
        r.refEpoch += cycle - r.srAt;
        r.xsUntil = cycle + c.tXs;
        _dll(r, cycle + c.tDllk, 'tDLLK');
      case Ddr3Op.nop || Ddr3Op.des:
        break;
    }
    r.lastCmdAt = cycle;
    _lastCycle = cycle;
    _busCycle = cycle;
    _busCmd = cmd;
  }

  static bool _sameCa(Ddr3Cmd a, Ddr3Cmd b) =>
      a.op == b.op &&
      a.bank == b.bank &&
      a.row == b.row &&
      a.col == b.col &&
      a.bc4 == b.bc4;

  void _dll(_Rank r, int at, String rule) {
    if (at > r.dllReadyAt) {
      r.dllReadyAt = at;
      r.dllRule = rule;
    }
  }

  void _checkAddress(int cycle, Ddr3Cmd cmd) {
    final ok = switch (cmd.op) {
      Ddr3Op.act =>
        cmd.bank < geo.banks && cmd.row >= 0 && cmd.row < 1 << geo.rowWidth,
      Ddr3Op.rd || Ddr3Op.rda || Ddr3Op.wr || Ddr3Op.wra =>
        cmd.bank < geo.banks && cmd.col >= 0 && cmd.col < 1 << geo.colWidth,
      Ddr3Op.pre => cmd.bank < geo.banks,
      Ddr3Op.mrs => cmd.bank < 4,
      _ => true,
    };
    _need(ok && cmd.bank >= 0, 'address', cycle, '$cmd out of range');
  }

  void _checkPower(int cycle, Ddr3Cmd cmd, _Rank r) {
    final ok = switch (r.power) {
      _Power.active => cmd.op != Ddr3Op.pdx && cmd.op != Ddr3Op.srx,
      _Power.powerDown => cmd.op == Ddr3Op.pdx,
      _Power.selfRefresh => cmd.op == Ddr3Op.srx,
    };
    _need(ok, 'power state', cycle, '$cmd in ${r.power.name}');
  }

  void _checkBusy(int cycle, Ddr3Cmd cmd, _Rank r) {
    final op = cmd.op;
    final cke = op == Ddr3Op.pde || op == Ddr3Op.pdx;
    // Power-down entry is legal during tRFC (JESD79-3F 4.17).
    if (!cke) {
      _need(cycle >= r.refUntil, 'tRFC', cycle, '$cmd during tRFC');
    }
    _need(cycle >= r.zqUntil, r.zqRule, cycle, '$cmd during ZQ');
    if (op == Ddr3Op.mrs) {
      _need(cycle >= r.mrdUntil, 'tMRD', cycle, '$cmd during tMRD');
    } else {
      _need(cycle >= r.modUntil, 'tMOD', cycle, '$cmd during tMOD');
    }
    if (op != Ddr3Op.pde && op != Ddr3Op.sre) {
      _need(cycle >= r.xpUntil, 'tXP', cycle, '$cmd during tXP');
      _need(cycle >= r.xsUntil, 'tXS', cycle, '$cmd during tXS');
    }
  }

  void _checkModes(int cycle, Ddr3Cmd cmd, _Rank r) {
    if (r.initStep < 5) {
      const order = [2, 3, 1, 0];
      final ok = r.initStep < 4
          ? cmd.op == Ddr3Op.mrs && cmd.bank == order[r.initStep]
          : cmd.op == Ddr3Op.zqcl;
      _need(ok, 'init order', cycle, '$cmd at init step ${r.initStep}');
    }
    // Only NOP, DES and MRS to MR1 in write leveling (JESD79-3F 4.8.2).
    if (r.writeLeveling) {
      _need(
        cmd.op == Ddr3Op.mrs && cmd.bank == 1,
        'write leveling',
        cycle,
        '$cmd in write leveling',
      );
    }
    // Only RD, RDA and MRS in MPR mode (JESD79-3F 4.10).
    if (r.mpr) {
      _need(
        cmd.isRead || cmd.op == Ddr3Op.mrs,
        'MPR',
        cycle,
        '$cmd in MPR mode',
      );
    }
  }

  void _needIdle(int cycle, Ddr3Cmd cmd, _Rank r) {
    for (var b = 0; b < geo.banks; b++) {
      final bank = r.banks[b];
      _need(bank.openRow == null, 'bank state', cycle, '$cmd, bank $b open');
      _need(
        cycle >= bank.preAt + c.tRp,
        bank.preRule,
        cycle,
        '$cmd, bank $b in precharge',
      );
    }
  }

  void _act(int cycle, Ddr3Cmd cmd, _Rank r) {
    final b = r.banks[cmd.bank];
    _need(b.openRow == null, 'bank state', cycle, '$cmd to an open bank');
    _need(cycle >= b.preAt + c.tRp, b.preRule, cycle, '$cmd in precharge');
    _need(cycle >= b.actAt + c.tRc, 'tRC', cycle, '$cmd');
    if (r.acts.isNotEmpty) {
      _need(cycle >= r.acts.last + c.tRrd, 'tRRD', cycle, '$cmd');
    }
    if (r.acts.length == 4) {
      _need(cycle >= r.acts.first + c.tFaw, 'tFAW', cycle, '$cmd');
    }
    b.openRow = cmd.row;
    b.actAt = cycle;
    b.lastRdAt = _never;
    b.wrRecoveredAt = _never;
    r.acts.add(cycle);
    if (r.acts.length > 4) r.acts.removeAt(0);
    r.pdenAt = _max(r.pdenAt, cycle + 1);
  }

  bool _isBc4(_Rank r, Ddr3Cmd cmd) => switch (r.burstMode) {
    1 => cmd.bc4,
    2 => true,
    _ => false,
  };

  void _checkColumn(int cycle, Ddr3Cmd cmd, _Rank r) {
    // Posted CAS: the internal command is AL later (JESD79-3F 3.4.3).
    final b = r.banks[cmd.bank];
    _need(b.openRow != null, 'bank state', cycle, '$cmd to a closed bank');
    _need(cycle + r.al >= b.actAt + c.tRcd, 'tRCD', cycle, '$cmd');
    _need(cycle >= r.lastColAt + 4, 'tCCD', cycle, '$cmd');
  }

  void _checkBus(int cycle, Ddr3Cmd cmd, int start, int end) {
    _bursts.removeWhere((b) => b.end < cycle - 64);
    for (final b in _bursts) {
      final same = b.rank == cmd.rank;
      var gap = same ? 0 : rankSwitchGap;
      // JESD79-3F 4.13: RD to WR is RL + tCCD + 2 - WL for BL8 and
      // RL + tCCD/2 + 2 - WL for BC4, so write data starts 2 after the read.
      final rdToWr = cmd.isWrite && !b.write;
      if (rdToWr) gap = _max(gap, 2);
      final rule = same ? (rdToWr ? 'RD to WR' : 'data bus') : 'rank switch';
      _need(
        start >= b.end + gap || (!rdToWr && end + gap <= b.start),
        rule,
        cycle,
        '$cmd data $start..$end, other burst ${b.start}..${b.end}',
      );
    }
    _bursts.add(_Burst(start, end, cmd.rank, cmd.isWrite));
  }

  void _read(int cycle, Ddr3Cmd cmd, _Rank r) {
    final bc4 = _isBc4(r, cmd);
    final n = bc4 ? 4 : 8;
    if (r.mpr) {
      final ok = (cmd.col & 3) == 0 && (bc4 || (cmd.col & 4) == 0);
      _need(ok, 'MPR', cycle, '$cmd column must be 0 or BC4 4');
      _need(cycle >= r.lastColAt + 4, 'tCCD', cycle, '$cmd');
    } else {
      _checkColumn(cycle, cmd, r);
      _need(
        cycle + r.al >= r.wrEndAt + c.tWtr,
        'tWTR',
        cycle,
        '$cmd after write',
      );
    }
    _need(cycle >= r.dllReadyAt, r.dllRule, cycle, '$cmd before DLL lock');
    final start = cycle + r.rl;
    _checkBus(cycle, cmd, start, start + n ~/ 2);
    r.lastColAt = cycle;
    r.pdenAt = _max(r.pdenAt, cycle + r.rl + 5);

    final List<int> beats;
    if (r.mpr) {
      // Predefined pattern 0, 1, 0, 1 on every DQ (JESD79-3F Table 13).
      var prime = 0;
      for (var l = 0; l < geo.lanes; l++) {
        prime |= 1 << (8 * l);
      }
      final high = mprPrimeOnly ? prime : _dataMask;
      beats = [for (var i = 0; i < n; i++) i.isOdd ? high : 0];
    } else {
      final b = r.banks[cmd.bank];
      final base = cmd.col & ~7;
      final s = cmd.col & 7;
      beats = [
        for (var i = 0; i < n; i++)
          peek(
            cmd.bank,
            b.openRow!,
            base |
                (((s >> 2) ^ (i >> 2)) << 2) |
                (r.interleaved ? (s ^ i) & 3 : (s + i) & 3),
            rank: cmd.rank,
          ),
      ];
      b.lastRdAt = cycle;
      if (cmd.op == Ddr3Op.rda) {
        _autoPrecharge(
          r,
          b,
          _max(cycle + r.al + c.tRtp, b.actAt + c.tRas),
          'tRP',
        );
      }
    }
    // Rtt_Nom off from the preamble to the postamble. ODTLoff is WL - 2.
    if (checkOdt && r.rttNom) {
      final end = start + n ~/ 2;
      _odtNeeds.add(
        _OdtNeed(cmd.rank, start + 1 - r.wl, end + 3 - r.wl, false, '$cmd'),
      );
    }
    readData.add(Ddr3ReadBurst(start, cmd.rank, beats));
  }

  void _write(int cycle, Ddr3Cmd cmd, _Rank r) {
    _checkColumn(cycle, cmd, r);
    final bc4 = _isBc4(r, cmd);
    final start = cycle + r.wl;
    _checkBus(cycle, cmd, start, start + (bc4 ? 2 : 4));
    // Fixed BC4 ends the internal write 2 clocks sooner (JESD79-3F Table 3).
    final end = cycle + r.wl + (r.burstMode == 2 ? 2 : 4);
    final b = r.banks[cmd.bank];
    _writes.add(
      _PendingWrite(start, cmd.rank, cmd.bank, b.openRow!, cmd.col, bc4),
    );
    r.lastColAt = cycle;
    r.wrEndAt = end;
    b.wrRecoveredAt = end + c.tWr;
    if (r.odtHigh) {
      r.odtWrAt = cycle;
      r.odtWrBl8 = !bc4;
    }
    // Rtt on from the preamble through the burst. ODTLon is WL - 2, so the
    // pin is high from WR + 1 (JESD79-3F 5.2).
    if (checkOdt && (r.rttNom || r.rttWr)) {
      _odtNeeds.add(
        _OdtNeed(cmd.rank, cycle + 1, cycle + (bc4 ? 2 : 4) + 2, true, '$cmd'),
      );
    }
    if (cmd.op == Ddr3Op.wra) {
      r.pdenAt = _max(r.pdenAt, end + r.wrClocks + 1);
      _autoPrecharge(r, b, _max(end + r.wrClocks, b.actAt + c.tRas), 'tDAL');
    } else {
      r.pdenAt = _max(r.pdenAt, end + c.tWr);
    }
  }

  void _autoPrecharge(_Rank r, _Bank b, int at, String rule) {
    b.openRow = null;
    b.preAt = at;
    b.preRule = rule;
  }

  void _checkPre(int cycle, _Rank r, int bank) {
    final b = r.banks[bank];
    if (b.openRow == null) return;
    _need(cycle >= b.actAt + c.tRas, 'tRAS', cycle, 'PRE bank $bank');
    _need(cycle >= b.lastRdAt + r.al + c.tRtp, 'tRTP', cycle, 'PRE bank $bank');
    _need(cycle >= b.wrRecoveredAt, 'tWR', cycle, 'PRE bank $bank');
  }

  void _closeBank(int cycle, _Rank r, int bank) {
    final b = r.banks[bank];
    if (b.openRow == null) return;
    b.openRow = null;
    b.preAt = cycle;
    b.preRule = 'tRP';
  }

  void _mrs(int cycle, Ddr3Cmd cmd, _Rank r) {
    _needIdle(cycle, cmd, r);
    final v = cmd.row;
    switch (cmd.bank) {
      case 0:
        final cl = _mr0Cl[((v >> 4) & 7) << 1 | ((v >> 2) & 1)];
        _need(
          cl != null && cl >= c.cl,
          'mode register',
          cycle,
          'MR0 CL $cl, tAA needs ${c.cl}',
        );
        _need((v & 3) != 3, 'mode register', cycle, 'MR0 burst length 3');
        final wr = _mr0Wr[(v >> 9) & 7]!;
        _need(
          wr >= c.tWr,
          'mode register',
          cycle,
          'MR0 WR $wr, tWR needs ${c.tWr}',
        );
        if (r.initStep < 5) {
          _need((v & 0x100) != 0, 'init order', cycle, 'MR0 without DLL reset');
        }
        if ((v & 0x100) != 0) _dll(r, cycle + c.tDllk, 'tDLLK');
      case 1:
        _need(((v >> 3) & 3) != 3, 'mode register', cycle, 'MR1 AL code 3');
        if (r.initStep < 5) {
          _need((v & 1) == 0, 'init order', cycle, 'MR1 with DLL off');
          // ODT is held low in init when Rtt_Nom is used (JESD79-3F 3.3.1).
          _need(
            !checkOdt || (v & 0x244) == 0 || !r.odtAt(cycle),
            'ODT',
            cycle,
            'Rtt_Nom set with ODT high in init',
          );
        }
        _need((v & 1) == 0, 'unsupported mode', cycle, 'DLL-off mode');
        final rtt = (v >> 2 & 1) | (v >> 6 & 1) << 1 | (v >> 9 & 1) << 2;
        // With outputs on only RZQ/2, /4 and /6 (JESD79-3F Table 9).
        _need(
          (v & 0x80) == 0 || (v & 0x1000) != 0 || rtt <= 3,
          'mode register',
          cycle,
          'Rtt_Nom $rtt in write leveling',
        );
        if ((v & 0x80) == 0 && r.writeLeveling) {
          _need(r.wlDqsAt == null, 'write leveling', cycle, 'exit, DQS on');
          // ODT low, then ODTLoff plus tAOF max (JESD79-3F 4.8.3).
          _need(
            !checkOdt ||
                !r.rttNom ||
                (!r.odtHigh && cycle >= r.odtFallAt + r.cwl - 2 + 1),
            'write leveling',
            cycle,
            'exit before the termination is off',
          );
        }
        if ((v & 0x80) != 0 && !r.writeLeveling) r.wlAt = cycle;
      case 2:
        final cwl = ((v >> 3) & 7) + 5;
        _need(
          cwl == c.cwl,
          'mode register',
          cycle,
          'MR2 CWL $cwl, tCK needs ${c.cwl}',
        );
    }
    r.mr[cmd.bank] = v;
    if (r.initStep < 4) r.initStep++;
    r.mrdUntil = cycle + c.tMrd;
    r.modUntil = cycle + c.tMod;
    r.pdenAt = _max(r.pdenAt, cycle + c.tMod);
  }
}
