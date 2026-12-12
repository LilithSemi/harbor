@Tags(['slow'])
library;

import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_kc705_wlat_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('a streamed burst one tCK off that loses its last 2 beats fails the '
      'stress pass, with no fly-by check', () async {
    final r = await wlatRun(
      'kc705_wlat_tail',
      const Ddr3TrainConfig(stressReads: 8, maxAttempts: 1),
      pads: const Ddr3PadParams(tckOffTailLost: true),
    );
    expect(r.high('cal_failed'), isTrue);
    expect(r.out('cal_fail_code'), Ddr3CalFail.stressNoEye.index);
    expect(r.out('cal_fail_lane'), 1);
  }, timeout: const Timeout(Duration(minutes: 30)));
}
