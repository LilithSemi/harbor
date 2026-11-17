import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_train_diff.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'ECP5: hardware taps equal the window sequence',
    () => diffTrain(
      (t) => orangeCrabPhySetup('diff_ecp5', train: t),
      Ddr3TrainConfig(
        taps: 32,
        tapPs: const Ddr3PhyEcp5Config.orangeCrab().stepPs,
        dlyTimeout:
            Ddr3PhyEcp5.dlyAckMax(const Ddr3PhyEcp5Config.orangeCrab()) + 8,
        maxAttempts: 2,
      ),
      seed: 1,
      laneDelays: false,
    ),
    timeout: const Timeout(Duration(minutes: 28)),
  );
}
