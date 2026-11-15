import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'harbor_ddr3_bench.dart';

Future<Ddr3TopRun> _start({
  Map<String, int> drive = const {},
  Ddr3TrainConfig train = const Ddr3TrainConfig(),
}) {
  final arty = HarborDdr3Board.artyS7();
  final ddr = HarborDdr3(
    board: HarborDdr3Board.custom(
      name: 'arty-test',
      config: arty.config,
      xilinx: arty.xilinx,
      train: train,
    ),
    baseAddress: 0,
    clockHz: 100000000,
    protocol: HarborFabricKind.axi4,
    phyStandIn: true,
    fastInit: true,
    useSpd: false,
  );
  return Ddr3TopRun.start(Ddr3MemtestTop(ddr, bursts: 2), drive: drive);
}

/// The 7-series PHY status ports and the training status of [HarborDdr3] on
/// the PHY stand-in, with no pad model.
void main() {
  tearDown(Simulator.reset);

  test('no IDELAYCTRL RDY: phy_init_timeout sets and init stays low', () async {
    final run = await _start();
    await run.waitDdr(() => run.high('phy_init_timeout'), limit: 5000);
    final rdy = run.high('phy_idelay_rdy');
    final lost = run.high('phy_rdy_lost');
    final timeout = run.high('phy_init_timeout');
    final init = run.high('init_done');
    await run.stop();
    expect(timeout, isTrue);
    expect(rdy, isFalse);
    expect(lost, isFalse);
    expect(init, isFalse);
  });

  test('RDY then lost RDY: phy_idelay_rdy and phy_rdy_lost', () async {
    final run = await _start(drive: {'sim_idelay_rdy': 1});
    await run.waitDdr(() => run.high('phy_idelay_rdy'), limit: 200);
    final rdy = run.high('phy_idelay_rdy');
    final before = run.high('phy_rdy_lost');
    run.set('sim_idelay_rdy', 0);
    await run.waitDdr(() => run.high('phy_rdy_lost'), limit: 50);
    final lost = run.high('phy_rdy_lost');
    final timeout = run.high('phy_init_timeout');
    final fifo = run.high('phy_rank_fifo_err');
    await run.stop();
    expect(rdy, isTrue);
    expect(before, isFalse);
    expect(lost, isTrue);
    expect(timeout, isFalse);
    expect(fifo, isFalse);
  });

  test(
    'training with no read data fails with a code, a lane and a state',
    () async {
      final run = await _start(drive: {'sim_idelay_rdy': 1});
      var maxTrainDebt = 0;
      final failed = await run.waitDdr(() {
        final d = run.top.output('train_refresh_debt').value;
        if (d.isValid && d.toInt() > maxTrainDebt) maxTrainDebt = d.toInt();
        return run.high('cal_failed');
      }, limit: 600000);
      final done = run.high('cal_done');
      final code = run.out('cal_fail_code');
      final state = run.out('cal_state');
      final attempts = run.out('cal_attempts');
      final lanePass = run.out('cal_lane_pass');
      final laneDone = run.out('cal_lane_done');
      final laneCode = run.top.output('cal_lane_code').value.isValid;
      final debt = run.top.output('train_refresh_debt').value.isValid;
      await run.stop();
      expect(failed, isTrue);
      expect(maxTrainDebt, greaterThan(0), reason: 'train_refresh_debt');
      expect(maxTrainDebt, greaterThan(0), reason: 'train_refresh_debt');
      expect(done, isFalse);
      expect(code, isNot(Ddr3CalFail.none.index));
      expect(state, Ddr3CalState.failed.index);
      expect(attempts, greaterThan(0));
      expect(lanePass, 0);
      expect(laneDone, isNot(3));
      expect(laneCode, isTrue);
      expect(debt, isTrue);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
