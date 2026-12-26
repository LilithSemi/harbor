import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_spd_images.dart';
import 'ddr3_spd_reader_bench.dart';

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  // 100 units of 125 ps are 12500 ps, five clocks at 2500 ps. A fine offset
  // of -1 (2.5 ps) stays at five, +1 goes to six.
  test('a fine offset of one step moves a clock multiple', () async {
    final low = spdImage({20: 0x64, 37: 0xFF});
    final high = spdImage({20: 0x64, 37: 0x01});
    final a = await readSpd(low);
    expect(a.status, 0);
    expect(a.field(Ddr3TimerField.tRp), 5);
    expectLoaded(a, spdClocks(low, 2500), spdGeometry(low));
    await Simulator.reset();
    final b = await readSpd(high);
    expect(b.status, 0);
    expect(b.field(Ddr3TimerField.tRp), 6);
    expectLoaded(b, spdClocks(high, 2500), spdGeometry(high));
  });

  test('an odd negative fine offset rounds like the decoder', () async {
    final img = spdImage({18: 0x64, 36: 0xFD});
    final r = await readSpd(img);
    expect(r.status, 0);
    expect(r.field(Ddr3TimerField.tRcd), 5);
    expectLoaded(r, spdClocks(img, 2500), spdGeometry(img));
  });

  test('a good image with the 126 byte CRC range loads', () async {
    final img = spdImage({0: 0x12});
    final r = await readSpd(img);
    expect(r.status, 0);
    expectLoaded(r, spdClocks(img, 2500), spdGeometry(img));
  });
}
