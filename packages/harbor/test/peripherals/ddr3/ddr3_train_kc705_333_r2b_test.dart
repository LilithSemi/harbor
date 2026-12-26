import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_phy_xilinx_load.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_kc705_333.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'KC705 board PHY at tCK 3000, 2 ranks, loaded delays carry data, seed 1',
    () async {
      final r = await Ddr3CoreRun.start(
        kc705At333Setup(
          'kc705_333_r2b',
          ranks: 2,
          train: const Ddr3TrainConfig(
            runtimeTrainable: true,
            firmwareStart: true,
          ),
        ),
        seed: 1,
      );
      await loadCenters(r);
      await r.drive(trainTraffic(r, 40));
      await r.finish();
      expect(r.errors, isEmpty);
      expect(r.liveBeats, greaterThan(4));
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
