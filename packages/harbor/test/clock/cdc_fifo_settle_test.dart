/// The settle recipe of [HarborCdcFifo.blindPopSettleWrCycles] on the read
/// port SRAM and flop storage, at fast and slow clock ratios.
library;

import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'cdc_fifo_sram_1rw_harness.dart';

const _khz400 = 250000;

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  for (final (name, clock, target, w, d, wr, rd, seeds, blocks) in [
    ('sky130 read port 48/50 MHz', null, sky130, 8, 2048, mhz48, mhz50, 1, 12),
    (
      'sky130 read port 48 MHz/400 kHz',
      null,
      sky130,
      8,
      2048,
      mhz48,
      _khz400,
      1,
      6,
    ),
    ('flops 48/50 MHz', null, null, 8, 256, mhz48, mhz50, 1, 12),
    ('flops 48 MHz/400 kHz', null, null, 8, 256, mhz48, _khz400, 1, 6),
    ('flops 400 kHz/48 MHz', null, null, 8, 256, _khz400, mhz48, 1, 8),
  ]) {
    for (var seed = 0; seed < seeds; seed++) {
      test('$name seed $seed', () async {
        final dut = await buildDut(
          dataWidth: w,
          depth: d,
          clock: clock,
          wrPeriod: wr,
          rdPeriod: rd,
          target: target,
        );
        await startSim(400000000000);
        await resetDut(dut);
        final rng = Random(seed * 131 + wr + rd);
        await cycles(dut.wrClk, rng.nextInt(26));
        final errors = await mimicBlocks(
          dut,
          rng,
          blocks: blocks,
          sizes: const [64, 1, 2, 8],
          inOrder: true,
          maxPause: rd > wr * 4 ? 0 : 40,
        );
        expect(errors, isEmpty);
        await Simulator.endSimulation();
      }, timeout: const Timeout(Duration(minutes: 20)));
    }
  }
}
