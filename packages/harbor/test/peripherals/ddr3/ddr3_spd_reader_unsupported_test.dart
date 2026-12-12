import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_spd_images.dart';
import 'ddr3_spd_reader_bench.dart';

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('failures keep the preset, more', () {
    test('a CL outside the tCK window gives status 3', () async {
      // 1600K at 1250 ps needs CL 11, and the module lists CL 6 to 8 only.
      final r = await readSpd(
        spdImage({14: 0x1C}),
        build: const SpdBuild(tCkPs: 1250),
      );
      expect(r.status, 3);
      expectPreset(r);
    });

    test('a write recovery of 26 clocks gives status 3', () async {
      final r = await readSpd(
        spdImage({17: 0xFF}),
        build: const SpdBuild(tCkPs: 1250),
      );
      expect(r.status, 3);
      expectPreset(r);
    });

    test('more row bits than the build maps give status 3', () async {
      final r = await readSpd(spdImage({5: 0x29}));
      expect(r.status, 3);
      expectPreset(r);
    });

    test('a 32 bit module on a 64 bit build gives status 3', () async {
      final r = await readSpd(spdImage({8: 0x02}));
      expect(r.status, 3);
      expectPreset(r);
    });

    test('16 banks give status 3', () async {
      final r = await readSpd(spdImage({4: 0x12}));
      expect(r.status, 3);
      expectPreset(r);
    });

    test('a timebase other than 125 ps gives status 3', () async {
      final r = await readSpd(spdImage({11: 0x10}));
      expect(r.status, 3);
      expectPreset(r);
    });

    test('a hot build and a module without the range bit', () async {
      final r = await readSpd(
        spdImage({31: 0x04}),
        build: const SpdBuild(config: kc705Hot),
      );
      expect(r.status, 3);
      expectPreset(r);
    });
  });
}
