import 'package:harbor/src/peripherals/ddr3/ddr3_compact.dart';
import 'package:test/test.dart';

import 'ddr3_golden.dart';
import 'ddr3_waist_driver.dart';

/// Per lane: write DQS, gate, read DQS, write DQ, write latency, code.
const _want = [
  [0, 26, 26, 0, 0, 0],
  [0, 30, 28, 0, 0, 0],
];

/// Per lane: read DQ taps of bits 0 to 7, then write DQ taps of bits 0 to 8.
const _bits = <List<int>>[
  [24, 23, 26, 25, 22, 21, 21, 24, 0, 0, 0, 0, 0, 0, 0, 0, 0],
  [14, 12, 15, 15, 13, 11, 12, 28, 0, 0, 0, 0, 0, 0, 0, 0, 0],
];

void main() {
  tearDown(() async => endAndReset());

  test(
    'Arty hw seed 1 gives the golden lane results',
    () => checkGolden(
      artyHwSetup('gold_arty_hw'),
      seed: 1,
      want: _want,
      bits: _bits,
      seam: const [96, 40, 6, 11, 7, 8],
      attempts: 1,
    ),
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'Arty hw seed 1 with the compact scheduler gives the golden lane '
    'results and passes traffic',
    () => checkGolden(
      artyHwSetup('gold_arty_hw_cmp', scheduler: HarborDdr3Scheduler.compact),
      seed: 1,
      want: _want,
      bits: _bits,
      seam: const [96, 40, 6, 11, 7, 8],
      attempts: 1,
      traffic: 40,
    ),
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
