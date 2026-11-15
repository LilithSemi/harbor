import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_device_core.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'harbor_ddr3_bench.dart';

/// The Arty S7 board on the 7-series PHY stand-in with the pad model, the
/// device model and hardware training, and a memory test behind the bus
/// port.
void main() {
  tearDown(Simulator.reset);

  test(
    'Arty S7 trains on the PHY stand-in and passes a memory test',
    () async {
      final board = HarborDdr3Board.artyS7();
      final ddr = HarborDdr3(
        board: board,
        baseAddress: 0,
        clockHz: 100000000,
        protocol: HarborFabricKind.axi4,
        phyStandIn: true,
        useSpd: false,
      );
      final top = Ddr3MemtestTop(ddr, bursts: 4);
      final fabricClk = SimpleClockGenerator(20).clk;
      final ddrClk = SimpleClockGenerator(20).clk;
      final c = ddr.dfiConfig;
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
      final bench = Ddr3XilinxPinBench(ddrClk, top, c, board.xilinx!, device);
      bench.pads = Ddr3XilinxPadModel(
        c,
        tCkPs: board.tCkPs,
        p: const Ddr3PadParams(),
        taps: board.train.taps,
        seed: 1,
      )..bindDevice(device);
      final run = await Ddr3TopRun.start(
        top,
        fabricClock: fabricClk,
        ddrClock: ddrClk,
        drive: {'start': 1},
      );
      final done = await run.waitFabric(
        () => run.high('memtest_done') || run.high('cal_failed'),
        limit: 400000,
      );
      final calDone = run.high('cal_done');
      final calFailed = run.high('cal_failed');
      final overlap = run.high('phy_dly_overlap');
      final mism = run.out('memtest_mismatches');
      final errs = run.out('memtest_bus_errors');
      bench.finish();
      await run.stop();
      expect(bench.violation, isNull, reason: '${bench.violation}');
      expect(calFailed, isFalse);
      expect(overlap, isFalse, reason: 'training sends no read with a delay');
      expect(calDone, isTrue);
      expect(done, isTrue);
      expect(mism, 0);
      expect(errs, 0);
    },
    timeout: const Timeout(Duration(minutes: 25)),
  );
}
