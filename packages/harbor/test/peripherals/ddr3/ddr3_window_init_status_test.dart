import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_window_driver.dart';
import 'ddr3_waist_driver.dart';

int _bit(int v, int b) => v >> b & 1;

void main() {
  tearDown(() async => endAndReset());

  test(
    'the window status tells a failed init from a running one',
    () async {
      final r = await Ddr3CoreRun.start(
        ax7203PhySetup(
          'win_nordy',
          initReadyTimeout: 6000,
          train: const Ddr3TrainConfig(
            runtimeTrainable: true,
            firmwareStart: true,
          ),
        ),
        waitInit: false,
        setup: (r) => (r.bench as Ddr3XilinxPinBench).rdyNever = true,
      );
      final win = WinDriver(r.s);
      // Init waits for RDY: nothing set yet.
      var st = await win.read(Ddr3TrainReg.status);
      expect(_bit(st, 28), 0, reason: 'init_done');
      expect(_bit(st, 29), 0, reason: 'init_failed');
      expect(_bit(st, 30), 0, reason: 'phy_init_timeout');
      expect(_bit(st, 31), 0, reason: 'phy_idelay_rdy');
      await r.s.cycles(4096 + 200);
      st = await win.read(Ddr3TrainReg.status);
      expect(_bit(st, 30), 1, reason: 'phy_init_timeout');
      expect(_bit(st, 29), 0, reason: 'init_failed');
      await r.s.cycles(6000);
      st = await win.read(Ddr3TrainReg.status);
      expect(_bit(st, 29), 1, reason: 'init_failed');
      expect(_bit(st, 30), 1, reason: 'phy_init_timeout');
      expect(_bit(st, 28), 0, reason: 'init_done');
      expect(_bit(st, 31), 0, reason: 'phy_idelay_rdy');
      expect(st >> 12 & 0xF, Ddr3CalState.idle.index);
      expect(r.high('init_failed'), isTrue);
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'the window status shows init done and RDY on a good PHY',
    () async {
      final r = await Ddr3CoreRun.start(
        ax7203PhySetup(
          'win_rdy',
          train: const Ddr3TrainConfig(
            runtimeTrainable: true,
            firmwareStart: true,
          ),
        ),
      );
      final win = WinDriver(r.s);
      final st = await win.read(Ddr3TrainReg.status);
      expect(_bit(st, 28), 1, reason: 'init_done');
      expect(_bit(st, 29), 0, reason: 'init_failed');
      expect(_bit(st, 30), 0, reason: 'phy_init_timeout');
      expect(_bit(st, 31), 1, reason: 'phy_idelay_rdy');
      expect(st >> 12 & 0xF, Ddr3CalState.firmware.index);
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
