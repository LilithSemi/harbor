@Tags(['slow'])
library;

import 'package:test/test.dart';

import 'ddr3_kc705_wlat_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('a read fault in center on the first attempt only: the retry runs the '
      'chain at offset 0 and passes', () async {
    final r = await wlatRun(
      'kc705_wlat_retry',
      wlatBoardTrain,
      setup: (r) => wlatReadFault(r, untilAttempt: 1),
    );
    expect(r.out('cal_attempts'), 2);
    await expectWlatRight(r);
  }, timeout: const Timeout(Duration(minutes: 50)));
}
