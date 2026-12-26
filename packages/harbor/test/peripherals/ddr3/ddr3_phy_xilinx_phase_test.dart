import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HR PHY stand-in, read round trip on a beat edge with no delay, seed 1',
    () async {
      final r = await trainRun(
        ax7203PhySetup('phy_edge', pads: const Ddr3PadParams(readPhase: 0.5)),
        seed: 1,
      );
      print(
        'phy edge: ${r.trainCycles} cycles, attempts ${r.out('cal_attempts')} '
        'taps ${[for (var l = 0; l < 4; l++) laneTaps(r, 0, l)]}',
      );
      await expectTrainedAndData(r, bursts: 24);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
