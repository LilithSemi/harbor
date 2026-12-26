import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'HP PHY stand-in, KC705 two ranks train to their own delays, seed 1',
    () async {
      // Small bit skews, so the lane steps alone center every bit and the
      // per bit sweeps can be left out to keep the run short.
      final r = await trainRun(
        kc705PhySetup(
          'phy_hp2r',
          pads: const Ddr3PadParams(bitSkewPs: 100, writeBitPs: 70),
          skip: const {Ddr3CalState.deskew, Ddr3CalState.wcenter},
        ),
        seed: 1,
      );
      print(
        'phy hp 2 ranks: ${r.trainCycles} cycles, '
        'attempts ${r.out('cal_attempts')}, wlat ${r.out('cal_lane_wlat')}',
      );
      expectTrained(r);
      for (var l = 0; l < r.t.dfi.lanes; l++) {
        expect(laneTaps(r, 0, l), isNot(laneTaps(r, 1, l)));
      }
      await r.finish();
      expect(r.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
