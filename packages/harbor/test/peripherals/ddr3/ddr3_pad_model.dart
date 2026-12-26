/// Pad-level timing between a PHY with delay taps and the device model:
/// read and write skew per lane and per bit, a DQS gate offset, and fly-by
/// CK to DQS delay.
library;

import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';

import 'ddr3_device_core.dart';
import 'ddr3_dfi_bench.dart';

/// Knobs of [Ddr3PadModel].
class Ddr3PadParams {
  /// Delay of one tap in ps, 78 for 7-series IDELAY and ODELAY at a 200 MHz
  /// reference.
  final int tapPs;

  /// Read data valid window per DQ bit in ps.
  final int readEyePs;

  /// Write data valid window per DQ bit in ps.
  final int writeEyePs;

  /// Read skew spread of the bits of a lane in ps. The bit offsets are 0 to
  /// this value in even steps, in a random bit order.
  final int bitSkewPs;

  /// Lane read skew range in ps.
  final int readLoPs;
  final int readHiPs;

  /// Lane write skew in ps, from a quarter tCK after DQS: a size from
  /// [writeSkewLoPs] to [writeSkewHiPs] with a random sign.
  final int writeSkewLoPs;
  final int writeSkewHiPs;

  /// Per bit write skew on top of the lane skew in ps: 0 on the prime DQ,
  /// and on the other 7 bits the steps -1, -5/7, ... 5/7, 1 of this value,
  /// less the 1/7 step, in a random order. A write delay that is good for
  /// the prime DQ misses the bits at plus and minus this value.
  final int writeBitPs;

  /// Most DM write skew from the prime DQ, plus or minus, in ps.
  final int dmSkewPs;

  /// Gate taps around the gate center that open in the preamble.
  final int gateHalfTaps;

  /// Fly-by CK to DQS delay range per lane in ps, for write leveling.
  final int flyByLoPs;
  final int flyByHiPs;

  /// Jitter band of the write leveling sample in ps.
  final int wlJitterPs;

  /// For a PHY that samples reads with CK: the read round trip of each
  /// lane is (n + 0.5 + phase) half tCK with n from 0 to 3, so at phase 0.5
  /// a sample with no delay sits on a beat edge. Null picks a seeded phase
  /// per lane.
  final double? readPhase;

  /// For a PHY that samples reads with CK: DQS of each lane reaches the
  /// sampler this many ps before its DQ, less the bit skew.
  final int dqsDqPs;

  /// A burst with a preamble lands right with its DQS a whole tCK early or
  /// late. A burst right after another (no preamble) is lost. This models
  /// one guess at the KC705 lanes 4 to 7 fault.
  final bool tckOffIsolatedOk;

  /// As [tckOffIsolatedOk], but a burst right after another lands with its
  /// last 2 beats not written: the DRAM keeps the old data there. This
  /// models a second guess at the same fault.
  final bool tckOffTailLost;

  const Ddr3PadParams({
    this.tapPs = 78,
    this.readEyePs = 560,
    this.writeEyePs = 560,
    this.bitSkewPs = 400,
    this.readLoPs = 600,
    this.readHiPs = 1300,
    this.writeSkewLoPs = 0,
    this.writeSkewHiPs = 100,
    this.writeBitPs = 350,
    this.dmSkewPs = 40,
    this.gateHalfTaps = 3,
    this.flyByLoPs = 250,
    this.flyByHiPs = 1900,
    this.wlJitterPs = 50,
    this.readPhase,
    this.dqsDqPs = 0,
    this.tckOffIsolatedOk = false,
    this.tckOffTailLost = false,
  });
}

/// Seeded pad timing for a [Ddr3DfiDeviceBench].
///
/// Read: the sample point of bit b of lane l is the read DQS delay less the
/// read DQ delay of b, in ps. The bit is right when the point is less than
/// half of [Ddr3PadParams.readEyePs] from the bit skew. Else it comes back
/// as seeded random data. A lane whose gate delay is not within
/// [Ddr3PadParams.gateHalfTaps] of the gate center comes back random, and
/// its gate response is low. A PHY with no gate delay has an open gate.
///
/// Write, with a write delay only: a lane whose DQS delay plus its write
/// latency in tCK is more than a quarter tCK from its fly-by delay (tDQSS,
/// with no wrap, so a whole tCK off loses the data) writes random data, and
/// so does a lane with write latency -1 on a PHY with no write data lead. A
/// bit is right when its DQ delay above DQS, in ps, is less than half of
/// [Ddr3PadParams.writeEyePs] from a quarter tCK plus its skew. DM works the
/// same way with its own skew: a DM that changes in the burst and is whole
/// tCK off masks the wrong beats, and one outside its eye masks random
/// bytes.
/// A PHY with no write delay writes the data as given.
class Ddr3PadModel implements Ddr3PadHooks {
  final Ddr3DfiConfig cfg;
  final Ddr3PadParams p;
  final int tCkPs;
  final int taps;
  final Random _noise;
  late final Ddr3BenchView bench;
  Ddr3DeviceCore? _device;

  /// Per rank, per DQ bit read skew in ps.
  late final List<List<int>> readSkew;

  /// Per rank, per DQ bit write skew in ps.
  late final List<List<int>> writeSkew;

  /// Per rank, per lane DM write skew in ps.
  late final List<List<int>> dmSkew;

  /// Per rank, per lane gate center in taps.
  late final List<List<int>> gateCenter;

  /// Per rank, per lane fly-by delay in ps.
  late final List<List<int>> flyBy;

  Ddr3PadModel(
    this.cfg, {
    required this.tCkPs,
    this.p = const Ddr3PadParams(),
    this.taps = 32,
    int seed = 1,
  }) : _noise = Random(seed * 7919 + 1) {
    final rng = Random(seed);
    int between(int lo, int hi) => lo + rng.nextInt(hi - lo + 1);
    final lanes = cfg.lanes;
    readSkew = [];
    writeSkew = [];
    gateCenter = [];
    flyBy = [];
    dmSkew = [];
    for (var r = 0; r < cfg.ranks; r++) {
      final rd = <int>[];
      final wr = <int>[];
      for (var l = 0; l < lanes; l++) {
        final rb = between(p.readLoPs, p.readHiPs);
        final ws = between(p.writeSkewLoPs, p.writeSkewHiPs);
        final wb = rng.nextBool() ? ws : -ws;
        final steps = [for (var b = 0; b < 8; b++) p.bitSkewPs * b ~/ 7]
          ..shuffle(rng);
        final wsteps = [
          for (final n in [-7, -5, -3, -1, 1, 3, 7]) p.writeBitPs * n ~/ 7,
        ]..shuffle(rng);
        for (var b = 0; b < 8; b++) {
          rd.add(rb + steps[b]);
          wr.add(wb + (b == 0 ? 0 : wsteps[b - 1]));
        }
      }
      readSkew.add(rd);
      writeSkew.add(wr);
      dmSkew.add([
        for (var l = 0; l < lanes; l++)
          wr[l * 8] + between(-p.dmSkewPs, p.dmSkewPs),
      ]);
      gateCenter.add([
        for (var l = 0; l < lanes; l++)
          cfg.gateTaps == 0
              ? 0
              : between(p.gateHalfTaps + 1, cfg.gateTaps - p.gateHalfTaps - 2),
      ]);
      // Fly-by delay grows along the module.
      final span = p.flyByHiPs - p.flyByLoPs;
      flyBy.add([
        for (var l = 0; l < lanes; l++)
          cfg.writeLeveling
              ? p.flyByLoPs +
                    span * l ~/ (lanes > 1 ? lanes : 2) +
                    rng.nextInt(span ~/ (lanes > 1 ? lanes : 2) + 1)
              : 0,
      ]);
    }
  }

  /// Puts the fly-by delays into [device] and binds to [b].
  void attach(Ddr3DfiDeviceBench b, Ddr3DeviceCore device) {
    bench = b;
    b.pads = this;
    bindDevice(device);
  }

  /// Puts the fly-by delays into [device].
  void bindDevice(Ddr3DeviceCore device) {
    _device = device;
    device.mprPrimeOnly = true;
    for (var r = 0; r < cfg.ranks; r++) {
      for (var l = 0; l < cfg.lanes; l++) {
        device.setLaneSkew(l, flyBy[r][l], rank: r);
      }
    }
  }

  /// Sets the fly-by delay of [lane] of [rank].
  void setFlyBy(int rank, int lane, int ps) {
    flyBy[rank][lane] = ps;
    _device?.setLaneSkew(lane, ps, rank: rank);
  }

  int _d(int rank, int lane, int bit, Ddr3DlySel sel) =>
      bench.delay(rank, lane, bit, sel);

  bool gateOpen(int rank, int lane) =>
      cfg.gateTaps == 0 ||
      (_d(rank, lane, 0, Ddr3DlySel.readGate) - gateCenter[rank][lane]).abs() <
          p.gateHalfTaps;

  /// Read sample point of [bit] in ps: read DQS less read DQ.
  int readPointPs(int rank, int lane, int bit) =>
      (_d(rank, lane, ddr3DlyBitDqs, Ddr3DlySel.readDqs) -
          _d(rank, lane, bit, Ddr3DlySel.readDq)) *
      p.tapPs;

  bool readOk(int rank, int lane, int bit) =>
      (readPointPs(rank, lane, bit) - readSkew[rank][lane * 8 + bit]).abs() *
          2 <
      p.readEyePs;

  /// Write latency of [lane] in tCK, signed.
  int writeLat(int rank, int lane) {
    final raw = _d(rank, lane, 0, Ddr3DlySel.writeLat);
    final half = 1 << (cfg.delayWidth - 1);
    return raw >= half ? raw - 2 * half : raw;
  }

  /// Write latency the PHY can give [lane]: it delays the lane data by
  /// `wrdataLead + writeLat` slots, and a delay below 0 stays at 0.
  int launchLat(int rank, int lane) {
    final lat = writeLat(rank, lane);
    return cfg.wrdataLead + lat >= 0 ? lat : -cfg.wrdataLead;
  }

  /// DQS to CK error of [lane] in ps, with its write latency, no wrap.
  int dqssError(int rank, int lane) =>
      dqsLaunchPs(rank, lane) - flyBy[rank][lane];

  /// DQS launch of [lane] in ps after its CK edge, with its write latency.
  int dqsLaunchPs(int rank, int lane) =>
      _d(rank, lane, ddr3DlyBitDqs, Ddr3DlySel.writeDqs) * p.tapPs +
      launchLat(rank, lane) * tCkPs;

  /// Launch of DQ or DM [bit] above DQS in ps.
  int dqAboveDqsPs(int rank, int lane, int bit) =>
      (_d(rank, lane, bit, Ddr3DlySel.writeDq) -
          _d(rank, lane, ddr3DlyBitDqs, Ddr3DlySel.writeDqs)) *
      p.tapPs;

  bool _tckOff(int rank, int lane) =>
      (dqssError(rank, lane).abs() - tCkPs).abs() * 4 <= tCkPs;

  bool _laneOk(int rank, int lane) {
    final e = dqssError(rank, lane);
    if (e.abs() * 4 <= tCkPs) return true;
    if (!_tckOff(rank, lane)) return false;
    if (p.tckOffTailLost) return true;
    return p.tckOffIsolatedOk && !streamed.contains(lane);
  }

  /// Lanes of the burst being written that came right after another burst.
  final Set<int> streamed = {};

  /// Lanes whose reads come back as random data, for a fault a test turns
  /// on and off. Only the Xilinx pin bench reads it.
  final Set<int> badReadLanes = {};

  int _eyeError(int rank, int lane, int bit, int skew) =>
      dqAboveDqsPs(rank, lane, bit) - (tCkPs ~/ 4 + skew);

  bool _eyeOk(int rank, int lane, int bit, int skew) =>
      _eyeError(rank, lane, bit, skew).abs() * 2 < p.writeEyePs;

  bool writeOk(int rank, int lane, int bit) {
    if (!cfg.hasOdelay) return true;
    return _laneOk(rank, lane) &&
        _eyeOk(rank, lane, bit, writeSkew[rank][lane * 8 + bit]);
  }

  /// DM of [lane] lands in its eye.
  bool dmOk(int rank, int lane) {
    if (!cfg.hasOdelay) return true;
    return _laneOk(rank, lane) &&
        _eyeOk(rank, lane, ddr3DlyBitDm, dmSkew[rank][lane]);
  }

  int _badMask(int rank, bool Function(int lane, int bit) ok) {
    var m = 0;
    for (var l = 0; l < cfg.lanes; l++) {
      for (var b = 0; b < 8; b++) {
        if (!ok(l, b)) m |= 1 << (8 * l + b);
      }
    }
    return m;
  }

  int _random() {
    var v = 0;
    for (var l = 0; l < cfg.lanes; l++) {
      v |= _noise.nextInt(256) << (8 * l);
    }
    return v;
  }

  List<int> _garble(List<int> beats, int bad) => [
    for (final x in beats) (x & ~bad) | (_random() & bad),
  ];

  @override
  List<int> read(int rank, List<int> beats) => _garble(
    beats,
    _badMask(rank, (l, b) => gateOpen(rank, l) && readOk(rank, l, b)),
  );

  /// Whole tCK that DM of [lane] is off, when it is inside its eye after
  /// that shift, else null.
  int? dmShift(int rank, int lane) {
    if (!cfg.hasOdelay || !_laneOk(rank, lane)) return null;
    final e = _eyeError(rank, lane, ddr3DlyBitDm, dmSkew[rank][lane]);
    for (final n in [0, 1, -1, 2, -2]) {
      if ((e - n * tCkPs).abs() * 2 < p.writeEyePs) return n;
    }
    return null;
  }

  @override
  (List<int>, List<int>) write(int rank, List<int> beats, List<int> masks) {
    final out = List.of(masks);
    for (var l = 0; l < cfg.lanes; l++) {
      if (!cfg.hasOdelay) break;
      final bits = [for (final m in masks) m >> l & 1];
      // A DM level that holds for the burst still reads right.
      if (bits.toSet().length < 2) continue;
      final n = dmShift(rank, l);
      for (var b = 0; b < masks.length; b++) {
        // A DM n tCK late masks beat b with the mask of beat b - 2n.
        final int bit;
        if (n == null) {
          bit = _noise.nextInt(2);
        } else {
          final from = b - 2 * n;
          bit = from >= 0 && from < bits.length ? bits[from] : 0;
        }
        out[b] = (out[b] & ~(1 << l)) | bit << l;
      }
    }
    if (p.tckOffTailLost) {
      for (var l = 0; l < cfg.lanes; l++) {
        if (!streamed.contains(l) || !_tckOff(rank, l)) continue;
        for (final b in [6, 7]) {
          if (b < out.length) out[b] |= 1 << l;
        }
      }
    }
    return (_garble(beats, _badMask(rank, (l, b) => writeOk(rank, l, b))), out);
  }

  @override
  int gate(int rank) {
    var m = 0;
    for (var l = 0; l < cfg.lanes; l++) {
      if (gateOpen(rank, l)) m |= 1 << l;
    }
    return m;
  }

  /// Makes [lane] of [rank] unreadable at any delay in range.
  void breakRead(
    int rank,
    int lane, {
    List<int> bits = const [0, 1, 2, 3, 4, 5, 6, 7],
  }) {
    for (final b in bits) {
      readSkew[rank][lane * 8 + b] = 3 * taps * p.tapPs + p.readEyePs;
    }
  }
}
