/// Primitive and pad stand-in for [Ddr3PhyXilinx] with `standIn` set: the
/// OSERDESE2, ISERDESE2, IDELAYE2, ODELAYE2 and IDELAYCTRL, with the
/// pads between them and [Ddr3DeviceCore].
library;

import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';

import 'ddr3_device_core.dart';
import 'ddr3_dfi_bench.dart';
import 'ddr3_pad_model.dart';

/// Read eye of one DQ that changes with the data, for
/// [Ddr3XilinxPadModel.bitEye].
///
/// The eye of the even beats moves by [evenShiftPs]. A beat unlike the
/// beats before and after it in the burst is a short pulse: its eye is
/// [pulsePs] smaller, and [xtalkPs] smaller again for each other bit of
/// the lane that changes the other way into that beat. The early edge of a
/// pulse also comes [runPs] later for each beat of the other level before
/// it past the first, up to 3 such beats, as a slow edge after a long run.
/// A pulse with no eye left reads as the beat before it. A sample less than
/// [bandPs] inside an eye edge reads a random bit, more often nearer the
/// edge.
class Ddr3BitEye {
  final int evenShiftPs;
  final int pulsePs;
  final int xtalkPs;
  final int runPs;
  final int bandPs;

  const Ddr3BitEye({
    this.evenShiftPs = 0,
    this.pulsePs = 0,
    this.xtalkPs = 0,
    this.runPs = 0,
    this.bandPs = 0,
  });

  /// Eye margin in ps of beat [j] of DQ [bit] of [lane] in [beats], with
  /// the sample at [ps], a beat of [halfPs] and an eye of [eyePs], and
  /// whether the beat is a pulse.
  (int, bool) margin(
    int ps,
    int halfPs,
    int eyePs,
    List<int> beats,
    int lane,
    int bit,
    int j,
  ) {
    int v(int b, int x) => beats[x] >> (8 * lane + b) & 1;
    final x = v(bit, j);
    final d = ps % halfPs - (halfPs ~/ 2 + (j.isEven ? evenShiftPs : 0));
    final pulse = j > 0 && j < 7 && v(bit, j - 1) != x && v(bit, j + 1) != x;
    if (!pulse) return (eyePs ~/ 2 - d.abs(), false);
    var agg = 0;
    for (var b = 0; b < 8; b++) {
      if (b != bit && v(b, j - 1) == x && v(b, j) != x) agg++;
    }
    var run = 0;
    for (var k = j - 1; k >= 0 && v(bit, k) != x; k--) {
      run++;
    }
    final early = eyePs ~/ 2 + d - runPs * min<int>(run - 1, 3);
    final late = eyePs ~/ 2 - d;
    return (min<int>(early, late) - pulsePs - xtalkPs * agg, true);
  }
}

/// [Ddr3PadModel] with its timing taken from the pins: the bench sets the
/// DQS launch and DQ offsets it sees on each write burst, and the DQ
/// IDELAYE2 delay on each read burst, per rank.
///
/// Reads are sampled with CK at each half tCK. Bit b of a lane reaches the
/// sampler `rho + sigma_b + its IDELAYE2 delay` after its nominal time,
/// with the lane round trip rho and the bit skew sigma_b around 0. DQS
/// reaches it [Ddr3PadParams.dqsDqPs] before its DQ. A sample
/// takes the beat it falls in, so the delay moves the data by whole beats
/// when it passes a beat edge. The bit is good when the sample is within
/// half of [Ddr3PadParams.readEyePs] of the middle of the beat, else the
/// sample is random. DQS works the same way through its own IDELAYE2 with
/// no skew. The PHY captures the read gate itself, so [gateOpen] is true.
///
/// With [roundTripCapPs] set, the lane round trips are scaled to stay at or
/// below it. Null keeps the spread of up to 4.5 half tCK.
class Ddr3XilinxPadModel extends Ddr3PadModel {
  Ddr3XilinxPadModel(
    super.cfg, {
    required super.tCkPs,
    super.p,
    super.taps,
    int seed = 1,
    this.roundTripCapPs,
  }) : assert(
         roundTripCapPs == null || roundTripCapPs >= tCkPs ~/ 4,
         'the round trip cap is below a quarter tCK',
       ),
       super(seed: seed) {
    final rng = Random(seed * 131 + 17);
    final half = tCkPs ~/ 2;
    for (var r = 0; r < cfg.ranks; r++) {
      final lane = <int>[];
      final sg = <int>[];
      for (var l = 0; l < cfg.lanes; l++) {
        final ph = p.readPhase ?? rng.nextDouble();
        final wide = ((rng.nextInt(4) + 0.5 + ph) * half).round();
        final cap = roundTripCapPs;
        lane.add(
          cap == null
              ? wide
              : half ~/ 2 +
                    (wide - half ~/ 2) * (cap - half ~/ 2) ~/ (4 * half),
        );
        final skew = readSkew[r].sublist(l * 8, l * 8 + 8);
        final mid = (skew.reduce(min) + skew.reduce(max)) ~/ 2;
        sg.addAll([for (final k in skew) k - mid]);
      }
      rho.add(lane);
      sigma.add(sg);
    }
  }

  /// Largest lane read round trip in ps, or null for no cap.
  final int? roundTripCapPs;

  static const int _far = 1 << 30;
  final Map<(int, int), int> launchPs = {};
  final Map<(int, int, int), int> abovePs = {};

  /// DQ IDELAYE2 delay in ps of the last read of the rank.
  final Map<(int, int, int), int> pointPs = {};

  /// Read round trip per rank and lane, and bit skew per rank and DQ, in ps.
  final List<List<int>> rho = [];
  final List<List<int>> sigma = [];

  /// DQ with an eye that changes with the data, by rank, lane and bit.
  /// The other DQ have the plain eye of [cleanAt].
  final Map<(int, int, int), Ddr3BitEye> bitEye = {};

  /// Read beat [j] of DQ [bit] of [lane] from the burst [beats], with the
  /// DQ sample at offset [ps], for a DQ in [bitEye].
  int eyeBit(
    int rank,
    int lane,
    int bit,
    int ps,
    List<int> beats,
    int j,
    Random noise,
  ) {
    final e = bitEye[(rank, lane, bit)]!;
    int v(int b, int x) => beats[x] >> (8 * lane + b) & 1;
    final x = v(bit, j);
    final (m, pulse) = e.margin(ps, _half, p.readEyePs, beats, lane, bit, j);
    if (pulse && m <= 0) return v(bit, j - 1);
    if (m <= 0) return noise.nextInt(2);
    if (m < e.bandPs && noise.nextInt(2 * e.bandPs) >= e.bandPs + m) {
      return 1 - x;
    }
    return x;
  }

  int get _half => tCkPs ~/ 2;

  /// Whole beats a read moves at offset [ps]: the sample takes the beat
  /// ceil(ps / half tCK) after its nominal one.
  int beatsAt(int ps) => (ps + _half - 1) ~/ _half;

  /// The sample at offset [ps] is inside the eye.
  bool cleanAt(int ps) {
    final f = ps % _half;
    return (f - _half ~/ 2).abs() * 2 < p.readEyePs;
  }

  /// Offset of DQS of [lane] with [delayPs] of IDELAYE2.
  int dqsAt(int rank, int lane, int delayPs) =>
      rho[rank][lane] - p.dqsDqPs + delayPs;

  /// Offset of DQ [bit] of [lane] with [delayPs] of IDELAYE2.
  int dqAt(int rank, int lane, int bit, int delayPs) =>
      rho[rank][lane] + sigma[rank][lane * 8 + bit] + delayPs;

  @override
  int dqsLaunchPs(int rank, int lane) => launchPs[(rank, lane)] ?? _far;

  @override
  int dqAboveDqsPs(int rank, int lane, int bit) =>
      abovePs[(rank, lane, bit)] ?? _far;

  @override
  bool readOk(int rank, int lane, int bit) {
    final d = pointPs[(rank, lane, bit)];
    return d != null && cleanAt(dqAt(rank, lane, bit, d));
  }

  @override
  bool gateOpen(int rank, int lane) => true;

  /// A gate value for [lane]: the fine step with DQS nearest the middle of
  /// a beat, and the coarse beats that come with it.
  int gateFor(int rank, int lane, Ddr3PhyXilinxConfig phy) {
    const fs = Ddr3PhyXilinxConfig.fineSteps;
    var best = 0;
    var bestErr = 1 << 30;
    for (var f = 0; f < fs; f++) {
      final ps = dqsAt(rank, lane, f * phy.fineTaps * phy.tapPs);
      final e = (ps % _half - _half ~/ 2).abs();
      if (e < bestErr) {
        bestErr = e;
        best = f;
      }
    }
    final ps = dqsAt(rank, lane, best * phy.fineTaps * phy.tapPs);
    return fs * (beatsAt(ps) + 8 * phy.readSlack) + best;
  }

  /// IDELAYE2 taps that put DQ [bit] nearest the middle of a beat.
  int readTapFor(int rank, int lane, int bit, Ddr3PhyXilinxConfig phy) {
    var best = 0;
    var bestErr = 1 << 30;
    for (var t = 0; t < 32; t++) {
      final ps = dqAt(rank, lane, bit, t * phy.tapPs);
      final e = (ps % _half - _half ~/ 2).abs();
      if (e < bestErr) {
        bestErr = e;
        best = t;
      }
    }
    return best;
  }
}

class _Out {
  BigInt dq = BigInt.zero;

  /// Lanes the pads drive at this beat.
  int dqDrive = 0;
  int dqs = 0;
  int dqsDrive = 0;
  int dm = 0;

  /// Lanes the word of this beat drives.
  int dqWord = 0;
  int dqsWord = 0;
}

class _In {
  final List<int> dq;
  int dqs = 0;
  int drive = 0;
  int data = 0;

  _In(int lanes) : dq = List.filled(lanes, 0);
}

class _Rd {
  final int start;
  final int rank;
  final List<int> beats;

  _Rd(this.start, this.rank, this.beats);
}

class _Wr {
  final int due;
  final int rank;

  const _Wr(this.due, this.rank);
}

/// Models the primitives of a stand-in [Ddr3PhyXilinx] on [top], whose
/// `sim_*` ports are the PHY ports, and plays the pins into [device].
///
/// Timing: a 4:1 SDR OSERDESE2 puts D1 out 3 CK after the CLKDIV edge
/// that loads it, an 8:1 DDR one 4 CK after (UG471 Table 3-11). The DQ and
/// DQS OSERDESE2 pass T1 to TQ (DATA_RATE_TQ BUF), so a T1 value is on the
/// pads for the 8 beats of the cycle it is in. The bench takes the drive of
/// each word from `sim_dq_t_src` and `sim_dqs_t_src`, 2 cycles before its
/// pins. The pads drive in a cycle when that word or the next one drives,
/// and the bench checks T1 against that in each cycle. A write burst must
/// have its drive from the start of the cycle before the cycle of its
/// preamble. An ISERDESE2 word comes out 2 cycles after the cycle its beats
/// are on the pin. A delay load in a cycle is in
/// effect from the next cycle. IDELAYCTRL RDY rises 16 cycles after RST
/// falls.
///
/// Read data comes back on the pins after RL plus the round trip of the
/// lane from the pad model, with a one tCK preamble on DQS. Taps act
/// through the pad model at the time a burst passes the pins.
///
/// The bench checks the device rules, that the PHY and the device never
/// drive a lane at the same time, that write bursts have DQS with its
/// preamble, and that no delay line loads while a burst is in it.
class Ddr3XilinxPinBench implements Ddr3BenchView {
  final Logic clk;
  final Module top;
  final Ddr3DfiConfig cfg;
  final Ddr3PhyXilinxConfig phy;
  final Ddr3DeviceCore device;
  late final Ddr3XilinxPadModel pads;

  @override
  Ddr3RuleViolation? violation;

  @override
  final List<(int, Ddr3Cmd)> commands = [];

  @override
  int? resetReleaseSlot;

  @override
  int? ckeSlot;

  // Last cycle with IDELAYCTRL RST high.
  int? _rstLow;

  /// Test knob: IDELAYCTRL RDY never rises.
  bool rdyNever = false;

  /// HR only: per lane, the half tCK beats by which the DQS of the lane
  /// must come after the nominal beat to meet tDQSS at the DRAM, from a CK
  /// to DQS delay that differs per lane. A write burst at another beat
  /// writes random data on the lane. Empty means 0 on every lane.
  List<int> hrLaneBeats = const [];

  /// HR only: lanes that also write right one beat after their
  /// [hrLaneBeats] beat, a lane with margin for two write phases.
  Set<int> hrLaneWide = const {};

  /// Per lane, the DQ bits that give the write leveling result. The other
  /// bits read 0. Empty means all 8 bits on every lane.
  List<int> wlBits = const [];

  /// Mask of DQ pins whose OSERDESE2 loads its word one CK late, 2 beats
  /// after the other pins. This is a model of a CLKDIV with edges that are
  /// not on the edges of CLK. The drive and DM do not move.
  BigInt lateDq = BigInt.zero;

  // The last sample of the falling edge DQ words, with the aligned CLKDIV.
  (BigInt, BigInt, int)? _negWord;

  /// Cycles with an IDELAYE2 load, and with an ODELAYE2 load.
  int readLoads = 0;
  int writeLoads = 0;

  /// Time spent in this bench.
  final Stopwatch benchTime = Stopwatch();

  int? _lastReadRank;

  // With more than one rank the delay lines hold the taps of the rank of the
  // last burst. These are the taps each rank had on its last burst, by
  // (rank, lane, bit, sel).
  final Map<(int, int, int, Ddr3DlySel), int> _snap = {};
  final Map<(int, int), int> _offset = {};

  int _n = -1;
  int _proc = 0;
  final Random _noise = Random(17);

  final Map<int, List<int>> _cmd = {};
  final Map<int, _Out> _out = {};
  final Map<int, _In> _in = {};
  final List<_Rd> _rd = [];
  final List<_Wr> _wr = [];

  // Taps per element as (from beat, value).
  late final List<List<(int, int)>> _idq;
  late final List<List<(int, int)>> _idqs;
  late final List<List<(int, int)>> _odq;
  late final List<List<(int, int)>> _odm;
  late final List<List<(int, int)>> _odqs;

  // Beats where the delay lines of a lane changed.
  late final List<List<int>> _iChange;
  late final List<List<int>> _oChange;

  bool _resetN = false;
  bool _ckeStarted = false;
  late final List<bool> _cke;
  late final List<bool> _selfRefresh;

  bool _wlOn = false;
  int? _wlRank;
  late final List<List<(int, int)>> _wlResp;

  Ddr3XilinxPinBench(this.clk, this.top, this.cfg, this.phy, this.device) {
    List<List<(int, int)>> taps(int n) => [
      for (var i = 0; i < n; i++) [(-1 << 40, 0)],
    ];
    _idq = taps(cfg.dataWidth);
    _idqs = taps(cfg.lanes);
    _odq = taps(cfg.dataWidth);
    _odm = taps(cfg.lanes);
    _odqs = taps(cfg.lanes);
    _iChange = [for (var l = 0; l < cfg.lanes; l++) <int>[]];
    _oChange = [for (var l = 0; l < cfg.lanes; l++) <int>[]];
    _wlResp = [for (var l = 0; l < cfg.lanes; l++) <(int, int)>[]];
    _cke = List.filled(cfg.ranks, false);
    _selfRefresh = List.filled(cfg.ranks, false);
    clk.negedge.listen((_) {
      if (violation != null) return;
      try {
        benchTime.start();
        _onFall();
        benchTime.stop();
      } on Ddr3RuleViolation catch (v) {
        violation ??= v;
      }
    });
  }

  @override
  int get cycle => _n;

  @override
  int get slot => _proc;

  int get _tCk => phy.tCkPs;

  Never _err(int s, String what) => throw Ddr3RuleViolation('pins', s, what);

  LogicValue _v(String n) => top.output(n).value;

  BigInt _big(String n) {
    final v = _v(n);
    if (!v.isValid) _err(_proc, '$n X');
    return v.toBigInt();
  }

  int _bit(BigInt v, int i) => ((v >> i) & BigInt.one).toInt();

  static int _tapAt(List<(int, int)> l, int beat) {
    var v = 0;
    for (final (from, t) in l) {
      if (from <= beat) v = t;
    }
    return v;
  }

  @override
  int delay(int rank, int lane, int bit, Ddr3DlySel sel) {
    if (cfg.ranks > 1) return _snap[(rank, lane, bit, sel)] ?? 0;
    final at = 8 * (_n + 1);
    return switch (sel) {
      Ddr3DlySel.readDq => _tapAt(_idq[lane * 8 + bit], at),
      Ddr3DlySel.readDqs => _tapAt(_idqs[lane], at),
      Ddr3DlySel.writeDq when bit == ddr3DlyBitDm => _tapAt(_odm[lane], at),
      Ddr3DlySel.writeDq => _tapAt(_odq[lane * 8 + bit], at),
      Ddr3DlySel.writeDqs => _tapAt(_odqs[lane], at),
      _ => 0,
    };
  }

  void _onFall() {
    if (_n < 0 && !_v('sim_reset_n').isValid) return;
    _n++;
    final n = _n;
    if (n == 0) _proc = 4 * n + 7;
    _readPins(n);
    _driveIn(n);
    // With one rank the delay lines hold its taps between reads.
    final lr = _lastReadRank;
    if (lr != null && cfg.ranks == 1) {
      for (var p = 0; p < cfg.dataWidth; p++) {
        pads.pointPs[(lr, p ~/ 8, p % 8)] =
            _tapAt(_idq[p], 8 * (n + 1)) * phy.tapPs;
      }
    }
    while (_proc <= 4 * n + 2) {
      _slot(_proc);
      _proc++;
    }
    // Old beats are no longer read.
    _out.removeWhere((b, _) => b < 8 * (n - 8));
    _in.removeWhere((b, _) => b < 8 * (n - 8));
    if (n % 64 == 0) _prune(8 * (n - 16));
  }

  void _readPins(int n) {
    final c = cfg;
    // Command group: D1 of the word goes out in slot 4(n+1)+3.
    final names = [
      ('sim_reset_n', 1),
      ('sim_cke', c.ranks),
      ('sim_cs_n', c.ranks),
      ('sim_odt', c.ranks),
      ('sim_ras_n', 1),
      ('sim_cas_n', 1),
      ('sim_we_n', 1),
      ('sim_ba', c.bankWidth),
      ('sim_addr', c.addressWidth),
    ];
    final words = [for (final (nm, _) in names) _big(nm)];
    for (var s = 0; s < 4; s++) {
      final pins = <int>[];
      for (var g = 0; g < names.length; g++) {
        var v = 0;
        for (var i = 0; i < names[g].$2; i++) {
          v |= _bit(words[g], i * 4 + s) << i;
        }
        pins.add(v);
      }
      _cmd[4 * n + 7 + s] = pins;
    }

    // Data: beat j of the word goes out at beat 8(n+2)+j. With the aligned
    // CLKDIV, DQ, DM and the DQ drive go through one more register, 1.25
    // tCK after the controller clock, and the OSERDESE2 loads them 1 tCK
    // after an aligned CLKDIV at 22.5 degrees would: 2 beats later.
    // The DQ, DM and DQ T1 flops then take their word on the falling edge,
    // so at a sample they hold the word that a rising edge flop takes at
    // the next one. The bench uses them one sample late.
    final ds = phy.alignedDqClkDiv ? 2 : 0;
    final all = (1 << c.lanes) - 1;
    var dq = _big('sim_dq_d');
    var dm = _big('sim_dm_d');
    var dqT = _big('sim_dq_t').toInt();
    if (phy.alignedDqClkDiv) {
      final now = (dq, dm, dqT);
      (dq, dm, dqT) = _negWord ?? (BigInt.zero, BigInt.zero, all);
      _negWord = now;
    }
    final dqs = _big('sim_dqs_d');
    final dqsT = _big('sim_dqs_t').toInt();
    for (var j = 0; j < 8; j++) {
      final oq = _out[8 * n + j + ds];
      final os = _out[8 * n + j];
      if ((oq?.dqDrive ?? 0) != ~dqT & all ||
          (os?.dqsDrive ?? 0) != ~dqsT & all) {
        _err(4 * n, 'T1 is not the drive of the words on the pads');
      }
    }
    final dqTSrc = _big('sim_dq_t_src').toInt();
    final dqsTSrc = _big('sim_dqs_t_src').toInt();
    for (var j = 0; j < 8; j++) {
      var v = BigInt.zero;
      for (var p = 0; p < c.dataWidth; p++) {
        if (_bit(dq, p * 8 + j) == 1) v |= BigInt.one << p;
      }
      var vs = 0;
      var vm = 0;
      for (var l = 0; l < c.lanes; l++) {
        vs |= _bit(dqs, l * 8 + j) << l;
        vm |= _bit(dm, l * 8 + j) << l;
      }
      final os = _out.putIfAbsent(8 * (n + 2) + j, _Out.new)
        ..dqsWord = ~dqsTSrc & all
        ..dqs = vs;
      final oq = _out.putIfAbsent(8 * (n + 2) + j + ds, _Out.new)
        ..dqWord = ~dqTSrc & all
        ..dq = (_out[8 * (n + 2) + j + ds]!.dq & lateDq) | (v & ~lateDq)
        ..dm = vm;
      if (lateDq != BigInt.zero) {
        final late = _out.putIfAbsent(8 * (n + 2) + j + ds + 2, _Out.new);
        late.dq = (late.dq & ~lateDq) | (v & lateDq);
      }
      // The pads of a cycle drive for its word and for the next one.
      final curS = _out.putIfAbsent(8 * (n + 1) + j, _Out.new);
      curS.dqsDrive = os.dqsWord | curS.dqsWord;
      final curQ = _out.putIfAbsent(8 * (n + 1) + j + ds, _Out.new);
      curQ.dqDrive = oq.dqWord | curQ.dqWord;
    }

    // Delay loads in this cycle take effect at beat 8(n+1).
    final at = 8 * (n + 1);
    void load(
      List<List<(int, int)>> taps,
      BigInt cnt,
      int i,
      int lane,
      List<List<int>> change,
    ) {
      final v = ((cnt >> (5 * i)) & BigInt.from(31)).toInt();
      if (_tapAt(taps[i], at) != v) {
        taps[i].add((at, v));
        change[lane].add(at);
      }
    }

    if (_big('sim_idelay_ld') == BigInt.one) {
      readLoads++;
      final cDq = _big('sim_idelay_dq_cnt');
      final cDqs = _big('sim_idelay_dqs_cnt');
      for (var p = 0; p < c.dataWidth; p++) {
        load(_idq, cDq, p, p ~/ 8, _iChange);
      }
      for (var l = 0; l < c.lanes; l++) {
        load(_idqs, cDqs, l, l, _iChange);
      }
    }
    if (phy.hasOdelay) {
      final ld = _big('sim_odelay_ld').toInt();
      if (ld != 0) writeLoads++;
      final cDq = _big('sim_odelay_dq_cnt');
      final cDm = _big('sim_odelay_dm_cnt');
      final cDqs = _big('sim_odelay_dqs_cnt');
      for (var l = 0; l < c.lanes; l++) {
        if (ld >> l & 1 == 0) continue;
        for (var b = 0; b < 8; b++) {
          load(_odq, cDq, l * 8 + b, l, _oChange);
        }
        load(_odm, cDm, l, l, _oChange);
        load(_odqs, cDqs, l, l, _oChange);
      }
    }
  }

  /// Drives the ISERDESE2 words of cycle [n]: the pins of cycle n - 2.
  void _driveIn(int n) {
    final c = cfg;
    final m = n - 2;
    for (final r in _rd.toList()) {
      // Earliest sample a burst can reach: its nominal beat less one beat
      // and the preamble.
      final bases = [
        for (var l = 0; l < c.lanes; l++)
          2 * r.start + pads.rho[r.rank][l] ~/ (phy.tCkPs ~/ 2),
      ];
      final first = bases.reduce(min) - 4;
      if (first >= 8 * (m + 1)) continue;
      _rd.remove(r);
      _place(r, bases);
    }
    var dq = BigInt.zero;
    var dqs = BigInt.zero;
    for (var j = 0; j < 8; j++) {
      final x = 8 * m + j;
      final i = _in[x];
      final o = _out[x];
      if (i != null && o != null && (i.drive & (o.dqDrive | o.dqsDrive)) != 0) {
        _err(x ~/ 2, 'PHY and device drive a lane at beat $x');
      }
      for (var l = 0; l < c.lanes; l++) {
        var byte = i?.dq[l] ?? 0;
        var s = i == null ? 0 : i.dqs >> l & 1;
        if ((i == null || i.drive >> l & 1 == 0) && _wlResp[l].isNotEmpty) {
          var bit = 0;
          for (final (from, b) in _wlResp[l]) {
            if (from <= x) bit = b;
          }
          byte = bit == 1 ? (l < wlBits.length ? wlBits[l] : 0xFF) : 0;
          s = 0;
        }
        for (var b = 0; b < 8; b++) {
          if (byte >> b & 1 == 1) dq |= BigInt.one << ((l * 8 + b) * 8 + j);
        }
        if (s == 1) dqs |= BigInt.one << (l * 8 + j);
      }
    }
    top
        .input('sim_dq_q')
        .srcConnection!
        .put(LogicValue.ofBigInt(dq, c.dataWidth * 8));
    top
        .input('sim_dqs_q')
        .srcConnection!
        .put(LogicValue.ofBigInt(dqs, c.lanes * 8));
    if (_v('sim_idelay_rst') == LogicValue.one) _rstLow = n;
    final rst = _rstLow;
    final rdy = !rdyNever && rst != null && n - rst >= 16;
    top.input('sim_idelay_rdy').srcConnection!.put(rdy ? 1 : 0);
  }

  /// Puts read burst [r] on the pins, through the taps at its first beat.
  /// [pins] holds the first beat of each lane on the pins.
  void _place(_Rd r, List<int> pins) {
    final c = cfg;
    final at = pins.reduce(min);
    final nominal = 2 * r.start;
    _lastReadRank = r.rank;
    for (var l = 0; l < c.lanes; l++) {
      for (final x in _iChange[l]) {
        if (x > pins[l] - 2 && x < pins[l] + 8 + phy.lineBeats) {
          _err(x ~/ 2, 'IDELAYE2 load at beat $x in a read burst of lane $l');
        }
      }
      for (var b = 0; b < 8; b++) {
        final tap = _tapAt(_idq[l * 8 + b], at);
        pads.pointPs[(r.rank, l, b)] = tap * phy.tapPs;
        _snap[(r.rank, l, b, Ddr3DlySel.readDq)] = tap;
      }
      _snap[(r.rank, l, ddr3DlyBitDqs, Ddr3DlySel.readDqs)] = _tapAt(
        _idqs[l],
        at,
      );
      // The device drives the lane on the pins from its preamble to its
      // postamble.
      for (var j = -2; j <= 8; j++) {
        _in.putIfAbsent(pins[l] + j, () => _In(c.lanes)).drive |= 1 << l;
      }
      // DQS through its IDELAYE2.
      final dqsPs = pads.dqsAt(r.rank, l, _tapAt(_idqs[l], at) * phy.tapPs);
      final dqsOk = pads.cleanAt(dqsPs);
      final kd = pads.beatsAt(dqsPs);
      for (var j = -2; j < 8; j++) {
        final i = _in.putIfAbsent(nominal + kd + j, () => _In(c.lanes));
        final v = dqsOk ? (j >= 0 && j.isEven ? 1 : 0) : _noise.nextInt(2);
        i.dqs = (i.dqs & ~(1 << l)) | v << l;
      }
      // DQ through the IDELAYE2 of each bit.
      for (var b = 0; b < 8; b++) {
        final ps = pads.dqAt(r.rank, l, b, pads.pointPs[(r.rank, l, b)]!);
        final ok = pads.cleanAt(ps);
        final kb = pads.beatsAt(ps);
        final shaped = pads.bitEye.containsKey((r.rank, l, b));
        final bad = pads.badReadLanes.contains(l);
        for (var j = 0; j < 8; j++) {
          final i = _in.putIfAbsent(nominal + kb + j, () => _In(c.lanes));
          final v = bad
              ? _noise.nextInt(2)
              : shaped
              ? pads.eyeBit(r.rank, l, b, ps, r.beats, j, _noise)
              : ok
              ? r.beats[j] >> (8 * l + b) & 1
              : _noise.nextInt(2);
          i.dq[l] = (i.dq[l] & ~(1 << b)) | v << b;
        }
      }
    }
  }

  void _slot(int s) {
    final c = cfg;
    while (_wr.isNotEmpty && _wr.first.due + 4 <= s) {
      _flush(_wr.removeAt(0));
    }
    final pins = _cmd.remove(s);
    if (pins == null) _err(s, 'no pins for slot $s');
    final rn = pins[0] == 1;
    if (rn != _resetN) {
      if (rn) {
        device.resetRelease(s);
        resetReleaseSlot = s;
      } else {
        device.resetAssert(s);
        _ckeStarted = false;
        _cke.fillRange(0, _cke.length, false);
      }
      _resetN = rn;
    }
    final cke = pins[1];
    final cs = pins[2];
    final odt = pins[3];
    final p = Ddr3Pins(
      pins[4] == 1,
      pins[5] == 1,
      pins[6] == 1,
      pins[7],
      pins[8],
    );
    final all = (1 << c.ranks) - 1;
    for (var r = 0; r < c.ranks; r++) {
      device.odt(s, (odt >> r) & 1 == 1, rank: r);
    }
    if (!_ckeStarted && cke != 0) {
      if (cke != all) _err(s, 'CKE ranks rise apart');
      device.ckeHigh(s);
      ckeSlot = s;
      _cke.fillRange(0, _cke.length, true);
      _ckeStarted = true;
    }
    for (var r = 0; r < c.ranks; r++) {
      final high = (cke >> r) & 1 == 1;
      final selected = (cs >> r) & 1 == 0;
      final mine = r.isOdd && device.mirrorOddRanks ? p.mirrored() : p;
      final cmd = selected ? mine.decode(r) : Ddr3Cmd.nop(rank: r);
      if (!_ckeStarted) {
        if (selected && _resetN) _command(s, cmd);
        continue;
      }
      if (high == _cke[r]) {
        if (high) _command(s, cmd);
        continue;
      }
      _cke[r] = high;
      if (!high) {
        final sr = cmd.op == Ddr3Op.ref;
        _selfRefresh[r] = sr;
        _command(s, sr ? Ddr3Cmd.sre(rank: r) : Ddr3Cmd.pde(rank: r));
      } else {
        final sr = _selfRefresh[r];
        _selfRefresh[r] = false;
        _command(s, sr ? Ddr3Cmd.srx(rank: r) : Ddr3Cmd.pdx(rank: r));
      }
    }
    _level(s);
  }

  void _command(int s, Ddr3Cmd cmd) {
    device.command(s, cmd);
    if (cmd.op != Ddr3Op.nop && cmd.op != Ddr3Op.des) commands.add((s, cmd));
    if (cmd.isWrite) {
      _wr.add(_Wr(s + device.writeLatency(rank: cmd.rank), cmd.rank));
    }
    while (device.readData.isNotEmpty) {
      final b = device.readData.removeFirst();
      _rd.add(_Rd(b.cycle, b.rank, b.beats));
    }
  }

  void _level(int s) {
    final c = cfg;
    final ranks = [
      for (var r = 0; r < c.ranks; r++)
        if (device.modeRegister(1, rank: r) & 0x80 != 0) r,
    ];
    if (s % 4 == 0) {
      final o = _out[2 * s];
      final driven = o != null && o.dqsDrive != 0;
      if (driven != _wlOn && (ranks.isNotEmpty || _wlOn)) {
        _wlOn = driven;
        if (driven) {
          if (ranks.length != 1) _err(s, 'leveling ranks $ranks');
          _wlRank = ranks.single;
          device.wlDqs(s, true, rank: _wlRank!);
        } else {
          for (var r = 0; r < c.ranks; r++) {
            device.wlDqs(s, false, rank: r);
          }
          for (final l in _wlResp) {
            l.clear();
          }
        }
      }
    }
    if (!_wlOn) return;
    for (final b in [2 * s, 2 * s + 1]) {
      final o = _out[b];
      final prev = _out[b - 1];
      if (o == null || prev == null) continue;
      for (var l = 0; l < c.lanes; l++) {
        if (o.dqs >> l & 1 == 0 || prev.dqs >> l & 1 == 1) continue;
        final d = (b.isEven ? _tCk ~/ 2 : 0) + _tapAt(_odqs[l], b) * phy.tapPs;
        final w = device.writeLevelSample(s, l, d, rank: _wlRank!);
        _wlResp[l].add((2 * w.cycle, w.bit));
      }
    }
  }

  void _flush(_Wr w) {
    final c = cfg;
    final nominal = 2 * w.due + 1;
    final beats = List.filled(8, 0);
    final masks = List.filled(8, 0);
    final bad = <int>{};
    for (var l = 0; l < c.lanes; l++) {
      int dqsAt(int x) => (_out[x]?.dqs ?? 0) >> l & 1;
      bool dqsOn(int x) => ((_out[x]?.dqsDrive ?? 0) >> l & 1) == 1;
      bool dqOn(int x) => ((_out[x]?.dqDrive ?? 0) >> l & 1) == 1;
      bool burstAt(int b) {
        for (var j = 0; j < 8; j++) {
          final x = b - 1 + j;
          if (!dqsOn(x) || !dqOn(x) || dqsAt(x) != (j & 1)) return false;
        }
        return dqsOn(b + 7) && dqsAt(b + 7) == 0;
      }

      // A burst with a preamble shows its lane offset. A burst right after
      // another has none, and goes where the last preamble showed.
      int? found;
      for (final d in [0, 1, -1, 2, -2, 3, -3, 4, -4, 5, 6, 7]) {
        final b = nominal + d;
        if (dqsOn(b - 2) && dqsAt(b - 2) == 0 && burstAt(b)) {
          found = b;
          _offset[(w.rank, l)] = d;
          break;
        }
      }
      final last = _offset[(w.rank, l)];
      if (found == null && last != null && burstAt(nominal + last)) {
        found = nominal + last;
      }
      if (found == null) {
        bad.add(l);
        pads.launchPs[(w.rank, l)] = 1 << 20;
        continue;
      }
      final b = found;
      // A burst right after another has DQS high where a preamble is low.
      if (dqsOn(b - 2) && dqsAt(b - 2) == 1) {
        pads.streamed.add(l);
      } else {
        pads.streamed.remove(l);
      }
      // DQS drives from the cycle before the cycle of its preamble, and DQ
      // from the cycle before the cycle of its first beat. The DQ words of
      // the aligned CLKDIV start 2 beats later.
      final ds = phy.alignedDqClkDiv ? 2 : 0;
      final dqFrom = (b - 1 - ds) ~/ 8 * 8 - 8 + ds;
      for (var x = (b - 2) ~/ 8 * 8 - 8; x < b - 1; x++) {
        if (!dqsOn(x) || (x >= dqFrom && !dqOn(x))) {
          _err(x ~/ 2, 'lane $l does not drive at beat $x, before its burst');
        }
      }
      for (var j = 0; j < 8; j++) {
        final o = _out[b - 1 + j]!;
        final byte = ((o.dq >> (8 * l)) & BigInt.from(0xFF)).toInt();
        beats[j] |= byte << (8 * l);
        masks[j] |= (o.dm >> l & 1) << l;
      }
      if (!phy.hasOdelay) {
        final want = l < hrLaneBeats.length ? hrLaneBeats[l] : 0;
        final ok =
            b == nominal + want ||
            (hrLaneWide.contains(l) && b == nominal + want + 1);
        if (!ok) bad.add(l);
        continue;
      }
      for (final x in _oChange[l]) {
        if (x > b - 2 && x <= b + 8 + phy.lineBeats) {
          _err(x ~/ 2, 'ODELAYE2 load at beat $x in a write burst of lane $l');
        }
      }
      final dqsTap = _tapAt(_odqs[l], b);
      // The ODELAYE2 delays the data, not the tristate: each delayed beat
      // must end before the drive does.
      void held(int x, int tap, bool Function(int) on, String what) {
        var off = x;
        while (on(off)) {
          off++;
        }
        if ((x + 1) * (_tCk ~/ 2) + tap * phy.tapPs > off * (_tCk ~/ 2)) {
          _err(x ~/ 2, '$what beat $x of lane $l ends after its drive');
        }
      }

      for (var x = b - 2; x <= b + 7; x++) {
        held(x, dqsTap, dqsOn, 'DQS');
      }
      for (var j = 0; j < 8; j++) {
        for (var bit = 0; bit < 8; bit++) {
          held(b - 1 + j, _tapAt(_odq[l * 8 + bit], b), dqOn, 'DQ');
        }
      }
      _snap[(w.rank, l, ddr3DlyBitDqs, Ddr3DlySel.writeDqs)] = dqsTap;
      for (var bit = 0; bit < 8; bit++) {
        _snap[(w.rank, l, bit, Ddr3DlySel.writeDq)] = _tapAt(
          _odq[l * 8 + bit],
          b,
        );
      }
      _snap[(w.rank, l, ddr3DlyBitDm, Ddr3DlySel.writeDq)] = _tapAt(_odm[l], b);
      pads.launchPs[(w.rank, l)] =
          (b - nominal) * (_tCk ~/ 2) + dqsTap * phy.tapPs;
      for (var bit = 0; bit < 8; bit++) {
        pads.abovePs[(w.rank, l, bit)] =
            _tCk ~/ 4 + (_tapAt(_odq[l * 8 + bit], b) - dqsTap) * phy.tapPs;
      }
      pads.abovePs[(w.rank, l, ddr3DlyBitDm)] =
          _tCk ~/ 4 + (_tapAt(_odm[l], b) - dqsTap) * phy.tapPs;
    }
    var (out, m) = pads.write(w.rank, beats, masks);
    if (bad.isNotEmpty) {
      out = [
        for (final x in out)
          bad.fold(
            x,
            (v, l) => (v & ~(0xFF << (8 * l))) | _noise.nextInt(256) << (8 * l),
          ),
      ];
    }
    device.writeData(w.due, out, m);
  }

  /// Drops tap history before [beat], keeping the value in effect there.
  void _prune(int beat) {
    for (final group in [_idq, _idqs, _odq, _odm, _odqs]) {
      for (final l in group) {
        var keep = 0;
        while (keep + 1 < l.length && l[keep + 1].$1 <= beat) {
          keep++;
        }
        if (keep > 0) l.removeRange(0, keep);
      }
    }
    for (final group in [_iChange, _oChange]) {
      for (final l in group) {
        l.removeWhere((x) => x < beat);
      }
    }
  }

  @override
  void finish() {
    if (violation != null) return;
    try {
      device.finish(_proc);
      if (_wr.isNotEmpty) _err(_proc, 'write data owed at finish');
    } on Ddr3RuleViolation catch (v) {
      violation ??= v;
    }
  }
}
