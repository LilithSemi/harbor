/// One DDR3 bank: its request queue, open row and bank timers.
library;

import 'package:rohd/rohd.dart';

import '../../bus/port/reg_fifo.dart';

int _w(int n) => n <= 2 ? 1 : (n - 1).bitLength;

/// Index of the first high bit of [bits], and whether one is high.
(Logic, Logic) ddr3First(List<Logic> bits) {
  final w = _w(bits.length);
  Logic idx = Const(bits.length - 1, width: w);
  for (var i = bits.length - 2; i >= 0; i--) {
    idx = mux<Logic>(bits[i], Const(i, width: w), idx);
  }
  return (bits.reduce((a, b) => a | b), idx);
}

/// The entry of [vals] at [idx]. Each bit is picked on its own, so an X in
/// an entry that is not picked does not reach the output.
Logic ddr3Pick(List<Logic> vals, Logic idx) {
  var r = vals.last;
  for (var i = vals.length - 2; i >= 0; i--) {
    r = harborBitMux(idx.eq(Const(i, width: idx.width)), vals[i], r);
  }
  return r;
}

/// [a] - 1, or 0 when [a] is 0.
Logic ddr3Dec(Logic a) => mux<Logic>(a.eq(0), a, a - 1);

/// The larger of [a] and [b].
Logic ddr3Max(Logic a, Logic b) => mux<Logic>(a.gt(b), a, b);

/// The request queue and state of one bank.
///
/// The queue keeps its entries in arrival order, entry 0 oldest. A row hit
/// of the direction in `want_write` can issue before older entries. Entry 0
/// is urgent when its age in cycles reaches `age_cap`. An urgent bank issues
/// only entry 0, and closes its row for entry 0 even when younger entries
/// hit it.
///
/// `enq_ready` is low when the queue is full, or when an entry with the same
/// row and column is a write or the new entry is a write. So two entries
/// to one address never both wait, and the queue never needs an order check
/// between its entries.
///
/// Bank timers are in controller cycles. A `k_*` input is the count of
/// cycles from the command to the first cycle a later command may issue:
/// `k_rcd` ACT to CAS, `k_ras` ACT to PRE, `k_rc` ACT to ACT, `k_rp` PRE to
/// ACT, `k_rtp` RD to PRE and `k_wr_pre` WR to PRE. Each must be at least 1.
///
/// `act_grant`, `pre_grant` and `cas_grant` take the command the outputs
/// offer in that cycle. `pre_grant` on a closed bank does nothing, so the
/// scheduler can use it for PREA.
class Ddr3BankMachine extends Module {
  final int depth;
  final int rowWidth;
  final int colWidth;
  final int tagWidth;
  final int ageWidth;

  /// Width of each `k_*` input.
  static const int kWidth = 12;

  Logic get enqReady => output('enq_ready');
  Logic get casValid => output('cas_valid');
  Logic get casCol => output('cas_col');
  Logic get casTag => output('cas_tag');
  Logic get actValid => output('act_valid');
  Logic get actRow => output('act_row');
  Logic get preValid => output('pre_valid');
  Logic get urgent => output('urgent');
  Logic get urgentWrite => output('urgent_write');
  Logic get hasRead => output('has_read');
  Logic get hasWrite => output('has_write');
  Logic get isOpen => output('is_open');
  Logic get preOk => output('pre_ok');
  Logic get idleOk => output('idle_ok');
  Logic get count => output('count');

  Ddr3BankMachine(
    Logic clk,
    Logic reset, {
    required Logic enqValid,
    required Logic enqWrite,
    required Logic enqRow,
    required Logic enqCol,
    required Logic enqTag,
    required Logic casGrant,
    required Logic actGrant,
    required Logic preGrant,
    required Logic wantWrite,
    required Logic ageCap,
    required Logic kRcd,
    required Logic kRas,
    required Logic kRc,
    required Logic kRp,
    required Logic kRtp,
    required Logic kWrPre,
    required this.depth,
    required this.rowWidth,
    required this.colWidth,
    required this.tagWidth,
    this.ageWidth = 10,
    super.name = 'ddr3_bank',
  }) : super(
         definitionName:
             'Ddr3BankMachine_n${depth}_r${rowWidth}_c${colWidth}'
             '_t${tagWidth}_a$ageWidth',
       ) {
    if (depth < 1) throw ArgumentError.value(depth, 'depth');
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    enqValid = addInput('enq_valid', enqValid);
    enqWrite = addInput('enq_write', enqWrite);
    enqRow = addInput('enq_row', enqRow, width: rowWidth);
    enqCol = addInput('enq_col', enqCol, width: colWidth);
    enqTag = addInput('enq_tag', enqTag, width: tagWidth);
    casGrant = addInput('cas_grant', casGrant);
    actGrant = addInput('act_grant', actGrant);
    preGrant = addInput('pre_grant', preGrant);
    wantWrite = addInput('want_write', wantWrite);
    ageCap = addInput('age_cap', ageCap, width: ageWidth);
    Logic k(String n, Logic v) => addInput(n, v, width: kWidth);
    kRcd = k('k_rcd', kRcd);
    kRas = k('k_ras', kRas);
    kRc = k('k_rc', kRc);
    kRp = k('k_rp', kRp);
    kRtp = k('k_rtp', kRtp);
    kWrPre = k('k_wr_pre', kWrPre);

    final cw = depth.bitLength;
    final cnt = Logic(name: 'count_q', width: cw);
    final open = Logic(name: 'open_q');
    final openRow = Logic(name: 'open_row_q', width: rowWidth);
    final casWait = Logic(name: 'cas_wait', width: kWidth);
    final actWait = Logic(name: 'act_wait', width: kWidth);
    final preWait = Logic(name: 'pre_wait', width: kWidth);
    final ws = [for (var i = 0; i < depth; i++) Logic(name: 'w$i')];
    final rows = [
      for (var i = 0; i < depth; i++) Logic(name: 'row$i', width: rowWidth),
    ];
    final cols = [
      for (var i = 0; i < depth; i++) Logic(name: 'col$i', width: colWidth),
    ];
    final tags = [
      for (var i = 0; i < depth; i++) Logic(name: 'tag$i', width: tagWidth),
    ];
    final ages = [
      for (var i = 0; i < depth; i++) Logic(name: 'age$i', width: ageWidth),
    ];
    final vs = [
      for (var i = 0; i < depth; i++) cnt.gt(Const(i, width: cw)).named('v$i'),
    ];

    final hits = [
      for (var i = 0; i < depth; i++)
        (vs[i] & open & rows[i].eq(openRow)).named('hit$i'),
    ];
    final mine = [
      for (var i = 0; i < depth; i++) (vs[i] & ~(ws[i] ^ wantWrite)),
    ];
    final urg = (vs[0] & ages[0].gte(ageCap)).named('urgent_q');
    final cand = [
      for (var i = 0; i < depth; i++)
        (i == 0 ? hits[0] & mine[0] : hits[i] & mine[i] & ~urg),
    ];
    final (anyCand, casIdx) = ddr3First(cand);
    final (hasMine, mineIdx) = ddr3First(mine);
    final hitMine = [
      for (var i = 0; i < depth; i++) hits[i] & mine[i],
    ].reduce((a, b) => a | b);
    final hitAny = hits.reduce((a, b) => a | b);
    final target = mux<Logic>(
      urg | ~hasMine,
      Const(0, width: mineIdx.width),
      mineIdx,
    );
    final full = cnt.eq(Const(depth, width: cw));
    final hazard = [
      for (var i = 0; i < depth; i++)
        vs[i] & (ws[i] | enqWrite) & rows[i].eq(enqRow) & cols[i].eq(enqCol),
    ].reduce((a, b) => a | b);

    final idle = cnt.eq(0);
    final casOk = casWait.eq(0);
    final preNow = preWait.eq(0);
    final actNow = actWait.eq(0);
    final closeIt = mux<Logic>(
      urg,
      ~hits[0],
      mux<Logic>(hasMine, ~hitMine, ~hitAny),
    );

    addOutput('enq_ready') <= ~full & ~hazard;
    addOutput('cas_valid') <= anyCand & casOk & open;
    addOutput('cas_col', width: colWidth) <= ddr3Pick(cols, casIdx);
    addOutput('cas_tag', width: tagWidth) <= ddr3Pick(tags, casIdx);
    addOutput('act_valid') <= ~open & ~idle & actNow;
    addOutput('act_row', width: rowWidth) <= ddr3Pick(rows, target);
    addOutput('pre_valid') <= open & ~idle & preNow & closeIt;
    addOutput('urgent') <= urg;
    addOutput('urgent_write') <= urg & ws[0];
    addOutput('has_read') <=
        [
          for (var i = 0; i < depth; i++) vs[i] & ~ws[i],
        ].reduce((a, b) => a | b);
    addOutput('has_write') <=
        [for (var i = 0; i < depth; i++) vs[i] & ws[i]].reduce((a, b) => a | b);
    addOutput('is_open') <= open;
    addOutput('pre_ok') <= ~open | preNow;
    addOutput('idle_ok') <= ~open & actNow;
    addOutput('count', width: cw) <= cnt;

    final casWrite = ddr3Pick(ws, casIdx);
    final rem = casGrant;
    final enq = enqValid;
    final pos = mux<Logic>(rem, cnt - 1, cnt).named('enq_pos');
    Logic sat(Logic a) => mux<Logic>(a.and(), a, a + 1);
    Logic m1(Logic k) => ddr3Dec(k);

    final next = <Conditional>[];
    for (var i = 0; i < depth; i++) {
      final shift = rem & casIdx.lte(Const(i, width: casIdx.width));
      final last = i == depth - 1;
      final put = enq & pos.eq(Const(i, width: cw));
      next.add(
        If.block([
          Iff(put, [
            ws[i] < enqWrite,
            rows[i] < enqRow,
            cols[i] < enqCol,
            tags[i] < enqTag,
            ages[i] < 0,
          ]),
          if (!last)
            ElseIf(shift, [
              ws[i] < ws[i + 1],
              rows[i] < rows[i + 1],
              cols[i] < cols[i + 1],
              tags[i] < tags[i + 1],
              ages[i] < sat(ages[i + 1]),
            ]),
          Else([ages[i] < sat(ages[i])]),
        ]),
      );
    }

    Sequential(clk, [
      If(
        reset,
        then: [
          cnt < 0,
          open < 0,
          openRow < 0,
          casWait < 0,
          actWait < 0,
          preWait < 0,
          for (var i = 0; i < depth; i++) ...[
            ws[i] < 0,
            rows[i] < 0,
            cols[i] < 0,
            tags[i] < 0,
            ages[i] < 0,
          ],
        ],
        orElse: [
          ...next,
          cnt < cnt + enq.zeroExtend(cw) - rem.zeroExtend(cw),
          casWait < ddr3Dec(casWait),
          actWait < ddr3Dec(actWait),
          preWait < ddr3Dec(preWait),
          If.block([
            Iff(actGrant, [
              open < 1,
              openRow < output('act_row'),
              casWait < m1(kRcd),
              actWait < m1(kRc),
              preWait < m1(kRas),
            ]),
            ElseIf(preGrant & open, [
              open < 0,
              actWait < ddr3Max(ddr3Dec(actWait), m1(kRp)),
            ]),
            ElseIf(rem, [
              preWait <
                  ddr3Max(
                    ddr3Dec(preWait),
                    mux<Logic>(casWrite, m1(kWrPre), m1(kRtp)),
                  ),
            ]),
          ]),
        ],
      ),
    ]);
  }
}
