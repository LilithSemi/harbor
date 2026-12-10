@Tags(['slow'])
library;

import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import 'ddr3_kc705_wlat_bench.dart';
import 'ddr3_waist_driver.dart';

/// The fly-by check, the streamed stress pass and a lane past one tCK
/// together.
void main() {
  tearDown(() async => endAndReset());

  for (final two in [false]) {
    test('fly-by check and streamed stress pass, lane one tCK late, '
        '${two ? 'two rank build' : 'one rank build'}', () async {
      final r = await wlatRun(
        two ? 'kc705_wlat_combo2' : 'kc705_wlat_combo',
        const Ddr3TrainConfig(
          flyByLatCheck: true,
          readBeatSearch: true,
          stressReads: 8,
          maxAttempts: 1,
        ),
        twoRankBuild: two,
      );
      expect(r.out('cal_stress_pass'), 1);
      await expectWlatRight(r);
    }, timeout: const Timeout(Duration(minutes: 40)));
  }
}
