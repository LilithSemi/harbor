import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_phy_xilinx_load.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'with no turnaround gaps the PHY and the device drive a lane at once',
    () async {
      final r = await Ddr3CoreRun.start(
        kc705PhySetup(
          'phy_nogap',
          train: const Ddr3TrainConfig(
            runtimeTrainable: true,
            firmwareStart: true,
          ),
          fault: Ddr3PhyXilinxFault.noTurnaroundGap,
        ),
        seed: 1,
        ageCap: 2,
      );
      expect(r.t.dfi.rdWrGap, 0);
      expect(r.t.dfi.wrRdGap, 0);
      await loadCenters(r);
      await r.drive(mixedTraffic(r, 48), inFlight: 8);
      expect(r.bench.violation, isNotNull);
      expect('${r.bench.violation}', contains('drive a lane'));
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
