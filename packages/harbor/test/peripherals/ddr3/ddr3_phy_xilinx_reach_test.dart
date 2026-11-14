import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HR PHY stand-in, read eyes far up the IDELAYE2 move the data a beat',
    () async {
      // At phase 0.2 the first eye is cut at tap 0, so training takes the
      // next one, about a beat of IDELAYE2 delay up.
      final r = await trainRun(
        ax7203PhySetup('phy_reach', pads: const Ddr3PadParams(readPhase: 0.2)),
        seed: 3,
      );
      final pads = r.pads! as Ddr3XilinxPadModel;
      var moved = 0;
      var most = 0;
      for (var l = 0; l < 4; l++) {
        for (var b = 0; b < 8; b++) {
          final d = pads.pointPs[(0, l, b)]!;
          if (d > most) most = d;
          if (pads.beatsAt(pads.dqAt(0, l, b, d)) >
              pads.beatsAt(pads.dqAt(0, l, b, 0))) {
            moved++;
          }
        }
      }
      print('phy reach: most ${most ~/ 78} taps, $moved bits moved a beat');
      expect(moved, greaterThan(0));
      await expectTrainedAndData(r, bursts: 24);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
