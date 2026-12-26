/// Dart references of the fin and eval math of `Ddr3Train` in hardware mode.
library;

/// Widths and constants the math of one `Ddr3Train` build depends on.
class TrainMath {
  /// Width of a window position: bits of the longest sweep.
  final int tw;

  /// Width of a delay value.
  final int dlw;

  /// Write DQ start above DQS in taps.
  final int quarter;

  /// Write delay step of the pattern columns.
  final int patStep;

  const TrainMath({
    required this.tw,
    required this.dlw,
    required this.quarter,
    required this.patStep,
  });

  /// Width of the signed window math.
  int get cw2 => (tw > dlw ? tw : dlw) + 2;

  int get top => (1 << dlw) - 1;

  int get _mask => (1 << cw2) - 1;

  int _sat(int v) => v > top ? top : v;

  /// Start of the longest run plus half of its length.
  int middle(int lo, int len) => (lo + (len >> 1)) & _mask;

  /// End of the longest run, `lo + len`.
  int runEnd(int lo, int len) => (lo + len) & _mask;

  /// [middle], or for a run that touches tap 0 or the last tap of [n]
  /// steps, its middle from the open edge and [laneMax] (the longest run of
  /// the lane). A run that touches both ends takes the plain middle.
  int middleSigned(int lo, int len, int n, int laneMax) {
    final end = runEnd(lo, len);
    final atLo = lo == 0;
    final atHi = end == (n & _mask);
    final half = laneMax >> 1;
    if (atLo && !atHi) return (end - half) & _mask;
    if (atHi && !atLo) return (lo + half) & _mask;
    return middle(lo, len);
  }

  /// Compare of the signed window math of width [cw2].
  bool signedLess(int a, int b) {
    final flip = 1 << (cw2 - 1);
    return (a ^ flip) < (b ^ flip);
  }

  /// Eye middle less the lowest middle [minC] of the lane, 0 below zero.
  int deskew(int lo, int len, int n, int laneMax, int minC) {
    final v = (middleSigned(lo, len, n, laneMax) - minC) & _mask;
    final neg = v >> (cw2 - 1) & 1 == 1;
    return neg ? 0 : _sat(v);
  }

  /// Read DQS, gate, and the other sweeps that take the middle.
  int centre(int lo, int len) => _sat(middle(lo, len));

  /// Lane write delay: write DQS plus the middle.
  int writeCentre(int dqs, int lo, int len) => _sat(dqs + middle(lo, len));

  /// Write DQ start after write leveling: write DQS plus a quarter tCK.
  int wrInit(int dqs) => _sat(dqs + quarter);

  /// Write leveling result: the first 1 after the confirmed 0s.
  int wrlvl(int cand) => _sat(cand);

  /// Write delay of pattern column [col]: the lane delay less a step, at
  /// it, above it, at it again for the last column.
  int pattern(int wr, int col) {
    if (col == 0) return wr >= patStep ? wr - patStep : 0;
    if (col == 2) return _sat(wr + patStep);
    return wr;
  }

  /// A lane fails the eval of a sweep that found no [minEye] wide eye.
  bool evalFail(int len, int minEye) => len < minEye;

  /// The longest run of the lane after one more target.
  int evalMax(int len, int laneMax) => len > laneMax ? len : laneMax;

  /// The lowest middle of the lane after one more target.
  int evalMinC(int lo, int len, int n, int laneMax, int minC) {
    final m = middleSigned(lo, len, n, laneMax);
    return signedLess(m, minC) ? m : minC;
  }
}
