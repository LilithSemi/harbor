import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HR PHY stand-in, AX7203 32-bit, seeds 1 and 2',
    () async {
      for (final seed in [1, 2]) {
        final r = await trainRun(ax7203PhySetup('phy_hr'), seed: seed);
        print(
          'phy hr seed $seed: ${r.trainCycles} cycles, '
          'attempts ${r.out('cal_attempts')}',
        );
        await expectTrainedAndData(r, bursts: 40);
        await endAndReset();
      }
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
