/// One DDR3 bank: its request queue, open row and bank timers.
library;

import 'package:rohd/rohd.dart';

int _w(int n) => n <= 2 ? 1 : (n - 1).bitLength;

/// One-hot of the lowest high bit of [bits]. It is `v & -v` on the packed
/// vector, so it maps to a carry chain.
List<Logic> ddr3Lowest(List<Logic> bits) {
  if (bits.length == 1) return bits;
  final v = bits.rconcat();
  final low = v & (~v + 1);
  return [for (var i = 0; i < bits.length; i++) low[i]];
}

/// OR of the [vals] whose bit in [oneHot] is high. An X in a value that is
/// not picked does not reach the output.
Logic ddr3AndOr(List<Logic> oneHot, List<Logic> vals) {
  final w = vals.first.width;
  return [
    for (var i = 0; i < vals.length; i++) vals[i] & oneHot[i].replicate(w),
  ].reduce((a, b) => a | b);
}

/// Index of the lowest high bit of [bits], and whether one is high.
(Logic, Logic) ddr3First(List<Logic> bits) {
  final w = _w(bits.length);
  final oh = ddr3Lowest(bits);
  final idx = ddr3AndOr(oh, [
    for (var i = 0; i < bits.length; i++) Const(i, width: w),
  ]);
  return (bits.reduce((a, b) => a | b), idx);
}

/// One-hot decode of [idx] over [n] entries. An index past the last entry
/// picks none.
List<Logic> ddr3Decode(Logic idx, int n) => [
  for (var i = 0; i < n; i++)
    i < 1 << idx.width ? idx.eq(Const(i, width: idx.width)) : Const(0),
];

/// The entry of [vals] at [idx], or 0 when [idx] is past the last entry.
Logic ddr3Pick(List<Logic> vals, Logic idx) =>
    ddr3AndOr(ddr3Decode(idx, vals.length), vals);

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
/// A request first lands in a one-entry input register. `enq_ready` is high
/// while that register is empty, so it comes from a flop. The request moves
/// on into the queue when the queue has room and no entry with the same row
/// and column is a write, or the request is a write. So two entries to one
/// address never both wait, and the queue never needs an order check between
/// its entries. The input register keeps arrival order: a later request to
/// this bank waits until it has moved on. `count` includes it.
///
/// Bank timers are in controller cycles. A `k_*` input is the count of
/// cycles from the command to the first cycle a later command may issue:
/// `k_rcd` ACT to CAS, `k_ras` ACT to PRE, `k_rc` ACT to ACT, `k_rp` PRE to
/// ACT, `k_rtp` RD to PRE and `k_wr_pre` WR to PRE. Each must be at least 1.
///
/// `act_grant`, `pre_grant` and `cas_grant` take the command the outputs
/// offered. `cas_tag_granted` holds the tag of the last CAS grant from the
/// next cycle on. `act_grant_row` is the row the ACT opens, the one the scheduler
/// sent. `pre_grant` on a closed bank does nothing, so the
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
  Logic get casTagGranted => output('cas_tag_granted');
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
    required Logic actGrantRow,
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
    actGrantRow = addInput('act_grant_row', actGrantRow, width: rowWidth);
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
    final pV = Logic(name: 'in_valid');
    final pW = Logic(name: 'in_write');
    final pRow = Logic(name: 'in_row', width: rowWidth);
    final pCol = Logic(name: 'in_col', width: colWidth);
    final pTag = Logic(name: 'in_tag', width: tagWidth);
    final hazard = [
      for (var i = 0; i < depth; i++)
        vs[i] & (ws[i] | pW) & rows[i].eq(pRow) & cols[i].eq(pCol),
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

    // The command offers are registered, so the scheduler picks from flops.
    // A grant uses the offer of the cycle before, and the scheduler skips a
    // bank for one cycle after any grant to it.
    final casV = Logic(name: 'cas_valid_q');
    final casC = Logic(name: 'cas_col_q', width: colWidth);
    final casT = Logic(name: 'cas_tag_q', width: tagWidth);
    final casI = Logic(name: 'cas_idx_q', width: casIdx.width);
    // Entries at or above the offered one, the ones a CAS grant shifts.
    final shiftQ = [for (var i = 0; i < depth; i++) Logic(name: 'shift_q$i')];
    final casWq = Logic(name: 'cas_write_q');
    final actV = Logic(name: 'act_valid_q');
    final actR = Logic(name: 'act_row_q', width: rowWidth);
    final preV = Logic(name: 'pre_valid_q');
    final urgQ = Logic(name: 'urgent_q');
    final urgWq = Logic(name: 'urgent_write_q');
    final casOh = ddr3Lowest(cand);
    Sequential(clk, [
      If(
        reset,
        then: [casV < 0, actV < 0, preV < 0, urgQ < 0, urgWq < 0],
        orElse: [
          casV < anyCand & casOk & open,
          casC < ddr3AndOr(casOh, cols),
          casT < ddr3AndOr(casOh, tags),
          casI < casIdx,
          for (var i = 0; i < depth; i++)
            shiftQ[i] < casIdx.lte(Const(i, width: casIdx.width)),
          casWq < ddr3AndOr(casOh, ws),
          actV < ~open & ~idle & actNow,
          actR < ddr3Pick(rows, target),
          preV < open & ~idle & preNow & closeIt,
          urgQ < urg,
          urgWq < urg & ws[0],
        ],
      ),
    ]);
    addOutput('enq_ready') <= ~pV;
    addOutput('cas_valid') <= casV;
    addOutput('cas_col', width: colWidth) <= casC;
    addOutput('cas_tag', width: tagWidth) <= casT;
    final tagG = Logic(name: 'cas_tag_granted_q', width: tagWidth);
    Sequential(clk, [
      If(
        reset,
        then: [tagG < 0],
        orElse: [
          If(casGrant, then: [tagG < casT]),
        ],
      ),
    ]);
    addOutput('cas_tag_granted', width: tagWidth) <= tagG;
    addOutput('act_valid') <= actV;
    addOutput('act_row', width: rowWidth) <= actR;
    addOutput('pre_valid') <= preV;
    addOutput('urgent') <= urgQ;
    addOutput('urgent_write') <= urgWq;
    addOutput('has_read') <=
        [
          for (var i = 0; i < depth; i++) vs[i] & ~ws[i],
        ].reduce((a, b) => a | b);
    addOutput('has_write') <=
        [for (var i = 0; i < depth; i++) vs[i] & ws[i]].reduce((a, b) => a | b);
    addOutput('is_open') <= open;
    addOutput('pre_ok') <= ~open | preNow;
    addOutput('idle_ok') <= ~open & actNow;
    addOutput('count', width: cw + 1) <=
        cnt.zeroExtend(cw + 1) + pV.zeroExtend(cw + 1);

    final casWrite = casWq;
    final rem = casGrant;
    final enq = (pV & ~full & ~hazard).named('in_move');
    // The free slot with and without a CAS grant this cycle, from flops.
    final posRem = [
      for (var i = 0; i < depth; i++) cnt.eq(Const(i + 1, width: cw)),
    ];
    final posKeep = [
      for (var i = 0; i < depth; i++) cnt.eq(Const(i, width: cw)),
    ];
    Logic sat(Logic a) => mux<Logic>(a.and(), a, a + 1);
    Logic m1(Logic k) => ddr3Dec(k);

    final next = <Conditional>[];
    for (var i = 0; i < depth; i++) {
      final shift = rem & shiftQ[i];
      final last = i == depth - 1;
      final put = enq & mux<Logic>(rem, posRem[i], posKeep[i]);
      next.add(
        If.block([
          Iff(put, [
            ws[i] < pW,
            rows[i] < pRow,
            cols[i] < pCol,
            tags[i] < pTag,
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
          pV < 0,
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
          If.block([
            Iff(enqValid & ~pV, [
              pV < 1,
              pW < enqWrite,
              pRow < enqRow,
              pCol < enqCol,
              pTag < enqTag,
            ]),
            ElseIf(enq, [pV < 0]),
          ]),
          casWait < ddr3Dec(casWait),
          actWait < ddr3Dec(actWait),
          preWait < ddr3Dec(preWait),
          If.block([
            Iff(actGrant, [
              open < 1,
              openRow < actGrantRow,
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
