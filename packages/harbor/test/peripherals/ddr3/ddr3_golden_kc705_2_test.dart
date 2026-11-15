import 'package:test/test.dart';

import 'ddr3_golden.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

/// Per lane: write DQS, gate, read DQS, write DQ, write latency, code.
const _want = [
  [10, 55, 12, 17, 0, 0],
  [20, 44, 12, 28, 0, 0],
  [10, 45, 4, 17, 0, 0],
  [20, 41, 13, 28, 0, 0],
];

void main() {
  tearDown(() async => endAndReset());

  test(
    'KC705 2 ranks seed 1 gives the golden lane results',
    () => checkGolden(
      kc705PhySetup('gold_kc705_2', ranks: 2, roundTripCapPs: 3500),
      seed: 1,
      want: _want,
      seam: const [96, 36, 17, 7, 11, 8],
      attempts: 1,
    ),
    timeout: const Timeout(Duration(minutes: 55)),
  );
}
