/// The word mux of the DDR3 diagnostic read port.
library;

import 'package:rohd/rohd.dart';

/// One diagnostic of the DDR3 read port: the 32-bit words from [firstWord]
/// to [firstWord] + [words] - 1 hold its [width] bits, bit 0 in bit 0 of
/// the first word. The bits above [width] in the last word read 0.
class HarborDdr3DebugEntry {
  /// The signal name, as the status output had before.
  final String name;

  /// The `dbg_sel` value of the first word.
  final int firstWord;

  /// Words of the signal.
  final int words;

  /// Bits of the signal.
  final int width;

  const HarborDdr3DebugEntry({
    required this.name,
    required this.firstWord,
    required this.words,
    required this.width,
  });

  @override
  String toString() => '$name: words $firstWord+$words ($width bits)';
}

/// The 32-bit words of each source, with [sel] as a global word index.
///
/// Each source has three flop stages: the decode of [sel] into a hit and a
/// local word index, the word of each group of 16, and the word, or 0 when
/// [sel] is not in its range. `word` is the OR of the word flops, so it
/// changes [latency] clocks after [sel]. Each stage has one LUT level or a
/// 16:1 slice mux, and the OR is the only logic after the flops.
class Ddr3DebugMux extends Module {
  /// Clocks from a [sel] change to its word on `word`.
  static const int latency = 3;

  Logic get word => output('word');

  Ddr3DebugMux(
    Logic clk,
    Logic reset,
    Logic sel, {
    required List<(HarborDdr3DebugEntry, Logic)> sources,
    super.name = 'ddr3_debug_mux',
  }) : super(
         definitionName:
             'Ddr3DebugMux_s${sel.width}'
             '_${sources.map((s) => '${s.$1.firstWord}x${s.$1.width}').join('_')}',
         reserveDefinitionName: true,
       ) {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    sel = addInput('sel', sel, width: sel.width);
    final sw = sel.width;
    // One more bit, so the end of a range at 2^sw does not wrap to 0.
    final selX = sel.zeroExtend(sw + 1);
    Logic flop(Logic v, String n) {
      final q = Logic(name: n, width: v.width);
      Sequential(clk, reset: reset, [q < v]);
      return q;
    }

    // A mux tree on [bits], low bit first. A missing word reads 0.
    Logic tree(List<Logic> words, List<Logic> bits) {
      var level = words;
      for (var b = 0; level.length > 1; b++) {
        level = [
          for (var k = 0; k < level.length; k += 2)
            k + 1 < level.length
                ? mux<Logic>(bits[b], level[k + 1], level[k])
                : mux<Logic>(bits[b], Const(0, width: 32), level[k]),
        ];
      }
      return level.single;
    }

    final qs = <Logic>[];
    for (final (i, (e, src)) in sources.indexed) {
      final s = addInput('src_$i', src, width: e.width);
      final padded = s.zeroExtend(e.words * 32);
      final words = [
        for (var k = 0; k < e.words; k++) padded.getRange(32 * k, 32 * k + 32),
      ];
      final hit = flop(
        selX.gte(Const(e.firstWord, width: sw + 1)) &
            selX.lt(Const(e.firstWord + e.words, width: sw + 1)),
        'hit_q_$i',
      );
      final local = flop(sel - Const(e.firstWord, width: sw), 'local_q_$i');
      final lo = [for (var b = 0; b < 4 && b < sw; b++) local[b]];
      final groups = [
        for (var g = 0; g < e.words; g += 16)
          flop(
            tree(words.sublist(g, g + 16 < e.words ? g + 16 : e.words), lo),
            'group_q_${i}_${g ~/ 16}',
          ),
      ];
      final hi = [
        for (var b = 4; b < sw; b++) flop(local[b], 'local_hi_q_${i}_$b'),
      ];
      final hit2 = flop(hit, 'hit_q2_$i');
      final q = flop(
        mux<Logic>(hit2, tree(groups, hi), Const(0, width: 32)),
        'word_q_$i',
      );
      qs.add(q);
    }
    addOutput('word', width: 32) <=
        (qs.isEmpty ? Const(0, width: 32) : qs.reduce((a, b) => a | b));
  }
}
