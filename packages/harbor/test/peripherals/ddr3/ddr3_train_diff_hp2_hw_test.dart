import 'package:test/test.dart';

import 'ddr3_train_diff.dart';
import 'ddr3_train_diff_hp2.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP fly-by, two ranks: hardware taps equal the recorded window sequence',
    () async {
      final hw = await diffHw(
        hp2Setup,
        hp2Train,
        seed: hp2Seed,
        setupRun: hp2SetupRun,
      );
      expect(hw.lanes, hp2Hw.lanes);
      expect(hw.delays, hp2Hw.delays);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
