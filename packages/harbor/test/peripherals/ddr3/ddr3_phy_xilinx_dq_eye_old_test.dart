import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import 'ddr3_dq_eye_bench.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

/// The training of the KC705 board before the read beat search, on the
/// lane of [dq61Lane]: it passes, but leaves the late DQ at the IDELAYE2
/// floor, where random data reads lone pulses wrong on even beats, as on
/// the board. If the bench changes so that this no longer holds, the beat
/// search test no longer proves the fix.
void main() {
  tearDown(() async => endAndReset());

  test(
    'HP PHY stand-in, KC705 one lane one rank, the old training leaves a DQ eye '
    'cut at IDELAYE2 count 0 at the floor and random data fails there, seed 2',
    () async {
      final r = await trainRun(
        dq61Setup('phy_dq_eye_old', train: const Ddr3TrainConfig()),
        seed: 2,
        setup: (r) =>
            dq61Lane(r.pads! as Ddr3XilinxPadModel, rhoPs: dq61Rho2500),
      );
      expectTrained(r);
      expect(dq61Count(r), lessThanOrEqualTo(2));
      // Random data then reads lone pulses of the late DQ wrong on even
      // beats, and nothing else fails.
      await r.drive(trainTraffic(r, 64));
      await r.finish();
      expect(r.errors, isNotEmpty);
      expect(dq61OtherErrors(r), isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 25)),
  );
}
