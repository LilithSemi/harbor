import 'package:test/test.dart';

import 'ddr3_train_diff.dart';
import 'ddr3_train_diff_hp2.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP fly-by, two ranks: window taps equal the recorded hardware sequence',
    () =>
        diffFw(hp2Setup, hp2Train, hp2Hw, seed: hp2Seed, setupRun: hp2SetupRun),
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
