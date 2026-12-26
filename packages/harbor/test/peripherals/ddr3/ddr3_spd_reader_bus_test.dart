import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_spd_images.dart';
import 'ddr3_spd_reader_bench.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_spd_reader.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';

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

    test('SDA held low on the main bus at start is cleared', () async {
      final r = await readSpd(mt8jtf12864hz, stuckPulses: 5, stuckMain: true);
      expect(r.status, 0);
      expect(r.model.violations, isEmpty);
      expectLoaded(
        r,
        spdClocks(mt8jtf12864hz, 2500),
        spdGeometry(mt8jtf12864hz),
      );
    });

    test(
      'SDA held low on the main bus through 9 pulses gives status 1',
      () async {
        final r = await readSpd(
          mt8jtf12864hz,
          stuckPulses: 12,
          stuckMain: true,
        );
        expect(r.status, 1);
        expectPreset(r);
      },
    );

    test(
      'an EEPROM stuck on the SPD channel is cleared after the mux',
      () async {
        final r = await readSpd(mt8jtf12864hz, stuckPulses: 5);
        expect(r.status, 0);
        expect(r.model.violations, isEmpty);
        expectLoaded(
          r,
          spdClocks(mt8jtf12864hz, 2500),
          spdGeometry(mt8jtf12864hz),
        );
      },
    );

    test('an EEPROM stuck through 9 pulses gives status 1', () async {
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

    test('SCL stuck high ends the read with status 1', () async {
      final r = await readSpd(
        mt8jtf12864hz,
        sclStuckHigh: true,
        maxCycles: 100000,
      );
      expect(r.done, isTrue);
      expect(r.status, 1);
      expect(r.cycles, lessThan(r.top.reader.worstCaseCycles));
      expectPreset(r);
    });

    test('a bus rate above 100 kHz is refused', () async {
      await expectLater(
        readSpd(
          mt8jtf12864hz,
          build: const SpdBuild(clockHz: 1000000, busHz: 400000),
          maxCycles: 3000,
        ),
        throwsArgumentError,
      );
    });
  });

  group('source checks', () {
    Ddr3SpdReader make(Ddr3SpdSource source) {
      const cfg = HarborDdrConfig.kc705();
      final dfi = Ddr3DfiConfig.fromConfig(cfg);
      return Ddr3SpdReader(
        Logic(),
        Logic(),
        sclIn: Logic(),
        sdaIn: Logic(),
        source: source,
        clockHz: 100000000,
        tCkPs: cfg.tCkPs,
        dataWidth: dfi.dataWidth,
        maxGeometry: Ddr3Geometry(
          colWidth: dfi.colWidth,
          rowWidth: dfi.rowWidth,
          ranks: dfi.ranks,
          sizeMb: 1 << 14,
        ),
        baseBits: 6,
      );
    }

    test('the kc705 source builds', () {
      expect(() => make(const HarborDdrConfig.kc705().spd!), returnsNormally);
    });

    test('a mux channel above 7 is refused', () {
      expect(
        () => make(
          const Ddr3SpdSource(i2cAddr: 0x50, muxAddr: 0x74, muxChannel: 8),
        ),
        throwsArgumentError,
      );
    });

    test('an address above 0x7F is refused', () {
      expect(
        () => make(const Ddr3SpdSource(i2cAddr: 0x80)),
        throwsArgumentError,
      );
      expect(
        () => make(
          const Ddr3SpdSource(i2cAddr: 0x50, muxAddr: 0x84, muxChannel: 1),
        ),
        throwsArgumentError,
      );
    });
  });
}
