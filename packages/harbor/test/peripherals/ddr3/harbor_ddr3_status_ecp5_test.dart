import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'harbor_ddr3_bench.dart';

Future<Ddr3TopRun> _start(
  Ddr3PhyEcp5Config p, {
  Map<String, int> drive = const {},
  bool fastInit = false,
}) {
  final board = HarborDdr3Board.custom(
    name: 'oc-test',
    config: const HarborDdrConfig.orangeCrab(),
    ecp5: p,
    train: Ddr3TrainConfig(
      taps: p.readTaps,
      tapPs: p.stepPs,
      dlyTimeout: Ddr3PhyEcp5.dlyAckMax(p) + 8,
    ),
  );
  final ddr = HarborDdr3(
    board: board,
    baseAddress: 0,
    clockHz: 100000000,
    protocol: HarborFabricKind.axi4,
    phyStandIn: true,
    fastInit: fastInit,
  );
  return Ddr3TopRun.start(
    Ddr3MemtestTop(ddr, bursts: 2),
    drive: {'sim_pll_locked': 1, 'sim_dll_lock': 1, ...drive},
  );
}

/// The ECP5 PHY status ports of [HarborDdr3] on the PHY stand-in.
void main() {
  tearDown(Simulator.reset);

  test('no PLL lock: phy_init_err is 1', () async {
    final run = await _start(
      const Ddr3PhyEcp5Config(tCkPs: 2500, pllLockTimeout: 200),
      drive: {'sim_pll_locked': 0},
    );
    await run.waitDdr(() => run.out('phy_init_err') != 0, limit: 400);
    final err = run.out('phy_init_err');
    final init = run.high('init_done');
    await run.stop();
    expect(err, 1);
    expect(init, isFalse);
  });

  test('no DDRDLLA lock: phy_init_err is 2 and phy_dll_lock is low', () async {
    final run = await _start(
      const Ddr3PhyEcp5Config(tCkPs: 2500, dllLockTimeout: 200),
      drive: {'sim_dll_lock': 0},
    );
    await run.waitDdr(() => run.out('phy_init_err') != 0, limit: 2000);
    final err = run.out('phy_init_err');
    final lock = run.high('phy_dll_lock');
    await run.stop();
    expect(err, 2);
    expect(lock, isFalse);
  });

  test('locks lost after init: phy_pll_lost and phy_dll_lost', () async {
    final run = await _start(const Ddr3PhyEcp5Config(tCkPs: 2500));
    await run.waitDdr(() => run.high('phy_dll_lock'), limit: 100);
    await run.waitDdr(() => false, limit: 1500);
    final before = [run.high('phy_pll_lost'), run.high('phy_dll_lost')];
    run.set('sim_pll_locked', 0);
    await run.waitDdr(() => run.high('phy_pll_lost'), limit: 20);
    final pll = [run.high('phy_pll_lost'), run.high('phy_dll_lost')];
    run.set('sim_dll_lock', 0);
    await run.waitDdr(() => run.high('phy_dll_lost'), limit: 20);
    final dll = run.high('phy_dll_lost');
    await run.stop();
    expect(before, [false, false]);
    expect(pll, [true, false]);
    expect(dll, isTrue);
  });

  test('no phyupd answer during init: phy_upd_timeout', () async {
    final run = await _start(
      const Ddr3PhyEcp5Config(tCkPs: 2500, updateCycles: 256),
    );
    final hit = await run.waitDdr(
      () => run.high('phy_upd_timeout'),
      limit: 12000,
    );
    await run.stop();
    expect(hit, isTrue);
  });

  // The overflow of the read buffer needs a stream of data groups that
  // the PHY alone drives, see ddr3_phy_ecp5_flags_test. Here the port shows
  // the flag low and valid.
  test('no data groups: phy_rd_fifo_err stays low', () async {
    final run = await _start(const Ddr3PhyEcp5Config(tCkPs: 2500));
    await run.waitDdr(() => false, limit: 3000);
    final v = run.top.output('phy_rd_fifo_err').value;
    await run.stop();
    expect(v, LogicValue.zero);
  });

  test(
    'training reads with no data: phy_rd_underflow',
    () async {
      final run = await _start(const Ddr3PhyEcp5Config(tCkPs: 2500));
      final hit = await run.waitDdr(
        () => run.high('phy_rd_underflow'),
        limit: 400000,
      );
      await run.stop();
      expect(hit, isTrue);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
