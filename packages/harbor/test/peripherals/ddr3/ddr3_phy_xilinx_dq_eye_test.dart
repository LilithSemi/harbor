import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import 'ddr3_dq_eye_bench.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP PHY stand-in, KC705 one lane one rank, the board training puts a DQ eye '
    'cut at IDELAYE2 count 0 on its next beat and reads random data with '
    'no error, seed 2',
    () async {
      final r = await trainRun(
        dq61Setup('phy_dq_eye', train: HarborDdr3Board.kc705().train),
        seed: 2,
        setup: (r) =>
            dq61Lane(r.pads! as Ddr3XilinxPadModel, rhoPs: dq61Rho2500),
        limit: 1200000,
      );
      expectTrained(r);
      expect(r.s.dut.output('cal_desk_beat').value[dq61Bit].toInt(), 1);
      expect(dq61Count(r), greaterThanOrEqualTo(8));
      await expectTrainedAndData(r, bursts: 64);
    },
    timeout: const Timeout(Duration(minutes: 40)),
  );
}
