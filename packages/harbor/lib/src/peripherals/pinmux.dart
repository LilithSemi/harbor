import 'dart:math' as math;

import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import 'register_block.dart';
import 'register_map.dart';

/// The direction of a pin function, as the pad sees it.
enum HarborPinDirection {
  /// A device output drives the pad.
  output,

  /// The pad drives a device input.
  input,
}

/// One function that a pad of a pinmux bank can select.
class HarborPinFunction {
  /// The pad in its bank.
  final int pad;

  /// The signal name, for example `uart1.tx` or `geyser.out[0]`. Functions
  /// with the same name are one signal.
  final String name;
  final HarborPinDirection direction;

  /// When true, the output drives the output enable of the pad. When false,
  /// the pad is an output while the function has it.
  final bool hasOe;

  /// The value of an input when no pad selects it, 0 or 1.
  final int idle;

  const HarborPinFunction.output(this.pad, this.name, {this.hasOe = false})
    : direction = HarborPinDirection.output,
      idle = 0;

  const HarborPinFunction.input(this.pad, this.name, {this.idle = 0})
    : direction = HarborPinDirection.input,
      hasOe = false;

  bool get isInput => direction == HarborPinDirection.input;
}

/// A group of pads with one FUNC field width. The functions of a pad are in
/// list order. In a [hosted] bank, FUNC value k selects the k-th function and
/// 0 keeps the pad on its host. In a bank with no host, FUNC value k selects
/// function k + 1, and 0 selects the first function.
class HarborPinmuxBank {
  final int padCount;
  final List<HarborPinFunction> functions;
  final bool hosted;

  const HarborPinmuxBank(
    this.padCount, {
    this.functions = const [],
    this.hosted = true,
  });

  /// The FUNC value of function [n] of a pad, counted from 0.
  int valueOf(int n) => hosted ? n + 1 : n;

  /// The largest FUNC value that [pad] stores.
  int maxValue(int pad) => functionsOf(pad).length - (hosted ? 0 : 1);

  List<HarborPinFunction> functionsOf(int pad) => [
    for (final f in functions)
      if (f.pad == pad) f,
  ];

  /// The most functions that one pad has.
  int get choices {
    final counts = <int, int>{};
    for (final f in functions) {
      counts[f.pad] = (counts[f.pad] ?? 0) + 1;
    }
    return counts.values.fold(0, (a, b) => a > b ? a : b);
  }

  /// A bank with no host has at least 1 bit, so FUNC shows the selection.
  int get fieldWidth => choices == 0
      ? 0
      : hosted
      ? choices.bitLength
      : math.max(1, (choices - 1).bitLength);

  int get padsPerRegister => fieldWidth == 0 ? 0 : 32 ~/ fieldWidth;

  int get registerCount =>
      fieldWidth == 0 ? 0 : (padCount + padsPerRegister - 1) ~/ padsPerRegister;

  /// Throws [ArgumentError] on a bad pad, a function given twice on one pad,
  /// or two functions with one name and different shapes.
  static void validate(List<HarborPinmuxBank> banks) {
    final shapes = <String, HarborPinFunction>{};
    for (final (b, bank) in banks.indexed) {
      if (bank.padCount < 1) {
        throw ArgumentError.value(bank.padCount, 'padCount', 'bank $b');
      }
      if (!bank.hosted) {
        for (var j = 0; j < bank.padCount; j++) {
          if (bank.functionsOf(j).isEmpty) {
            throw ArgumentError.value(j, 'pad', 'of bank $b has no function');
          }
        }
      }
      final seen = <(int, String)>{};
      for (final f in bank.functions) {
        if (f.pad < 0 || f.pad >= bank.padCount) {
          throw ArgumentError.value(
            f.pad,
            'pad',
            'is outside the ${bank.padCount} pads of bank $b',
          );
        }
        if (!seen.add((f.pad, f.name))) {
          throw ArgumentError.value(
            f.pad,
            'pad',
            'has ${f.name} two times in bank $b',
          );
        }
        if (f.idle != 0 && f.idle != 1) {
          throw ArgumentError.value(f.idle, 'idle', 'of ${f.name}');
        }
        final first = shapes.putIfAbsent(f.name, () => f);
        if (first.direction != f.direction ||
            first.hasOe != f.hasOe ||
            first.idle != f.idle) {
          throw ArgumentError.value(f.name, 'name', 'has two different shapes');
        }
      }
    }
  }

  /// The distinct signals of [banks] in the order they first occur.
  static List<HarborPinFunction> signals(List<HarborPinmuxBank> banks) {
    final out = <String, HarborPinFunction>{};
    for (final bank in banks) {
      for (final f in bank.functions) {
        out.putIfAbsent(f.name, () => f);
      }
    }
    return out.values.toList();
  }

  /// An 8-digit FNV-1a hash of [signature], for definition names.
  static String hash(List<HarborPinmuxBank> banks) {
    var h = 0x811c9dc5;
    for (final c in signature(banks).codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  /// A short text that is the same for two equal configurations.
  static String signature(List<HarborPinmuxBank> banks) => [
    for (final bank in banks)
      [
        bank.hosted ? bank.padCount : '${bank.padCount}f',
        for (final f in bank.functions)
          '${f.pad}:${f.name}:${f.direction.name}:${f.hasOe}:${f.idle}',
      ].join(','),
  ].join(';');
}

/// The FUNC register name of register [index] of bank [bank]. The name has a
/// bank prefix when there is more than one bank.
String harborPinmuxRegisterName(int bank, int index, int bankCount) =>
    bankCount > 1 ? 'B${bank}_FUNC$index' : 'FUNC$index';

/// The FUNC registers of [banks], 32 bits each, from [offset] with [stride]
/// bytes between registers. [firstPins] gives the host pin of pad 0 of each
/// bank for the descriptions.
List<HarborRegister> harborPinmuxRegisters(
  List<HarborPinmuxBank> banks, {
  required int offset,
  int stride = 8,
  List<int>? firstPins,
}) {
  final regs = <HarborRegister>[];
  var at = offset;
  for (final (b, bank) in banks.indexed) {
    final w = bank.fieldWidth;
    final per = bank.padsPerRegister;
    for (var r = 0; r < bank.registerCount; r++) {
      final pads = [
        for (var j = r * per; j < (r + 1) * per && j < bank.padCount; j++) j,
      ];
      regs.add(
        HarborRegister(
          harborPinmuxRegisterName(b, r, banks.length),
          offset: at,
          width: 32,
          description:
              'Function select of pads ${pads.first} to ${pads.last} of '
              'bank $b.',
          fields: [
            for (final j in pads)
              HarborField(
                'PAD$j',
                bit: (j - r * per) * w,
                width: w,
                source: HarborFieldSource.live,
                hook: HarborHook.write,
                description: _padText(bank, j, firstPins?[b]),
              ),
          ],
        ),
      );
      at += stride;
    }
  }
  return regs;
}

String _padText(HarborPinmuxBank bank, int pad, int? firstPin) {
  final fns = bank.functionsOf(pad);
  final where = firstPin == null ? 'pad $pad' : 'pin ${firstPin + pad}';
  final list = [
    if (bank.hosted) '0 is GPIO',
    for (final (k, f) in fns.indexed) '${bank.valueOf(k)} is ${f.name}',
  ].join(', ');
  return 'Function of $where: $list. A write of a value above '
      '${bank.maxValue(pad)} is not stored.';
}

/// Builds the FUNC flops of [banks] behind [regs], which holds the registers
/// of [harborPinmuxRegisters]. A write of a value above [HarborPinmuxBank.maxValue]
/// keeps the old value. Gives the FUNC value of each pad by bank,
/// with no values for a bank that has no functions.
List<List<Logic>> harborPinmuxSelects(
  HarborRegisterBlock regs,
  List<HarborPinmuxBank> banks,
  Logic clk,
  Logic reset,
) {
  final out = <List<Logic>>[];
  final resets = <Conditional>[];
  final writes = <Conditional>[];
  for (final (b, bank) in banks.indexed) {
    final w = bank.fieldWidth;
    final per = bank.padsPerRegister;
    final sels = <Logic>[];
    for (var r = 0; r < bank.registerCount; r++) {
      final name = harborPinmuxRegisterName(b, r, banks.length);
      final strobe = regs.writeStrobe(name);
      final data = regs.writeData(name);
      for (var j = r * per; j < (r + 1) * per && j < bank.padCount; j++) {
        final top = bank.maxValue(j);
        final q = Logic(name: 'func_b${b}_pad$j', width: w);
        final lo = (j - r * per) * w;
        final d = data.getRange(lo, lo + w);
        final ok = top >= (1 << w) - 1
            ? strobe
            : strobe & d.lte(Const(top, width: w));
        resets.add(q < Const(0, width: w));
        writes.add(If(ok, then: [q < d]));
        regs.live('$name.PAD$j') <= q;
        sels.add(q);
      }
    }
    out.add(sels);
  }
  if (resets.isNotEmpty) {
    Sequential(clk, [If(reset, then: resets, orElse: writes)]);
  }
  return out;
}

/// Builds the pad nets of [banks] from the FUNC values [selects]. [out] and
/// [oe] hold one net for each pad, banks in order from pad 0, and give the
/// host value of a hosted pad. A pad with functions gets new nets. An input
/// function makes the pad out and oe 0. [fnIn] gets the level of each input
/// signal: the lowest pad that selects it, else its idle value.
void harborPinmuxPads(
  List<HarborPinmuxBank> banks,
  List<List<Logic>> selects, {
  required Logic padIn,
  required List<Logic> out,
  required List<Logic> oe,
  required Logic Function(String name) fnOut,
  required Logic Function(String name) fnOe,
  required void Function(String name, Logic level) fnIn,
}) {
  final taps = <String, List<(int, Logic)>>{};
  var first = 0;
  for (final (b, bank) in banks.indexed) {
    for (var j = 0; j < bank.padCount && selects[b].isNotEmpty; j++) {
      final fns = bank.functionsOf(j);
      if (fns.isEmpty) continue;
      final p = first + j;
      final sel = selects[b][j];
      final outs = <Logic>[];
      final oes = <Logic>[];
      if (bank.hosted) {
        final host = sel.eq(Const(0, width: sel.width));
        outs.add(out[p] & host);
        oes.add(oe[p] & host);
      }
      for (final (n, f) in fns.indexed) {
        final v = bank.valueOf(n);
        final hit = sel
            .eq(Const(v, width: sel.width))
            .named('func_hit_p${p}_$v');
        if (f.isInput) {
          taps.putIfAbsent(f.name, () => []).add((p, hit));
        } else {
          outs.add(fnOut(f.name) & hit);
          oes.add((f.hasOe ? fnOe(f.name) : Const(1)) & hit);
        }
      }
      out[p] = outs.isEmpty ? Const(0) : outs.reduce((a, c) => a | c);
      oe[p] = oes.isEmpty ? Const(0) : oes.reduce((a, c) => a | c);
    }
    first += bank.padCount;
  }

  // The lowest pad that selects an input wins.
  for (final s in HarborPinmuxBank.signals(banks)) {
    if (!s.isInput) continue;
    Logic v = Const(s.idle);
    for (final (p, hit) in (taps[s.name] ?? const <(int, Logic)>[]).reversed) {
      v = mux(hit, padIn[p], v);
    }
    fnIn(s.name, v);
  }
}

/// Adds the pinmux ports of [signals] to [m]. Signal k of an output has the
/// inputs `fn_out_<k>` and, with an output enable, `fn_oe_<k>`. Signal k of
/// an input has the output `fn_in_<k>`.
void harborPinmuxPorts(BridgeModule m, List<HarborPinFunction> signals) {
  for (final (k, s) in signals.indexed) {
    if (s.isInput) {
      m.addOutput('fn_in_$k');
    } else {
      m.createPort('fn_out_$k', PortDirection.input);
      if (s.hasOe) m.createPort('fn_oe_$k', PortDirection.input);
    }
  }
}
