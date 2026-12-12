import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import 'ddr3_dq_eye_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

/// The KC705 board PHY at tCK 3000 with two ranks, and the board training
/// with a short stress set. Both ranks have the lane of [dq61Lane], so the
/// late DQ of each rank takes the second fixed beat away from count 0.
void main() {
  tearDown(() async => endAndReset());

  test(
    'KC705 board training, tCK 3000, one lane, two ranks, the late DQ of each '
    'rank takes the second beat, seed 2',
    () async {
      final r = await trainRun(
        dq61Setup(
          'phy_dq_eye_333',
          ranks: 2,
          tCkPs: 3000,
          // The board training with the first stress wave only: the lone 1
          // at beat 4 after 4 beats of 0, the board case. With no per bit
          // write skew the writes need no wcenter, so the stress pass
          // follows center.
          train: const Ddr3TrainConfig(
            deskewDump: true,
            readBeatSearch: true,
            stressReads: 8,
          ),
          pads: const Ddr3PadParams(writeBitPs: 0, dmSkewPs: 0),
          skip: const {Ddr3CalState.wcenter, Ddr3CalState.dmCheck},
        ),
        seed: 2,
        setup: (r) {
          for (var rank = 0; rank < 2; rank++) {
            dq61Lane(
              r.pads! as Ddr3XilinxPadModel,
              rhoPs: dq61Rho3000,
              rank: rank,
            );
          }
        },
        limit: 2400000,
      );
      // With two ranks the bench takes the delays of a rank from its last
      // read, so each rank reads once with its trained delays first.
      await r.drive(trainTraffic(r, 16));
      expectTrained(r);
      final beat = r.s.dut.output('cal_desk_beat').value;
      final dw = r.t.dfi.dataWidth;
      for (var rank = 0; rank < 2; rank++) {
        expect(beat[rank * dw + dq61Bit].toInt(), 1, reason: 'rank $rank');
        expect(
          dq61Count(r, rank: rank),
          greaterThanOrEqualTo(8),
          reason: 'rank $rank',
        );
      }
      await r.finish();
      expect(r.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 35)),
  );
}
