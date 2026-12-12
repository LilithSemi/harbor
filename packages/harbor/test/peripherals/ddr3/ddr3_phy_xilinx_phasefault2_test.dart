import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('a PHY that acks a lane sweep before the last code is written fails '
      'training', () async {
    final r = await trainRun(
      ax7203PhySetup(
        'phy_early_code',
        train: const Ddr3TrainConfig(maxAttempts: 1),
        fault: Ddr3PhyXilinxFault.earlyCodeAck,
      ),
      seed: 1,
    );
    print(
      'early code ack: failed ${r.high('cal_failed')} '
      'code ${r.out('cal_fail_code')} lane ${r.out('cal_fail_lane')}',
    );
    expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
    expect(r.high('cal_failed'), isTrue);
    await r.finish();
  }, timeout: const Timeout(Duration(minutes: 20)));
}
