/// The no-bubble contract of [HarborCdcFifo] on single port SRAM macros:
/// blind pops after the settle time, block counts, and the read clock limit
/// with the macros on the write clock.
library;

import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'cdc_fifo_sram_1rw_harness.dart';

/// The settle time of a word in simulator time.
int _settleTime(CdcDut d) =>
    HarborCdcFifo.blindPopSettleWrCycles * d.wrPeriod +
    HarborCdcFifo.blindPopSettleRdCycles * d.rdPeriod;

/// Pushes [n] words with the reader stopped, so that the macros hold them.
/// Then the reader pops them with `rd_en` held high, while the writer pushes
/// [n] more when [writing]. Returns the first bubble.
Future<String?> _drain(CdcDut d, int n, {required bool writing}) async {
  final s = CdcStream(d, seed: n);
  await s.write(n);
  await cycles(d.wrClk, HarborCdcFifo.blindPopSettleWrCycles);
  await cycles(d.rdClk, HarborCdcFifo.blindPopSettleRdCycles + 4);
  String? err;
  Future<void> pop() async => err = await blindPop(d, s, n);
  await Future.wait([if (writing) s.write(n), pop()]);
  await s.read(s.words.length - s.popped);
  s.check();
  return err;
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('no bubble', () {
    // Waits for rd_empty to fall, then takes up to 128 words with rd_en held
    // high. It takes only the words pushed the settle time or more before
    // it starts, and fails if rd_empty rises before the last of them.
    Future<void> blindBlock(CdcDut dut, CdcStream s) async {
      while (dut.empty) {
        await dut.rdClk.nextNegedge;
      }
      final take = min(
        128,
        s.pushedBefore(Simulator.time - _settleTime(dut)) - s.popped,
      );
      dut.rdEn.inject(1);
      for (var i = 0; i < take; i++) {
        if (dut.empty) {
          s.errors.add('bubble at word ${s.popped}, $i of $take');
          break;
        }
        final v = dut.fifo.output('rd_data').value;
        if (!v.isValid || v.toInt() != s.words[s.popped]) {
          s.errors.add('pop ${s.popped} got $v');
          break;
        }
        await dut.rdClk.nextPosedge;
        s.popped++;
        await dut.rdClk.nextNegedge;
      }
      dut.rdEn.inject(0);
    }

    test('blind pops of 128 at 48/50 MHz, write side', () async {
      final dut = await buildDut(
        dataWidth: 8,
        depth: 2048,
        clock: HarborCdcSramClock.write,
      );
      await startSim(400000000);
      await resetDut(dut);
      final s = CdcStream(dut);
      // The writer pushes on every write clock. The reader stops for a
      // random time after each block, so the macros fill and drain.
      var blocks = 0;
      Future<void> reader() async {
        while (s.popped < 2200 && s.errors.isEmpty) {
          await blindBlock(dut, s);
          blocks++;
          await cycles(dut.rdClk, Random(blocks).nextInt(200));
          await dut.rdClk.nextNegedge;
        }
      }

      await Future.wait([s.write(2400), reader()]);
      s.check();
      expect(blocks, greaterThan(10));
      await Simulator.endSimulation();
    });

    test('blind pops of 128 at 48/50 MHz, read side', () async {
      final dut = await buildDut(
        dataWidth: 32,
        depth: 128,
        clock: HarborCdcSramClock.read,
      );
      await startSim(400000000);
      await resetDut(dut);
      final s = CdcStream(dut);
      for (var block = 0; block < 6 && s.errors.isEmpty; block++) {
        // The reader starts while the writer pushes 128 words.
        await Future.wait([s.write(128), blindBlock(dut, s)]);
        await s.read(s.words.length - s.popped);
        // The writer pushes 128 words first, so they go into the macros.
        await s.write(128);
        await cycles(dut.rdClk, 20);
        await dut.rdClk.nextNegedge;
        await blindBlock(dut, s);
        await s.read(s.words.length - s.popped);
      }
      s.check();
      await Simulator.endSimulation();
    });
  });

  group('blind reader after the settle time', () {
    for (final (name, clock, w, d, rd) in [
      ('write side 48/50 MHz', HarborCdcSramClock.write, 8, 2048, mhz50),
      ('write side 48/25 MHz', HarborCdcSramClock.write, 8, 2048, 4000),
      ('read side 48/50 MHz', HarborCdcSramClock.read, 32, 128, mhz50),
      ('read side 48/25 MHz', HarborCdcSramClock.read, 32, 128, 4000),
    ]) {
      // Pushes of 2 to 4 words with stalls of 2 to 4 write clocks, over a
      // sweep of the clock phase. The reader starts the settle time after
      // the last push and takes all words with rd_en held high.
      test('stalled pushes, $name', () async {
        final dut = await buildDut(
          dataWidth: w,
          depth: d,
          clock: clock,
          rdPeriod: rd,
        );
        await startSim(4000000000);
        await resetDut(dut);
        final s = CdcStream(dut);
        final hits = <String>[];
        for (var gap = 2; gap <= 4; gap++) {
          for (var phase = 0; phase < 26; phase += 2) {
            await cycles(dut.wrClk, 3 + phase);
            final n = 2 + (phase ~/ 2) % 3;
            for (var i = 0; i < n; i++) {
              if (i > 0) await cycles(dut.wrClk, gap);
              await s.write(1);
            }
            await cycles(dut.wrClk, HarborCdcFifo.blindPopSettleWrCycles);
            await cycles(dut.rdClk, HarborCdcFifo.blindPopSettleRdCycles);
            final err = await blindPop(dut, s, s.words.length - s.popped);
            if (err != null) hits.add('gap $gap phase $phase: $err');
          }
        }
        expect(hits, isEmpty);
        s.check();
        await Simulator.endSimulation();
      });
    }
  });

  group('blocks counted the settle time after their last push', () {
    for (final (name, clock, w, d, rd, target, seeds) in [
      (
        'gf180 write side 48/50 MHz',
        HarborCdcSramClock.write,
        8,
        2048,
        mhz50,
        null,
        3,
      ),
      (
        'gf180 write side 48/25 MHz',
        HarborCdcSramClock.write,
        8,
        2048,
        4000,
        null,
        2,
      ),
      (
        'gf180 read side 48/50 MHz',
        HarborCdcSramClock.read,
        32,
        128,
        mhz50,
        null,
        3,
      ),
    ]) {
      for (var seed = 0; seed < seeds; seed++) {
        test('$name seed $seed', () async {
          final dut = await buildDut(
            dataWidth: w,
            depth: d,
            clock: clock,
            rdPeriod: rd,
            target: target,
          );
          await startSim(4000000000);
          await resetDut(dut);
          final rng = Random(seed * 31 + w + rd);
          await cycles(dut.wrClk, rng.nextInt(26));
          final errors = await mimicBlocks(dut, rng, blocks: 24);
          expect(errors, isEmpty);
          await Simulator.endSimulation();
        });
      }
    }
  });

  group('read clock limit with the macros on the write clock', () {
    for (final (name, w, d, rd, n, writing) in [
      ('pack 4 at 1.25 f_wr with writes', 8, 2048, 1667, 128, true),
      ('pack 2 at 1.3 f_wr with writes', 16, 1024, 1603, 128, true),
      ('pack 1 at 0.9 f_wr with writes', 32, 128, 2316, 100, true),
    ]) {
      test(name, () async {
        final dut = await buildDut(
          dataWidth: w,
          depth: d,
          clock: HarborCdcSramClock.write,
          rdPeriod: rd,
        );
        await startSim(4000000000);
        await resetDut(dut);
        final hits = <String>[];
        for (final phase in [0, 5, 11]) {
          await cycles(dut.wrClk, phase);
          final err = await _drain(dut, n, writing: writing);
          if (err != null) hits.add('phase $phase: $err');
        }
        expect(hits, isEmpty);
        await Simulator.endSimulation();
      });
    }
  });

  test('read latency of one word', () async {
    final results = <String>[];
    for (final clock in HarborCdcSramClock.values) {
      final (w, d) = clock == HarborCdcSramClock.write ? (8, 2048) : (32, 128);
      final dut = await buildDut(dataWidth: w, depth: d, clock: clock);
      await startSim(400000000);
      await resetDut(dut);
      final s = CdcStream(dut);
      await s.write(1);
      final t0 = s.pushTimes.first;
      var fell = 0;
      while (dut.empty) {
        await dut.rdClk.nextPosedge;
        fell = Simulator.time;
        await dut.rdClk.nextNegedge;
      }
      final rdClocks = ((fell - t0) / mhz50).toStringAsFixed(1);
      results.add(
        '${clock.name}: rd_empty fell $rdClocks rd clocks after push',
      );
      expect(fell - t0, lessThan(8 * mhz50));
      await Simulator.endSimulation();
      await Simulator.reset();
    }
    printOnFailure(results.join('\n'));
    print(results.join('\n'));
  });
}
