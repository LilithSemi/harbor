/// Primitive and pad stand-in for [Ddr3PhyEcp5] with `standIn` set: the
/// gearbox, the output cells, DQSBUFM, DELAYF, IDDRX2DQA and DDRDLLA, with
/// the pads between them and [Ddr3DeviceCore].
library;

import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:rohd/rohd.dart';

import 'ddr3_device_core.dart';
import 'ddr3_dfi_bench.dart';
import 'ddr3_pad_model.dart';

/// [Ddr3PadModel] for DQS capture.
///
/// Lane l has a round trip [rtPs] from a command at the pins to its first
/// DQS edge at the pins, past RL, and a DQSR90 insertion [insPs]: DQSR90
/// samples beat k of the lane at k half tCK plus a quarter tCK plus
/// [insPs] after the first DQS edge. DQ bit b reaches DELAYF [sigma] after
/// DQS, with DELAYF adding 25 ps a step. The sample takes the beat it falls
/// in, so a delay past a beat edge moves the data by whole beats. The bit
/// is good when the sample is within half of [Ddr3PadParams.readEyePs] of
/// the middle of its beat, else the sample is random.
class Ddr3Ecp5PadModel extends Ddr3PadModel {
  /// Round trip and DQSR90 insertion per lane, bit offset per DQ, in ps.
  final List<int> rtPs = [];
  final List<int> insPs = [];
  final List<int> sigma = [];

  /// DELAYF delay in ps of each DQ at the last read.
  final Map<(int, int, int), int> pointPs = {};

  Ddr3Ecp5PadModel(
    super.cfg, {
    required super.tCkPs,
    super.p,
    int seed = 1,
    int rtLoPs = 300,
    int rtHiPs = 2200,
    int insLoPs = 300,
    int insHiPs = 900,
    double? rtTck,
  }) : super(seed: seed) {
    final rng = Random(seed * 131 + 17);
    for (var l = 0; l < cfg.lanes; l++) {
      rtPs.add(
        rtTck != null
            ? (rtTck * tCkPs).round()
            : rtLoPs + rng.nextInt(rtHiPs - rtLoPs + 1),
      );
      insPs.add(insLoPs + rng.nextInt(insHiPs - insLoPs + 1));
      final skew = readSkew[0].sublist(l * 8, l * 8 + 8);
      final mid = (skew.reduce(min) + skew.reduce(max)) ~/ 2;
      sigma.addAll([for (final k in skew) k - mid + p.dqsDqPs]);
    }
  }

  int get ui => tCkPs ~/ 2;

  /// Sample offset into beat k of [bit] with [delayPs] of DELAYF.
  int offsetPs(int lane, int bit, int delayPs) =>
      tCkPs ~/ 4 + insPs[lane] - sigma[lane * 8 + bit] - delayPs;

  /// Whole beats the sample moves: floor of the offset over a beat.
  int shiftAt(int ps) => ps >= 0 ? ps ~/ ui : -((-ps + ui - 1) ~/ ui);

  bool cleanAt(int ps) {
    final f = ps - shiftAt(ps) * ui;
    return (f - ui ~/ 2).abs() * 2 < p.readEyePs;
  }

  @override
  bool readOk(int rank, int lane, int bit) {
    final d = pointPs[(rank, lane, bit)];
    if (d == null) return false;
    final o = offsetPs(lane, bit, d);
    return shiftAt(o) == 0 && cleanAt(o);
  }

  @override
  bool gateOpen(int rank, int lane) => true;

  @override
  int dqsLaunchPs(int rank, int lane) => 0;

  @override
  int dqAboveDqsPs(int rank, int lane, int bit) => tCkPs ~/ 4;
}

class _Out {
  BigInt dq = BigInt.zero;
  int dqDrive = 0;
  int dqs = 0;
  int dqsDrive = 0;
  int dm = 0;
}

class _Rd {
  final int start;
  final List<int> beats;
  final List<bool> done;

  _Rd(this.start, this.beats, int lanes) : done = List.filled(lanes, false);
}

/// Internal READ pulse of a lane, open from [open] to [close] in ps.
class _Pulse {
  final int open;
  int? close;

  _Pulse(this.open);
}

class _Group {
  final int cycle;
  final int half;
  final int lane;
  final List<List<int>> bits;

  const _Group(this.cycle, this.half, this.lane, this.bits);
}

/// Models the primitives of a stand-in [Ddr3PhyEcp5] on [top], whose
/// `sim_*` ports are the PHY ports, and plays the pins into [device].
///
/// Timing: a controller word of cycle n is on the pins from slot
/// 4 n + [Ddr3PhyEcp5.outSlots] + [phase], with [phase] from 0 to
/// [Ddr3PhyEcp5.outSpread] for the gearbox start, and DQ, DM and DQS
/// [dqCellLate] slots after that. READ reaches the DQSBUFM on the
/// same slots, and the internal READ pulse of the lane follows READ 5.5
/// tCK later plus READCLKSEL quarter tCK (TN-02035 Table 6.3, 6.2.4). A
/// burst is gated right when a pulse is open at its first DQS edge and
/// opened in its 1 tCK preamble, at least 0.1 tCK after its start and 0.05
/// tCK before that edge, or when the same pulse gated the burst right
/// before it with no gap. A burst gated right gives its groups with
/// DATAVALID and raises BURSTDET after the last DQS edge, until READ rises
/// again. Else it gives nothing. A group shows on IDDRX2DQA
/// [Ddr3PhyEcp5.iddrSlots] plus [readLate] after its last DQS edge, at the
/// next SCLK edge, and on the controller side [Ddr3PhyEcp5.inSlots] later.
/// DELAYF steps on a falling MOVE and loads 0 with LOADN low. DDRDLLA locks
/// 32 cycles after its reset falls, the PLL is locked from the start.
///
/// The bench checks the device rules, that the PHY and the device never
/// drive a lane at the same time, write DQS with its preamble, READCLKSEL
/// changes only inside PAUSE, UDDCNTLN low only inside PAUSE with no burst
/// on the pins, no DELAYF step while a burst passes it, and the ECLK stop
/// while the CLKDIVF reset falls.
class Ddr3Ecp5PinBench implements Ddr3BenchView {
  final Logic clk;
  final Module top;
  final Ddr3DfiConfig cfg;
  final Ddr3PhyEcp5Config phy;
  final Ddr3DeviceCore device;
  late final Ddr3Ecp5PadModel pads;

  /// Gearbox start offset in slots, 0 to [Ddr3PhyEcp5.outSpread].
  int phase = 0;

  /// Slots the DQ, DM and DQS cells take past the command cells.
  int dqCellLate = 0;

  /// Slots a read group comes later than the PHY assumes.
  int readLate = 0;

  /// Test knobs: DDRDLLA never locks, and the PLL never locks.
  bool lockNever = false;
  bool pllNever = false;

  @override
  Ddr3RuleViolation? violation;

  @override
  final List<(int, Ddr3Cmd)> commands = [];

  @override
  int? resetReleaseSlot;

  @override
  int? ckeSlot;

  /// READ pulses placed in a preamble and misplaced, and DLL updates.
  int gateHits = 0;
  int gateMisses = 0;
  int updates = 0;

  int _n = -1;
  int _proc = 0;
  final Random _noise = Random(17);

  final Map<int, List<int>> _cmd = {};
  final Map<int, _Out> _out = {};
  final List<_Rd> _rd = [];
  final List<int> _wr = [];
  final List<_Group> _groups = [];

  late final List<int> _tap;
  late final List<List<(int, int)>> _tapAt;
  late final List<int> _prevMove;
  late final List<List<_Pulse>> _pulses;
  late final List<_Pulse?> _lastPulse;
  late final List<int> _lastEnd;
  late final List<List<(int, int)>> _burstAt;
  late final List<int> _prevRead;
  final List<(int, int)> _devDrive = [];
  final List<int> _pause = [];
  int? _selChange;
  int _prevSel = 0;
  int _dllRstLow = -1;
  bool _prevDdrReset = true;
  final List<(int, int)> _busy = [];

  bool _resetN = false;
  bool _ckeStarted = false;
  bool _cke = false;
  bool _selfRefresh = false;

  Ddr3Ecp5PinBench(this.clk, this.top, this.cfg, this.phy, this.device) {
    _tap = List.filled(cfg.dataWidth, 0);
    _tapAt = [
      for (var i = 0; i < cfg.dataWidth; i++) [(-1 << 40, 0)],
    ];
    _prevMove = List.filled(cfg.dataWidth, 0);
    _pulses = [for (var l = 0; l < cfg.lanes; l++) <_Pulse>[]];
    _lastPulse = List.filled(cfg.lanes, null);
    _lastEnd = List.filled(cfg.lanes, 0);
    _burstAt = [
      for (var l = 0; l < cfg.lanes; l++) [(-1 << 40, 0)],
    ];
    _prevRead = List.filled(cfg.lanes, 0);
    clk.negedge.listen((_) {
      if (violation != null) return;
      try {
        _onFall();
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
  int get _g => Ddr3PhyEcp5.outSlots + phase;

  Never _err(int s, String what) => throw Ddr3RuleViolation('pins', s, what);

  LogicValue _v(String n) => top.output(n).value;

  BigInt _big(String n) {
    final v = _v(n);
    if (!v.isValid) _err(_proc, '$n X');
    return v.toBigInt();
  }

  int _int(String n) => _big(n).toInt();

  int _bit(BigInt v, int i) => ((v >> i) & BigInt.one).toInt();

  static int _at(List<(int, int)> l, int t) {
    var v = 0;
    for (final (from, x) in l) {
      if (from <= t) v = x;
    }
    return v;
  }

  @override
  int delay(int rank, int lane, int bit, Ddr3DlySel sel) {
    assert(rank == 0, 'the ECP5 bench has one rank');
    return sel == Ddr3DlySel.readDq && bit < 8 ? _tap[lane * 8 + bit] : 0;
  }

  void _onFall() {
    if (_n < 0 && !_v('sim_reset_n').isValid) return;
    _n++;
    final n = _n;
    if (n == 0) _proc = 4 * n + _g;
    _control(n);
    _readPins(n);
    for (var p = 0; p < cfg.dataWidth; p++) {
      pads.pointPs[(0, p ~/ 8, p % 8)] = _tap[p] * Ddr3PhyEcp5Config.delayfPs;
    }
    while (_proc <= 4 * n + _g + 3) {
      _slot(_proc);
      _proc++;
    }
    _placeReads(n);
    _driveIn(n);
    _checkDrive(n);
    _out.removeWhere((b, _) => b < 8 * (n - 16));
  }

  /// DDRDLLA, init steps, PAUSE, READCLKSEL, UDDCNTLN and DELAYF.
  void _control(int n) {
    final dllRst = _int('sim_dll_rst') == 1;
    if (dllRst) {
      _dllRstLow = -1;
    } else if (_dllRstLow < 0) {
      _dllRstLow = n;
    }
    final lock = !lockNever && _dllRstLow >= 0 && n - _dllRstLow >= 32;
    top.input('sim_dll_lock').srcConnection!.put(lock ? 1 : 0);
    top.input('sim_pll_locked').srcConnection!.put(pllNever ? 0 : 1);

    final ddrReset = _int('sim_ddr_reset') == 1;
    if (_prevDdrReset && !ddrReset && _int('sim_stop') != 1) {
      _err(4 * n, 'CLKDIVF reset falls with ECLK running');
    }
    _prevDdrReset = ddrReset;

    final pause = _int('sim_pause');
    _pause.add(pause);
    final sel = _int('sim_readclksel');
    if (_selChange != null && pause != 1) {
      _err(4 * n, 'PAUSE falls one cycle after a READCLKSEL change');
    }
    _selChange = null;
    // The PAUSE rule holds after a reset (TN-02035 6.2.4): a change with
    // the DQSBUFM in reset is free.
    if (n > 0 && sel != _prevSel && !ddrReset) {
      if (pause != 1 || _pause[n - 1] != 1) {
        _err(4 * n, 'READCLKSEL changes outside PAUSE');
      }
      _selChange = n;
    }
    _prevSel = sel;

    if (_int('sim_uddcntln') == 0) {
      if (pause != 1 || _pause[n - 1] != 1) {
        _err(4 * n, 'UDDCNTLN low outside PAUSE');
      }
      for (final (a, b) in _busy) {
        if (a < 4 * n + 4 && b > 4 * n) {
          _err(4 * n, 'UDDCNTLN low with a burst on the pins');
        }
      }
      if (_n > 0 && _pause[n - 1] == 1) updates++;
    }
    _busy.removeWhere((e) => e.$2 < 4 * n - 64);

    // DELAYF: a step on each falling MOVE, in effect from this cycle.
    final loadn = _int('sim_delayf_loadn');
    final move = _big('sim_delayf_move');
    final dir = _big('sim_delayf_dir');
    for (var p = 0; p < cfg.dataWidth; p++) {
      final m = _bit(move, p);
      var t = _tap[p];
      if (loadn == 0) {
        t = 0;
      } else if (_prevMove[p] == 1 && m == 0) {
        t = _bit(dir, p) == 1 ? max(0, t - 1) : min(127, t + 1);
      }
      _prevMove[p] = m;
      if (t != _tap[p]) {
        _tap[p] = t;
        _tapAt[p].add((4 * n, t));
      }
    }
  }

  void _readPins(int n) {
    final c = cfg;
    final names = [
      ('sim_reset_n', 1),
      ('sim_cke', 1),
      ('sim_cs_n', 1),
      ('sim_odt', 1),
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
      _cmd[4 * n + _g + s] = pins;
    }

    final dq = _big('sim_dq_d');
    final dqs = _big('sim_dqs_d');
    final dm = _big('sim_dm_d');
    final dqT = _int('sim_dq_t');
    final dqsT = _int('sim_dqs_t');
    final remap = phy.dmRemapping;
    for (var j = 0; j < 8; j++) {
      final o = _Out();
      for (var l = 0; l < c.lanes; l++) {
        final k = j >> 1;
        if (dqT >> (4 * l + k) & 1 == 0) o.dqDrive |= 1 << l;
        if (dqsT >> (4 * l + k) & 1 == 0) o.dqsDrive |= 1 << l;
        o.dqs |= _bit(dqs, l * 8 + j) << l;
        // DM pad l carries the mask of lane remap[l].
        o.dm |= _bit(dm, l * 8 + j) << (remap?[l] ?? l);
      }
      var v = BigInt.zero;
      for (var p = 0; p < c.dataWidth; p++) {
        if (_bit(dq, p * 8 + j) == 1) v |= BigInt.one << p;
      }
      o.dq = v;
      _out[2 * (4 * n + _g + dqCellLate) + j] = o;
    }

    // The internal READ pulse follows READ 5.5 tCK plus READCLKSEL quarter
    // tCK later. BURSTDET falls when READ rises.
    final read = _int('sim_read');
    final sel = _int('sim_readclksel');
    for (var l = 0; l < c.lanes; l++) {
      for (var k = 0; k < 4; k++) {
        final r = read >> (4 * l + k) & 1;
        final t = (4 * n + k + _g) * _tCk;
        final shift = 11 * _tCk ~/ 2 + (sel >> (3 * l) & 7) * _tCk ~/ 4;
        if (r == 1 && _prevRead[l] == 0) {
          _pulses[l].add(_Pulse(t + shift));
          _burstAt[l].add((4 * n + k + _g, 0));
        } else if (r == 0 && _prevRead[l] == 1) {
          _pulses[l].last.close = t + shift;
        }
        _prevRead[l] = r;
      }
    }
  }

  void _slot(int s) {
    // The device wants the data before slot due + 4. A burst at its
    // nominal beats ends in slot due + 4.
    while (_wr.isNotEmpty && _wr.first + 4 <= s) {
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
        _cke = false;
      }
      _resetN = rn;
    }
    final cke = pins[1] == 1;
    final selected = pins[2] == 0;
    device.odt(s, pins[3] == 1, rank: 0);
    final p = Ddr3Pins(
      pins[4] == 1,
      pins[5] == 1,
      pins[6] == 1,
      pins[7],
      pins[8],
    );
    if (!_ckeStarted && cke) {
      device.ckeHigh(s);
      ckeSlot = s;
      _cke = true;
      _ckeStarted = true;
    }
    final cmd = selected ? p.decode(0) : const Ddr3Cmd.nop();
    if (!_ckeStarted) {
      if (selected && _resetN) _command(s, cmd);
      return;
    }
    if (cke == _cke) {
      if (cke) _command(s, cmd);
      return;
    }
    _cke = cke;
    if (!cke) {
      _selfRefresh = cmd.op == Ddr3Op.ref;
      _command(s, _selfRefresh ? const Ddr3Cmd.sre() : const Ddr3Cmd.pde());
    } else {
      final sr = _selfRefresh;
      _selfRefresh = false;
      _command(s, sr ? const Ddr3Cmd.srx() : const Ddr3Cmd.pdx());
    }
  }

  void _command(int s, Ddr3Cmd cmd) {
    device.command(s, cmd);
    if (cmd.op != Ddr3Op.nop && cmd.op != Ddr3Op.des) commands.add((s, cmd));
    if (cmd.isWrite) {
      final due = s + device.writeLatency();
      _wr.add(due);
      _busy.add((due - 1, due + 6));
    }
    while (device.readData.isNotEmpty) {
      final b = device.readData.removeFirst();
      _rd.add(_Rd(b.cycle, b.beats, cfg.lanes));
    }
  }

  /// Gate, data and BURSTDET of each read burst, once its preamble passed.
  void _placeReads(int n) {
    final now = (4 * n + _g) * _tCk;
    final ui = _tCk ~/ 2;
    for (final r in _rd.toList()) {
      for (var l = 0; l < cfg.lanes; l++) {
        if (r.done[l]) continue;
        final rt = pads.rtPs[l];
        final edge = r.start * _tCk + rt;
        if (now < edge + 2 * _tCk) continue;
        r.done[l] = true;
        final first = (2 * edge) ~/ _tCk;
        _devDrive.add((l, first));
        _busy.add((first ~/ 2 - 1, first ~/ 2 + 6));
        final pre = edge - _tCk;
        final nb = r.beats.length;
        // A pulse open at the first DQS edge that opened in the preamble,
        // or the pulse of the burst just before it on the lane.
        final pulses = _pulses[l];
        final i = pulses.indexWhere(
          (e) =>
              e.open < edge - _tCk ~/ 20 &&
              (e.close == null || e.close! > edge),
        );
        final pulse = i < 0 ? null : pulses[i];
        final good =
            pulse != null &&
            (pulse.open >= pre + _tCk ~/ 10 ||
                (_lastPulse[l] == pulse && _lastEnd[l] == edge));
        pulses.removeWhere((e) => e.close != null && e.close! < edge);
        if (!good) {
          gateMisses++;
          continue;
        }
        _lastPulse[l] = pulse;
        _lastEnd[l] = edge + nb * ui;
        gateHits++;
        // DQ through DELAYF, sampled by DQSR90.
        final sample = List.generate(nb, (_) => 0);
        for (var b = 0; b < 8; b++) {
          final p = l * 8 + b;
          for (final (from, _) in _tapAt[p]) {
            if (from > (first ~/ 2 - 2) && from < first ~/ 2 + nb ~/ 2 + 2) {
              _err(from, 'DELAYF step of DQ $p in a read burst');
            }
          }
          final d = _at(_tapAt[p], first ~/ 2) * Ddr3PhyEcp5Config.delayfPs;
          final o = pads.offsetPs(l, b, d);
          final sh = pads.shiftAt(o);
          final ok = pads.cleanAt(o);
          for (var k = 0; k < nb; k++) {
            final j = k + sh;
            final v = ok && j >= 0 && j < nb
                ? r.beats[j] >> (8 * l + b) & 1
                : _noise.nextInt(2);
            sample[k] |= v << b;
          }
        }
        final end = edge + nb * ui;
        for (var g = 0; g < nb ~/ 4; g++) {
          final done = edge + (4 * g + 4) * ui;
          // Slots up to the next SCLK edge, then through the gearbox.
          final at =
              (done + (Ddr3PhyEcp5.iddrSlots + readLate) * _tCk + _tCk - 1) ~/
              _tCk;
          var q = at;
          if ((q - phase).isOdd) q++;
          final h = ((q - phase) >> 1) & 1;
          final c = (q - 2 * h + Ddr3PhyEcp5.inSlots + 3) ~/ 4;
          _groups.add(
            _Group(c, h, l, [
              for (var b = 0; b < 8; b++)
                [for (var k = 0; k < 4; k++) sample[4 * g + k] >> b & 1],
            ]),
          );
        }
        final bd = (end + Ddr3PhyEcp5.iddrSlots * _tCk + _tCk - 1) ~/ _tCk;
        _burstAt[l].add((bd, 1));
        _burstAt[l].sort((a, b) => a.$1.compareTo(b.$1));
      }
      if (r.done.every((d) => d)) _rd.remove(r);
    }
  }

  /// Drives the IDDRX2DQA words, DATAVALID and BURSTDET of cycle n + 1.
  void _driveIn(int n) {
    final c = cfg;
    var q = BigInt.zero;
    var dv = 0;
    for (final g in _groups.where((g) => g.cycle == n + 1)) {
      if (dv >> (2 * g.lane + g.half) & 1 == 1) {
        _err(4 * n, 'two groups in one SCLK word of lane ${g.lane}');
      }
      dv |= 1 << (2 * g.lane + g.half);
      for (var b = 0; b < 8; b++) {
        for (var k = 0; k < 4; k++) {
          if (g.bits[b][k] == 1) {
            q |= BigInt.one << ((g.lane * 8 + b) * 8 + 4 * g.half + k);
          }
        }
      }
    }
    _groups.removeWhere((g) => g.cycle <= n + 1);
    top
        .input('sim_rd_q')
        .srcConnection!
        .put(LogicValue.ofBigInt(q, c.dataWidth * 8));
    top.input('sim_rd_dv').srcConnection!.put(dv);
    var bd = 0;
    for (var l = 0; l < c.lanes; l++) {
      bd |= _at(_burstAt[l], 4 * (n + 1)) << l;
      _burstAt[l].removeWhere((e) => e.$1 < 4 * (n - 64));
    }
    top.input('sim_burstdet').srcConnection!.put(bd);
  }

  /// The PHY and the device never drive a lane at one beat.
  void _checkDrive(int n) {
    for (final (l, first) in _devDrive.toList()) {
      if (first + 12 > 8 * (4 * n + _g)) continue;
      _devDrive.remove((l, first));
      for (var x = first - 2; x <= first + 8; x++) {
        final o = _out[x];
        if (o != null && ((o.dqDrive | o.dqsDrive) >> l & 1) == 1) {
          _err(x ~/ 2, 'PHY and device drive lane $l at beat $x');
        }
      }
    }
  }

  void _flush(int due) {
    final c = cfg;
    final nominal = 2 * due + 1;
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

      // With no write delay the device samples DQ at the DQS it expects,
      // so only a burst at its nominal beats counts. It has a preamble, or
      // the burst before it ends right there.
      final b = nominal;
      final lead =
          dqsOn(b - 2) && (dqsAt(b - 2) == 0 || dqOn(b - 2) && dqOn(b - 3));
      final int? found = lead && burstAt(b) ? b : null;
      if (found == null) bad.add(l);
      if (found == null) continue;
      for (var j = 0; j < 8; j++) {
        final o = _out[found - 1 + j]!;
        final byte = ((o.dq >> (8 * l)) & BigInt.from(0xFF)).toInt();
        beats[j] |= byte << (8 * l);
        masks[j] |= (o.dm >> l & 1) << l;
      }
    }
    var out = beats;
    if (bad.isNotEmpty) {
      out = [
        for (final x in out)
          bad.fold(
            x,
            (v, l) => (v & ~(0xFF << (8 * l))) | _noise.nextInt(256) << (8 * l),
          ),
      ];
    }
    device.writeData(due, out, masks);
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
