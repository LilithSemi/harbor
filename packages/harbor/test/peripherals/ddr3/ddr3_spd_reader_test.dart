import 'package:harbor/src/peripherals/ddr3/ddr3_spd_reader.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_spd_images.dart';
import 'ddr3_spd_reader_bench.dart';

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('a good module', () {
    test('the fitted module loads its timings and geometry', () async {
      final r = await readSpd(mt8jtf12864hz);
      expect(r.firstStatus, Ddr3SpdStatus.busy.index);
      expect(r.status, 0);
      expect(r.model.violations, isEmpty);
      expectLoaded(
        r,
        spdClocks(mt8jtf12864hz, 2500),
        spdGeometry(mt8jtf12864hz),
      );
      expect(r.geo(Ddr3GeomField.sizeMb), 1024);
      expect(r.geo(Ddr3GeomField.ranks), 1);
      expect(r.top.reader.mirror.value.toInt(), 0);
    });

    test('a dual rank module loads two ranks', () async {
      final r = await readSpd(dualRank);
      expect(r.status, 0);
      expectLoaded(r, spdClocks(dualRank, 2500), spdGeometry(dualRank));
      expect(r.geo(Ddr3GeomField.ranks), 2);
      expect(r.geo(Ddr3GeomField.sizeMb), 2048);
    });

    test('byte 63 bit 0 sets the mirror output', () async {
      final r = await readSpd(spdImage({63: 0x01}));
      expect(r.status, 0);
      expect(r.top.reader.mirror.value.toInt(), 1);
    });

    for (final tCk in [1250, 3000]) {
      test('the 1600K module at tCK $tCk ps', () async {
        final r = await readSpd(mt8jtf12864hz, build: SpdBuild(tCkPs: tCk));
        expect(r.status, 0, reason: 'tCK $tCk');
        expectLoaded(
          r,
          spdClocks(mt8jtf12864hz, tCk),
          spdGeometry(mt8jtf12864hz),
          reason: 'tCK $tCk',
        );
      });
    }

    test('a DDR3-1066 module at 1875 ps picks CL 7', () async {
      final r = await readSpd(ddr31066, build: const SpdBuild(tCkPs: 1875));
      expect(r.status, 0);
      expectLoaded(r, spdClocks(ddr31066, 1875), spdGeometry(ddr31066));
    });

    test('a negative fine offset lowers the time', () async {
      final img = spdImage({36: 0xFE, 37: 0x03, 38: 0x80});
      final r = await readSpd(img);
      expect(r.status, 0);
      expectLoaded(r, spdClocks(img, 2500), spdGeometry(img));
    });

    test('the extended range bit passes a hot build', () async {
      final r = await readSpd(
        mt8jtf12864hz,
        build: const SpdBuild(config: kc705Hot),
      );
      expect(r.status, 0);
      expectLoaded(
        r,
        spdClocks(mt8jtf12864hz, 2500, hot: true),
        spdGeometry(mt8jtf12864hz),
      );
    });
  });
}
