import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_spd_images.dart';
import 'ddr3_spd_reader_bench.dart';

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  // A 10 MHz clock gives 50 cycles per bus phase and 100 ns cycles.
  test('a full read at 50 cycles per phase meets standard mode', () async {
    final r = await readSpd(
      mt8jtf12864hz,
      build: const SpdBuild(clockHz: 10000000),
      maxCycles: 600000,
    );
    expect(r.status, 0);
    expect(r.model.violations, isEmpty);
    expectLoaded(r, spdClocks(mt8jtf12864hz, 2500), spdGeometry(mt8jtf12864hz));
  });
}
