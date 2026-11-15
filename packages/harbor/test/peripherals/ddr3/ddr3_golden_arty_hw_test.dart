import 'package:test/test.dart';

import 'ddr3_golden.dart';
import 'ddr3_waist_driver.dart';

/// Per lane: write DQS, gate, read DQS, write DQ, write latency, code.
const _want = [
  [0, 26, 26, 0, 0, 0],
  [0, 30, 28, 0, 0, 0],
];

void main() {
  tearDown(() async => endAndReset());

  test(
    'Arty hw seed 1 gives the golden lane results',
    () => checkGolden(
      artyHwSetup('gold_arty_hw'),
      seed: 1,
      want: _want,
      seam: const [96, 36, 6, 7, 7, 8],
      attempts: 1,
    ),
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
