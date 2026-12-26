import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_phy_ecp5_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('no DDRDLLA lock: error code 2, init never completes and the '
      'controller init times out', () async {
    final r = await Ddr3CoreRun.start(
      orangeCrabPhySetup('ecp5_nolock', initReadyTimeout: 6000),
      waitInit: false,
      setup: (r) => (r.bench as Ddr3Ecp5PinBench).lockNever = true,
    );
    await r.s.cycles(4096 + 200);
    expect(r.out('phy_init_err'), 2);
    expect(r.high('phy_dll_lock'), isFalse);
    expect(r.high('init_done'), isFalse);
    await r.s.cycles(6000);
    expect(r.high('init_failed'), isTrue);
    expect(r.high('init_done'), isFalse);
    expect(r.bench.commands, isEmpty);
    expect(r.bench.violation, isNull);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test(
    'lock in time: init completes with no flags',
    () async {
      final r = await Ddr3CoreRun.start(orangeCrabPhySetup('ecp5_lock'));
      expect(r.high('init_done'), isTrue);
      expect(r.out('phy_init_err'), 0);
      expect(r.high('phy_dll_lock'), isTrue);
      expect(r.high('phy_dll_lost'), isFalse);
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
