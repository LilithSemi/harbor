import 'package:test/test.dart';

import 'ddr3_device_core.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'geo_ranks 1 on a two rank build sends nothing to rank 1, seed 3',
    () async {
      final r = await trainRun(hpSetup('hp_g1', ranks: 1), seed: 3);
      print('hp geo 1 seed 3: ${r.trainCycles} cycles');
      expect(benchDelays(r), goldenDelays);
      await expectTrainedAndData(r, bursts: 20);
      final rank1 = [
        for (final (s, c) in r.bench.commands)
          if (c.rank == 1 && c.op != Ddr3Op.nop) '$s: $c',
      ];
      expect(rank1, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
