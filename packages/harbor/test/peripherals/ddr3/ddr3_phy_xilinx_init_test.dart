import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('no IDELAYCTRL RDY: the PHY flags it, init never completes and the '
      'controller init times out', () async {
    final r = await Ddr3CoreRun.start(
      ax7203PhySetup('phy_nordy', initReadyTimeout: 6000),
      waitInit: false,
      setup: (r) => (r.bench as Ddr3XilinxPinBench).rdyNever = true,
    );
    await r.s.cycles(4096 + 200);
    expect(r.high('phy_init_timeout'), isTrue);
    expect(r.high('phy_idelay_rdy'), isFalse);
    expect(r.high('init_done'), isFalse);
    expect(r.high('init_failed'), isFalse);
    await r.s.cycles(6000);
    expect(r.high('init_failed'), isTrue);
    expect(r.high('init_done'), isFalse);
    expect(r.bench.commands, isEmpty);
    expect(r.bench.violation, isNull);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test(
    'RDY in time: init completes with no flags',
    () async {
      final r = await Ddr3CoreRun.start(ax7203PhySetup('phy_rdy'));
      expect(r.high('init_done'), isTrue);
      expect(r.high('phy_init_timeout'), isFalse);
      expect(r.high('phy_idelay_rdy'), isTrue);
      expect(r.high('phy_rdy_lost'), isFalse);
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
