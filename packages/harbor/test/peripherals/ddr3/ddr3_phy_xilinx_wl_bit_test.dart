import 'package:test/test.dart';

import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('HP PHY stand-in, KC705 one rank, the leveling result on a DQ other '
      'than DQ0 trains, seed 2', () async {
    // Lane l gives the result on DQ (3l + 1) mod 8 only.
    final bits = [for (var l = 0; l < 8; l++) 1 << ((3 * l + 1) % 8)];
    final r = await trainRun(
      kc705PhySetup('phy_wl_bit', ranks: 1),
      seed: 2,
      setup: (r) => (r.bench as Ddr3XilinxPinBench).wlBits = bits,
    );
    await expectTrainedAndData(r, bursts: 0);
  }, timeout: const Timeout(Duration(minutes: 20)));
}
