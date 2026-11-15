import 'package:test/test.dart';

import 'ddr3_golden.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

/// Per lane: write DQS, gate, read DQS, write DQ, write latency, code.
const _want = [
  [0, 10, 18, 0, 0, 0],
  [0, 9, 22, 0, 0, 0],
];

/// Per lane: read DQ taps of bits 0 to 7, then write DQ taps of bits 0 to 8.
const _bits = <List<int>>[
  [30, 26, 36, 32, 24, 20, 22, 28, 0, 0, 0, 0, 0, 0, 0, 0, 0],
  [38, 32, 42, 44, 36, 30, 34, 28, 0, 0, 0, 0, 0, 0, 0, 0, 0],
];

void main() {
  tearDown(() async => endAndReset());

  test(
    'OrangeCrab seed 1 gives the golden lane results',
    () => checkGolden(
      orangeCrabPhySetup('gold_orangecrab'),
      seed: 1,
      want: _want,
      bits: _bits,
      seam: const [32, 76, 6, 1, 1, 8],
      attempts: 1,
    ),
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
