import 'package:test/test.dart';

import 'ddr3_golden.dart';
import 'ddr3_waist_driver.dart';

/// Per lane: write DQS, gate, read DQS, write DQ, write latency, code.
const _want = [
  [0, 41, 12, 0, 0, 0],
  [0, 27, 7, 0, 0, 0],
  [0, 27, 25, 0, 0, 0],
  [0, 45, 4, 0, 0, 0],
];

/// Per lane: read DQ taps of bits 0 to 7, then write DQ taps of bits 0 to 8.
const _bits = <List<int>>[
  [10, 9, 12, 11, 8, 7, 7, 10, 0, 0, 0, 0, 0, 0, 0, 0, 0],
  [6, 4, 7, 7, 5, 3, 4, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0],
  [21, 23, 20, 25, 24, 4, 22, 23, 0, 0, 0, 0, 0, 0, 0, 0, 0],
  [0, 0, 2, 3, 0, 4, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0],
];

void main() {
  tearDown(() async => endAndReset());

  test(
    'AX7203 seed 1 gives the golden lane results',
    () => checkGolden(
      ax7203HwSetup('gold_ax7203'),
      seed: 1,
      want: _want,
      bits: _bits,
      seam: const [96, 40, 6, 11, 7, 8],
      attempts: 1,
    ),
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
