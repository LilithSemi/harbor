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

  /// Most per bit skew on top of the lane skew, read and write, in ps.
  final int bitSkewPs;

  /// Lane read skew range in ps. The bit center at zero delay sits in it.
  final int readLoPs;
  final int readHiPs;

  /// Lane write skew range in ps around a quarter tCK after DQS.
  final int writeSkewPs;

  /// Gate taps around the gate center that open in the preamble.
  final int gateHalfTaps;

  /// Fly-by CK to DQS delay range per lane in ps, for write leveling.
  final int flyByLoPs;
  final int flyByHiPs;

  /// Jitter band of the write leveling sample in ps.
  final int wlJitterPs;

  const Ddr3PadParams({
    this.tapPs = 78,
    this.readEyePs = 560,
    this.writeEyePs = 560,
    this.bitSkewPs = 120,
    this.readLoPs = 600,
    this.readHiPs = 1300,
    this.writeSkewPs = 150,
    this.gateHalfTaps = 3,
    this.flyByLoPs = 250,
    this.flyByHiPs = 1900,
    this.wlJitterPs = 50,
  });
}

/// Seeded pad timing for a [Ddr3DfiDeviceBench].
///
/// Read: bit b of lane l is right when the read DQ delay of b plus the read
/// DQS delay of l, in ps, is less than half of [Ddr3PadParams.readEyePs]
/// from the bit skew. Else the bit comes back inverted. The whole lane comes
/// back inverted when its gate delay is not within
/// [Ddr3PadParams.gateHalfTaps] of the gate center, and the gate response
/// is low then. A PHY with no gate delay has an open gate.
///
/// Write, with a write delay only: a lane whose DQS delay is more than a
/// quarter tCK from its fly-by delay (tDQSS) writes every bit inverted. A
/// bit is right when its DQ delay above DQS, in ps, is less than half of
/// [Ddr3PadParams.writeEyePs] from a quarter tCK plus its skew. A PHY with
/// no write delay writes the data as given.
class Ddr3PadModel implements Ddr3PadHooks {
  final Ddr3DfiConfig cfg;
  final Ddr3PadParams p;
  final int tCkPs;
  final int taps;
  late final Ddr3DfiDeviceBench bench;

  /// Per rank, per DQ bit read skew in ps.
  late final List<List<int>> readSkew;

  /// Per rank, per DQ bit write skew in ps.
  late final List<List<int>> writeSkew;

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
  }) {
    final rng = Random(seed);
    int between(int lo, int hi) => lo + rng.nextInt(hi - lo + 1);
    final lanes = cfg.lanes;
    readSkew = [];
    writeSkew = [];
    gateCenter = [];
    flyBy = [];
    for (var r = 0; r < cfg.ranks; r++) {
      final rd = <int>[];
      final wr = <int>[];
      for (var l = 0; l < lanes; l++) {
        final rb = between(p.readLoPs, p.readHiPs);
        final wb = between(-p.writeSkewPs, p.writeSkewPs);
        for (var b = 0; b < 8; b++) {
          rd.add(rb + between(0, p.bitSkewPs));
          wr.add(wb + between(-p.bitSkewPs ~/ 3, p.bitSkewPs ~/ 3));
        }
      }
      readSkew.add(rd);
      writeSkew.add(wr);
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
    device.mprPrimeOnly = true;
    for (var r = 0; r < cfg.ranks; r++) {
      for (var l = 0; l < cfg.lanes; l++) {
        device.setLaneSkew(l, flyBy[r][l], rank: r);
      }
    }
  }

  int _d(int rank, int lane, int bit, Ddr3DlySel sel) =>
      bench.delay(rank, lane, bit, sel);

  bool gateOpen(int rank, int lane) =>
      cfg.gateTaps == 0 ||
      (_d(rank, lane, 0, Ddr3DlySel.readGate) - gateCenter[rank][lane]).abs() <
          p.gateHalfTaps;

  bool readOk(int rank, int lane, int bit) {
    final pos =
        (_d(rank, lane, bit, Ddr3DlySel.readDq) +
            _d(rank, lane, ddr3DlyBitDqs, Ddr3DlySel.readDqs)) *
        p.tapPs;
    return (pos - readSkew[rank][lane * 8 + bit]).abs() * 2 < p.readEyePs;
  }

  /// DQS to CK error of [lane] in ps, in -tCK/2 to tCK/2.
  int dqssError(int rank, int lane) {
    final d = _d(rank, lane, ddr3DlyBitDqs, Ddr3DlySel.writeDqs) * p.tapPs;
    var e = (d - flyBy[rank][lane]) % tCkPs;
    if (e > tCkPs ~/ 2) e -= tCkPs;
    return e;
  }

  bool writeOk(int rank, int lane, int bit) {
    if (!cfg.hasOdelay) return true;
    if (dqssError(rank, lane).abs() * 4 > tCkPs) return false;
    final dqs = _d(rank, lane, ddr3DlyBitDqs, Ddr3DlySel.writeDqs);
    final off = (_d(rank, lane, bit, Ddr3DlySel.writeDq) - dqs) * p.tapPs;
    final want = tCkPs ~/ 4 + writeSkew[rank][lane * 8 + bit];
    return (off - want).abs() * 2 < p.writeEyePs;
  }

  int _flipMask(int rank, bool Function(int lane, int bit) ok) {
    var m = 0;
    for (var l = 0; l < cfg.lanes; l++) {
      for (var b = 0; b < 8; b++) {
        if (!ok(l, b)) m |= 1 << (8 * l + b);
      }
    }
    return m;
  }

  @override
  List<int> read(int rank, List<int> beats) {
    final flip = _flipMask(
      rank,
      (l, b) => gateOpen(rank, l) && readOk(rank, l, b),
    );
    return [for (final x in beats) x ^ flip];
  }

  @override
  List<int> write(int rank, List<int> beats) {
    final flip = _flipMask(rank, (l, b) => writeOk(rank, l, b));
    return [for (final x in beats) x ^ flip];
  }

  @override
  int gate(int rank) {
    var m = 0;
    for (var l = 0; l < cfg.lanes; l++) {
      if (gateOpen(rank, l)) m |= 1 << l;
    }
    return m;
  }

  /// Makes [lane] of [rank] unreadable at any delay in range: its read
  /// skew is past the last tap by more than an eye.
  void breakRead(int rank, int lane) {
    for (var b = 0; b < 8; b++) {
      readSkew[rank][lane * 8 + b] = 3 * taps * p.tapPs + p.readEyePs;
    }
  }
}
