import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_device_core.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'harbor_ddr3_bench.dart';

const _spartan = HarborFpgaTarget.spartan7(
  device: 'xc7s50',
  package: 'csga324',
);

/// The status flags of a sameClock build follow training, on the PHY
/// stand-in.
void main() {
  tearDown(Simulator.reset);

  test(
    'status follows training: init_done, then cal_done',
    () async {
      final board = HarborDdr3Board.artyS7();
      final ddr = HarborDdr3(
        board: board,
        baseAddress: 0x80000000,
        clockHz: 1000000000000 ~/ (4 * board.tCkPs),
        protocol: HarborFabricKind.axi4,
        target: _spartan,
        sameClock: true,
        phyStandIn: true,
        useSpd: false,
      );
      final top = Ddr3MemtestTop(ddr, bursts: 4);
      final clk = SimpleClockGenerator(20).clk;
      final device = Ddr3DeviceCore(
        Ddr3DeviceGeometry.fromConfig(board.config),
        Ddr3Timings.forPart(
          board.config.speedBin,
          board.config.density,
          board.tCkPs,
          deviceWidth: board.config.deviceWidth,
        ),
        ranks: board.config.ranks,
        powerUpResetCycles: 64,
        resetToCkeCycles: 64,
        sharedZq: true,
        wlSeed: 1,
      );
      final bench = Ddr3XilinxPinBench(
        clk,
        top,
        ddr.dfiConfig,
        board.xilinx!,
        device,
      );
      bench.pads = Ddr3XilinxPadModel(
        ddr.dfiConfig,
        tCkPs: board.tCkPs,
        p: const Ddr3PadParams(),
        taps: board.train.taps,
        seed: 1,
      )..bindDevice(device);
      final run = await Ddr3TopRun.start(
        top,
        fabricClock: clk,
        drive: {'start': 1},
      );
      var initFirst = false;
      var calBeforeInit = false;
      final done = await run.waitFabric(() {
        final init = run.high('init_done');
        final cal = run.high('cal_done');
        if (cal && !init) calBeforeInit = true;
        if (init && !cal) initFirst = true;
        return run.high('memtest_done') || run.high('cal_failed');
      }, limit: 400000);
      final calDone = run.high('cal_done');
      final calFailed = run.high('cal_failed');
      final mism = run.out('memtest_mismatches');
      bench.finish();
      await run.stop();
      expect(bench.violation, isNull, reason: '${bench.violation}');
      expect(initFirst, isTrue);
      expect(calBeforeInit, isFalse);
      expect(calFailed, isFalse);
      expect(calDone, isTrue);
      expect(done, isTrue);
      expect(mism, 0);
    },
    timeout: const Timeout(Duration(minutes: 25)),
  );

  test(
    'status follows training: cal_failed stays high',
    () async {
      final arty = HarborDdr3Board.artyS7();
      final ddr = HarborDdr3(
        board: arty,
        baseAddress: 0,
        clockHz: 1000000000000 ~/ (4 * arty.tCkPs),
        protocol: HarborFabricKind.axi4,
        target: _spartan,
        phyStandIn: true,
        fastInit: true,
        useSpd: false,
        sameClock: true,
      );
      final run = await Ddr3TopRun.start(
        Ddr3MemtestTop(ddr, bursts: 2),
        drive: {'sim_idelay_rdy': 1},
      );
      final failed = await run.waitDdr(
        () => run.high('cal_failed'),
        limit: 600000,
      );
      var dropped = false;
      for (var i = 0; i < 2000; i++) {
        await run.ddrClk.nextNegedge;
        if (!run.high('cal_failed')) dropped = true;
      }
      final done = run.high('cal_done');
      final init = run.high('init_done');
      await run.stop();
      expect(failed, isTrue);
      expect(dropped, isFalse);
      expect(done, isFalse);
      expect(init, isTrue);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
