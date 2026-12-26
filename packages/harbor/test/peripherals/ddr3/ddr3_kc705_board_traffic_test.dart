import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_train_kc705_333.dart';
import 'ddr3_waist_driver.dart';

/// The KC705 board training (beat search, stress pass after dmCheck) on a
/// two rank build with one rank fitted, as on the board, then random
/// traffic of every size through the normal path.
void main() {
  tearDown(() async => endAndReset());

  test(
    'KC705 board training, two rank build, one rank fitted, then traffic',
    () async {
      final board = HarborDdr3Board.kc705();
      final r = await trainRun(
        kc705PhySetup(
          'kc705_board_traffic',
          ranks: 1,
          config: kc705SmallAt333,
          capPads: true,
          // The first stress wave only, to keep the run short.
          train: Ddr3TrainConfig(
            deskewDump: board.train.deskewDump,
            readBeatSearch: board.train.readBeatSearch,
            stressReads: 8,
          ),
          xilinx: board.xilinx!,
        ),
        seed: 1,
        limit: 3000000,
      );
      expect(r.out('cal_stress_pass'), 1);
      // The bench takes the delays from the last read, and training ends on
      // a center sweep, so traffic comes before the pad checks.
      await r.drive(trainTraffic(r, 40));
      expectTrained(r);
      await r.finish();
      expect(r.errors, isEmpty);
      expect(r.liveBeats, greaterThan(4));
    },
    timeout: const Timeout(Duration(minutes: 35)),
  );
}
