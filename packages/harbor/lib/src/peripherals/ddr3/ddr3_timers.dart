/// DDR3 timing register file in tCK counts.
library;

import 'package:rohd/rohd.dart';

import 'ddr3_config.dart';
import 'ddr3_dfi.dart';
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

  /// The smallest value a load takes. CL and CWL start at 5 (JESD79-3F
  /// Table 68), and a CWL of 0 would break the training waits.
  int get minValue => switch (this) {
    cl || cwl => 5,
    _ => 0,
  };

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

/// Memory geometry the address map uses at run time. [sizeMb] is the size
/// in MiB.
class Ddr3Geometry {
  final int colWidth;
  final int rowWidth;
  final int ranks;
  final int sizeMb;

  const Ddr3Geometry({
    required this.colWidth,
    required this.rowWidth,
    required this.ranks,
    required this.sizeMb,
  });

  /// The geometry of [c] as built.
  factory Ddr3Geometry.fromConfig(HarborDdrConfig c) => Ddr3Geometry(
    colWidth: c.colWidth,
    rowWidth: c.rowWidth,
    ranks: c.ranks,
    sizeMb: c.size >> 20,
  );

  /// The largest geometry a [dfi] seam can carry. Size is not used.
  factory Ddr3Geometry.fromConfigDfi(Ddr3DfiConfig dfi) => Ddr3Geometry(
    colWidth: dfi.colWidth,
    rowWidth: dfi.rowWidth,
    ranks: dfi.ranks,
    sizeMb: 1,
  );

  /// Smallest column and row widths a load may set (JESD79-3F, 512 Mb x16).
  static const int minColWidth = 10;
  static const int minRowWidth = 12;

  String get tag => 'c${colWidth}_r${rowWidth}_k${ranks}_m$sizeMb';
}

/// Geometry registers. They load after the timer fields: index
/// `Ddr3TimerField.values.length + index`.
enum Ddr3GeomField {
  colWidth(4),
  rowWidth(5),
  ranks(2),
  sizeMb(16);

  const Ddr3GeomField(this.width);

  final int width;

  String get portName =>
      'geo_${switch (this) {
        colWidth => 'col_width',
        rowWidth => 'row_width',
        ranks => 'ranks',
        sizeMb => 'size_mb',
      }}';

  /// Load index of this field.
  int get loadIndex => Ddr3TimerField.values.length + index;

  int of(Ddr3Geometry g) => switch (this) {
    colWidth => g.colWidth,
    rowWidth => g.rowWidth,
    ranks => g.ranks,
    sizeMb => g.sizeMb,
  };

  /// Smallest and largest load for a build of [max].
  (int, int) range(Ddr3Geometry max) => switch (this) {
    colWidth => (
      max.colWidth < Ddr3Geometry.minColWidth
          ? max.colWidth
          : Ddr3Geometry.minColWidth,
      max.colWidth,
    ),
    rowWidth => (
      max.rowWidth < Ddr3Geometry.minRowWidth
          ? max.rowWidth
          : Ddr3Geometry.minRowWidth,
      max.rowWidth,
    ),
    ranks => (1, max.ranks),
    sizeMb => (1, max.sizeMb),
  };
}

/// Timing registers in tCK counts, and with [geometry] the geometry
/// registers. Reset loads [preset] and [geometry]. Each field is an output
/// with its [Ddr3TimerField.portName] or [Ddr3GeomField.portName].
///
/// Load port: a cycle with `load` high writes `load_value` into the field
/// with index `load_index` ([Ddr3TimerField.index] or
/// [Ddr3GeomField.loadIndex]). Loads count only before `start` first goes
/// high. A load after that, an index past the last field, a value wider
/// than the field or a geometry value outside [Ddr3GeomField.range] of
/// [maxGeometry] sets the sticky `load_err` and changes nothing. A timer
/// field takes values up to [Ddr3TimerField.maxValue]. Reset clears
/// `load_err`.
///
/// `geo_ok` is high while `geo_size_mb` fits in the column, row, rank, bank
/// and byte bits ([baseBits] holds the bank and byte bits). With the load
/// port, `start` while `geo_ok` is low sets `load_err`, and the controller
/// does not start.
class Ddr3Timers extends Module {
  static int get indexWidth =>
      (Ddr3TimerField.values.length + Ddr3GeomField.values.length).bitLength;

  static int get valueWidth => [
    for (final f in Ddr3TimerField.values) f.width,
    for (final g in Ddr3GeomField.values) g.width,
  ].reduce(_maxOf);

  final Ddr3Clocks preset;

  /// Whether the values are constants: there is no load port.
  final bool fixed;
  final Ddr3Geometry? geometry;
  final Ddr3Geometry? maxGeometry;

  /// Bank bits plus log2 of the bytes in one column.
  final int baseBits;

  Logic get loadErr => output('load_err');
  Logic get geoOk => output('geo_ok');

  /// Whether [g] fits in its own capacity with [baseBits].
  static bool capacityFits(Ddr3Geometry g, int baseBits) =>
      (g.sizeMb << 20) <=
      1 << (g.colWidth + g.rowWidth + (g.ranks > 1 ? 1 : 0) + baseBits);

  Ddr3Timers(
    Logic clk,
    Logic reset, {
    required this.preset,
    this.geometry,
    Ddr3Geometry? maxGeometry,
    this.baseBits = 0,
    Logic? start,
    Logic? load,
    Logic? loadIndex,
    Logic? loadValue,
    super.name = 'ddr3_timers',
  }) : maxGeometry = maxGeometry ?? geometry,
       fixed = load == null,
       super(
         definitionName: ddr3DefinitionName(
           'Ddr3Timers',
           '${presetTag(preset)}${load == null ? '' : '_ld'}'
               '${geometry == null ? '' : '_${geometry.tag}_${(maxGeometry ?? geometry).tag}_b$baseBits'}',
         ),
       ) {
    for (final f in Ddr3TimerField.values) {
      final v = f.of(preset);
      if (v < 0 || v.bitLength > f.width) {
        throw ArgumentError.value(v, f.name, 'outside ${f.width} bits');
      }
      if (v < f.minValue) {
        throw ArgumentError.value(v, f.name, 'below ${f.minValue}');
      }
    }
    final geo = geometry;
    final gMax = this.maxGeometry;
    if (geo != null) {
      for (final g in Ddr3GeomField.values) {
        final (lo, hi) = g.range(gMax!);
        final v = g.of(geo);
        if (v < lo || v > hi || v.bitLength > g.width) {
          throw ArgumentError.value(v, g.name, 'outside $lo to $hi');
        }
      }
      if (!capacityFits(geo, baseBits)) {
        throw ArgumentError.value(geo.sizeMb, 'sizeMb', 'above the capacity');
      }
    }
    if ((load == null) != (loadIndex == null) ||
        (load == null) != (loadValue == null) ||
        (load == null) != (start == null)) {
      throw ArgumentError('give start, load, loadIndex and loadValue together');
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);

    // Every register as (index, width, preset, lowest, highest).
    final entries = <(int, int, int, int, int)>[
      for (final f in Ddr3TimerField.values)
        (f.index, f.width, f.of(preset), f.minValue, f.maxValue),
      if (geo != null)
        for (final g in Ddr3GeomField.values)
          (
            g.loadIndex,
            g.width,
            g.of(geo),
            g.range(gMax!).$1,
            g.range(gMax).$2,
          ),
    ];
    final names = [
      for (final f in Ddr3TimerField.values) f.portName,
      if (geo != null)
        for (final g in Ddr3GeomField.values) g.portName,
    ];
    // With no load port the values never change, so they are constants.
    final fixed = load == null;
    final regs = [
      for (var i = 0; i < entries.length; i++)
        fixed
            ? Const(entries[i].$3, width: entries[i].$2)
            : Logic(name: '${names[i]}_q', width: entries[i].$2),
    ];
    for (var i = 0; i < entries.length; i++) {
      addOutput(names[i], width: entries[i].$2) <= regs[i];
    }
    final err = Logic(name: 'load_err_q');
    addOutput('load_err') <= err;

    // Capacity check: size in MiB at most 2^(col + row + rank + base - 20).
    Logic geoOkNow = Const(1);
    if (geo != null) {
      int at(Ddr3GeomField g) => names.indexOf(g.portName);
      final col = regs[at(Ddr3GeomField.colWidth)].zeroExtend(8);
      final row = regs[at(Ddr3GeomField.rowWidth)].zeroExtend(8);
      final rk = regs[at(Ddr3GeomField.ranks)].gt(1).zeroExtend(8);
      final size = regs[at(Ddr3GeomField.sizeMb)].zeroExtend(40);
      final e = (col + row + rk + Const(baseBits, width: 8)).named('cap_bits');
      final cap = (Const(1, width: 40) << e.getRange(0, 6)).named('cap_bytes');
      geoOkNow = ((size << 20).lte(cap) & e.lt(40)).named('geo_fits');
    }
    addOutput('geo_ok') <= geoOkNow;

    final presetAll = [
      if (!fixed)
        for (var i = 0; i < entries.length; i++)
          regs[i] < Const(entries[i].$3, width: entries[i].$2),
    ];
    if (load == null) {
      err <= Const(0);
      return;
    }
    final st = addInput('start', start!);
    final ld = addInput('load', load);
    final idx = addInput('load_index', loadIndex!, width: indexWidth);
    final val = addInput('load_value', loadValue!, width: valueWidth);

    final locked = Logic(name: 'locked');
    final lockedNow = (locked | st).named('locked_now');
    final fits = Logic(name: 'value_fits');
    Combinational([
      fits < 0,
      Case(idx, [
        for (final (index, width, _, lo, hi) in entries)
          CaseItem(Const(index, width: indexWidth), [
            fits <
                (width == valueWidth ? Const(1) : val.getRange(width).eq(0)) &
                    val.gte(Const(lo, width: valueWidth)) &
                    val.lte(Const(hi, width: valueWidth)),
          ]),
      ]),
    ]);
    final bad = (lockedNow | ~fits).named('load_bad');

    Sequential(clk, [
      If(
        reset,
        then: [...presetAll, err < 0, locked < 0],
        orElse: [
          If(st, then: [locked < 1]),
          If(st & ~locked & ~geoOkNow, then: [err < 1]),
          If(
            ld,
            then: [
              If(
                bad,
                then: [err < 1],
                orElse: [
                  Case(idx, [
                    for (var i = 0; i < entries.length; i++)
                      CaseItem(Const(entries[i].$1, width: indexWidth), [
                        regs[i] < val.getRange(0, entries[i].$2),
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

  /// The geometry register for [g]. Needs [geometry].
  Logic geo(Ddr3GeomField g) => output(g.portName);
}
