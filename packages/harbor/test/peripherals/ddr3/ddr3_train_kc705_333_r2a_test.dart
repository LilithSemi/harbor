import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_kc705_333.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'KC705 board PHY at tCK 3000, 2 ranks train to their own delays, seed 1',
    () async {
      // Small bit skews, so the lane steps alone center every bit and the
      // per bit sweeps can be left out. The 1 rank run does them.
      final r = await trainRun(
        kc705At333Setup(
          'kc705_333_r2a',
          ranks: 2,
          pads: const Ddr3PadParams(bitSkewPs: 100, writeBitPs: 70),
          skip: const {Ddr3CalState.deskew, Ddr3CalState.wcenter},
        ),
        seed: 1,
      );
      print(
        'kc705 333 r2a: ${r.trainCycles} cycles, '
        'attempts ${r.out('cal_attempts')}',
      );
      expectTrained(r);
      for (var l = 0; l < r.t.dfi.lanes; l++) {
        expect(laneTaps(r, 0, l), isNot(laneTaps(r, 1, l)));
      }
      await expectTrainedAndData(r, bursts: 16);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
