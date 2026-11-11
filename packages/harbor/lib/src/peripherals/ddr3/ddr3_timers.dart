/// DDR3 timing register file in tCK counts.
library;

import 'package:rohd/rohd.dart';

import 'ddr3_jedec.dart';

/// Smallest tCK the widths cover, DDR3-2133.
const int _tCkMin = 938;

int _ck(int ps) => (ps + _tCkMin - 1) ~/ _tCkMin;

int _maxOf(int a, int b) => a > b ? a : b;

/// One register. [maxValue] is the largest count SPD bytes can encode at
/// 938 ps (JESD21-C Annex K, MTB 125 ps), or the largest JEDEC value.
enum Ddr3TimerField {
  cl(14),
  cwl(10),
  al(13),
  tRcd(0, 255 * 125),
  tRp(0, 255 * 125),
  tRas(0, 4095 * 125),
  tRc(0, 4095 * 125),
  tRrd(0, 255 * 125),
  tFaw(0, 4095 * 125),
  tWr(0, 255 * 125),
  tWtr(0, 255 * 125),
  tRtp(0, 255 * 125),
  tRfc(0, 65535 * 125),
  tRefi(0, 0),
  tXpr(0, 65535 * 125 + 10000),
  tMod(12, 15000),
  tMrd(4),
  tZqInit(512, 640000),
  tZqOper(256, 320000),
  tZqCs(64, 80000),
  tCke(3, 7500),
  tXs(0, 65535 * 125 + 10000),
  tDllk(512);

  const Ddr3TimerField(this._nck, [this._ps = 0]);

  final int _nck;
  final int _ps;

  int get maxValue =>
      this == tRefi ? 7800000 ~/ _tCkMin : _maxOf(_nck, _ck(_ps));

  int get width => maxValue.bitLength;

  /// Port name, for example `t_rcd`.
  String get portName =>
      name.replaceAllMapped(RegExp('[A-Z]'), (m) => '_${m[0]!.toLowerCase()}');

  /// This field of [c].
  int of(Ddr3Clocks c) => switch (this) {
    cl => c.cl,
    cwl => c.cwl,
    al => c.al,
    tRcd => c.tRcd,
    tRp => c.tRp,
    tRas => c.tRas,
    tRc => c.tRc,
    tRrd => c.tRrd,
    tFaw => c.tFaw,
    tWr => c.tWr,
    tWtr => c.tWtr,
    tRtp => c.tRtp,
    tRfc => c.tRfc,
    tRefi => c.tRefi,
    tXpr => c.tXpr,
    tMod => c.tMod,
    tMrd => c.tMrd,
    tZqInit => c.tZqInit,
    tZqOper => c.tZqOper,
    tZqCs => c.tZqCs,
    tCke => c.tCke,
    tXs => c.tXs,
    tDllk => c.tDllk,
  };
}

/// Timing registers in tCK counts. Reset loads [preset]. A cycle with `load`
/// high writes the low bits of `load_value` into the field with index
/// `load_index` ([Ddr3TimerField.index]). Each field is an output with its
/// [Ddr3TimerField.portName].
class Ddr3Timers extends Module {
  static int get indexWidth => (Ddr3TimerField.values.length - 1).bitLength;

  static int get valueWidth =>
      Ddr3TimerField.values.map((f) => f.width).reduce(_maxOf);

  final Ddr3Clocks preset;

  Ddr3Timers(
    Logic clk,
    Logic reset, {
    required this.preset,
    Logic? load,
    Logic? loadIndex,
    Logic? loadValue,
    super.name = 'ddr3_timers',
  }) : super(
         definitionName:
             'Ddr3Timers_${_presetTag(preset)}${load == null ? '' : '_ld'}',
       ) {
    for (final f in Ddr3TimerField.values) {
      final v = f.of(preset);
      if (v < 0 || v.bitLength > f.width) {
        throw ArgumentError.value(v, f.name, 'outside ${f.width} bits');
      }
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    final ld = load == null ? Const(0) : addInput('load', load);
    final idx = loadIndex == null
        ? Const(0, width: indexWidth)
        : addInput('load_index', loadIndex, width: indexWidth);
    final val = loadValue == null
        ? Const(0, width: valueWidth)
        : addInput('load_value', loadValue, width: valueWidth);

    final regs = [
      for (final f in Ddr3TimerField.values)
        Logic(name: '${f.portName}_q', width: f.width),
    ];
    for (final f in Ddr3TimerField.values) {
      addOutput(f.portName, width: f.width) <= regs[f.index];
    }

    Sequential(clk, [
      If(
        reset,
        then: [
          for (final f in Ddr3TimerField.values)
            regs[f.index] < Const(f.of(preset), width: f.width),
        ],
        orElse: [
          If(
            ld,
            then: [
              Case(idx, [
                for (final f in Ddr3TimerField.values)
                  CaseItem(Const(f.index, width: indexWidth), [
                    regs[f.index] < val.getRange(0, f.width),
                  ]),
              ]),
            ],
          ),
        ],
      ),
    ]);
  }

  static String _presetTag(Ddr3Clocks c) => [
    for (final f in Ddr3TimerField.values) f.of(c).toRadixString(36),
  ].join('_');

  /// The register for [f].
  Logic field(Ddr3TimerField f) => output(f.portName);
}
