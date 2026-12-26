@Tags(['slow'])
library;

import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import 'ddr3_kc705_wlat_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('with no fly-by check, wlane keeps write latency 0 on a lane one tCK '
      'late and training passes with its DQS a whole tCK off', () async {
    final r = await wlatRun('kc705_wlat_old', const Ddr3TrainConfig());
    expect(r.high('cal_done'), isTrue);
    expect(r.high('cal_failed'), isFalse);
    expect(wlatOf(r, 1), 0);
    // tDQSS allows a quarter tCK.
    final e = r.pads!.dqssError(0, 1);
    expect(e.abs() * 4, greaterThan(r.t.config.tCkPs), reason: '$e ps');
    await r.finish();
  }, timeout: const Timeout(Duration(minutes: 30)));
}
