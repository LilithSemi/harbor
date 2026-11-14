import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_train_window_driver.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'a phyupd request held high does not stop refresh',
    () async {
      final r = await trainRun(
        hrSetup('hr_s', small: true, phyupdAt: {1500}, phyupdStuck: true),
        seed: 27,
        limit: 100000,
      );
      print('stuck phyupd: ${r.trainCycles} cycles, debt ${r.maxTrainDebt}');
      expectTrained(r);
      expect(r.high('cal_phyupd_ignored'), isTrue);
      await r.finish();
      expect(r.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'a phyupd request that comes back after each window hits the watchdog',
    () async {
      // The request falls in its window and rises at once, every time, so
      // it is never ignored and no primitive gets the bus.
      final r = await trainRun(
        hrSetup(
          'hr_s',
          small: true,
          train: const Ddr3TrainConfig(watchdogCycles: 20000, maxAttempts: 1),
          phyupdAt: {for (var c = 1500; c < 60000; c++) c},
        ),
        seed: 28,
        limit: 60000,
      );
      print('phyupd storm: ${r.trainCycles} cycles, debt ${r.maxTrainDebt}');
      expect(r.maxTrainDebt, lessThanOrEqualTo(2));
      expect(r.high('cal_phyupd_ignored'), isFalse);
      await expectFailed(r, code: Ddr3CalFail.watchdog, lane: 0);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'firmware releases the bus while phyupd requests come back',
    () async {
      final r = await Ddr3CoreRun.start(
        hrSetup(
          'hr_s_fw',
          small: true,
          train: const Ddr3TrainConfig(
            runtimeTrainable: true,
            firmwareStart: true,
          ),
          phyupdAt: {for (var c = 1500; c < 60000; c++) c},
        ),
        seed: 29,
      );
      final w = WinDriver(r.s);
      await r.s.cycles(3000);
      await w.write(Ddr3TrainReg.cmd, Ddr3TrainCmd.release.index);
      var st = 0;
      for (var i = 0; i < 2000 && st >> 1 & 1 == 0; i++) {
        st = await w.read(Ddr3TrainReg.status);
      }
      expect(st >> 1 & 1, 1, reason: 'released');
      expect(r.high('cal_done'), isTrue);
      expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
      await r.finish();
      expect(r.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
