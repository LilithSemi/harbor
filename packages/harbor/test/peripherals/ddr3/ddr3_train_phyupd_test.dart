import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'a phyupd request held high does not stop refresh',
    () async {
      final r = await trainRun(
        hrSetup('hr_s', small: true, phyupdAt: {1500}, phyupdStuck: true),
        seed: 27,
        limit: 100000,
      );
      print('stuck phyupd: ${r.trainCycles} cycles, debt ${r.maxTrainDebt}');
      expectTrained(r);
      await r.finish();
      expect(r.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
