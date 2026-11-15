import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_golden.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';

void main() {
  void check(Ddr3CoreSetup t, int cap) {
    final phy = t.xilinx!;
    final half = phy.tCkPs ~/ 2;
    final reach = (cap + half - 1) ~/ half + 1;
    var widest = 0;
    for (var seed = 1; seed <= 40; seed++) {
      final pads = Ddr3XilinxPadModel(
        t.dfi,
        tCkPs: phy.tCkPs,
        seed: seed,
        roundTripCapPs: cap,
      );
      for (var r = 0; r < pads.rho.length; r++) {
        for (var l = 0; l < pads.rho[r].length; l++) {
          expect(pads.rho[r][l], lessThanOrEqualTo(cap));
          final c = pads.gateFor(r, l, phy) ~/ Ddr3PhyXilinxConfig.fineSteps;
          if (c > widest) widest = c;
          expect(c, lessThanOrEqualTo(reach), reason: 'seed $seed lane $l');
        }
      }
    }
    print('${t.name}: cap $cap reach $reach widest coarse $widest');
  }

  test('capped Arty pads never train the gate coarse step above reach', () {
    check(artyHwSetup('cap_arty'), 2000);
  });

  test('capped AX7203 pads never train the gate coarse step above reach', () {
    check(ax7203HwSetup('cap_ax'), 2500);
  });

  test('capped KC705 pads never train the gate coarse step above reach', () {
    check(kc705PhySetup('cap_kc', roundTripCapPs: 3500), 3500);
  });

  test('uncapped pads keep the wide spread', () {
    final t = artyHwSetup('cap_wide');
    final pads = Ddr3XilinxPadModel(t.dfi, tCkPs: 3000, seed: 1);
    expect(pads.rho.expand((e) => e).any((v) => v > 2000), isTrue);
  });
}
