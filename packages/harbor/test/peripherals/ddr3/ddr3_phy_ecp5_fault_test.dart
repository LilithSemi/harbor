import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  // A round trip of 1 tCK puts the preamble between two coarse READ steps,
  // so only READCLKSEL reaches it.
  test(
    'READCLKSEL stuck at 0: the gate finds no window',
    () async {
      final r = await trainRun(
        orangeCrabPhySetup(
          'ecp5_nofine',
          fault: Ddr3PhyEcp5Fault.noFineGate,
          rtTck: 1.0,
        ),
        seed: 3,
      );
      await expectFailed(r, code: Ddr3CalFail.gateNoWindow, lane: 0);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'no PAUSE on a gate change: the bench flags it',
    () async {
      final r = await trainRun(
        orangeCrabPhySetup('ecp5_nopause', fault: Ddr3PhyEcp5Fault.noPause),
        seed: 3,
      );
      expect('${r.bench.violation}', contains('READCLKSEL changes outside'));
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
