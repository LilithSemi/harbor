import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_window_driver.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'window commands reach the hardware taps',
    () async {
      const fw = Ddr3TrainConfig(runtimeTrainable: true, firmwareStart: true);
      final b = await Ddr3CoreRun.start(
        hpSetup('rt_fw', ranks: 1, train: fw),
        seed: goldenSeed,
      );
      final w = WinDriver(b.s);
      expect(b.out('cal_state'), Ddr3CalState.firmware.index);
      final from = b.bench.cycle;
      await FwTrain(b, w, fw).run(1);
      var st = 0;
      for (var i = 0; i < 400 && st >> 1 & 1 == 0; i++) {
        st = await w.read(Ddr3TrainReg.status);
      }
      print('fw: ${b.bench.cycle - from} cycles');
      expect(st >> 1 & 1, 1, reason: 'released');
      expect(st >> 2 & 1, 1, reason: 'cal_done');
      expect(st >> 12 & 0xF, Ddr3CalState.done.index);
      expect(b.bench.violation, isNull, reason: '${b.bench.violation}');
      expect(benchDelays(b), goldenDelays);
      await b.drive(trainTraffic(b, 20));
      await b.finish();
      expect(b.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
