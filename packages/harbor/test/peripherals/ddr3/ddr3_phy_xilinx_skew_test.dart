import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HR PHY stand-in, DQ up to 0.35 half tCK after DQS, seed 4',
    () async {
      // Bit skew 400 ps around 0 and DQS 237 ps early: the latest DQ comes
      // 437 ps, 0.35 half tCK, after its DQS.
      final r = await trainRun(
        ax7203PhySetup('phy_dqs_dq', pads: const Ddr3PadParams(dqsDqPs: 237)),
        seed: 4,
      );
      print(
        'phy dqs to dq: ${r.trainCycles} cycles, '
        'taps ${[for (var l = 0; l < 4; l++) laneTaps(r, 0, l)]}',
      );
      await expectTrainedAndData(r, bursts: 24);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test('HR PHY that acks a lane sweep before the last code is written does not '
      'train to good reads, seed 4', () async {
    final r = await trainRun(
      ax7203PhySetup(
        'phy_dqs_dq_early',
        pads: const Ddr3PadParams(dqsDqPs: 237),
        fault: Ddr3PhyXilinxFault.earlyCodeAck,
      ),
      seed: 4,
    );
    final c = r.t.dfi;
    var readsOk = true;
    for (var l = 0; l < c.lanes; l++) {
      for (var b = 0; b < 8; b++) {
        readsOk &= r.pads!.readOk(0, l, b);
      }
    }
    print(
      'early code ack: failed ${r.high('cal_failed')} '
      'code ${r.out('cal_fail_code')} reads ok $readsOk',
    );
    expect(r.high('cal_failed') || !readsOk, isTrue);
    await r.finish();
  }, timeout: const Timeout(Duration(minutes: 20)));
}
