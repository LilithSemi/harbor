/// Late inputs and the reset handshake of [HarborCdcFifo] on single port SRAM
/// macros get to the flops through short paths.
library;

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'cdc_fifo_sram_1rw_harness.dart';

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  const shapes = [
    (HarborCdcSramClock.write, 8, 2048),
    (HarborCdcSramClock.write, 8, 256),
    (HarborCdcSramClock.read, 32, 128),
  ];

  for (final (clock, w, d) in shapes) {
    test('the pop only selects the next rd_push_left, $w x $d on '
        '${clock.name}', () async {
      final dut = await buildDut(dataWidth: w, depth: d, clock: clock);
      final f = dut.fifo;
      for (final name in ['rd_push_left_hold', 'rd_push_left_pop']) {
        expect(coneSources(f, fifoSignal(f, name)), {
          'rd_push_seen',
          'rd_pop_count',
        }, reason: name);
      }
      // The two results go into AND gates with the pop, then into an OR.
      final next = fifoSignal(f, 'rd_push_left_next');
      expect(next.srcConnection!.parentModule, isA<Or2Gate>());
    });
  }
}
