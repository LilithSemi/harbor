import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'a PHY with no write data lead cannot write a fly-by lane near tap 0',
    () async {
      final r = await trainRun(
        kc705PhySetup(
          'phy_nolead',
          ranks: 1,
          pads: flyBy0Pads,
          train: const Ddr3TrainConfig(maxAttempts: 1),
          fault: Ddr3PhyXilinxFault.noLead,
        ),
        seed: 31,
        setup: (r) => r.pads!.setFlyBy(0, 0, 40),
      );
      await expectFailed(r, code: Ddr3CalFail.writeNoEye, lane: 0);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
