import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP PHY, fly-by, two ranks, Rtt_Nom and dynamic ODT, seed 1',
    () async {
      final r = await trainRun(hpSetup('hp'), seed: 1);
      print(
        'hp seed 1: ${r.trainCycles} cycles, '
        'attempts ${r.out('cal_attempts')}, debt ${r.maxTrainDebt}',
      );
      await expectTrainedAndData(r, bursts: 40);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
