import 'dart:async';
import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_debug_mux.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// Runs one mux with sources of [widths] from word [start] and checks each
/// `sel` value against a slice of the source values.
Future<void> _check(List<int> widths, {int start = 0, int seed = 1}) async {
  final rnd = Random(seed);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic();
  final entries = <HarborDdr3DebugEntry>[];
  var next = start;
  for (final (i, w) in widths.indexed) {
    final e = HarborDdr3DebugEntry(
      name: 's$i',
      firstWord: next,
      words: (w + 31) ~/ 32,
      width: w,
    );
    next += e.words;
    entries.add(e);
  }
  final sw = (next - 1).bitLength.clamp(1, 32);
  final sel = Logic(width: sw);
  final srcs = [for (final w in widths) Logic(width: w)];
  final mux = Ddr3DebugMux(
    clk,
    reset,
    sel,
    sources: [for (final (i, e) in entries.indexed) (e, srcs[i])],
  );
  await mux.build();

  BigInt random(int w) {
    var v = BigInt.zero;
    for (var i = 0; i < w; i++) {
      if (rnd.nextBool()) v |= BigInt.one << i;
    }
    return v;
  }

  final vals = [for (final w in widths) random(w)];
  for (final (i, s) in srcs.indexed) {
    s.put(LogicValue.ofBigInt(vals[i], widths[i]));
  }
  int expected(int s) {
    for (final (i, e) in entries.indexed) {
      if (s >= e.firstWord && s < e.firstWord + e.words) {
        return (vals[i] >> (32 * (s - e.firstWord))).toUnsigned(32).toInt();
      }
    }
    return 0;
  }

  int word() {
    final v = mux.word.value;
    expect(v.isValid, isTrue);
    return v.toInt();
  }

  reset.put(1);
  sel.put(0);
  Simulator.setMaxSimTime(100000000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  await clk.nextNegedge;
  expect(word(), 0, reason: 'reset');
  reset.put(0);

  // Every sel value, then random sel each clock. The word of a sel shows
  // latency rising edges later, and not before it.
  const lat = Ddr3DebugMux.latency;
  final all = 1 << sw;
  final seq = [
    for (var s = 0; s < all; s++) s,
    for (var i = 0; i < 200; i++) rnd.nextInt(all),
  ];
  final want = [for (var i = 0; i < lat; i++) 0];
  final sels = [for (var i = 0; i < lat; i++) -1];
  for (final s in seq) {
    sel.put(s);
    expect(word(), want[want.length - lat], reason: 'sel $s before the edge');
    await clk.nextNegedge;
    want.add(expected(s));
    sels.add(s);
    final i = want.length - lat;
    expect(word(), want[i], reason: 'sel ${sels[i]} of $next words');
  }

  // The last word of the last entry holds while sel holds.
  final last = next - 1;
  sel.put(last);
  for (var i = 0; i < lat; i++) {
    await clk.nextNegedge;
  }
  for (var i = 0; i < 8; i++) {
    expect(word(), expected(last), reason: 'hold');
    await clk.nextNegedge;
  }
  await Simulator.endSimulation();
}

void main() {
  tearDown(Simulator.reset);

  final cases = <String, (List<int>, int)>{
    '1 word, 1 bit': ([1], 0),
    '1 word, 32 bits': ([32], 0),
    '63 words, partial first': ([32 * 20 + 7, 32 * 42], 0),
    '64 words, partial last': ([32 * 40, 32 * 23 + 5], 0),
    '65 words, 1-bit first': ([1, 32 * 63 + 1], 0),
    '128 words': ([32 * 100, 32 * 28], 0),
    '132 words, KC705 map': ([448, 1792, 128, 640, 1156, 5], 0),
    'KC705 controller group': ([448, 1792, 128], 0),
    'KC705 PHY group from word 74': ([640, 1156, 5], 74),
    'from word 60 to word 63': ([32 * 3 + 9], 60),
    'from word 100 to word 127': ([32 * 28], 100),
  };
  for (final c in cases.entries) {
    test(c.key, () => _check(c.value.$1, start: c.value.$2));
  }
}
