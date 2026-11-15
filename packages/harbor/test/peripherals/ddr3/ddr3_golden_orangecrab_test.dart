import 'package:test/test.dart';

import 'ddr3_golden.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

/// Per lane: write DQS, gate, read DQS, write DQ, write latency, code.
const _want = [
  [0, 10, 18, 0, 0, 0],
  [0, 9, 22, 0, 0, 0],
];

void main() {
  tearDown(() async => endAndReset());

  test(
    'OrangeCrab seed 1 gives the golden lane results',
    () => checkGolden(
      orangeCrabPhySetup('gold_orangecrab'),
      seed: 1,
      want: _want,
      seam: const [32, 76, 6, 1, 1, 8],
      attempts: 1,
    ),
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
