import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_phy_ecp5_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('DQ cells one SCLK slower than the command cells with dqCellSlots 0: '
      'the writes miss and training fails', () async {
    const phy = Ddr3PhyEcp5Config.orangeCrab();
    final r = await trainRun(
      orangeCrabPhySetup('ecp5_cell0', train: ecp5Train(phy, maxAttempts: 1)),
      seed: 6,
      setup: (r) => (r.bench as Ddr3Ecp5PinBench).dqCellLate = 2,
    );
    expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
    expect(r.high('cal_failed'), isTrue);
    expect(
      Ddr3CalFail.values[r.out('cal_fail_code')],
      isNot(Ddr3CalFail.gateNoWindow),
    );
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('reads later than readSlack allows: the gate sees no data and '
      'normal reads set phy_rd_underflow', () async {
    final r = await trainRun(
      orangeCrabPhySetup('ecp5_slow'),
      seed: 6,
      setup: (r) => (r.bench as Ddr3Ecp5PinBench).readLate = 32,
    );
    expect(r.high('cal_failed'), isTrue);
    expect(
      Ddr3CalFail.values[r.out('cal_fail_code')],
      Ddr3CalFail.gateNoWindow,
    );
    expect(r.high('phy_rd_underflow'), isFalse);
    await r.drive(trainTraffic(r, 8));
    expect(r.high('phy_rd_underflow'), isTrue);
  }, timeout: const Timeout(Duration(minutes: 20)));
}
