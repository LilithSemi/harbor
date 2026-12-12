import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'timeouts: delay ack and read data',
    () async {
      var r = await trainRun(
        hrSetup('hr_s', small: true),
        seed: 14,
        setup: (r) => r.dfiBench.dlyDeadLane = 1,
      );
      await expectFailed(r, code: Ddr3CalFail.dlyTimeout, lane: 1);
      await endAndReset();

      r = await trainRun(
        hrSetup('hr_s', small: true),
        seed: 15,
        setup: (r) => r.dfiBench.rdDrop = true,
      );
      await expectFailed(r, code: Ddr3CalFail.readTimeout, lane: 0);
      // A read timeout fails every lane.
      expect(r.out('cal_lane_code'), Ddr3CalFail.readTimeout.index * 0x11);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
