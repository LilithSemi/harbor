import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_train_diff.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HR PHY: hardware taps equal the window sequence',
    () => diffTrain(
      (t) => hrSetup('diff_hr', train: t),
      const Ddr3TrainConfig(),
      seed: 1,
    ),
    timeout: const Timeout(Duration(minutes: 28)),
  );
}
