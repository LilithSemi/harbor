/// `wr_full` of [HarborCdcFifo] on single port SRAM macros comes from a flop
/// and has the value of the blocked or full state on each write clock. With a
/// margin of the full depth, `wr_almost_full` also comes from flops.
library;

import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'cdc_fifo_sram_1rw_harness.dart';

/// The flops and the inputs of [fifo] that reach [port] with no flop
/// between.
Set<String> _sources(HarborCdcFifo fifo, Logic port) {
  final seen = <Logic>{};
  final out = <String>{};
  final stack = [port.srcConnection!];
  while (stack.isNotEmpty) {
    final l = stack.removeLast();
    if (!seen.add(l)) continue;
    final m = l.parentModule;
    if (m == fifo && l.isInput) {
      out.add(l.name);
      continue;
    }
    final src = l.srcConnection;
    if (src != null) {
      final sm = src.parentModule;
      if (src.isOutput && (sm is Sequential || sm is FlipFlop)) {
        out.add(l.name);
        continue;
      }
      stack.add(src);
    }
    if (m != null && m != fifo && l.isOutput) {
      stack.addAll(m.inputs.values);
    }
  }
  return out;
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  for (final (clock, w, d) in [
    (HarborCdcSramClock.write, 8, 2048),
    (HarborCdcSramClock.write, 8, 256),
    (HarborCdcSramClock.read, 32, 128),
  ]) {
    test('wr_full comes from a flop, $w x $d on ${clock.name}', () async {
      final dut = await buildDut(dataWidth: w, depth: d, clock: clock);
      expect(_sources(dut.fifo, dut.fifo.output('wr_full')), {
        'wr_reset',
        'wr_full_reg',
      });
    });
  }

  // A margin of the full depth makes wr_almost_full a not empty flag.
  for (final (clock, w, d) in [
    (HarborCdcSramClock.write, 8, 256),
    (HarborCdcSramClock.read, 32, 128),
  ]) {
    test('wr_almost_full comes from flops, margin $d, $w x $d on '
        '${clock.name}', () async {
      final dut = await buildDut(
        dataWidth: w,
        depth: d,
        clock: clock,
        almostFullMargin: d,
      );
      expect(_sources(dut.fifo, dut.fifo.output('wr_almost_full')), {
        'wr_reset',
        'wr_full_reg',
        'wr_almost_full_reg',
      });
    });
  }

  // A reference model of the blocked or full state from the handshake and
  // lane pointer flops. Random pushes, pops and resets on both sides.
  // With a margin of the full depth, wr_almost_full also has a reference:
  // the blocked or full state, or a push count that is not the pop count.
  for (final (clock, w, d, margin, seeds) in [
    (HarborCdcSramClock.write, 8, 256, 1, 2),
    (HarborCdcSramClock.read, 32, 128, 1, 2),
    (HarborCdcSramClock.write, 8, 256, 256, 1),
    (HarborCdcSramClock.read, 32, 128, 128, 1),
  ]) {
    for (var seed = 0; seed < seeds; seed++) {
      test('wr_full is the blocked or full state, $w x $d margin $margin on '
          '${clock.name} seed $seed', () async {
        final dut = await buildDut(
          dataWidth: w,
          depth: d,
          clock: clock,
          almostFullMargin: margin,
        );
        final f = dut.fifo;
        Logic sig(String name) => f.signals.firstWhere((s) => s.name == name);
        int v(String name) => sig(name).value.toInt();
        final onWrite = clock == HarborCdcSramClock.write;
        final side = onWrite ? 'sram' : 'peer';
        final lane = onWrite ? 'stage' : 'cross';
        final rp = onWrite ? 'rp' : 'rp_seen';
        var k = 0;
        while (f.signals.any((s) => s.name == '$lane${k}_wp')) {
          k++;
        }
        final pw = sig('${lane}0_wp').width;
        final laneDepth = 1 << (pw - 1);
        bool reference() {
          if (dut.wrReset.value.toInt() == 1) return true;
          if (v('${side}_rst_req') == 1 ||
              v('${side}_rst_ack_sync') == 1 ||
              v('${side}_rst_peer_sync') == 1) {
            return true;
          }
          final j = k == 1 ? 0 : v('wr_lane');
          final count = (v('$lane${j}_wp') - v('$lane${j}_$rp')) % (1 << pw);
          return count >= laneDepth;
        }

        await startSim(1 << 50);
        await resetDut(dut);
        final rng = Random(seed * 977 + d);
        var done = false;
        var rdRate = 0.5;
        var rdResetLeft = 0;
        Future<void> reader() async {
          while (!done) {
            await dut.rdClk.nextNegedge;
            if (rdResetLeft > 0) {
              rdResetLeft--;
            } else if (rng.nextInt(1500) == 0) {
              rdResetLeft = 1 + rng.nextInt(4);
            }
            dut.rdReset.inject(rdResetLeft > 0 ? 1 : 0);
            dut.rdEn.inject(rng.nextDouble() < rdRate ? 1 : 0);
          }
          dut.rdReset.inject(0);
        }

        final rd = reader();
        var wrResetLeft = 0;
        var fullCycles = 0;
        var blockCycles = 0;
        final errors = <String>[];
        for (var i = 0; i < 12000 && errors.length < 4; i++) {
          await dut.wrClk.nextNegedge;
          if (i % 800 == 0) rdRate = [0.0, 0.1, 0.5, 1.0][rng.nextInt(4)];
          if (wrResetLeft > 0) {
            wrResetLeft--;
          } else if (rng.nextInt(1500) == 0) {
            wrResetLeft = 1 + rng.nextInt(4);
          }
          dut.wrReset.inject(wrResetLeft > 0 ? 1 : 0);
          dut.wrEn.inject(rng.nextInt(4) != 0 ? 1 : 0);
          dut.wrData.inject(rng.nextInt(1 << 30) & dut.mask);
          final want = reference();
          if (dut.full != want) {
            errors.add('write clock $i: wr_full ${dut.full}, want $want');
          }
          if (margin == d) {
            final wantSoon = want || v('wr_push_count') != v('wr_pop_seen');
            if (dut.almostFull != wantSoon) {
              errors.add(
                'write clock $i: wr_almost_full ${dut.almostFull}, '
                'want $wantSoon',
              );
            }
          }
          if (want) {
            if (v('${side}_block') == 1) {
              blockCycles++;
            } else {
              fullCycles++;
            }
          }
        }
        done = true;
        await rd;
        await Simulator.endSimulation();
        expect(errors, isEmpty);
        expect(fullCycles, greaterThan(100), reason: 'the lanes never fill');
        expect(blockCycles, greaterThan(10), reason: 'no reset handshake');
      }, timeout: const Timeout(Duration(minutes: 20)));
    }
  }
}
