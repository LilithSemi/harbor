import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HR PHY stand-in, AX7203 32-bit, seed 2',
    () async {
      final r = await trainRun(ax7203PhySetup('phy_hr'), seed: 2);
      print(
        'phy hr seed 2: ${r.trainCycles} cycles, '
        'attempts ${r.out('cal_attempts')}',
      );
      await expectTrainedAndData(r, bursts: 40);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
