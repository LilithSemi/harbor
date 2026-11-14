import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP PHY stand-in, read round trip near a beat edge, seed 2',
    () async {
      final r = await trainRun(
        kc705PhySetup(
          'phy_edge_hp',
          ranks: 1,
          pads: const Ddr3PadParams(readPhase: 0.45),
        ),
        seed: 2,
      );
      print(
        'phy edge hp: ${r.trainCycles} cycles, '
        'taps ${[for (var l = 0; l < 2; l++) laneTaps(r, 0, l)]}',
      );
      await expectTrainedAndData(r, bursts: 24);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
