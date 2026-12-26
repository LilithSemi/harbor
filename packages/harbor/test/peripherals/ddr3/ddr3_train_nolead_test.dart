import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'fly-by near tap 0 fails with no write data lead',
    () async {
      // As the flyby0 test, on a build with no lead and the lead check off:
      // the PHY cannot launch lane 0 one tCK early.
      final r = await trainRun(
        hpSetup(
          'hp_nolead',
          ranks: 1,
          perBit: false,
          wrdataLead: 0,
          leadCheck: false,
          train: const Ddr3TrainConfig(maxAttempts: 1),
          pads: const Ddr3PadParams(
            flyByLoPs: 0,
            flyByHiPs: 150,
            bitSkewPs: 100,
            writeBitPs: 70,
          ),
        ),
        seed: 31,
        setup: (r) => r.pads!.setFlyBy(0, 0, 40),
      );
      await expectFailed(r, code: Ddr3CalFail.writeNoEye, lane: 0);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
