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
/// An entry stays in its queue slot until its CAS, and a bit for each pair
/// of slots keeps which of the two came in first. The oldest entry is the
/// first in arrival order. A row hit of the direction in `want_write` can
/// issue before older entries. The oldest entry is urgent when its age in
/// cycles reaches `age_cap`. An urgent bank issues only the oldest entry,
/// and closes its row for it even when younger entries hit it.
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
/// cycles from the command to the first cycle a later command may issue,
/// less one: `k_rcd` ACT to CAS, `k_ras` ACT to PRE, `k_rc` ACT to ACT,
/// `k_rp` PRE to ACT, `k_rtp` RD to PRE and `k_wr_pre` WR to PRE. The
/// count itself must be at least 1.
///
/// `act_grant` and `pre_grant` take the command the outputs offer.
/// `cas_grant` takes the CAS the outputs offered one cycle before, as the
/// scheduler picks a CAS one cycle before its grant. `cas_tag_granted` holds
/// the tag of the last CAS grant from the next cycle on. `act_grant_row` is
/// the row the ACT opens, the one the scheduler sent. `pre_grant` on a closed
/// bank does nothing, so the scheduler can use it for PREA. A `cas_grant`
/// must not come in the two cycles after another grant to the bank, as the
/// CAS offer it takes is then old.
class Ddr3BankMachine extends Module {
  final int depth;
  final int rowWidth;
  final int colWidth;
  final int tagWidth;
  final int ageWidth;

  /// Width of each `k_*` input.
  static const int kWidth = 8;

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

    Logic any(Iterable<Logic> l) => l.reduce((a, b) => a | b);
    Logic all(Iterable<Logic> l) => l.reduce((a, b) => a & b);

    final cw = depth.bitLength;
    final open = Logic(name: 'open_q');
    final openRow = Logic(name: 'open_row_q', width: rowWidth);
    final casWait = Logic(name: 'cas_wait', width: kWidth);
    final actWait = Logic(name: 'act_wait', width: kWidth);
    final preWait = Logic(name: 'pre_wait', width: kWidth);
    final vs = [for (var i = 0; i < depth; i++) Logic(name: 'v$i')];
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
    // ord[x][y], x < y, is high when slot x came in before slot y.
    final ord = [
      for (var x = 0; x < depth; x++)
        [
          for (var y = 0; y < depth; y++)
            x < y ? Logic(name: 'ord${x}_$y') : null,
        ],
    ];
    Logic before(int x, int y) => x < y ? ord[x][y]! : ~ord[y][x]!;
    // The one-hot of the oldest slot of [c].
    List<Logic> oldestOf(List<Logic> c) => [
      for (var s = 0; s < depth; s++)
        all([
          c[s],
          for (var x = 0; x < depth; x++)
            if (x != s) ~(c[x] & before(x, s)),
        ]),
    ];

    final hits = [
      for (var i = 0; i < depth; i++)
        (vs[i] & open & rows[i].eq(openRow)).named('hit$i'),
    ];
    final mine = [
      for (var i = 0; i < depth; i++) (vs[i] & ~(ws[i] ^ wantWrite)),
    ];
    final first = oldestOf(vs);
    // An older entry is never younger in cycles, so the oldest entry reaches
    // the cap first.
    final urg = any([
      for (var i = 0; i < depth; i++) vs[i] & ages[i].gte(ageCap),
    ]).named('urgent_now');
    final cand = [
      for (var i = 0; i < depth; i++) hits[i] & mine[i] & (first[i] | ~urg),
    ];
    final anyCand = any(cand);
    final casOh = oldestOf(cand);
    final hasMine = any(mine);
    final mineOh = oldestOf(mine);
    final hitMine = any([for (var i = 0; i < depth; i++) hits[i] & mine[i]]);
    final hitAny = any(hits);
    final toFirst = urg | ~hasMine;
    final target = [
      for (var i = 0; i < depth; i++) mux<Logic>(toFirst, first[i], mineOh[i]),
    ];
    final full = all(vs);
    final pV = Logic(name: 'in_valid');
    final pW = Logic(name: 'in_write');
    final pRow = Logic(name: 'in_row', width: rowWidth);
    final pCol = Logic(name: 'in_col', width: colWidth);
    final pTag = Logic(name: 'in_tag', width: tagWidth);
    final hazard = any([
      for (var i = 0; i < depth; i++)
        vs[i] & (ws[i] | pW) & rows[i].eq(pRow) & cols[i].eq(pCol),
    ]);

    final idle = ~any(vs);
    final casOk = casWait.eq(0);
    final preNow = preWait.eq(0);
    final actNow = actWait.eq(0);
    final closeIt = mux<Logic>(
      urg,
      ~any([for (var i = 0; i < depth; i++) first[i] & hits[i]]),
      mux<Logic>(hasMine, ~hitMine, ~hitAny),
    );

    // The command offers are registered, so the scheduler picks from flops.
    // A grant uses the offer of the cycle before, and the scheduler skips a
    // bank for one cycle after any grant to it.
    final casV = Logic(name: 'cas_valid_q');
    final casC = Logic(name: 'cas_col_q', width: colWidth);
    final casT = Logic(name: 'cas_tag_q', width: tagWidth);
    // The slot of the offered CAS, which a grant frees.
    final casSlot = [for (var i = 0; i < depth; i++) Logic(name: 'cas_s$i')];
    final casWq = Logic(name: 'cas_write_q');
    // The CAS offer of the cycle before, which a `cas_grant` takes.
    final casTd = Logic(name: 'cas_tag_d', width: tagWidth);
    final casWd = Logic(name: 'cas_write_d');
    final casSlotD = [for (var i = 0; i < depth; i++) Logic(name: 'cas_sd$i')];
    Sequential(clk, [
      casTd < casT,
      casWd < casWq,
      for (var i = 0; i < depth; i++) casSlotD[i] < casSlot[i],
    ]);
    final actV = Logic(name: 'act_valid_q');
    final actR = Logic(name: 'act_row_q', width: rowWidth);
    final preV = Logic(name: 'pre_valid_q');
    final urgQ = Logic(name: 'urgent_q');
    final urgWq = Logic(name: 'urgent_write_q');
    Sequential(clk, [
      If(
        reset,
        then: [casV < 0, actV < 0, preV < 0, urgQ < 0, urgWq < 0],
        orElse: [
          casV < anyCand & casOk & open,
          casC < ddr3AndOr(casOh, cols),
          casT < ddr3AndOr(casOh, tags),
          for (var i = 0; i < depth; i++) casSlot[i] < casOh[i],
          casWq < ddr3AndOr(casOh, ws),
          actV < ~open & ~idle & actNow,
          actR < ddr3AndOr(target, rows),
          preV < open & ~idle & preNow & closeIt,
          urgQ < urg,
          urgWq < urg & ddr3AndOr(first, ws),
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
          If(casGrant, then: [tagG < casTd]),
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
        any([for (var i = 0; i < depth; i++) vs[i] & ~ws[i]]);
    addOutput('has_write') <=
        any([for (var i = 0; i < depth; i++) vs[i] & ws[i]]);
    addOutput('is_open') <= open;
    addOutput('pre_ok') <= ~open | preNow;
    addOutput('idle_ok') <= ~open & actNow;
    addOutput('count', width: cw + 1) <=
        [...vs, pV].map((v) => v.zeroExtend(cw + 1)).reduce((a, b) => a + b);

    final casWrite = casWd;
    final rem = casGrant;
    final enq = (pV & ~full & ~hazard).named('in_move');
    // A new entry takes the lowest free slot.
    final put = [
      for (final f in ddr3Lowest([for (final v in vs) ~v])) enq & f,
    ];

    final next = <Conditional>[];
    for (var i = 0; i < depth; i++) {
      next.addAll([
        If.block([
          Iff(put[i], [vs[i] < 1]),
          ElseIf(rem & casSlotD[i], [vs[i] < 0]),
        ]),
        If(
          put[i],
          then: [
            ws[i] < pW,
            rows[i] < pRow,
            cols[i] < pCol,
            tags[i] < pTag,
            ages[i] < 0,
          ],
          orElse: [
            If(~ages[i].and(), then: [ages[i] < ages[i] + 1]),
          ],
        ),
        for (var x = 0; x < depth; x++)
          if (x < i)
            If(put[i], then: [ord[x][i]! < 1])
          else if (x > i)
            If(put[i], then: [ord[i][x]! < 0]),
      ]);
    }

    Sequential(clk, [
      If(
        reset,
        then: [
          pV < 0,
          open < 0,
          openRow < 0,
          casWait < 0,
          actWait < 0,
          preWait < 0,
          for (var i = 0; i < depth; i++) ...[
            vs[i] < 0,
            ws[i] < 0,
            rows[i] < 0,
            cols[i] < 0,
            tags[i] < 0,
            ages[i] < 0,
            for (var x = i + 1; x < depth; x++) ord[i][x]! < 0,
          ],
        ],
        orElse: [
          ...next,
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
              casWait < kRcd,
              actWait < kRc,
              preWait < kRas,
            ]),
            ElseIf(preGrant & open, [
              open < 0,
              actWait < ddr3Max(ddr3Dec(actWait), kRp),
            ]),
            ElseIf(rem, [
              preWait <
                  ddr3Max(ddr3Dec(preWait), mux<Logic>(casWrite, kWrPre, kRtp)),
            ]),
          ]),
        ],
      ),
    ]);
  }
}
