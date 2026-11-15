import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HR PHY stand-in, AX7203 32-bit, seed 1',
    () async {
      final r = await trainRun(ax7203PhySetup('phy_hr'), seed: 1);
      print(
        'phy hr seed 1: ${r.trainCycles} cycles, '
        'attempts ${r.out('cal_attempts')}',
      );
      await expectTrainedAndData(r, bursts: 40);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'HR PHY stand-in with a fixed write shift trains and moves data',
    () async {
      final r = await trainRun(
        ax7203PhySetup('phy_hr_fixed', fixedWriteShift: true),
        seed: 2,
      );
      await expectTrainedAndData(r, bursts: 40);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
