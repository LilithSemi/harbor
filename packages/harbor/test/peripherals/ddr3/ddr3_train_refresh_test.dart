import 'package:test/test.dart';

import 'ddr3_device_core.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'refresh stays within the postpone limit in a long training',
    () async {
      // tREFI of 800 ns is 80 controller cycles.
      final r = await trainRun(hpSetup('hp_ref', tRefiPs: 800000), seed: 8);
      final refs = [0, 0];
      for (final (s, c) in r.bench.commands) {
        if (c.op == Ddr3Op.ref && s >= r.initCycle * 4) refs[c.rank]++;
      }
      print(
        'refresh: ${r.trainCycles} cycles, REF $refs, '
        'debt ${r.maxTrainDebt}',
      );
      await expectTrainedAndData(r, bursts: 20);
      final due = r.trainCycles ~/ 80;
      expect(refs[0], greaterThanOrEqualTo(due - 2));
      expect(refs[1], greaterThanOrEqualTo(due - 2));
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
