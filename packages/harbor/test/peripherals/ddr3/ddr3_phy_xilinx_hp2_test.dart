import 'package:test/test.dart';

import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP PHY stand-in, KC705 two ranks with their own delays, seed 2',
    () async {
      final r = await trainRun(kc705PhySetup('phy_hp'), seed: 2);
      print(
        'phy hp seed 2: ${r.trainCycles} cycles, '
        'attempts ${r.out('cal_attempts')}, wlat ${r.out('cal_lane_wlat')}',
      );
      // After training only a rank change loads the delay lines.
      final bench = r.bench as Ddr3XilinxPinBench;
      final rd = bench.readLoads;
      final wr = bench.writeLoads;
      expectTrained(r);
      // The ranks train to their own delays.
      expect(laneTaps(r, 0, 0), isNot(laneTaps(r, 1, 0)));
      await expectTrainedAndData(r, bursts: 60);
      print(
        'rank loads: read ${bench.readLoads - rd}, '
        'write ${bench.writeLoads - wr}',
      );
      expect(bench.readLoads - rd, greaterThan(2));
      expect(bench.writeLoads - wr, greaterThan(2));
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
