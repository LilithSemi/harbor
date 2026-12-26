@Tags(['slow'])
library;

import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import 'ddr3_kc705_wlat_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'the fly-by check gives the lane one tCK late write latency 1',
    () async {
      final r = await wlatRun(
        'kc705_wlat_chain',
        const Ddr3TrainConfig(flyByLatCheck: true),
      );
      await expectWlatRight(r);
    },
    timeout: const Timeout(Duration(minutes: 30)),
  );
}
