import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'a DM outside its eye fails dmNoEye',
    () async {
      final r = await trainRun(
        hpSetup(
          'hp_g1',
          ranks: 1,
          train: const Ddr3TrainConfig(maxAttempts: 1),
        ),
        seed: 29,
        setup: (r) => r.pads!.dmSkew[0][1] = 5000,
      );
      await expectFailed(r, code: Ddr3CalFail.dmNoEye, lane: 1);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
