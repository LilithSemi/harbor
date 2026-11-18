import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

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
