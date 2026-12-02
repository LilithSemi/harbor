/// DDR3 refresh and ZQ calibration timing.
library;

import 'package:rohd/rohd.dart';

import 'ddr3_bank_machine.dart';

/// Counts refresh debt per rank and asks for ZQCS.
///
/// From the first cycle with `enable` high, each rank owes one REF every
/// `t_refi` tCK, counted as `t_refi >> log2(ratio)` controller cycles. A
/// `ref_done` pulse pays one. `ref_want` is high while a REF is owed and
/// `ref_force` from [postponeMax] owed REF on (JESD79-3F 4.15 lets 8 wait).
/// `debt` holds the count per rank, 4 bits each.
///
/// Every [zqPeriod] cycles each rank owes a ZQCS, `zq_want`, until its
/// `zq_done` pulse. A [zqPeriod] of 0 asks for no ZQCS.
///
/// A rank with its `rank_en` bit low owes nothing: its debt stays 0 and it
/// asks for no ZQCS. With no `rank_en` input every rank is on.
class Ddr3Refresh extends Module {
  final int ranks;
  final int ratio;
  final int postponeMax;
  final int zqPeriod;

  static const int debtWidth = 4;

  Logic get refWant => output('ref_want');
  Logic get refForce => output('ref_force');
  Logic get zqWant => output('zq_want');
  Logic get debt => output('debt');

  Ddr3Refresh(
    Logic clk,
    Logic reset, {
    required Logic enable,
    required Logic tRefi,
    required Logic refDone,
    required Logic zqDone,
    Logic? rankEn,
    required this.ranks,
    required this.ratio,
    this.postponeMax = 8,
    this.zqPeriod = 0,
    super.name = 'ddr3_refresh',
  }) : super(
         definitionName:
             'Ddr3Refresh_r${ranks}_x${ratio}_p${postponeMax}_z$zqPeriod'
             '${rankEn == null ? '' : '_en'}',
       ) {
    if (postponeMax < 1 || postponeMax > 8) {
      throw ArgumentError.value(postponeMax, 'postponeMax', 'not 1 to 8');
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    enable = addInput('enable', enable);
    tRefi = addInput('t_refi', tRefi, width: tRefi.width);
    refDone = addInput('ref_done', refDone, width: ranks);
    zqDone = addInput('zq_done', zqDone, width: ranks);
    final en = rankEn == null
        ? Const((1 << ranks) - 1, width: ranks)
        : addInput('rank_en', rankEn, width: ranks);

    final shift = ratio == 8 ? 3 : 2;
    final period = (tRefi >>> shift).named('refi_cycles');
    final pw = period.width;
    final tick = Logic(name: 'refi_count', width: pw);
    // `t_refi` stays the same while `enable` is high, so the last count is a
    // flop.
    final last = Logic(name: 'refi_last', width: pw);
    Sequential(clk, [last < ddr3Dec(period)]);
    final wrap = (tick.gte(last) & enable).named('refi_wrap');
    const dw = debtWidth;
    final debts = [
      for (var r = 0; r < ranks; r++) Logic(name: 'debt$r', width: dw),
    ];

    final zw = zqPeriod < 2 ? 1 : (zqPeriod - 1).bitLength;
    final zt = Logic(name: 'zq_count', width: zw);
    final zqWrap = zqPeriod == 0
        ? Const(0)
        : (zt.eq(Const(zqPeriod - 1, width: zw)) & enable).named('zq_wrap');
    final zq = Logic(name: 'zq_q', width: ranks);

    Sequential(clk, [
      If(
        reset,
        then: [tick < 0, zt < 0, zq < 0, for (final d in debts) d < 0],
        orElse: [
          If(
            enable,
            then: [
              tick < mux<Logic>(wrap, Const(0, width: pw), tick + 1),
              zt < mux<Logic>(zqWrap, Const(0, width: zw), zt + 1),
            ],
          ),
          zq < mux<Logic>(zqWrap, en, zq & ~zqDone) & en,
          for (var r = 0; r < ranks; r++)
            debts[r] <
                debts[r] +
                    (wrap & en[r] & debts[r].lt(15)).zeroExtend(dw) -
                    (refDone[r] & debts[r].gt(0)).zeroExtend(dw),
        ],
      ),
    ]);

    addOutput('ref_want', width: ranks) <=
        [for (final d in debts) d.gt(0)].rconcat();
    addOutput('ref_force', width: ranks) <=
        [for (final d in debts) d.gte(postponeMax)].rconcat();
    addOutput('zq_want', width: ranks) <= zq;
    addOutput('debt', width: ranks * dw) <= debts.rconcat();
  }
}
