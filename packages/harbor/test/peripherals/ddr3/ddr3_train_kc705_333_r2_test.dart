import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_train_kc705_333.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'KC705 board PHY at tCK 3000, 2 ranks, seed 1',
    () async {
      final r = await trainRun(
        kc705At333Setup('kc705_333_r2', ranks: 2),
        seed: 1,
      );
      print(
        'kc705 333 r2: ${r.trainCycles} cycles, '
        'attempts ${r.out('cal_attempts')}',
      );
      await expectTrainedAndData(r, bursts: 40);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
