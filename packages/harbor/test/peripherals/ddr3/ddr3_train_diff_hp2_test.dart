import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_diff.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  // Two ranks with a mirrored rank 1 and a write latency retry on rank 0.
  // Per bit delays on two ranks run too long for one file, the KC705 two
  // rank golden covers them.
  test(
    'HP fly-by, two ranks: hardware taps equal the window sequence',
    () => diffTrain(
      (t) => hpSetup(
        'diff_hp2',
        ranks: 2,
        perBit: false,
        train: t,
        pads: const Ddr3PadParams(
          flyByLoPs: 0,
          flyByHiPs: 150,
          bitSkewPs: 100,
          writeBitPs: 70,
        ),
      ),
      const Ddr3TrainConfig(taps: 16),
      seed: 31,
      setupRun: (r) => r.pads!.setFlyBy(0, 0, 40),
    ),
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
