import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_controller.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'harbor_ddr3_bench.dart';

/// Status ports of [HarborDdr3] on a fast sim build.
void main() {
  tearDown(Simulator.reset);

  test(
    'KC705 with no SPD device: spd_done, spd_status and mux_reset_n',
    () async {
      final ddr = HarborDdr3(
        board: HarborDdr3Board.kc705(),
        baseAddress: 0,
        clockHz: 100000000,
        protocol: HarborFabricKind.axi4,
        fastSim: true,
      );
      final top = Ddr3MemtestTop(ddr, bursts: 4);
      final run = await Ddr3TopRun.start(
        top,
        drive: {'start': 1, 'i2c_scl_in': 1, 'i2c_sda_in': 1},
      );
      var sawMuxLow = false;
      final done = await run.waitFabric(() {
        sawMuxLow |= !run.high('mux_reset_n');
        return run.high('memtest_done');
      }, limit: 400000);
      final spdDone = run.high('spd_done');
      final spdStatus = run.out('spd_status');
      final mism = run.out('memtest_mismatches');
      final initDone = run.high('init_done');
      await run.stop();
      expect(done, isTrue);
      expect(spdDone, isTrue);
      expect(spdStatus, isNot(0), reason: 'a bus with no device must fail');
      expect(sawMuxLow, isTrue, reason: 'the mux reset pulses low');
      expect(initDone, isTrue);
      expect(mism, 0);
    },
  );

  test(
    'a read past the DRAM sets sched_err, its cause and bus_error',
    () async {
      final ddr = HarborDdr3(
        config: const HarborDdrConfig.artyS7(),
        baseAddress: 0,
        clockHz: 100000000,
        ckPeriodPs: 2500,
        protocol: HarborFabricKind.axi4,
        fastSim: true,
      );
      final top = Ddr3MemtestTop(ddr, bursts: 2, base: ddr.config.size);
      final run = await Ddr3TopRun.start(top, drive: {'start': 1});
      final before = [run.high('sched_err'), run.high('bus_error')];
      await run.waitFabric(() => run.high('memtest_done'), limit: 200000);
      final after = [run.high('sched_err'), run.high('bus_error')];
      final cause = run.out('sched_err_cause');
      final errs = run.out('memtest_bus_errors');
      await run.stop();
      expect(before, [false, false]);
      expect(after, [true, true]);
      expect(cause >> (Ddr3Controller.errWidth - 1) & 1, 1);
      expect(errs, greaterThan(0));
    },
  );

  test(
    'refresh_debt, queue_count and init_done run on a fast sim build',
    () async {
      final ddr = HarborDdr3(
        config: const HarborDdrConfig.artyS7(),
        baseAddress: 0,
        clockHz: 100000000,
        ckPeriodPs: 2500,
        protocol: HarborFabricKind.axi4,
        fastSim: true,
      );
      final top = Ddr3MemtestTop(ddr, bursts: 4);
      final run = await Ddr3TopRun.start(top, drive: {'start': 1});
      var maxDebt = 0;
      var maxQueue = 0;
      await run.waitFabric(() {
        final d = top.output('refresh_debt').value;
        if (d.isValid && d.toInt() > maxDebt) maxDebt = d.toInt();
        final q = top.output('queue_count').value;
        if (q.isValid && q.toInt() > maxQueue) maxQueue = q.toInt();
        return run.high('memtest_done');
      }, limit: 200000);
      // Refresh goes on after the traffic, so sample the debt on the
      // controller clock for a few refresh intervals.
      await run.waitDdr(() {
        final d = top.output('refresh_debt').value;
        if (d.isValid && d.toInt() > maxDebt) maxDebt = d.toInt();
        return false;
      }, limit: 4000);
      final calDone = run.high('cal_done');
      final calFailed = run.high('cal_failed');
      await run.stop();
      expect(maxQueue, greaterThan(0));
      expect(maxDebt, inInclusiveRange(1, 8));
      expect(calDone, isTrue);
      expect(calFailed, isFalse);
    },
  );
}
