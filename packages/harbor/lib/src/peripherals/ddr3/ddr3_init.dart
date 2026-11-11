/// DDR3 power-up and mode register sequence (JESD79-3F 3.3.1).
library;

import 'package:rohd/rohd.dart';

import 'ddr3_dfi.dart';
import 'ddr3_jedec.dart';
import 'ddr3_timers.dart';

/// States on the `state` output.
enum Ddr3InitState {
  powerUp,
  ready,
  release,
  xpr,
  mr2,
  mr3,
  mr1,
  mr0,
  zq,
  done,
  failed,
}

/// Runs the JESD79-3F power-up sequence on all ranks at once:
///
/// 1. RESET# low and CKE low for [powerUpCk] tCK.
/// 2. Waits for `start` and `phy_ready`, at most [readyTimeout] cycles.
///    After the timeout `failed` goes high and the sequence stops.
/// 3. RESET# high, then CKE high after [resetToCkeCk] tCK.
/// 4. After tXPR: MR2, MR3, MR1, MR0 with DLL reset, tMRD apart, then ZQCL
///    tMOD after MR0.
/// 5. `done` after the longer of tZQinit and tDLLK.
///
/// Commands go out on phase 0 of a controller cycle, so each wait is the
/// tCK count from the timers rounded up to whole cycles. CL, CWL and WR come
/// from the timers. AL is 0. The command outputs are registered.
class Ddr3Init extends Module {
  final Ddr3DfiConfig dfi;
  final int tCkPs;
  final bool fastInit;
  final Ddr3Burst burst;
  final Ddr3Drive drive;
  final Ddr3Rtt rttNom;
  final Ddr3RttWr rttWr;
  final int readyTimeout;

  /// RESET# low time at power up in tCK, 200 us, or 64 with [fastInit].
  int get powerUpCk => fastInit ? 64 : _ceilDiv(200000000, tCkPs);

  /// RESET# high to CKE high in tCK, 500 us, or 64 with [fastInit].
  int get resetToCkeCk => fastInit ? 64 : _ceilDiv(500000000, tCkPs);

  Logic get resetN => output('reset_n');
  Logic get cke => output('cke');
  Logic get csN => output('cs_n');
  Logic get rasN => output('ras_n');
  Logic get casN => output('cas_n');
  Logic get weN => output('we_n');
  Logic get bank => output('bank');
  Logic get address => output('address');
  Logic get initStart => output('init_start');
  Logic get done => output('done');
  Logic get failed => output('failed');
  Logic get state => output('state');

  static int _ceilDiv(int a, int b) => (a + b - 1) ~/ b;

  static int get stateWidth => (Ddr3InitState.values.length - 1).bitLength;

  Ddr3Init(
    Logic clk,
    Logic reset, {
    required Logic start,
    required Logic phyReady,
    required Ddr3Timers timers,
    required this.dfi,
    required this.tCkPs,
    this.fastInit = false,
    this.burst = Ddr3Burst.fixedBl8,
    this.drive = Ddr3Drive.rzq6,
    this.rttNom = Ddr3Rtt.off,
    this.rttWr = Ddr3RttWr.off,
    this.readyTimeout = 1 << 24,
    super.name = 'ddr3_init',
  }) : super(
         definitionName:
             'Ddr3Init_${dfi.tag}_t${tCkPs}_f${fastInit ? 1 : 0}'
             '_b${burst.bits}_d${drive.bits}_n${rttNom.bits}'
             '_w${rttWr.bits}_o$readyTimeout',
       ) {
    dfi.validate();
    if (readyTimeout < 1) {
      throw ArgumentError.value(readyTimeout, 'readyTimeout');
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    start = addInput('start', start);
    phyReady = addInput('phy_ready', phyReady);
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

    final powerUpCycles = _ceilDiv(powerUpCk, dfi.ratio);
    final resetCycles = _ceilDiv(resetToCkeCk, dfi.ratio);
    final cw = [
      powerUpCycles,
      resetCycles,
      readyTimeout,
      for (final f in Ddr3TimerField.values) f.maxValue,
    ].reduce((a, b) => a > b ? a : b).bitLength;

    // Whole controller cycles for a tCK count, at least 1, less 1.
    Logic wait(Logic ck) {
      final w = ck.zeroExtend(cw);
      final cycles = (w + Const(dfi.ratio - 1, width: cw)) >>> shift;
      return mux(
        cycles.eq(0),
        Const(0, width: cw),
        cycles - Const(1, width: cw),
      ).named('wait_${ck.name}');
    }

    final zqWait = mux(
      tZqInit.zeroExtend(cw).gt(tDllk.zeroExtend(cw)),
      tZqInit.zeroExtend(cw),
      tDllk.zeroExtend(cw),
    ).named('zq_wait_ck');

    final mr0 = _mr0(cl, tWr).zeroExtend(aw).named('mr0_value');
    final mr1 = Const(
      encodeMr1(drive: drive, rttNom: rttNom),
      width: aw,
    ).named('mr1_value');
    final mr2 = _mr2(cwl).zeroExtend(aw).named('mr2_value');

    final st = Logic(name: 'state_q', width: stateWidth);
    final cnt = Logic(name: 'count', width: cw);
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
    final startQ = Logic(name: 'init_start_q');

    Const s(Ddr3InitState x) => Const(x.index, width: stateWidth);
    final zero = cnt.eq(0);
    final cntDec = (cnt - 1).named('count_dec');
    Conditional dec() => cnt < cntDec;

    // MRS or ZQCL to all ranks this cycle.
    List<Conditional> issue(bool zq, int mr, Logic value) => [
      csQ < Const(0, width: ranks),
      rasQ < Const(zq ? 1 : 0),
      casQ < Const(zq ? 1 : 0),
      weQ < Const(0),
      bankQ < Const(zq ? 0 : mr, width: bw),
      addrQ < (zq ? Const(1 << 10, width: aw) : value),
    ];

    // Waits for the counter, then runs [then].
    Conditional after(List<Conditional> then) =>
        If(zero, then: then, orElse: [dec()]);

    Sequential(clk, [
      If(
        reset,
        then: [
          st < s(Ddr3InitState.powerUp),
          cnt < Const(powerUpCycles - 1, width: cw),
          resetNq < 0,
          ckeQ < 0,
          csQ < Const((1 << ranks) - 1, width: ranks),
          rasQ < 1,
          casQ < 1,
          weQ < 1,
          bankQ < 0,
          addrQ < 0,
          doneQ < 0,
          failQ < 0,
          startQ < 0,
        ],
        orElse: [
          startQ < 1,
          csQ < Const((1 << ranks) - 1, width: ranks),
          rasQ < 1,
          casQ < 1,
          weQ < 1,
          Case(st, [
            CaseItem(s(Ddr3InitState.powerUp), [
              after([
                st < s(Ddr3InitState.ready),
                cnt < Const(readyTimeout - 1, width: cw),
              ]),
            ]),
            CaseItem(s(Ddr3InitState.ready), [
              If(
                start & phyReady,
                then: [
                  resetNq < 1,
                  st < s(Ddr3InitState.release),
                  cnt < Const(resetCycles - 1, width: cw),
                ],
                orElse: [
                  If(
                    zero,
                    then: [st < s(Ddr3InitState.failed), failQ < 1],
                    orElse: [dec()],
                  ),
                ],
              ),
            ]),
            CaseItem(s(Ddr3InitState.release), [
              after([ckeQ < 1, st < s(Ddr3InitState.xpr), cnt < wait(tXpr)]),
            ]),
            CaseItem(s(Ddr3InitState.xpr), [
              after([
                ...issue(false, 2, mr2),
                st < s(Ddr3InitState.mr2),
                cnt < wait(tMrd),
              ]),
            ]),
            CaseItem(s(Ddr3InitState.mr2), [
              after([
                ...issue(false, 3, Const(encodeMr3(), width: aw)),
                st < s(Ddr3InitState.mr3),
                cnt < wait(tMrd),
              ]),
            ]),
            CaseItem(s(Ddr3InitState.mr3), [
              after([
                ...issue(false, 1, mr1),
                st < s(Ddr3InitState.mr1),
                cnt < wait(tMrd),
              ]),
            ]),
            CaseItem(s(Ddr3InitState.mr1), [
              after([
                ...issue(false, 0, mr0),
                st < s(Ddr3InitState.mr0),
                cnt < wait(tMod),
              ]),
            ]),
            CaseItem(s(Ddr3InitState.mr0), [
              after([
                ...issue(true, 0, mr0),
                st < s(Ddr3InitState.zq),
                cnt < wait(zqWait),
              ]),
            ]),
            CaseItem(s(Ddr3InitState.zq), [
              after([st < s(Ddr3InitState.done), doneQ < 1]),
            ]),
          ]),
        ],
      ),
    ]);

    addOutput('reset_n') <= resetNq;
    addOutput('cke') <= ckeQ;
    addOutput('cs_n', width: ranks) <= csQ;
    addOutput('ras_n') <= rasQ;
    addOutput('cas_n') <= casQ;
    addOutput('we_n') <= weQ;
    addOutput('bank', width: bw) <= bankQ;
    addOutput('address', width: aw) <= addrQ;
    addOutput('init_start') <= startQ;
    addOutput('done') <= doneQ;
    addOutput('failed') <= failQ;
    addOutput('state', width: stateWidth) <= st;
  }

  /// MR0 with CL from [cl] and the smallest WR at or above [tWr].
  Logic _mr0(Logic cl, Logic tWr) {
    int base({int cl = 5, int wr = 5}) =>
        encodeMr0(cl: cl, wr: wr, burst: burst, dllReset: true);
    final fixed = base();
    const cls = [5, 6, 7, 8, 9, 10, 11, 12, 13, 14];
    const wrs = [5, 6, 7, 8, 10, 12, 14, 16];
    final clMask = cls.fold(0, (m, c) => m | base(cl: c) ^ fixed);
    final wrMask = wrs.fold(0, (m, wr) => m | base(wr: wr) ^ fixed);
    final rest = fixed & ~clMask & ~wrMask;
    const w = 13;

    Logic clBits = Const(base(cl: 5) & clMask, width: w);
    for (var c = 14; c >= 6; c--) {
      clBits = mux(
        cl.eq(Const(c, width: cl.width)),
        Const(base(cl: c) & clMask, width: w),
        clBits,
      );
    }
    Logic wrBits = Const(base(wr: 16) & wrMask, width: w);
    for (final wr in [14, 12, 10, 8, 7, 6, 5]) {
      wrBits = mux(
        tWr.lte(Const(wr, width: tWr.width)),
        Const(base(wr: wr) & wrMask, width: w),
        wrBits,
      );
    }
    return (Const(rest, width: w) | clBits | wrBits).named('mr0_bits');
  }

  /// MR2 with CWL from [cwl].
  Logic _mr2(Logic cwl) {
    Logic v = Const(encodeMr2(cwl: 5, rttWr: rttWr), width: 13);
    for (var c = 6; c <= 10; c++) {
      v = mux(
        cwl.eq(Const(c, width: cwl.width)),
        Const(encodeMr2(cwl: c, rttWr: rttWr), width: 13),
        v,
      );
    }
    return v.named('mr2_bits');
  }
}
