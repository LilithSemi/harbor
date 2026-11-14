import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

/// The run failed in training or in the data that follows it.
Future<void> expectBroken(Ddr3CoreRun r) async {
  expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
  if (!r.high('cal_failed')) {
    await r.drive(trainTraffic(r, 20));
  }
  await r.finish();
  expect(
    r.high('cal_failed') || r.errors.isNotEmpty,
    isTrue,
    reason: 'the step was not needed',
  );
}

void main() {
  tearDown(() async => endAndReset());

  test('the model needs deskew', () async {
    final r = await trainRun(
      hrSetup(
        'hr_s',
        small: true,
        train: const Ddr3TrainConfig(
          maxAttempts: 1,
          skip: {Ddr3CalState.deskew},
        ),
      ),
      seed: 24,
    );
    await expectBroken(r);
  }, timeout: const Timeout(Duration(minutes: 28)));

  test(
    'the model needs write centering',
    () async {
      final r = await trainRun(
        hpSetup(
          'hp_g1',
          ranks: 1,
          train: const Ddr3TrainConfig(
            maxAttempts: 1,
            skip: {Ddr3CalState.wlane, Ddr3CalState.wcenter},
          ),
        ),
        seed: 25,
      );
      await expectBroken(r);
    },
    timeout: const Timeout(Duration(minutes: 28)),
  );
}
