import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('a gate that samples DQS with no fine step fails a round trip on a beat '
      'edge', () async {
    for (final ph in [0.5, 0.45]) {
      final r = await trainRun(
        ax7203PhySetup(
          'phy_fixed_gate',
          pads: Ddr3PadParams(readPhase: ph),
          train: const Ddr3TrainConfig(maxAttempts: 1),
          fault: Ddr3PhyXilinxFault.fixedGate,
        ),
        seed: 1,
      );
      print(
        'fixed gate phase $ph: failed ${r.high('cal_failed')} '
        'code ${r.out('cal_fail_code')}',
      );
      expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
      expect(r.high('cal_failed'), isTrue);
      await r.finish();
      await endAndReset();
    }
  }, timeout: const Timeout(Duration(minutes: 20)));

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
