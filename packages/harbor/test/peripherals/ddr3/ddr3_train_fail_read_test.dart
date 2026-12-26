import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'read fail codes: gate, MPR read center, deskew',
    () async {
      // The gate of lane 1 never opens.
      var r = await trainRun(
        hrSetup('hr_s', small: true),
        seed: 11,
        setup: (r) => r.pads!.gateCenter[0][1] = 200,
      );
      await expectFailed(r, code: Ddr3CalFail.gateNoWindow, lane: 1);
      await endAndReset();

      // Lane 1 reads nothing at any delay.
      r = await trainRun(
        hrSetup('hr_s', small: true),
        seed: 12,
        setup: (r) => r.pads!.breakRead(0, 1),
      );
      await expectFailed(r, code: Ddr3CalFail.readNoEye, lane: 1);
      await endAndReset();

      // Bit 5 of lane 1 reads nothing, the prime DQ is good.
      r = await trainRun(
        hrSetup('hr_s', small: true),
        seed: 13,
        setup: (r) => r.pads!.breakRead(0, 1, bits: [5]),
      );
      await expectFailed(r, code: Ddr3CalFail.deskewNoEye, lane: 1);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
