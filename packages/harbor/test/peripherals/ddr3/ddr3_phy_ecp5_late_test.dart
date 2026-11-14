import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:test/test.dart';

import 'ddr3_phy_ecp5_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('reads 6 slots later than assumed, inside readSlack, and DQ cells one '
      'SCLK slower than the command cells with dqCellSlots 2, gearbox start '
      '2 slots late: training and data pass', () async {
    const phy = Ddr3PhyEcp5Config(
      tCkPs: 2500,
      eclkBridge: true,
      dmRemapping: [1, 0],
      dqCellSlots: 2,
    );
    final r = await trainRun(
      orangeCrabPhySetup('ecp5_late', phy: phy),
      seed: 6,
      setup: (r) => (r.bench as Ddr3Ecp5PinBench)
        ..readLate = 6
        ..dqCellLate = 2
        ..phase = 2,
    );
    print('ecp5 late: ${r.trainCycles} cycles');
    await expectTrainedAndData(r, bursts: 40);
    expect(r.high('phy_rd_underflow'), isFalse);
    expect(r.high('phy_rd_fifo_err'), isFalse);
  }, timeout: const Timeout(Duration(minutes: 20)));
}
