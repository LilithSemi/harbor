/// `wr_almost_full` of [HarborCdcFifo] on single port SRAM macros, with the
/// margins of a block FIFO and of a whole-depth FIFO.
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

  for (final (clock, w, d) in [
    (HarborCdcSramClock.write, 8, 2048),
    (HarborCdcSramClock.read, 32, 128),
  ]) {
    for (final (ratio, rd, randomRd) in [
      ('48/50 MHz', mhz50, 3000),
      ('48 MHz/400 kHz', _khz400, 30),
    ]) {
      test(
        '$w x $d macros on ${clock.name}, margin 128, $ratio',
        () async {
          const margin = 128;
          final dut = await buildDut(
            dataWidth: w,
            depth: d,
            clock: clock,
            almostFullMargin: margin,
            rdPeriod: rd,
          );
          await startSim(400000000000);
          await resetDut(dut);
          final rng = Random(w + rd);
          var pushed = 0;
          var popped = 0;
          var maxHeld = 0;
          final errors = <String>[];
          var writeRate = 1.0;
          var readRate = 0.0;
          var stop = false;

          // The flag must be high when more than depth - margin words are not
          // popped.
          Future<void> writer() async {
            while (!stop) {
              await dut.wrClk.nextNegedge;
              final held = pushed - popped;
              maxHeld = max(maxHeld, held);
              if (held > d - margin && !dut.almostFull) {
                errors.add('wr_almost_full low with $held words not popped');
              }
              final en = rng.nextDouble() < writeRate;
              final full = dut.full;
              dut.wrEn.inject(en ? 1 : 0);
              await dut.wrClk.nextPosedge;
              if (en && !full) pushed++;
            }
            await dut.wrClk.nextNegedge;
            dut.wrEn.inject(0);
          }

          Future<void> reader(int clocks) async {
            for (var i = 0; i < clocks && !stop; i++) {
              await dut.rdClk.nextNegedge;
              final en = rng.nextDouble() < readRate;
              final empty = dut.empty;
              dut.rdEn.inject(en ? 1 : 0);
              await dut.rdClk.nextPosedge;
              if (en && !empty) popped++;
            }
            await dut.rdClk.nextNegedge;
            dut.rdEn.inject(0);
          }

          final w0 = writer();
          // Fill with the reader stopped until wr_full.
          await waitUntil(dut.wrClk, () => dut.full, 'wr_full');
          expect(dut.almostFull, isTrue);
          // Random traffic near full.
          writeRate = 0.6;
          readRate = 0.7;
          await reader(randomRd);
          // Drain below the margin with the writer stopped.
          writeRate = 0;
          readRate = 1;
          final target = max(0, d - margin - 8);
          while (pushed - popped > target) {
            await reader(pushed - popped - target);
          }
          await cycles(dut.rdClk, 2);
          await cycles(dut.wrClk, 6);
          expect(dut.almostFull, isFalse, reason: 'no deadlock after a drain');
          stop = true;
          await w0;
          expect(errors, isEmpty);
          expect(maxHeld, greaterThan(d - margin));
          await Simulator.endSimulation();
        },
        timeout: const Timeout(Duration(minutes: 20)),
      );
    }
  }

  for (final clock in HarborCdcSramClock.values) {
    test(
      'a push burst at the margin keeps room and order, ${clock.name}',
      () async {
        const margin = 16;
        const d = 128;
        final dut = await buildDut(
          dataWidth: 32,
          depth: d,
          clock: clock,
          almostFullMargin: margin,
        );
        await startSim(400000000000);
        await resetDut(dut);
        final s = CdcStream(dut);
        var seen = -1;
        var refused = 0;
        for (var i = 0; i < d + 40; i++) {
          await dut.wrClk.nextNegedge;
          if (seen < 0 && dut.almostFull) seen = s.words.length;
          final v = s.value(s.words.length);
          dut.wrData.inject(v);
          dut.wrEn.inject(1);
          final take = !dut.full;
          await dut.wrClk.nextPosedge;
          if (take) {
            s.words.add(v);
            s.pushTimes.add(Simulator.time);
          } else if (seen >= 0 && s.words.length < seen + margin) {
            refused++;
          }
        }
        await dut.wrClk.nextNegedge;
        dut.wrEn.inject(0);
        expect(seen, greaterThan(0));
        expect(
          seen,
          lessThanOrEqualTo(d - margin + 1),
          reason: 'flag too late',
        );
        expect(refused, 0, reason: 'a push inside the margin was refused');
        await s.read(s.words.length);
        s.check();
        await Simulator.endSimulation();
      },
      timeout: const Timeout(Duration(minutes: 20)),
    );
  }
}
