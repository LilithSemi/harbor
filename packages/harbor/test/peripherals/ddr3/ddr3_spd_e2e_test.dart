import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_spd.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_device_core.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'ddr3_spd_images.dart';
import 'ddr3_waist_driver.dart';
import 'i2c_spd_model.dart';

const _cfg = HarborDdrConfig.kc705();

Burst _burst(int addr, {int? seed}) => Burst(
  id: 0,
  write: seed != null,
  addr: addr,
  len: 3,
  size: 2,
  burst: 1,
  data: seed == null ? const [] : [for (var i = 0; i < 4; i++) seed + i],
  strb: seed == null ? const [] : const [0xF, 0xF, 0xF, 0xF],
);

Ddr3CoreSetup _setup({
  List<int>? image,
  bool stuckHigh = false,
  bool fastInit = true,
  I2cSpdMode mode = I2cSpdMode.good,
  bool required = false,
  Ddr3TrainConfig? train,
}) {
  final img = image ?? mt8jtf12864hz;
  final info = Ddr3SpdInfo.decode(img);
  const refi = 1600000;
  return Ddr3CoreSetup(
    'spd_e2e',
    config: _cfg,
    spdImage: img,
    spdMode: mode,
    spdRequired: required,
    train: train,
    sclStuckHigh: stuckHigh,
    fastInit: fastInit,
    device: Ddr3DeviceGeometry(
      rowWidth: info.rowWidth,
      colWidth: info.colWidth,
      dataWidth: 64,
    ),
    deviceTimings: info.timings!.toTimings(_cfg.tCkPs).copyWith(tRefi: refi),
    tRefiPs: refi,
  );
}

void main() {
  tearDown(() async => endAndReset());

  test('SPD load, init, and traffic on the loaded geometry', () async {
    final r = await Ddr3CoreRun.start(_setup(), initLimit: 40000);
    expect(r.out('spd_status'), 0);
    expect(r.high('spd_done'), isTrue);
    expect(r.out('load_err'), 0);
    expect(r.high('geo_ok'), isTrue);
    final lo = _burst(0x0, seed: 0x1000);
    final hi = _burst(0x10000, seed: 0x2000);
    await r.drive([(0, lo), (0, hi), (0, _burst(0x0)), (0, _burst(0x10000))]);
    // A second pass reads the two bursts back after the first reads.
    await r.drive([(0, _burst(0x10000)), (0, _burst(0x0))]);
    await r.finish();
    expect(r.errors, isEmpty);
    expect(r.liveBeats, greaterThan(8));
    // Two ranks built, one rank in the SPD: rank 1 gets no command.
    final rank1 = [
      for (final (_, c) in r.bench.commands)
        if (c.rank == 1) c.op,
    ];
    expect(rank1, isEmpty);
    expect(r.spdModel!.violations, isEmpty);
  });

  test('the trainer waits use the SPD timers', () async {
    final r = await Ddr3CoreRun.start(
      _setup(
        // tRFC 384 ns, past the preset.
        image: spdImage({24: 0x00, 25: 0x0C}),
        train: const Ddr3TrainConfig(maxAttempts: 1),
      ),
      initLimit: 40000,
    );
    await r.drive([(0, _burst(0x0, seed: 0x1000)), (0, _burst(0x0))]);
    await r.finish();
    expect(r.errors, isEmpty);
    expect(r.spdModel!.violations, isEmpty);
  });

  test('a failed SPD read keeps start low when it is required', () async {
    final r = await Ddr3CoreRun.start(
      _setup(mode: I2cSpdMode.absent, required: true),
      waitInit: false,
    );
    for (var i = 0; i < 20000 && !r.high('spd_done'); i++) {
      await r.s.cycles(1);
    }
    expect(r.high('spd_done'), isTrue);
    expect(r.out('spd_status'), 1);
    await r.s.cycles(3000);
    expect(r.high('load_err'), isTrue);
    expect(r.high('init_done'), isFalse);
    await r.s.stop();
  });

  test('SCL stuck high ends the SPD read and init still runs', () async {
    final r = await Ddr3CoreRun.start(_setup(stuckHigh: true), waitInit: false);
    for (var i = 0; i < 40000 && !r.high('init_done'); i++) {
      await r.s.cycles(1);
    }
    expect(r.high('spd_done'), isTrue);
    expect(r.out('spd_status'), 1);
    expect(r.high('init_done'), isTrue);
    await r.s.stop();
  });

  test('a sim clock override needs fast init', () {
    expect(
      () => Ddr3CoreTop(_setup(fastInit: false), Ddr3Dfi(_setup().dfi)),
      throwsArgumentError,
    );
  });
}
