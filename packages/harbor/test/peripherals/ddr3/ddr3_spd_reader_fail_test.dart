import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_spd_images.dart';
import 'ddr3_spd_reader_bench.dart';
import 'i2c_spd_model.dart';

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('failures keep the preset', () {
    test('an absent module gives status 1', () async {
      final r = await readSpd(mt8jtf12864hz, mode: I2cSpdMode.absent);
      expect(r.status, 1);
      expect(r.top.reader.done.value.toInt(), 1);
      expectPreset(r);
    });

    test('a missing mux gives status 1', () async {
      final r = await readSpd(mt8jtf12864hz, muxAddr: 0x75);
      expect(r.status, 1);
      expectPreset(r);
    });

    test('a bad CRC gives status 2', () async {
      final r = await readSpd(mt8jtf12864hz, mode: I2cSpdMode.badCrc);
      expect(r.status, 2);
      expectPreset(r);
    });

    test('the CRC covers 126 bytes when byte 0 bit 7 is clear', () async {
      final img = spdImage({0: 0x12});
      final bad = List<int>.of(img)..[120] ^= 1;
      final r = await readSpd(bad);
      expect(r.status, 2);
      expectPreset(r);
    });

    test('a different DRAM type gives status 3', () async {
      final r = await readSpd(spdImage({2: 0x0C}));
      expect(r.status, 3);
      expectPreset(r);
    });

    test('a clock the module cannot run gives status 3', () async {
      final r = await readSpd(ddr31066, build: const SpdBuild(tCkPs: 1250));
      expect(r.status, 3);
      expectPreset(r);
    });

    test('no supported CL gives status 3', () async {
      final r = await readSpd(spdImage({14: 0x00, 15: 0x00}));
      expect(r.status, 3);
      expectPreset(r);
    });
  });
}
