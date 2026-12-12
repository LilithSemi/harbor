import 'package:test/test.dart';

import 'ddr3_phy_ecp5_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'OrangeCrab PHY stand-in, seed 1',
    () async {
      final r = await trainRun(orangeCrabPhySetup('ecp5_s1'), seed: 1);
      final b = r.bench as Ddr3Ecp5PinBench;
      print(
        'ecp5 seed 1: ${r.trainCycles} cycles, gate ${b.gateHits} hit '
        '${b.gateMisses} miss, taps ${[for (var l = 0; l < 2; l++) laneTaps(r, 0, l)]}',
      );
      await expectTrainedAndData(r, bursts: 40);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
