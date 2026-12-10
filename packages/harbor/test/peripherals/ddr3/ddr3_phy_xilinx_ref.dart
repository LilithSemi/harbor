/// Dart references of the delay math of `Ddr3PhyXilinx`.
library;

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';

/// Coarse gate steps a board needs: the round trip and the fine gate span
/// in half tCK, at least 4.
int gateCoarseRange(Ddr3PhyXilinxConfig p) {
  final half = p.tCkPs ~/ 2;
  final span =
      p.maxRoundTripPs + (Ddr3PhyXilinxConfig.fineSteps - 1) * 2 * p.tapPs;
  final reach = (span + half - 1) ~/ half;
  return reach < 4 ? 4 : reach;
}

int _bits(int n) => n <= 2 ? 1 : (n - 1).bitLength;

/// The values of a PHY build and the functions that derive its capture codes
/// and its write counts from the logical delays.
class XilinxRef {
  final Ddr3PhyXilinxConfig p;
  final Ddr3DfiConfig c;

  const XilinxRef(this.p, this.c);

  static const int fineSteps = Ddr3PhyXilinxConfig.fineSteps;

  int get ht => p.halfTaps;

  int get fineMax => (fineSteps - 1) * p.fineTaps;

  /// Fewest and most whole beats a DQ IDELAYE2 moves its capture.
  int get exMin => ((ht ~/ 2 - fineMax) / ht).floor();
  int get exMax => ((31 + ht ~/ 2) / ht).floor();

  int get coarseSteps => c.gateTaps ~/ fineSteps;

  int get shMax => coarseSteps - 1 + exMax - exMin;

  /// Width of a capture code.
  int get shWidth => _bits(shMax + 1);

  /// Coarse gate step: g / 12, as a count of the thresholds g passes.
  int coarseOfGate(int g) {
    var cc = 0;
    for (var i = 1; i < coarseSteps; i++) {
      if (g >= i * fineSteps) cc++;
    }
    return cc;
  }

  /// Fine gate step: g less 12 coarse, 4 bits.
  int fineOfGate(int g) => (g - fineSteps * coarseOfGate(g)) & 15;

  /// Capture code of a DQ pin: the lane coarse step plus the whole beats of
  /// its IDELAYE2 count past the DQS sample point.
  int ruCode(int gate, int readDqs, int readDq) {
    final t = readDq > readDqs ? 0 : readDqs - readDq;
    final v = (t + ht ~/ 2 + fineMax - fineOfGate(gate) * p.fineTaps) & 127;
    var ex = 0;
    for (var m = exMin + 1; m <= exMax; m++) {
      if (v >= m * ht + fineMax) ex++;
    }
    return (coarseOfGate(gate) + ex) & ((1 << shWidth) - 1);
  }

  /// Capture code of a DQ pin with capture beat [beat]: 0 is [ruCode], 1
  /// and 2 the code at count 0 and one more.
  int ruCodeBeat(int gate, int readDqs, int readDq, int beat) => beat == 0
      ? ruCode(gate, readDqs, readDq)
      : (ruCode(gate, 0, 0) + beat - 1) & ((1 << shWidth) - 1);

  /// IDELAYE2 count of a DQ pin, 5 bits.
  int idlyDqCnt(int readDqs, int readDq) =>
      readDq > readDqs ? 0 : readDqs - readDq;

  /// IDELAYE2 count of the DQS pin from the fine gate step, 5 bits.
  int idlyDqsCnt(int fine) => (fine * p.fineTaps) & 31;

  /// Coarse write DQS shift in half tCK, 0 to 3, from the DQS value.
  int coarseOfDqs(int dqs) {
    var cc = 0;
    for (var t = 1; t <= 3; t++) {
      final th = 16 + (2 * t - 1) * ht ~/ 2;
      if (th > 63) break;
      if (dqs >= th) cc = t;
    }
    return cc;
  }

  /// Taps the coarse shift takes off the DQS value.
  int coarseSub(int cc) => cc * ht;

  /// A 6-bit delay less [sub], 5 bits, clamped at 0 and 31.
  int satFine(int v6, int sub) {
    if (v6 < sub) return 0;
    final d = v6 - sub;
    return d > 31 ? 31 : d;
  }

  /// ODELAYE2 count of the DQS pin.
  int odlyDqs(int wrDqs) => satFine(wrDqs, coarseSub(coarseOfDqs(wrDqs)));

  /// ODELAYE2 count of a DQ or DM pin, from the lane DQS value and the
  /// pin's own value.
  int odlyDq(int wrDqs, int wrDq) =>
      satFine(wrDq, coarseSub(coarseOfDqs(wrDqs)) + p.quarterTaps);

  /// Lane write shift in half tCK, 3 bits, from the write latency in tCK
  /// (-4 to 3) and the coarse shift.
  int shiftSum(int lat, int cc) {
    final sum = (2 * c.wrdataLead + 2 * lat + cc) & 63;
    if (sum >> 5 & 1 == 1) return 0;
    return sum > 7 ? 7 : sum;
  }

  /// A delay request on a shadow of [width] bits that holds up to [max].
  int next(int old, int op, int val, int width, int max) {
    if (op == Ddr3DlyOp.load.index) {
      return val > max ? max : val & ((1 << width) - 1);
    }
    if (op == Ddr3DlyOp.stepUp.index) return old == max ? old : old + 1;
    return old == 0 ? old : old - 1;
  }

  /// A delay request on the write latency shadow, two's complement in 3
  /// bits, from -4 to 3.
  int nextLat(int old, int op, int val) {
    if (op == Ddr3DlyOp.load.index) {
      final neg = val >> (c.delayWidth - 1) & 1 == 1;
      if (neg) return val < (1 << c.delayWidth) - 4 ? 4 : val & 7;
      return val > 3 ? 3 : val & 7;
    }
    if (op == Ddr3DlyOp.stepUp.index) return old == 3 ? old : (old + 1) & 7;
    return old == 4 ? old : (old - 1) & 7;
  }
}
