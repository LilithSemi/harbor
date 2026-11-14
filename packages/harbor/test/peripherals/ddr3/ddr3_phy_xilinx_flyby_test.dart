import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP PHY stand-in, fly-by lane 0 near tap 0 trains with write latency -1',
    () async {
      for (final seed in [31, 32]) {
        final r = await trainRun(
          kc705PhySetup('phy_f0', ranks: 1, pads: flyBy0Pads),
          seed: seed,
          setup: (r) => r.pads!.setFlyBy(0, 0, 40),
        );
        print(
          'phy fly-by 0 seed $seed: ${r.trainCycles} cycles, '
          'wlat ${r.out('cal_lane_wlat')}',
        );
        expect(r.out('cal_lane_wlat') & 3, 3);
        await expectTrainedAndData(r, bursts: seed == 31 ? 40 : 0);
        await endAndReset();
      }
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
