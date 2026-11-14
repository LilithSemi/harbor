import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP PHY, fly-by, two ranks, random skew, seeds 3 and 4, then data',
    () async {
      for (final seed in [3, 4]) {
        final r = await trainRun(hpSetup('hp'), seed: seed);
        print(
          'hp seed $seed: ${r.trainCycles} cycles, '
          'attempts ${r.out('cal_attempts')}, debt ${r.maxTrainDebt}',
        );
        await expectTrainedAndData(r);
        await endAndReset();
      }
    },
    timeout: const Timeout(Duration(minutes: 28)),
  );
}
