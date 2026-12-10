@Tags(['slow'])
library;

import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_kc705_wlat_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'a read fault in center on attempts 1 and 2: attempt 3 at +1 fails on '
    'the chain, and attempt 4 at -1, every lane a tCK early, is rejected',
    () async {
      final r = await wlatRun(
        'kc705_wlat_minus',
        wlatBoardTrain,
        setup: (r) => wlatReadFault(r, untilAttempt: 2),
      );
      expect(r.out('cal_attempts'), 4);
      expect(r.high('cal_failed'), isTrue);
      // The streamed stress pass rejects the -1 attempt.
      expect(r.out('cal_fail_code'), Ddr3CalFail.stressNoEye.index);
      // The last attempt ran at -1: lane 0 at -1 and lane 1 at 0.
      expect(wlatOf(r, 0), -1);
      expect(wlatOf(r, 1), 0);
    },
    timeout: const Timeout(Duration(minutes: 55)),
  );
}
