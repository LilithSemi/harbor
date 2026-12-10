import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_dq_eye_bench.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

/// With the eye of the first model, the late DQ has less than `minEye` of
/// stress eye. The board training then fails in the stress pass with its own
/// code, and `cal_stress_pass` shows the pass.
void main() {
  tearDown(() async => endAndReset());

  test('HP PHY stand-in, KC705 one lane one rank, a stress eye shorter than '
      'minEye fails calibration with stressNoEye, seed 2', () async {
    final r = await trainRun(
      dq61Setup(
        'phy_dq_eye_fail',
        train: const Ddr3TrainConfig(
          maxAttempts: 1,
          deskewDump: true,
          readBeatSearch: true,
          stressReads: Ddr3Train.stressBursts,
        ),
      ),
      seed: 2,
      setup: (r) => dq61Lane(
        r.pads! as Ddr3XilinxPadModel,
        rhoPs: dq61Rho2500,
        eye: dq61EyeRound1,
      ),
      limit: 1200000,
    );
    expect(r.out('cal_stress_pass'), 1);
    await expectFailed(r, code: Ddr3CalFail.stressNoEye, lane: 0);
  }, timeout: const Timeout(Duration(minutes: 30)));
}
