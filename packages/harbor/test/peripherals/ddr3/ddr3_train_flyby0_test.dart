import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'fly-by of 0 to 150 ps levels in the right tCK',
    () async {
      for (final seed in [31, 32]) {
        final r = await trainRun(
          hpSetup(
            'hp_f0',
            ranks: 1,
            perBit: false,
            pads: const Ddr3PadParams(
              flyByLoPs: 0,
              flyByHiPs: 150,
              bitSkewPs: 100,
              writeBitPs: 70,
            ),
          ),
          seed: seed,
          // CK of lane 0 at 40 ps: one 0 before the edge, so lane 0 levels
          // one tCK late. At 80 ps tap 1 falls in the jitter band and the
          // seed picks the tCK.
          setup: (r) => r.pads!.setFlyBy(0, 0, 40),
        );
        print(
          'fly-by 0 seed $seed: ${r.trainCycles} cycles, '
          'fly-by ${r.pads!.flyBy[0]}, wlat ${r.out('cal_lane_wlat')}',
        );
        expectTrained(r);
        expect(r.out('cal_lane_wlat') & 3, 3);
        await r.finish();
        expect(r.errors, isEmpty);
        await endAndReset();
      }
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
