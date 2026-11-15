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

void main() {
  tearDown(() async => endAndReset());

  test(
    'AX7203 seed 1 gives the golden lane results',
    () => checkGolden(
      ax7203HwSetup('gold_ax7203'),
      seed: 1,
      want: _want,
      seam: const [96, 36, 6, 7, 7, 8],
      attempts: 1,
    ),
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
