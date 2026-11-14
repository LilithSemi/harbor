import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'a lane past the tap range fails with its lane and code',
    () async {
      final r = await trainRun(
        hrSetup('hr_bad'),
        seed: 7,
        setup: (r) => r.pads!.breakRead(0, 2),
        limit: 100000,
      );
      print('bad lane: ${r.trainCycles} cycles');
      expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
      expect(r.high('cal_failed'), isTrue);
      expect(r.high('cal_done'), isFalse);
      expect(r.out('cal_state'), Ddr3CalState.failed.index);
      expect(r.out('cal_attempts'), const Ddr3TrainConfig().maxAttempts);
      expect(r.out('cal_fail_lane'), 2);
      expect(r.out('cal_fail_rank'), 0);
      expect(r.out('cal_fail_code'), Ddr3CalFail.deskewNoEye.index);
      expect(r.out('cal_lane_pass'), 0xB);
      final codes = r.out('cal_lane_code');
      expect(codes >> 8 & 0xF, Ddr3CalFail.deskewNoEye.index);
      // The scheduler runs after a failed training, so the bus does not hang.
      await r.finish();
      expect(r.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 28)),
  );
}
