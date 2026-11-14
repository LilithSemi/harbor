import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP PHY stand-in, fly-by lane 0 near tap 0 trains with write latency -1, '
    'seed 31',
    () async {
      final r = await trainRun(
        kc705PhySetup(
          'phy_f0',
          ranks: 1,
          pads: flyBy0Pads,
          // The bit skews are small, so the lane steps center every bit.
          skip: const {Ddr3CalState.deskew, Ddr3CalState.wcenter},
        ),
        seed: 31,
        setup: (r) => r.pads!.setFlyBy(0, 0, 40),
      );
      print(
        'phy fly-by 0 seed 31: ${r.trainCycles} cycles, '
        'wlat ${r.out('cal_lane_wlat')}',
      );
      expect(r.out('cal_lane_wlat') & 3, 3);
      await expectTrainedAndData(r, bursts: 20);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
