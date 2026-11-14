import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HR PHY, 32-bit, random skew, seeds 3 and 4',
    () async {
      for (final seed in [3, 4]) {
        final r = await trainRun(hrSetup('hr'), seed: seed);
        print(
          'hr seed $seed: ${r.trainCycles} cycles, '
          'attempts ${r.out('cal_attempts')}, debt ${r.maxTrainDebt}',
        );
        await expectTrainedAndData(r, bursts: seed == 3 ? 0 : 0);
        await endAndReset();
      }
    },
    timeout: const Timeout(Duration(minutes: 28)),
  );
}
