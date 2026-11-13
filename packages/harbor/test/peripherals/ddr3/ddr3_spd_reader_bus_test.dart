import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_spd_images.dart';
import 'ddr3_spd_reader_bench.dart';
import 'i2c_spd_model.dart';

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('the bus', () {
    test('the mux reset is released before the first start', () async {
      final r = await readSpd(mt8jtf12864hz);
      expect(r.status, 0);
      expect(r.released, isNotNull);
      expect(r.firstStart! - r.released!, greaterThanOrEqualTo(1000));
    });

    test('clock stretching by the module is honoured', () async {
      final r = await readSpd(mt8jtf12864hz, stretchNs: 20000);
      expect(r.status, 0);
      expect(r.model.violations, isEmpty);
      expectLoaded(
        r,
        spdClocks(mt8jtf12864hz, 2500),
        spdGeometry(mt8jtf12864hz),
      );
    });

    test('a stretch past the timeout gives status 1', () async {
      final r = await readSpd(mt8jtf12864hz, stretchNs: 3000000);
      expect(r.status, 1);
      expectPreset(r);
    });

    test('SDA held low at start is cleared by SCL pulses', () async {
      final r = await readSpd(mt8jtf12864hz, stuckPulses: 5);
      expect(r.status, 0);
      expect(r.model.violations, isEmpty);
      expectLoaded(
        r,
        spdClocks(mt8jtf12864hz, 2500),
        spdGeometry(mt8jtf12864hz),
      );
    });

    test('SDA held low through 9 pulses gives status 1', () async {
      final r = await readSpd(mt8jtf12864hz, stuckPulses: 12);
      expect(r.status, 1);
      expectPreset(r);
    });

    test(
      'standard mode times hold at 500 kHz, 2.5 cycles per half period',
      () async {
        final r = await readSpd(
          mt8jtf12864hz,
          build: const SpdBuild(clockHz: 500000),
        );
        expect(r.status, 0);
        expect(r.model.violations, isEmpty);
      },
    );

    test('a 400 kHz master breaks standard mode', () async {
      await expectLater(
        readSpd(
          mt8jtf12864hz,
          build: const SpdBuild(clockHz: 1000000, busHz: 400000),
          maxCycles: 3000,
        ),
        throwsA(isA<I2cTimingViolation>()),
      );
    });
  });
}
