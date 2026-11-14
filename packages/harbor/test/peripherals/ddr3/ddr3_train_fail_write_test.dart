import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'write fail codes, and a write sweep stops at the top tap',
    () async {
      // Lane 1 writes far past the sweep, also with a tCK more latency.
      var r = await trainRun(
        hpSetup(
          'hp_g1',
          ranks: 1,
          train: const Ddr3TrainConfig(maxAttempts: 1),
        ),
        seed: 18,
        setup: (r) {
          for (var b = 0; b < 8; b++) {
            r.pads!.writeSkew[0][8 + b] = 5000;
          }
        },
      );
      await expectFailed(r, code: Ddr3CalFail.writeNoEye, lane: 1);
      await endAndReset();

      // 5-bit delays: lane 1 levels at tap 25 and its write eye is at taps
      // 31 to 37, one tap in range. A sweep that held tap 31 for the taps
      // above it passed there.
      r = await trainRun(
        hpSetup(
          'hp_d5',
          ranks: 1,
          delayWidth: 5,
          train: const Ddr3TrainConfig(maxAttempts: 1),
        ),
        seed: 19,
        setup: (r) {
          r.pads!.setFlyBy(0, 1, 1920);
          for (var b = 0; b < 8; b++) {
            r.pads!.writeSkew[0][8 + b] = 100;
          }
        },
      );
      await expectFailed(r, code: Ddr3CalFail.writeNoEye, lane: 1);
    },
    timeout: const Timeout(Duration(minutes: 28)),
  );
}
