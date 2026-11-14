import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('leveling fail codes', () async {
    // Lane 1 always samples CK high, so there is no 0 to 1 step.
    var r = await trainRun(
      hpSetup('hp_g1', ranks: 1),
      seed: 16,
      setup: (r) => r.dfiBench.wlForce[1] = 1,
    );
    await expectFailed(r, code: Ddr3CalFail.wrlvlNoEdge, lane: 1);
    await endAndReset();

    r = await trainRun(
      hpSetup('hp_g1', ranks: 1),
      seed: 17,
      setup: (r) => r.dfiBench.wlNoResp = true,
    );
    await expectFailed(r, code: Ddr3CalFail.wrlvlTimeout, lane: 0);
  }, timeout: const Timeout(Duration(minutes: 20)));
}
