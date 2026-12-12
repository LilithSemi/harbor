import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'fly-by above tCK gets one more tCK of write latency',
    () async {
      final r = await trainRun(
        hpSetup('hp_g1', ranks: 1),
        seed: 23,
        setup: (r) => r.pads!.setFlyBy(0, 1, 2500 + 700),
      );
      expectTrained(r);
      expect(r.out('cal_lane_wlat'), 1 << 2);
      await r.drive(trainTraffic(r, 20));
      await r.finish();
      expect(r.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
