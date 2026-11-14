import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HR PHY, 32-bit, random skew, seeds 1 and 2',
    () async {
      for (final seed in [1, 2]) {
        final r = await trainRun(hrSetup('hr'), seed: seed);
        print(
          'hr seed $seed: ${r.trainCycles} cycles, '
          'attempts ${r.out('cal_attempts')}, debt ${r.maxTrainDebt}',
        );
        await expectTrainedAndData(r, bursts: seed == 1 ? 40 : 0);
        await endAndReset();
      }
    },
    timeout: const Timeout(Duration(minutes: 28)),
  );
}
