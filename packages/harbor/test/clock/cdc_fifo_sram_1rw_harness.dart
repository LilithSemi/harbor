/// Shared benches for the tests of [HarborCdcFifo] on single port SRAM
/// macros.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

final gf180 = HarborAsicTarget(
  provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
  topCell: 'top',
);

final sky130 = HarborAsicTarget(
  provider: Sky130Provider(pdkRoot: '/pdk/sky130A'),
  topCell: 'top',
);

/// 48 MHz and 50 MHz in steps of 10 ps.
const mhz48 = 2084;
const mhz50 = 2000;

class CdcDut {
  final HarborCdcFifo fifo;
  final Logic wrClk;
  final Logic rdClk;
  final Logic wrRun;
  final Logic rdRun;
  final Logic wrFree;
  final Logic rdFree;
  final Logic wrReset;
  final Logic rdReset;
  final Logic wrData;
  final Logic wrEn;
  final Logic rdEn;
  final int wrPeriod;
  final int rdPeriod;

  CdcDut(
    this.fifo,
    this.wrClk,
    this.rdClk,
    this.wrRun,
    this.rdRun,
    this.wrFree,
    this.rdFree,
    this.wrReset,
    this.rdReset,
    this.wrData,
    this.wrEn,
    this.rdEn,
    this.wrPeriod,
    this.rdPeriod,
  );

  bool get empty => fifo.output('rd_empty').value.toInt() == 1;
  bool get full => fifo.output('wr_full').value.toInt() == 1;
  bool get almostFull => fifo.output('wr_almost_full').value.toInt() == 1;
  int get mask => (1 << fifo.dataWidth) - 1;
}

Future<CdcDut> buildDut({
  required int dataWidth,
  required int depth,
  required HarborCdcSramClock? clock,
  int almostFullMargin = 1,
  int wrPeriod = mhz48,
  int rdPeriod = mhz50,
  HarborDeviceTarget? target,
}) async {
  final fifo = HarborCdcFifo(
    dataWidth: dataWidth,
    depth: depth,
    almostFullMargin: almostFullMargin,
    target: clock == null ? target : gf180,
    blockRam: true,
    sramClock: clock,
    name: 'fifo_1rw',
  );
  final wrFree = SimpleClockGenerator(wrPeriod + (wrPeriod & 1)).clk;
  final rdFree = SimpleClockGenerator(rdPeriod + (rdPeriod & 1)).clk;
  final wrRun = Logic(name: 'wr_run')..inject(1);
  final rdRun = Logic(name: 'rd_run')..inject(1);
  final dut = CdcDut(
    fifo,
    (wrFree & wrRun).named('wr_clk_gated'),
    (rdFree & rdRun).named('rd_clk_gated'),
    wrRun,
    rdRun,
    wrFree,
    rdFree,
    Logic(name: 'wr_reset_in'),
    Logic(name: 'rd_reset_in'),
    Logic(name: 'wr_data_in', width: dataWidth),
    Logic(name: 'wr_en_in'),
    Logic(name: 'rd_en_in'),
    wrPeriod + (wrPeriod & 1),
    rdPeriod + (rdPeriod & 1),
  );
  fifo.input('wr_clk').srcConnection! <= dut.wrClk;
  fifo.input('wr_reset').srcConnection! <= dut.wrReset;
  fifo.input('wr_data').srcConnection! <= dut.wrData;
  fifo.input('wr_en').srcConnection! <= dut.wrEn;
  fifo.input('rd_clk').srcConnection! <= dut.rdClk;
  fifo.input('rd_reset').srcConnection! <= dut.rdReset;
  fifo.input('rd_en').srcConnection! <= dut.rdEn;
  await fifo.build();
  return dut;
}

Future<void> startSim(int maxTime) async {
  Simulator.setMaxSimTime(maxTime);
  unawaited(Simulator.run());
}

Future<void> cycles(Logic clk, int n) async {
  for (var i = 0; i < n; i++) {
    await clk.nextPosedge;
  }
}

/// Waits until [cond] is true at a falling edge of [clk], or fails.
Future<void> waitUntil(Logic clk, bool Function() cond, String what) async {
  for (var i = 0; i < 100000; i++) {
    await clk.nextNegedge;
    if (cond()) return;
  }
  fail('timed out waiting for $what');
}

Future<void> resetDut(CdcDut d) async {
  d.wrReset.inject(1);
  d.rdReset.inject(1);
  d.wrEn.inject(0);
  d.rdEn.inject(0);
  d.wrData.inject(0);
  for (var i = 0; i < 4; i++) {
    await d.wrClk.nextPosedge;
    await d.rdClk.nextPosedge;
  }
  await d.wrClk.nextNegedge;
  d.wrReset.inject(0);
  await d.rdClk.nextNegedge;
  d.rdReset.inject(0);
  await waitUntil(d.wrClk, () => !d.full, 'the reset handshake');
  await cycles(d.rdClk, 8);
}

/// Stops or starts a gated clock while its free clock is low, so the gate
/// makes no short pulse.
Future<void> gateClock(Logic free, Logic run, bool on) async {
  await free.nextNegedge;
  run.inject(on ? 1 : 0);
}

/// The words of a test and the times of their pushes.
class CdcStream {
  final CdcDut d;
  final List<int> words = [];
  final List<int> pushTimes = [];
  int popped = 0;
  final List<String> errors = [];
  final int seed;

  CdcStream(this.d, {this.seed = 0});

  int value(int i) => (i * 0x9e3779b1 + 0x5bd1e995 + seed) & d.mask;

  int pushedBefore(int time) {
    var n = 0;
    while (n < pushTimes.length && pushTimes[n] < time) {
      n++;
    }
    return n;
  }

  /// Pushes [count] words, each with chance [rate] on a write clock. It
  /// stops after [tries] write clocks.
  Future<void> write(
    int count, {
    double rate = 1,
    Random? rng,
    int tries = 1 << 30,
  }) async {
    final end = words.length + count;
    while (words.length < end && errors.isEmpty && tries-- > 0) {
      await d.wrClk.nextNegedge;
      final want = rng == null || rng.nextDouble() < rate;
      final v = value(words.length);
      d.wrData.inject(v);
      d.wrEn.inject(want ? 1 : 0);
      final take = want && !d.full;
      await d.wrClk.nextPosedge;
      if (take) {
        words.add(v);
        pushTimes.add(Simulator.time);
      }
    }
    await d.wrClk.nextNegedge;
    d.wrEn.inject(0);
  }

  /// Pops until [count] words are out, each with chance [rate] on a read
  /// clock.
  Future<void> read(
    int count, {
    double rate = 1,
    Random? rng,
    int idleLimit = 400,
  }) async {
    final end = popped + count;
    var idle = 0;
    while (popped < end && errors.isEmpty) {
      await d.rdClk.nextNegedge;
      final empty = d.empty;
      final want = rng == null || rng.nextDouble() < rate;
      d.rdEn.inject(want ? 1 : 0);
      if (!empty) {
        idle = 0;
        if (popped >= words.length) {
          errors.add('rd_empty low with no word written (pop $popped)');
          break;
        }
        final v = d.fifo.output('rd_data').value;
        if (!v.isValid || v.toInt() != words[popped]) {
          errors.add('pop $popped got $v, want ${words[popped]}');
          break;
        }
      } else if (popped < words.length && ++idle > idleLimit) {
        errors.add('rd_empty stuck high at pop $popped of ${words.length}');
        break;
      }
      await d.rdClk.nextPosedge;
      if (want && !empty) popped++;
    }
    await d.rdClk.nextNegedge;
    d.rdEn.inject(0);
  }

  void check() => expect(errors, isEmpty);
}

/// FNV-1a of the SystemVerilog without the line with the generation time.
String svHash(String sv) {
  var h = 0xcbf29ce484222325;
  final lines = sv.split('\n').where((l) => !l.contains('Generation time'));
  for (final b in utf8.encode(lines.join('\n'))) {
    h ^= b;
    h *= 0x100000001b3;
  }
  String half(int v) => (v & 0xffffffff).toRadixString(16).padLeft(8, '0');
  return half(h >> 32) + half(h);
}

Future<String> emitSv(HarborCdcFifo f) async {
  for (final p in [
    'wr_clk',
    'wr_reset',
    'wr_data',
    'wr_en',
    'rd_clk',
    'rd_reset',
    'rd_en',
  ]) {
    f.input(p).srcConnection! <=
        Logic(name: '${p}_in', width: f.input(p).width);
  }
  await f.build();
  return f.dumpSystemVerilog();
}

/// Waits for `rd_empty` to fall, then pops [n] words with `rd_en` held high.
/// Returns an error if `rd_empty` rises before the last word.
Future<String?> blindPop(CdcDut d, CdcStream s, int n) async {
  await d.rdClk.nextNegedge;
  for (var i = 0; d.empty; i++) {
    if (i > 400) return 'rd_empty stuck high';
    await d.rdClk.nextNegedge;
  }
  d.rdEn.inject(1);
  String? err;
  for (var i = 0; i < n; i++) {
    if (d.empty) {
      err = 'bubble at word ${s.popped}, $i of $n';
      break;
    }
    final v = d.fifo.output('rd_data').value;
    if (!v.isValid || v.toInt() != s.words[s.popped]) {
      s.errors.add('pop ${s.popped} got $v, want ${s.words[s.popped]}');
      break;
    }
    await d.rdClk.nextPosedge;
    s.popped++;
    await d.rdClk.nextNegedge;
  }
  d.rdEn.inject(0);
  if (err != null) await s.read(s.words.length - s.popped);
  return err;
}

/// A writer pushes blocks of [sizes] words (in a random order, or in the
/// list order with [inOrder]) with random stalls, and follows
/// the settle recipe of [HarborCdcFifo.blindPopSettleWrCycles]: it adds one
/// to a block count that many write clocks after the last push of a block.
/// The count crosses to the read clock through two flops and
/// [HarborCdcFifo.blindPopSettleRdCycles] more. The reader waits for a
/// counted block and a low `rd_empty`, then pops the full block with
/// `rd_en` held high. Returns the bubbles and wrong words.
Future<List<String>> mimicBlocks(
  CdcDut d,
  Random rng, {
  required int blocks,
  List<int> sizes = const [1, 2, 7, 8, 128],
  int maxPause = 300,
  bool inOrder = false,
}) async {
  final s = CdcStream(d, seed: rng.nextInt(1 << 16));
  final errors = <String>[];
  final taken = <int>[];
  final due = <int>[];
  var counted = 0;
  var done = false;

  Future<void> counter() async {
    while (!done) {
      await d.wrClk.nextPosedge;
      while (due.isNotEmpty && Simulator.time >= due.first) {
        due.removeAt(0);
        counted++;
      }
    }
  }

  final sync = List.filled(2 + HarborCdcFifo.blindPopSettleRdCycles, 0);
  Future<void> syncer() async {
    while (!done) {
      await d.rdClk.nextPosedge;
      for (var i = sync.length - 1; i > 0; i--) {
        sync[i] = sync[i - 1];
      }
      sync[0] = counted;
    }
  }

  Future<void> writer() async {
    for (var b = 0; b < blocks; b++) {
      final n = sizes[inOrder ? b % sizes.length : rng.nextInt(sizes.length)];
      for (var i = 0; i < n; i++) {
        final stall = rng.nextInt(8) < 5 ? 0 : rng.nextInt(5);
        await cycles(d.wrClk, stall);
        final before = s.words.length;
        while (s.words.length == before) {
          await s.write(1);
        }
      }
      taken.add(n);
      due.add(
        s.pushTimes.last + HarborCdcFifo.blindPopSettleWrCycles * d.wrPeriod,
      );
    }
  }

  Future<void> reader() async {
    var block = 0;
    while (block < blocks && errors.isEmpty && s.errors.isEmpty) {
      await d.rdClk.nextNegedge;
      if (sync.last <= block || d.empty) continue;
      if (maxPause > 0 && rng.nextInt(6) == 0) {
        await cycles(d.rdClk, rng.nextInt(maxPause));
      }
      final err = await blindPop(d, s, taken[block]);
      if (err != null) errors.add('block $block of ${taken[block]}: $err');
      block++;
    }
  }

  final bg = [counter(), syncer()];
  await Future.wait([writer(), reader()]);
  done = true;
  await Future.wait(bg);
  return [...errors, ...s.errors];
}

/// Pushes one word into the empty FIFO [trials] times at a sweep of clock
/// phases. Each time, it waits [wrCycles] write clocks after the push, and
/// then counts the read clocks until [seen] is true. Returns the largest
/// count plus one, because a synchronizer flop can take a value one clock
/// late in silicon.
Future<int> settleRdClocks(
  CdcDut d, {
  required int wrCycles,
  required bool Function(int pushes) seen,
  int trials = 64,
}) async {
  final s = CdcStream(d);
  var most = 0;
  for (var t = 0; t < trials; t++) {
    await cycles(d.wrClk, t % 7);
    await s.write(1);
    // The write returns after the falling edge that follows the push.
    await cycles(d.wrClk, wrCycles);
    var n = 0;
    do {
      await d.rdClk.nextPosedge;
      n++;
      await d.rdClk.nextNegedge;
    } while (!seen(s.words.length) && n < 400);
    most = max(most, n + 1);
    await s.read(1);
    await cycles(d.rdClk, 4);
  }
  s.check();
  return most;
}

/// The push count that the read side uses for `rd_empty`.
int pushesSeen(CdcDut d) {
  int v(String name) =>
      d.fifo.signals.firstWhere((s) => s.name == name).value.toInt();
  final left = d.fifo.signals.firstWhere((s) => s.name == 'rd_push_left');
  return (v('rd_push_left') + v('rd_pop_count')) % (1 << left.width);
}

/// The flops and the inputs of [fifo] that reach [signal] with no flop
/// between.
Set<String> coneSources(HarborCdcFifo fifo, Logic signal) {
  final seen = <Logic>{};
  final out = <String>{};
  final stack = [signal.srcConnection!];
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

/// The signal of [fifo] with the name [name].
Logic fifoSignal(HarborCdcFifo fifo, String name) =>
    fifo.signals.firstWhere((s) => s.name == name);
