import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_phy_xilinx_top.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'the scheduler keeps the PHY rank and turnaround gaps',
    () async {
      final t = Ddr3CoreSetup(
        'gap',
        config: kc705Small,
        mirror: true,
        rankGap: Ddr3PhyXilinx.rankGapSlots(kc705Phy, kc705Phy.gateTaps),
        rdWrGap: Ddr3PhyXilinx.rdWrGapSlots(kc705Phy, kc705Phy.gateTaps),
        wrRdGap: Ddr3PhyXilinx.wrRdGapSlots(kc705Phy, kc705Phy.gateTaps),
      );
      final r = await Ddr3CoreRun.start(t, seed: 3, ageCap: 2);
      await r.drive(mixedTraffic(r, 64), inFlight: 8);
      await r.finish();
      expect(r.errors, isEmpty);
      final least = leastSpacing(r);
      print('least spacing $least');
      expect(least['RRo'], greaterThanOrEqualTo(t.rankGap));
      expect(least['WWo'], greaterThanOrEqualTo(t.rankGap));
      expect(least['WWo'], lessThan(t.rankGap + 4));
      expectTightTurnarounds(r, least);
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
