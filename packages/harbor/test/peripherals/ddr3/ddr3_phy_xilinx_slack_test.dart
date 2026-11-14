import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HR PHY stand-in with one word of read slack, seed 2',
    () async {
      final r = await trainRun(
        ax7203PhySetup('phy_slack', readSlack: 1),
        seed: 2,
      );
      final c = r.t.dfi;
      print(
        'phy slack: ${r.trainCycles} cycles, gateTaps ${c.gateTaps}, '
        'tphyRdlat ${c.tphyRdlat}, gaps ${c.rdWrGap} ${c.wrRdGap}',
      );
      expect(c.gateTaps, 288);
      await expectTrainedAndData(r, bursts: 24);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
