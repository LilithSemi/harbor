import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_phy_xilinx_bench.dart';

/// The sample points in one beat at which DQ 5 of lane 0 reads every burst
/// of [bursts] right, with [eye].
Set<int> _passing(Ddr3BitEye eye, List<List<int>> bursts) => {
  for (var ps = 0; ps < 1250; ps += 5)
    if (bursts.every((b) {
      for (var j = 0; j < 8; j++) {
        if (eye.margin(ps, 1250, 560, b, 0, 5, j).$1 <= 0) return false;
      }
      return true;
    }))
      ps,
};

/// Bursts with DQ 5 on [wave] and the other bits of the lane on its
/// inverse.
List<int> _victim(List<int> wave) => [
  for (final x in wave) x == 1 ? 1 << 5 : 0xFF & ~(1 << 5),
];

void main() {
  // The eye of the late DQ of the dq_eye benches, with a slow edge after a
  // long run.
  const eye = Ddr3BitEye(evenShiftPs: -40, pulsePs: 20, xtalkPs: 12, runPs: 20);

  test('every stress burst puts 7 aggressors on each pulse of its victim', () {
    for (var lane = 0; lane < 8; lane++) {
      for (var s = 0; s < Ddr3Train.stressBursts; s++) {
        final beats = [
          for (var j = 0; j < 8; j++) Ddr3Train.stressByte(s, j, lane),
        ];
        final v = (s + lane) % 8;
        for (var j = 1; j < 7; j++) {
          int bit(int b, int k) => beats[k] >> b & 1;
          final x = bit(v, j);
          if (bit(v, j - 1) == x || bit(v, j + 1) == x) continue;
          var agg = 0;
          for (var b = 0; b < 8; b++) {
            if (b != v && bit(b, j - 1) == x && bit(b, j) != x) agg++;
          }
          expect(agg, 7, reason: 'lane $lane burst $s beat $j');
        }
      }
    }
  });

  test('the stress bursts give the eye of the worst victim wave, and the '
      'set of the last round does not', () {
    final all = [
      for (var w = 0; w < 256; w++)
        _victim([for (var j = 0; j < 8; j++) w >> j & 1]),
    ];
    final stress = [for (final w in Ddr3Train.stressWaves) _victim(w)];
    // The last round: one wave with pulses after one beat only.
    const lastRound = [0, 1, 0, 1, 1, 0, 1, 0];
    final last = [
      _victim(lastRound),
      _victim([for (final x in lastRound) 1 - x]),
    ];
    final worst = _passing(eye, all);
    expect(worst, isNotEmpty);
    expect(_passing(eye, stress), worst);
    final lastPass = _passing(eye, last);
    expect(lastPass.containsAll(worst), isTrue);
    expect(lastPass.difference(worst), isNotEmpty);
  });
}
