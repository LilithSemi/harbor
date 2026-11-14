import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP PHY stand-in, KC705 one rank, seed 2',
    () async {
      final r = await trainRun(kc705PhySetup('phy_hp', ranks: 1), seed: 2);
      print(
        'phy hp seed 2: ${r.trainCycles} cycles, '
        'attempts ${r.out('cal_attempts')}, wlat ${r.out('cal_lane_wlat')}',
      );
      await expectTrainedAndData(r, bursts: 30);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
