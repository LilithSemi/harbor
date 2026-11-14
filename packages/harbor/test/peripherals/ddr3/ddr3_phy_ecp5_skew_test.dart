import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_phy_ecp5_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('OrangeCrab PHY stand-in, round trip 1.3 tCK, DQ 150 ps after DQS, '
      'SCLK one tCK late, DLL updates, seed 2', () async {
    const phy = Ddr3PhyEcp5Config(
      tCkPs: 2500,
      eclkBridge: true,
      dmRemapping: [1, 0],
      updateCycles: 3000,
    );
    final r = await trainRun(
      orangeCrabPhySetup(
        'ecp5_skew',
        phy: phy,
        rtTck: 1.3,
        pads: const Ddr3PadParams(dqsDqPs: 150),
      ),
      seed: 2,
      setup: (r) => (r.bench as Ddr3Ecp5PinBench).phase = 1,
    );
    final b = r.bench as Ddr3Ecp5PinBench;
    print(
      'ecp5 skew: ${r.trainCycles} cycles, gate ${b.gateHits} hit '
      '${b.gateMisses} miss, updates ${b.updates}, taps '
      '${[for (var l = 0; l < 2; l++) laneTaps(r, 0, l)]}',
    );
    await expectTrainedAndData(r, bursts: 40);
    expect(b.updates, greaterThan(0));
    expect(r.high('phy_upd_timeout'), isFalse);
    expect(r.high('phy_rd_fifo_err'), isFalse);
  }, timeout: const Timeout(Duration(minutes: 20)));
}
