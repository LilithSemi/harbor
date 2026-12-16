/// The settle recipe of [HarborCdcFifo.blindPopSettleWrCycles] on single
/// port SRAM macros, at fast and slow clock ratios.
library;

import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'cdc_fifo_sram_1rw_harness.dart';

const _khz400 = 250000;
const _khz100 = 1000000;

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  for (final (name, clock, target, w, d, wr, rd, seeds, blocks) in [
    (
      'gf180 write side 48/50 MHz',
      HarborCdcSramClock.write,
      null,
      8,
      2048,
      mhz48,
      mhz50,
      2,
      16,
    ),
    (
      'gf180 write side 48/25 MHz',
      HarborCdcSramClock.write,
      null,
      8,
      2048,
      mhz48,
      4000,
      2,
      16,
    ),
    (
      'gf180 write side 48 MHz/400 kHz',
      HarborCdcSramClock.write,
      null,
      8,
      2048,
      mhz48,
      _khz400,
      1,
      5,
    ),
    (
      'gf180 write side 48 MHz/100 kHz',
      HarborCdcSramClock.write,
      null,
      8,
      2048,
      mhz48,
      _khz100,
      1,
      3,
    ),
    (
      'gf180 read side 400 kHz/48 MHz',
      HarborCdcSramClock.read,
      null,
      32,
      128,
      _khz400,
      mhz48,
      1,
      3,
    ),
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
