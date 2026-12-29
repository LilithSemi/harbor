import 'package:rohd/rohd.dart';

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
/// list order. FUNC value k of a pad selects its k-th function, and 0 keeps
/// the pad on its host.
class HarborPinmuxBank {
  final int padCount;
  final List<HarborPinFunction> functions;

  const HarborPinmuxBank(this.padCount, {this.functions = const []});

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

  int get fieldWidth => choices.bitLength;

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

  /// A short text that is the same for two equal configurations.
  static String signature(List<HarborPinmuxBank> banks) => [
    for (final bank in banks)
      [
        bank.padCount,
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
    '0 is GPIO',
    for (final (k, f) in fns.indexed) '${k + 1} is ${f.name}',
  ].join(', ');
  return 'Function of $where: $list. A write of a value above ${fns.length} '
      'is not stored.';
}

/// Builds the FUNC flops of [banks] behind [regs], which holds the registers
/// of [harborPinmuxRegisters]. A write of a value above the function count
/// of a pad keeps the old value. Gives the FUNC value of each pad by bank,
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
        final count = bank.functionsOf(j).length;
        final q = Logic(name: 'func_b${b}_pad$j', width: w);
        final lo = (j - r * per) * w;
        final d = data.getRange(lo, lo + w);
        final ok = count >= (1 << w) - 1
            ? strobe
            : strobe & d.lte(Const(count, width: w));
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
