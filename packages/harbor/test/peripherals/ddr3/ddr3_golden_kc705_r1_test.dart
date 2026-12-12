import 'package:test/test.dart';

import 'ddr3_golden.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

/// Per lane: write DQS, gate, read DQS, write DQ, write latency, code.
const _want = [
  [10, 55, 12, 17, 0, 0],
  [20, 44, 12, 28, 0, 0],
];

/// Per lane: read DQ taps of bits 0 to 7, then write DQ taps of bits 0 to 8.
const _bits = <List<int>>[
  [0, 0, 0, 0, 12, 10, 11, 0, 9, 6, 7, 10, 5, 13, 11, 8, 9],
  [0, 0, 1, 1, 0, 0, 0, 12, 20, 15, 18, 21, 19, 22, 24, 17, 20],
];

void main() {
  tearDown(() async => endAndReset());

  test(
    'KC705 1 rank build seed 1 gives the golden lane results',
    () => checkGolden(
      kc705PhySetup(
        'gold_kc705_r1',
        ranks: 1,
        config: kc705Small1,
        capPads: true,
      ),
      seed: 1,
      want: _want,
      bits: _bits,
      seam: const [96, 40, 6, 11, 11, 8],
      attempts: 1,
    ),
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
