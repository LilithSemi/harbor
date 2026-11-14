import 'package:test/test.dart';

import 'ddr3_device_core.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'geo_ranks 1 on a two rank build sends nothing to rank 1, seeds 6 and 7',
    () async {
      for (final seed in [6, 7]) {
        final r = await trainRun(hpSetup('hp_g1', ranks: 1), seed: seed);
        print('hp geo 1 seed $seed: ${r.trainCycles} cycles');
        if (seed == goldenSeed) {
          print(benchDelays(r));
          expect(benchDelays(r), goldenDelays);
        }
        await expectTrainedAndData(r, bursts: seed == 6 ? 20 : 0);
        final rank1 = [
          for (final (s, c) in r.bench.commands)
            if (c.rank == 1 && c.op != Ddr3Op.nop) '$s: $c',
        ];
        expect(rank1, isEmpty);
        await endAndReset();
      }
    },
    timeout: const Timeout(Duration(minutes: 28)),
  );
}
