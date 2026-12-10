/// DDR3 power-up and mode register sequence (JESD79-3F 3.3.1).
library;

import 'package:rohd/rohd.dart';

import 'ddr3_dfi.dart';
import 'ddr3_jedec.dart';
import 'ddr3_phy_xilinx.dart' show Ddr3KeepFlop;
import 'ddr3_timers.dart';

/// States on the `state` output.
enum Ddr3InitState { powerUp, ready, release, xpr, mrs, zq, done, failed }

/// Values on the `fail_code` output.
enum Ddr3InitFail { none, startTimeout, badCl, badCwl, badWr }

/// Runs the JESD79-3F power-up sequence:
///
/// 1. RESET# and CKE low for [powerUpCk] tCK.
/// 2. Waits for `start` and `phy_ready`, at most [readyTimeout] cycles.
///    `start` counts when it was high in the two cycles before.
/// 3. Checks that the timers give a CL (5 to 14), CWL (5 to 10) and WR (at
///    most 16) that MR0 and MR2 can hold.
/// 4. RESET# high, then CKE high after [resetToCkeCk] tCK.
/// 5. After tXPR: MR2, MR3, MR1, MR0 with DLL reset, each to rank 0 and then
///    rank 1, tMRD apart. ZQCL to each rank in turn, tMOD after the last MR0.
///    Each ZQCL waits the longer of tZQinit and tDLLK, so the ranks never
///    calibrate at the same time on a shared ZQ resistor (JESD79-3F 5.5.3).
/// 6. `done`.
///
/// With `hold` given and high, the wait for `start` does not count down, so
/// a slow SPD read does not use up [readyTimeout].
///
/// With `geo_ranks` given and at 1 on a two rank build, rank 1 gets no MRS
/// and no ZQCL.
///
/// A failed check or the timeout sets `failed` and `fail_code`
/// ([Ddr3InitFail]) and stops the sequence. Commands go out on phase 0, one
/// rank at a time, so each wait is the tCK count rounded up to whole cycles.
/// AL is 0. `odt` stays low. The command outputs are registered.
class Ddr3Init extends Module {
  final Ddr3DfiConfig dfi;
  final int tCkPs;
  final bool fastInit;
  final Ddr3Burst burst;
  final Ddr3Drive drive;
  final Ddr3Rtt rttNom;
  final Ddr3RttWr rttWr;
  final bool extendedTemp;
  final int readyTimeout;

  /// RESET# low time at power up in tCK, 200 us, or 64 with [fastInit].
  int get powerUpCk => fastInit ? 64 : _ceilDiv(200000000, tCkPs);

  /// RESET# high to CKE high in tCK, 500 us, or 64 with [fastInit].
  int get resetToCkeCk => fastInit ? 64 : _ceilDiv(500000000, tCkPs);

  Logic get resetN => output('reset_n');
  Logic get cke => output('cke');
  Logic get odt => output('odt');
  Logic get csN => output('cs_n');
  Logic get rasN => output('ras_n');
  Logic get casN => output('cas_n');
  Logic get weN => output('we_n');
  Logic get bank => output('bank');
  Logic get address => output('address');
  Logic get initStart => output('init_start');
  Logic get done => output('done');
  Logic get failed => output('failed');
  Logic get failCode => output('fail_code');
  Logic get state => output('state');

  static int _ceilDiv(int a, int b) => (a + b - 1) ~/ b;

  static int get stateWidth => (Ddr3InitState.values.length - 1).bitLength;

  static int get failWidth => (Ddr3InitFail.values.length - 1).bitLength;

  static const _mrOrder = [2, 3, 1, 0];
  static const _cls = [5, 6, 7, 8, 9, 10, 11, 12, 13, 14];
  static const _wrs = [5, 6, 7, 8, 10, 12, 14, 16];

  Ddr3Init(
    Logic clk,
    Logic reset, {
    required Logic start,
    required Logic phyReady,
    Logic? geoRanks,
    Logic? hold,
    required Ddr3Timers timers,
    required this.dfi,
    required this.tCkPs,
    this.fastInit = false,
    this.burst = Ddr3Burst.fixedBl8,
    this.drive = Ddr3Drive.rzq6,
    this.rttNom = Ddr3Rtt.off,
    this.rttWr = Ddr3RttWr.off,
    this.extendedTemp = false,
    this.readyTimeout = 1 << 24,
    super.name = 'ddr3_init',
  }) : super(
         definitionName: ddr3DefinitionName(
           'Ddr3Init',
           '${dfi.tag}${geoRanks == null ? '' : '_g'}${hold == null ? '' : '_h'}_t${tCkPs}_f${fastInit ? 1 : 0}'
               '_b${burst.bits}_d${drive.bits}_n${rttNom.bits}'
               '_w${rttWr.bits}_e${extendedTemp ? 1 : 0}_o$readyTimeout',
         ),
       ) {
    dfi.validate();
    if (readyTimeout < 1) {
      throw ArgumentError.value(readyTimeout, 'readyTimeout');
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    start = addInput('start', start);
    phyReady = addInput('phy_ready', phyReady);
    final holdOff = hold == null ? Const(0) : addInput('hold', hold);
    final single = geoRanks == null || dfi.ranks != 2
        ? Const(0)
        : addInput(
            'geo_ranks',
            geoRanks,
            width: geoRanks.width,
          ).eq(Const(1, width: geoRanks.width)).named('single_rank');
    Logic t(Ddr3TimerField f) =>
        addInput(f.portName, timers.field(f), width: f.width);
    final cl = t(Ddr3TimerField.cl);
    final cwl = t(Ddr3TimerField.cwl);
    final tWr = t(Ddr3TimerField.tWr);
    final tXpr = t(Ddr3TimerField.tXpr);
    final tMrd = t(Ddr3TimerField.tMrd);
    final tMod = t(Ddr3TimerField.tMod);
    final tZqInit = t(Ddr3TimerField.tZqInit);
    final tDllk = t(Ddr3TimerField.tDllk);

    final ranks = dfi.ranks;
    final aw = dfi.addressWidth;
    final bw = dfi.bankWidth;
    final shift = dfi.ratioShift;
    final mrsTotal = 4 * ranks;
    final miWidth = mrsTotal.bitLength;

    final powerUpCycles = _ceilDiv(powerUpCk, dfi.ratio);
    final resetCycles = _ceilDiv(resetToCkeCk, dfi.ratio);
    final cw = [
      powerUpCycles,
      resetCycles,
      readyTimeout,
      for (final f in Ddr3TimerField.values) f.maxValue,
    ].reduce((a, b) => a > b ? a : b).bitLength;

    // The timers do not change after `start`, so the values made from them
    // are flops. The checks read loaded timers through two flops and
    // `start` also goes through two, so the timers must be final in the
    // first cycle of `start`.
    Logic reg(String n, Logic v) {
      final q = Logic(name: n, width: v.width);
      Sequential(clk, [q < v]);
      return q;
    }

    // Whole controller cycles for a tCK count, at least 1, less 1.
    Logic wait(String n, Logic ck) {
      final w = ck.zeroExtend(cw);
      return reg(
        n,
        mux<Logic>(w.eq(0), Const(0, width: cw), (w - 1) >>> shift),
      );
    }

    final zqWait = reg(
      'zq_wait_ck',
      mux<Logic>(
        tZqInit.zeroExtend(cw).gt(tDllk.zeroExtend(cw)),
        tZqInit.zeroExtend(cw),
        tDllk.zeroExtend(cw),
      ),
    );

    final waitXpr = wait('wait_t_xpr', tXpr);
    final waitMrd = wait('wait_t_mrd', tMrd);
    final waitMod = wait('wait_t_mod', tMod);
    final waitZq = wait('wait_zq', zqWait);

    // The checks read their own kept copies of loaded timers, so synthesis
    // cannot share the compare logic with the scheduler. Fixed timers are
    // constants and need no copy.
    Logic own(Logic v, String n) => timers.fixed
        ? v
        : [
            for (var b = 0; b < v.width; b++)
              Ddr3KeepFlop(clk, reset, v[b], name: 'keep_chk_$n$b').q,
          ].rconcat();
    final clC = own(cl, 'cl');
    final cwlC = own(cwl, 'cwl');
    final clOk = clC.gte(_cls.first) & clC.lte(_cls.last);
    final cwlOk = cwlC.gte(5) & cwlC.lte(10);
    final wrOk = own(tWr, 'wr').lte(_wrs.last);
    final code = reg(
      'check_code',
      mux<Logic>(
        ~clOk,
        Const(Ddr3InitFail.badCl.index, width: failWidth),
        mux<Logic>(
          ~cwlOk,
          Const(Ddr3InitFail.badCwl.index, width: failWidth),
          Const(Ddr3InitFail.badWr.index, width: failWidth),
        ),
      ),
    );
    final checksOk = reg('checks_ok', clOk & cwlOk & wrOk);
    final startD1 = Logic(name: 'start_d1');
    final startD2 = Logic(name: 'start_d2');
    final started = (startD1 & startD2).named('start_held');

    final mrValues = [
      reg('mr2_value', _mr2(cwl).zeroExtend(aw)),
      Const(encodeMr3(), width: aw).named('mr3_value'),
      Const(
        encodeMr1(drive: drive, rttNom: rttNom),
        width: aw,
      ).named('mr1_value'),
      reg('mr0_value', _mr0(cl, tWr).zeroExtend(aw)),
    ];

    final st = Logic(name: 'state_q', width: stateWidth);
    final cnt = Logic(name: 'count', width: cw);
    final mi = Logic(name: 'mrs_index', width: miWidth);
    final zr = Logic(name: 'zq_rank', width: dfi.rankWidth);
    final resetNq = Logic(name: 'reset_n_q');
    final ckeQ = Logic(name: 'cke_q');
    final csQ = Logic(name: 'cs_n_q', width: ranks);
    final rasQ = Logic(name: 'ras_n_q');
    final casQ = Logic(name: 'cas_n_q');
    final weQ = Logic(name: 'we_n_q');
    final bankQ = Logic(name: 'bank_q', width: bw);
    final addrQ = Logic(name: 'address_q', width: aw);
    final doneQ = Logic(name: 'done_q');
    final failQ = Logic(name: 'failed_q');
    final codeQ = Logic(name: 'fail_code_q', width: failWidth);
    final startQ = Logic(name: 'init_start_q');

    // Rank and MR of the next MRS.
    final step = ranks == 2 ? mi.getRange(1) : mi;
    final mrsRank = ranks == 2 ? mi[0] : Const(0);
    Logic pick(List<Logic> v) {
      var r = v.last;
      for (var i = v.length - 2; i >= 0; i--) {
        r = mux<Logic>(step.eq(i), v[i], r);
      }
      return r;
    }

    final mrsBank = pick([
      for (final mr in _mrOrder) Const(mr, width: bw),
    ]).named('mrs_bank');
    final mrsValue = pick(mrValues).named('mrs_value');

    Logic rankSel(Logic r) => ranks == 2
        ? mux<Logic>(r, Const(1, width: 2), Const(2, width: 2))
        : Const(0, width: 1);
    final mrsCs = rankSel(mrsRank).named('mrs_cs_n');
    final lastMrs = mux<Logic>(
      single,
      mi.eq(mrsTotal - 2),
      mi.eq(mrsTotal - 1),
    ).named('last_mrs');
    final lastZq = (ranks == 2 ? zr.eq(1) | single : Const(1)).named('last_zq');

    Const s(Ddr3InitState x) => Const(x.index, width: stateWidth);
    final zero = cnt.eq(0);
    final cntDec = (cnt - 1).named('count_dec');
    Conditional dec() => cnt < cntDec;

    List<Conditional> nop() => [
      csQ < Const((1 << ranks) - 1, width: ranks),
      rasQ < 1,
      casQ < 1,
      weQ < 1,
    ];

    List<Conditional> zqcl(Logic rank) => [
      csQ < rankSel(rank),
      rasQ < 1,
      casQ < 1,
      weQ < 0,
      bankQ < 0,
      addrQ < Const(1 << 10, width: aw),
    ];

    Conditional after(List<Conditional> then) =>
        If(zero, then: then, orElse: [dec()]);

    Sequential(clk, [
      If(
        reset,
        then: [
          st < s(Ddr3InitState.powerUp),
          cnt < Const(powerUpCycles - 1, width: cw),
          mi < 0,
          zr < 0,
          resetNq < 0,
          ckeQ < 0,
          ...nop(),
          bankQ < 0,
          addrQ < 0,
          doneQ < 0,
          failQ < 0,
          codeQ < 0,
          startQ < 0,
          startD1 < 0,
          startD2 < 0,
        ],
        orElse: [
          startQ < 1,
          startD1 < start,
          startD2 < startD1,
          ...nop(),
          Case(st, [
            CaseItem(s(Ddr3InitState.powerUp), [
              after([
                st < s(Ddr3InitState.ready),
                cnt < Const(readyTimeout - 1, width: cw),
              ]),
            ]),
            CaseItem(s(Ddr3InitState.ready), [
              If.block([
                Iff(started & phyReady & checksOk, [
                  resetNq < 1,
                  st < s(Ddr3InitState.release),
                  cnt < Const(resetCycles - 1, width: cw),
                ]),
                ElseIf(started & phyReady, [
                  st < s(Ddr3InitState.failed),
                  failQ < 1,
                  codeQ < code,
                ]),
                ElseIf(zero & ~holdOff, [
                  st < s(Ddr3InitState.failed),
                  failQ < 1,
                  codeQ <
                      Const(Ddr3InitFail.startTimeout.index, width: failWidth),
                ]),
                Else([
                  If(~holdOff, then: [dec()]),
                ]),
              ]),
            ]),
            CaseItem(s(Ddr3InitState.release), [
              after([ckeQ < 1, st < s(Ddr3InitState.xpr), cnt < waitXpr]),
            ]),
            CaseItem(s(Ddr3InitState.xpr), [
              after([st < s(Ddr3InitState.mrs)]),
            ]),
            CaseItem(s(Ddr3InitState.mrs), [
              after([
                If(
                  mi.lt(mrsTotal),
                  then: [
                    csQ < mrsCs,
                    rasQ < 0,
                    casQ < 0,
                    weQ < 0,
                    bankQ < mrsBank,
                    addrQ < mrsValue,
                    mi < mux<Logic>(single, mi + 2, mi + 1),
                    cnt < mux<Logic>(lastMrs, waitMod, waitMrd),
                  ],
                  orElse: [...zqcl(zr), st < s(Ddr3InitState.zq), cnt < waitZq],
                ),
              ]),
            ]),
            CaseItem(s(Ddr3InitState.zq), [
              after([
                If(
                  lastZq,
                  then: [st < s(Ddr3InitState.done), doneQ < 1],
                  orElse: [zr < zr + 1, ...zqcl(zr + 1), cnt < waitZq],
                ),
              ]),
            ]),
          ]),
        ],
      ),
    ]);

    addOutput('reset_n') <= resetNq;
    addOutput('cke') <= ckeQ;
    addOutput('odt', width: ranks) <= Const(0, width: ranks);
    addOutput('cs_n', width: ranks) <= csQ;
    addOutput('ras_n') <= rasQ;
    addOutput('cas_n') <= casQ;
    addOutput('we_n') <= weQ;
    addOutput('bank', width: bw) <= bankQ;
    addOutput('address', width: aw) <= addrQ;
    addOutput('init_start') <= startQ;
    addOutput('done') <= doneQ;
    addOutput('failed') <= failQ;
    addOutput('fail_code', width: failWidth) <= codeQ;
    addOutput('state', width: stateWidth) <= st;
  }

  /// MR0 with CL from [cl] and the smallest WR at or above [tWr]. Values
  /// outside the tables give the CL 5 and WR 16 bits, but init checks them
  /// first and fails.
  Logic _mr0(Logic cl, Logic tWr) {
    int base({int cl = 5, int wr = 5}) =>
        encodeMr0(cl: cl, wr: wr, burst: burst, dllReset: true);
    final fixed = base();
    final clMask = _cls.fold(0, (m, c) => m | base(cl: c) ^ fixed);
    final wrMask = _wrs.fold(0, (m, wr) => m | base(wr: wr) ^ fixed);
    final rest = fixed & ~clMask & ~wrMask;
    const w = 13;

    // One-hot legs, so the bits come from one OR and not a mux chain.
    Logic legs(List<Logic> sel, List<int> vals) => [
      for (var i = 0; i < sel.length; i++)
        sel[i].replicate(w) & Const(vals[i], width: w),
    ].reduce((a, b) => a | b);
    final clEq = [
      for (final c in _cls.skip(1)) cl.eq(Const(c, width: cl.width)),
    ];
    final clBits = legs(
      [...clEq, ~clEq.reduce((a, b) => a | b)],
      [
        for (final c in _cls.skip(1)) base(cl: c) & clMask,
        base(cl: 5) & clMask,
      ],
    );
    // The smallest WR at or above tWr, or WR 16 when none is.
    final le = [for (final wr in _wrs) tWr.lte(Const(wr, width: tWr.width))];
    final wrBits = legs(
      [
        for (var i = 0; i < _wrs.length; i++)
          if (i == 0)
            le[0]
          else if (i == _wrs.length - 1)
            ~le[i - 1]
          else
            le[i] & ~le[i - 1],
      ],
      [for (final wr in _wrs) base(wr: wr) & wrMask],
    );
    return (Const(rest, width: w) | clBits | wrBits).named('mr0_bits');
  }

  /// MR2 with CWL from [cwl].
  Logic _mr2(Logic cwl) {
    int enc(int c) =>
        encodeMr2(cwl: c, rttWr: rttWr, srtExtended: extendedTemp);
    final eq = [
      for (var c = 6; c <= 10; c++) cwl.eq(Const(c, width: cwl.width)),
    ];
    final sel = [...eq, ~eq.reduce((a, b) => a | b)];
    final vals = [for (var c = 6; c <= 10; c++) enc(c), enc(5)];
    final v = [
      for (var i = 0; i < sel.length; i++)
        sel[i].replicate(13) & Const(vals[i], width: 13),
    ].reduce((a, b) => a | b);
    return v.named('mr2_bits');
  }
}
