import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:test/test.dart';

import 'ddr3_phy_ecp5_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('a controller reset after traffic: the PHY stops ECLK across its reset '
      'again, init, training and data pass a second time', () async {
    const phy = Ddr3PhyEcp5Config(
      tCkPs: 2500,
      eclkBridge: true,
      dmRemapping: [1, 0],
      dqStep: 4,
    );
    final r = await trainRun(
      orangeCrabPhySetup('ecp5_reinit', phy: phy),
      seed: 7,
    );
    expectTrained(r);
    await r.drive(trainTraffic(r, 16));
    expect(r.errors, isEmpty);
    final b = r.bench as Ddr3Ecp5PinBench;
    final first = b.gateHits;
    r.s.set('reset', 1);
    await r.s.cycles(8);
    r.s.set('reset', 0);
    await r.s.cycles(4);
    expect(r.high('init_done'), isFalse);
    await waitUntil(
      r.s,
      () =>
          r.high('cal_done') ||
          r.high('cal_failed') ||
          r.bench.violation != null,
      limit: 400000,
    );
    await r.s.cycles(80);
    expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
    expect(b.gateHits, greaterThan(first));
    await expectTrainedAndData(r, bursts: 24);
  }, timeout: const Timeout(Duration(minutes: 20)));
}
