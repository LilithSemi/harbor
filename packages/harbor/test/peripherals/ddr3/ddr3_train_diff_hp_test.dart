import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_train_diff.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP fly-by, one rank: hardware taps equal the window sequence',
    () => diffTrain(
      (t) => hpSetup('diff_hp', ranks: 1, train: t),
      const Ddr3TrainConfig(taps: 24),
      seed: goldenSeed,
    ),
    timeout: const Timeout(Duration(minutes: 28)),
  );
}
