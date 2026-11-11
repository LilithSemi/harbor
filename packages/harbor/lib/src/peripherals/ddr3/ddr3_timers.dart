/// DDR3 timing register file in tCK counts.
library;

import 'package:rohd/rohd.dart';

import 'ddr3_jedec.dart';

/// Smallest tCK the widths cover, DDR3-2133.
const int _tCkMin = 938;

int _ck(int ps) => (ps + _tCkMin - 1) ~/ _tCkMin;

int _maxOf(int a, int b) => a > b ? a : b;

/// One register. [maxValue] is the largest count SPD bytes can encode at
/// 938 ps (JESD21-C Annex K, MTB 125 ps), or the largest JEDEC value
/// (JESD79-3F Table 68).
///
/// Fixed values the file does not hold: tCCD is 4, and write to precharge is
/// WL + 4 + tWR for BL8. tDAL uses the WR value in MR0, not [tWr]. AL is 0.
enum Ddr3TimerField {
  cl(14),
  cwl(10),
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
  tDllk(512),
  tXp(3, 7500),
  tXpdll(10, 24000),
  tCkesr(4, 7500 + _tCkMin),
  tCksre(5, 10000),
  tCksrx(5, 10000),
  tWlmrd(40),
  tWldqsen(25),
  tWlo(0, 9000),
  tWloe(0, 2000),
  tAonpd(0, 8500);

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
    tXp => c.tXp,
    tXpdll => c.tXpdll,
    tCkesr => c.tCkesr,
    tCksre => c.tCksre,
    tCksrx => c.tCksrx,
    tWlmrd => c.tWlmrd,
    tWldqsen => c.tWldqsen,
    tWlo => c.tWlo,
    tWloe => c.tWloe,
    tAonpd => c.tAonpd,
  };
}

/// Timing registers in tCK counts. Reset loads [preset]. Each field is an
/// output with its [Ddr3TimerField.portName].
///
/// Load port: a cycle with `load` high writes `load_value` into the field
/// with index `load_index` ([Ddr3TimerField.index]). Loads count only before
/// `start` first goes high. A load after that, an index past the last field
/// or a value wider than the field sets the sticky `load_err` and changes
/// nothing. Reset clears `load_err`.
class Ddr3Timers extends Module {
  static int get indexWidth => Ddr3TimerField.values.length.bitLength;

  static int get valueWidth =>
      Ddr3TimerField.values.map((f) => f.width).reduce(_maxOf);

  final Ddr3Clocks preset;

  Logic get loadErr => output('load_err');

  Ddr3Timers(
    Logic clk,
    Logic reset, {
    required this.preset,
    Logic? start,
    Logic? load,
    Logic? loadIndex,
    Logic? loadValue,
    super.name = 'ddr3_timers',
  }) : super(
         definitionName:
             'Ddr3Timers_${presetTag(preset)}${load == null ? '' : '_ld'}',
       ) {
    for (final f in Ddr3TimerField.values) {
      final v = f.of(preset);
      if (v < 0 || v.bitLength > f.width) {
        throw ArgumentError.value(v, f.name, 'outside ${f.width} bits');
      }
    }
    if ((load == null) != (loadIndex == null) ||
        (load == null) != (loadValue == null) ||
        (load == null) != (start == null)) {
      throw ArgumentError('give start, load, loadIndex and loadValue together');
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);

    final regs = [
      for (final f in Ddr3TimerField.values)
        Logic(name: '${f.portName}_q', width: f.width),
    ];
    for (final f in Ddr3TimerField.values) {
      addOutput(f.portName, width: f.width) <= regs[f.index];
    }
    final err = Logic(name: 'load_err_q');
    addOutput('load_err') <= err;

    final presetAll = [
      for (final f in Ddr3TimerField.values)
        regs[f.index] < Const(f.of(preset), width: f.width),
    ];
    if (load == null) {
      Sequential(clk, [
        If(reset, then: [...presetAll, err < 0]),
      ]);
      return;
    }
    final st = addInput('start', start!);
    final ld = addInput('load', load);
    final idx = addInput('load_index', loadIndex!, width: indexWidth);
    final val = addInput('load_value', loadValue!, width: valueWidth);

    final locked = Logic(name: 'locked');
    final lockedNow = (locked | st).named('locked_now');
    final fits = Logic(name: 'value_fits');
    final last = Ddr3TimerField.values.length - 1;
    Combinational([
      fits < 0,
      Case(idx, [
        for (final f in Ddr3TimerField.values)
          CaseItem(Const(f.index, width: indexWidth), [
            fits <
                (f.width == valueWidth
                    ? Const(1)
                    : val.getRange(f.width).eq(0)),
          ]),
      ]),
    ]);
    final bad = (lockedNow | idx.gt(Const(last, width: indexWidth)) | ~fits)
        .named('load_bad');

    Sequential(clk, [
      If(
        reset,
        then: [...presetAll, err < 0, locked < 0],
        orElse: [
          If(st, then: [locked < 1]),
          If(
            ld,
            then: [
              If(
                bad,
                then: [err < 1],
                orElse: [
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
        ],
      ),
    ]);
  }

  /// Short tag of [c] for definition names.
  static String presetTag(Ddr3Clocks c) => [
    for (final f in Ddr3TimerField.values) f.of(c).toRadixString(36),
  ].join('_');

  /// The register for [f].
  Logic field(Ddr3TimerField f) => output(f.portName);
}
