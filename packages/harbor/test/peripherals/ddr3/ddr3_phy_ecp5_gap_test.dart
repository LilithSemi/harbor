import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('turnarounds at the seam gaps through the PHY: no drive overlap on the '
      'pins', () async {
    final r = await trainRun(orangeCrabPhySetup('ecp5_gap'), seed: 5);
    expectTrained(r);
    await r.drive(mixedTraffic(r, 64), inFlight: 8);
    await r.finish();
    expect(r.errors, isEmpty);
    final least = leastSpacing(r);
    print('least spacing $least');
    expectTightTurnarounds(r, least);
  }, timeout: const Timeout(Duration(minutes: 20)));
}
