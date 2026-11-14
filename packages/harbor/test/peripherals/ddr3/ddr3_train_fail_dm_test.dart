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

  test(
    'a DM a whole tCK late fails dmNoEye',
    () async {
      // The mask lands two beats late. Beats 1, 2, 4 and 7 have no 2-beat
      // period, so the read shows it.
      final r = await trainRun(
        hpSetup(
          'hp_g1',
          ranks: 1,
          train: const Ddr3TrainConfig(maxAttempts: 1),
        ),
        seed: 30,
        setup: (r) => r.pads!.dmSkew[0][1] += 2500,
      );
      await expectFailed(r, code: Ddr3CalFail.dmNoEye, lane: 1);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
