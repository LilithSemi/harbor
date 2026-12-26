/// DDR3 command scheduler: bank machines, rank timers, refresh, updates and
/// the DFI command and data timing.
library;

import 'package:rohd/rohd.dart';

import '../../bus/port/reg_fifo.dart';
import 'ddr3_bank_machine.dart';
import 'ddr3_dfi.dart';
import 'ddr3_phy_xilinx.dart' show Ddr3KeepFlop;
import 'ddr3_refresh.dart';
import 'ddr3_timers.dart';

/// Build options of [Ddr3Scheduler].
class Ddr3SchedConfig {
  /// Entries in each bank queue.
  final int queueDepth;

  /// Width of the request age and of `age_cap`.
  final int ageWidth;

  /// Writes waiting before the scheduler leaves reads to drain writes.
  final int drainHigh;

  /// REF that may wait while the rank is busy, 1 to 8.
  final int postponeMax;

  /// Controller cycles between ZQCS. Null gives 128 ms at the clock the
  /// controller runs (JESD79-3F ZQCS guidance), 0 turns ZQCS off.
  final int? zqPeriod;

  /// Controller cycles between `dfi_ctrlupd_req`, 0 for none.
  final int ctrlupdPeriod;

  /// Cycles `dfi_ctrlupd_req` stays high when the PHY does not ack.
  final int ctrlupdMin;

  /// Drive `dfi_odt` for writes. Set it when MR1 Rtt_Nom or MR2 Rtt_WR is
  /// on.
  final bool odt;

  const Ddr3SchedConfig({
    this.queueDepth = 4,
    this.ageWidth = 10,
    this.drainHigh = 4,
    this.postponeMax = 8,
    this.zqPeriod,
    this.ctrlupdPeriod = 0,
    this.ctrlupdMin = 4,
    this.odt = false,
  });

  /// This config with [odt] and the ZQCS period set.
  Ddr3SchedConfig resolved({required bool odt, required int zqPeriod}) =>
      Ddr3SchedConfig(
        queueDepth: queueDepth,
        ageWidth: ageWidth,
        drainHigh: drainHigh,
        postponeMax: postponeMax,
        zqPeriod: this.zqPeriod ?? zqPeriod,
        ctrlupdPeriod: ctrlupdPeriod,
        ctrlupdMin: ctrlupdMin,
        odt: odt,
      );

  String get tag =>
      'q${queueDepth}_a${ageWidth}_d${drainHigh}_p${postponeMax}'
      '_z${zqPeriod}_u${ctrlupdPeriod}_m${ctrlupdMin}_o${odt ? 1 : 0}';

  void validate() {
    if (queueDepth < 1) throw ArgumentError.value(queueDepth, 'queueDepth');
    if (ageWidth < 2) throw ArgumentError.value(ageWidth, 'ageWidth');
    if (drainHigh < 1) throw ArgumentError.value(drainHigh, 'drainHigh');
    if (ctrlupdMin < 2) throw ArgumentError.value(ctrlupdMin, 'ctrlupdMin');
  }
}

/// Bits of `err`, the sticky error causes.
enum Ddr3SchedErr {
  /// `dfi_ctrlupd_ack` stayed high past tUpdMax.
  ctrlupdAck,

  /// `dfi_phyupd_ack` went out later than tPhyupdResp.
  phyupdLate,

  /// `dfi_phyupd_req` stayed high past tUpdMax after the ack. The ack drops
  /// and the scheduler goes on until the request falls.
  phyupdAck,

  /// Read data came back with no read in flight.
  readData,

  /// A bank of a rank was open after the rank closed all banks for a
  /// refresh. The rank closes the banks again.
  maintOpen,
}

int _w(int n) => n <= 2 ? 1 : (n - 1).bitLength;

enum _Maint { idle, drain, waitRp, cmd, busy }

enum _Upd { idle, ctrlQuiet, ctrlReq, phyQuiet, phyAck }

/// The load of a gap counter from the CAS sent, here and write bits.
typedef _GapLoad = Logic Function(Logic sent, Logic here, Logic write);

/// Picks commands for the bank machines and drives the DFI command, write
/// data, read enable and ODT signals. One row command (ACT, PRE, PREA, REF
/// or ZQCS) goes out on phase 0 and one RD or WR on phase `ratio / 2` of a
/// cycle. The command outputs are registered.
///
/// Requests come in on `enq_*`: `enq_rank`, `enq_bank`, `enq_row` and
/// `enq_col` (column bits above the burst), and `enq_tag`. A request with
/// `enq_null` goes nowhere and is taken at once. The scheduler fetches the
/// data of a WR with `wr_fetch_tag` one cycle before it needs it, reads
/// `wr_data` and `wr_mask` in that cycle, and pulses `wr_free` then. A
/// read burst comes back on `rd_ret_*` with its tag.
///
/// Policy, per cycle:
/// - A bank whose oldest entry is older than `age_cap` cycles is urgent: it
///   serves only that entry, and closes its row for it. Banks take turns in
///   a rotating order, so an urgent bank waits at most one turn.
/// - A bank issues row hits of the current direction before older misses.
/// - Reads go first. Writes drain when [Ddr3SchedConfig.drainHigh] writes
///   wait or `wr_flush` is high and no read is urgent, when no read waits,
///   or when a write is urgent. The drain runs until no write waits or a
///   read is urgent. With urgent requests both ways the direction flips
///   after each CAS.
/// - A rank owing [Ddr3SchedConfig.postponeMax] REF, or owing one with no
///   request queued, stops new ACT and CAS, waits for its bursts, sends
///   PREA if a bank is open, then every REF it owes. A ZQCS owed goes out
///   after the REF, one rank at a time.
/// - `dfi_ctrlupd_req` and `dfi_phyupd_ack` go high only when no command,
///   no data and no read data is in flight.
///
/// The command offers of the banks are flops, so a bank sits out the cycle
/// after any grant to it: one bank issues a CAS at most every other cycle.
/// A row command or a CAS is picked in one cycle and granted in the next.
/// The grant drops a CAS pick when the direction changed, the rank went
/// into maintenance, the read tag FIFO has no room, or the CAS of the cycle
/// before was on the other rank and the rank gap is more than one cycle.
/// CAS also pauses for one cycle when the direction changes. A PHY update
/// waits while a refresh is forced or a rank is in maintenance.
///
/// With `geo_ranks` given, a rank at or above it gets no refresh and no
/// ZQCS.
///
/// AL is 0, bursts are BL8, and there is no auto precharge. CKE stays high
/// after init: there is no power-down and no self refresh.
class Ddr3Scheduler extends Module {
  final Ddr3DfiConfig dfi;
  final Ddr3SchedConfig sched;
  final int tagWidth;

  Logic get enqReady => output('enq_ready');
  Logic get wrFetchTag => output('wr_fetch_tag');
  Logic get wrFree => output('wr_free');
  Logic get wrFreeTag => output('wr_free_tag');
  Logic get rdRetValid => output('rd_ret_valid');
  Logic get rdRetTag => output('rd_ret_tag');
  Logic get rdRetNext => output('rd_ret_next');
  Logic get rdRetNextTag => output('rd_ret_next_tag');
  Logic get rdRetData => output('rd_ret_data');
  Logic get refreshDebt => output('refresh_debt');
  Logic get err => output('err');
  Logic get queueCount => output('queue_count');

  /// Phase of the RD and WR commands.
  int get casPhase => dfi.ratio ~/ 2;

  Ddr3Scheduler(
    Logic clk,
    Logic reset, {
    required Logic enable,
    required Logic ageCap,
    required Ddr3Timers timers,
    required Logic enqValid,
    required Logic enqNull,
    required Logic enqWrite,
    required Logic enqRank,
    required Logic enqBank,
    required Logic enqOh,
    required Logic enqRow,
    required Logic enqCol,
    required Logic enqTag,
    required Logic wrData,
    required Logic wrMask,
    required Logic rddata,
    required Logic rddataValid,
    required Logic ctrlupdAck,
    required Logic phyupdReq,
    required Logic wrFlush,
    Logic? geoRanks,
    required this.dfi,
    required this.tagWidth,
    this.sched = const Ddr3SchedConfig(),
    bool events = false,
    super.name = 'ddr3_scheduler',
  }) : super(
         definitionName: ddr3DefinitionName(
           'Ddr3Scheduler',
           '${dfi.tag}_${sched.tag}_t$tagWidth'
               '${geoRanks == null ? '' : '_g'}${events ? '_ev' : ''}',
         ),
       ) {
    dfi.validate();
    sched.validate();
    final c = dfi;
    if (sched.drainHigh > c.ranks * c.banks * sched.queueDepth) {
      throw ArgumentError.value(
        sched.drainHigh,
        'drainHigh',
        'above the bank queue entries',
      );
    }
    // Ddr3Controller resolves the 128 ms default, see [Ddr3SchedConfig].
    final zqPeriod =
        sched.zqPeriod ??
        (throw ArgumentError.value(null, 'zqPeriod', 'not resolved'));
    final ratio = c.ratio;
    final shift = c.ratioShift;
    final ranks = c.ranks;
    final banks = c.banks;
    final nb = ranks * banks;
    final rw = c.rankWidth;
    final bw = c.bankWidth;
    final aw = c.addressWidth;
    final colW = c.colWidth - 3;
    final d = c.dataWidth;
    final burstBits = 8 * d;
    final maskBits = d;
    final pc = casPhase;
    const kw = 12;
    // The longest bank timer is tRAS or tRC at the fastest tCK, in cycles.
    // It is 137 at ratio 4, so this holds for every supported ratio.
    final longestBank = (Ddr3TimerField.tRc.maxValue + ratio - 1) ~/ ratio;
    if (longestBank > 1 << Ddr3BankMachine.kWidth) {
      throw ArgumentError.value(
        longestBank,
        'ratio',
        'a bank timer needs more than ${Ddr3BankMachine.kWidth} bits',
      );
    }

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    enable = addInput('enable', enable);
    ageCap = addInput('age_cap', ageCap, width: sched.ageWidth);
    Logic t(Ddr3TimerField f) =>
        addInput(f.portName, timers.field(f), width: f.width);
    final cl = t(Ddr3TimerField.cl);
    final cwl = t(Ddr3TimerField.cwl);
    final tRcd = t(Ddr3TimerField.tRcd);
    final tRp = t(Ddr3TimerField.tRp);
    final tRas = t(Ddr3TimerField.tRas);
    final tRc = t(Ddr3TimerField.tRc);
    final tRrd = t(Ddr3TimerField.tRrd);
    final tFaw = t(Ddr3TimerField.tFaw);
    final tWr = t(Ddr3TimerField.tWr);
    final tWtr = t(Ddr3TimerField.tWtr);
    final tRtp = t(Ddr3TimerField.tRtp);
    final tRfc = t(Ddr3TimerField.tRfc);
    final tRefi = t(Ddr3TimerField.tRefi);
    final tZqCs = t(Ddr3TimerField.tZqCs);
    enqValid = addInput('enq_valid', enqValid);
    enqNull = addInput('enq_null', enqNull);
    enqWrite = addInput('enq_write', enqWrite);
    enqRank = addInput('enq_rank', enqRank, width: rw);
    enqBank = addInput('enq_bank', enqBank, width: bw);
    enqOh = addInput('enq_oh', enqOh, width: nb);
    enqRow = addInput('enq_row', enqRow, width: c.rowWidth);
    enqCol = addInput('enq_col', enqCol, width: colW);
    enqTag = addInput('enq_tag', enqTag, width: tagWidth);
    wrData = addInput('wr_data', wrData, width: burstBits);
    wrMask = addInput('wr_mask', wrMask, width: maskBits);
    rddata = addInput('rddata', rddata, width: 2 * d * ratio);
    rddataValid = addInput('rddata_valid', rddataValid, width: ratio);
    ctrlupdAck = addInput('ctrlupd_ack', ctrlupdAck);
    phyupdReq = addInput('phyupd_req', phyupdReq);
    wrFlush = addInput('wr_flush', wrFlush);
    Logic? rankEn;
    if (geoRanks != null) {
      final gr = addInput('geo_ranks', geoRanks, width: geoRanks.width);
      rankEn = [
        for (var r = 0; r < ranks; r++) gr.gt(Const(r, width: gr.width)),
      ].rconcat();
    }

    Logic reg(String n, Logic v) {
      final q = Logic(name: n, width: v.width);
      Sequential(clk, [q < v]);
      return q;
    }

    // Cycle counts from the tCK timers. Each is a ceiling, at least 1. The
    // timers stay the same while the controller runs, so the slot counts go
    // through a flop before the ceiling.
    const xw = 16;
    Logic x(Logic v) => v.zeroExtend(xw);
    Logic cx(int v) => Const(v, width: xw);
    // The ceiling of [slots] plus [plus] cycles.
    Logic kc(String n, Logic slots, {int plus = 0}) {
      final s = reg('${n}_slots', slots);
      final k = (s + cx(ratio - 1 + plus * ratio)) >>> shift;
      return reg(n, mux<Logic>(s.eq(0), cx(1 + plus), k).getRange(0, kw));
    }

    // The bank machines take each count less one.
    const kb = Ddr3BankMachine.kWidth;
    Logic bankK(String n, Logic slots) {
      final s = reg('${n}_slots', slots);
      final k = (s - cx(1)) >>> shift;
      return reg(n, mux<Logic>(s.eq(0), cx(0), k).getRange(0, kb));
    }

    final kRcdB = bankK(
      'k_rcd',
      mux<Logic>(x(tRcd).gt(cx(pc)), x(tRcd) - cx(pc), cx(0)),
    );
    final kRasB = bankK('k_ras', x(tRas));
    final kRcB = bankK('k_rc', x(tRc));
    final kRpB = bankK('k_rp', x(tRp));
    final kRrd = kc('k_rrd', x(tRrd));
    final kFaw = kc('k_faw', x(tFaw));
    final kRtpB = bankK('k_rtp', x(tRtp) + cx(pc));
    final kWrPreB = bankK('k_wr_pre', x(cwl) + cx(4 + pc) + x(tWr));
    final kRfc = kc('k_rfc', x(tRfc));
    final kZq = kc('k_zqcs', x(tZqCs));
    final kRw = kc('k_rw', x(cl) + cx(7 + c.rdWrGap) - x(cwl));
    // WR to RD of the same rank: tWTR, and no sooner than the PHY needs
    // for the other rank.
    final wrRdPhy = reg(
      'wr_rd_phy',
      mux<Logic>(
        (x(cwl) + cx(6 + c.wrRdGap)).gt(x(cl)),
        x(cwl) + cx(6 + c.wrRdGap) - x(cl),
        cx(0),
      ),
    );
    final wrRdJedec = reg('wr_rd_jedec', x(cwl) + cx(4) + x(tWtr));
    final kWrSame = kc(
      'k_wr_same',
      mux<Logic>(wrRdPhy.gt(wrRdJedec), wrRdPhy, wrRdJedec),
    );
    final kWrOther = kc('k_wr_other', wrRdPhy);
    final rdLat = x(cl);
    final wrLat = reg('wr_lat', x(cwl) + cx(c.tphyWrlat));
    final kQuiet = kc(
      'k_quiet',
      mux<Logic>(rdLat.gt(wrLat), rdLat, wrLat) + cx(pc + 4),
      plus: 1,
    );

    // Requests into the bank machines.
    final iw = nb <= 1 ? 1 : (nb - 1).bitLength;
    final enqIdx = ranks > 1
        ? [enqBank, enqRank].rconcat().named('enq_idx')
        : enqBank.zeroExtend(iw).named('enq_idx');
    final mode = Logic(name: 'mode_write');
    final casGrant = [for (var i = 0; i < nb; i++) Logic(name: 'cas_g$i')];
    final actGrant = [for (var i = 0; i < nb; i++) Logic(name: 'act_g$i')];
    final preGrant = [for (var i = 0; i < nb; i++) Logic(name: 'pre_g$i')];
    final enqFire = [for (var i = 0; i < nb; i++) Logic(name: 'enq_f$i')];
    // The row of the ACT the scheduler sends, registered with the row pick.
    final rowRowQ = Logic(name: 'row_row_q', width: c.rowWidth);
    final bm = <Ddr3BankMachine>[];
    for (var i = 0; i < nb; i++) {
      bm.add(
        Ddr3BankMachine(
          clk,
          reset,
          enqValid: enqFire[i],
          enqWrite: enqWrite,
          enqRow: enqRow,
          enqCol: enqCol,
          enqTag: enqTag,
          casGrant: casGrant[i],
          actGrant: actGrant[i],
          actGrantRow: rowRowQ,
          preGrant: preGrant[i],
          wantWrite: mode,
          ageCap: ageCap,
          kRcd: kRcdB,
          kRas: kRasB,
          kRc: kRcB,
          kRp: kRpB,
          kRtp: kRtpB,
          kWrPre: kWrPreB,
          depth: sched.queueDepth,
          rowWidth: c.rowWidth,
          colWidth: colW,
          tagWidth: tagWidth,
          ageWidth: sched.ageWidth,
          name: 'bank_r${i ~/ banks}_b${i % banks}',
        ),
      );
    }
    final bankReady = [for (final b in bm) b.enqReady];
    // The ready takes the one-hot bank of the request, which has its own
    // flops in the front, and the bank machines take the decode of the bank.
    final selReady = ddr3AndOr([
      for (var i = 0; i < nb; i++) enqOh[i],
    ], bankReady).named('sel_ready');
    addOutput('enq_ready') <= enqNull | selReady;
    for (var i = 0; i < nb; i++) {
      enqFire[i] <=
          enqValid & ~enqNull & enqIdx.eq(Const(i, width: iw)) & bankReady[i];
    }
    final enqWr = (enqValid & ~enqNull & selReady & enqWrite).named('enq_wr');

    // Rank state.
    Logic ctr(String n) => Logic(name: n, width: kw);
    final rrd = [for (var r = 0; r < ranks; r++) ctr('rrd$r')];
    final faw = [
      for (var r = 0; r < ranks; r++)
        [for (var j = 0; j < 4; j++) ctr('faw${r}_$j')],
    ];
    final quiet = [for (var r = 0; r < ranks; r++) ctr('quiet$r')];
    final mState = [
      for (var r = 0; r < ranks; r++) Logic(name: 'maint$r', width: 3),
    ];
    final mCount = [for (var r = 0; r < ranks; r++) ctr('maint_count$r')];
    final mZqBusy = [for (var r = 0; r < ranks; r++) Logic(name: 'zq_busy$r')];
    final upd = Logic(name: 'upd_state', width: 3);
    Logic isM(int r, _Maint s) => mState[r].eq(Const(s.index, width: 3));
    Logic isU(_Upd s) => upd.eq(Const(s.index, width: 3));

    final refDone = [for (var r = 0; r < ranks; r++) Logic(name: 'ref_done$r')];
    final zqDone = [for (var r = 0; r < ranks; r++) Logic(name: 'zq_done$r')];
    final refresh = Ddr3Refresh(
      clk,
      reset,
      enable: enable,
      tRefi: tRefi,
      refDone: refDone.rconcat(),
      zqDone: zqDone.rconcat(),
      rankEn: rankEn,
      ranks: ranks,
      ratio: ratio,
      postponeMax: sched.postponeMax,
      zqPeriod: zqPeriod,
    );

    List<Ddr3BankMachine> ofRank(int r) =>
        bm.sublist(r * banks, (r + 1) * banks);
    Logic all(Iterable<Logic> l) => l.reduce((a, b) => a & b);
    Logic any(Iterable<Logic> l) => l.reduce((a, b) => a | b);

    final go = (enable & isU(_Upd.idle)).named('go');
    final rankEmpty = [
      for (var r = 0; r < ranks; r++)
        all(ofRank(r).map((b) => b.count.eq(0))).named('rank_empty$r'),
    ];
    final mBlock = [
      for (var r = 0; r < ranks; r++) (~isM(r, _Maint.idle)).named('mblock$r'),
    ];
    // The CAS sent last cycle. The rank timers take it one cycle late, so
    // they do not follow the pick.
    final casV = Logic(name: 'cas_v');
    final casW = Logic(name: 'cas_w');
    final casRankQ = Logic(name: 'cas_rank_q', width: rw);
    Logic rankIs(Logic rk, int r) =>
        ranks > 1 ? rk.eq(Const(r, width: rk.width)) : Const(1);
    // Each rank reads its own kept copy of the CAS registers. Synthesis
    // merges equal flops, and one copy for the DFI, the data pipes and the
    // timers of both ranks has a large fanout.
    final tV = [for (var r = 0; r < ranks; r++) Logic(name: 'cas_v_t$r')];
    final tW = [for (var r = 0; r < ranks; r++) Logic(name: 'cas_w_t$r')];
    final tRank = [
      for (var r = 0; r < ranks; r++) Logic(name: 'cas_rank_t$r', width: rw),
    ];
    final casLast = [
      for (var r = 0; r < ranks; r++)
        (tV[r] & rankIs(tRank[r], r)).named('cas_last$r'),
    ];
    // The quiet counter of a rank is 0 and holds no CAS of last cycle.
    final quietZ = [
      for (var r = 0; r < ranks; r++)
        (quiet[r].eq(0) & ~casLast[r]).named('quiet_z$r'),
    ];

    // Maintenance commands, lowest rank first.
    final mPrea = <Logic>[];
    final mRef = <Logic>[];
    final mZq = <Logic>[];
    for (var r = 0; r < ranks; r++) {
      final q = quietZ[r];
      final others = [
        for (var o = 0; o < ranks; o++)
          if (o != r) mZqBusy[o],
      ];
      final zqFree = others.isEmpty ? Const(1) : ~any(others);
      mPrea.add(
        (isM(r, _Maint.drain) &
                q &
                all(ofRank(r).map((b) => b.preOk)) &
                any(ofRank(r).map((b) => b.isOpen)))
            .named('m_prea$r'),
      );
      mRef.add((isM(r, _Maint.cmd) & q & refresh.refWant[r]).named('m_ref$r'));
      mZq.add(
        (isM(r, _Maint.cmd) &
                q &
                ~refresh.refWant[r] &
                refresh.zqWant[r] &
                zqFree)
            .named('m_zq$r'),
      );
    }
    // The picks read flops only. Maintenance requests are registered and
    // sit out the cycle after a maintenance grant or a grant to a bank of
    // the rank, whose effects the registered value has not seen.
    final lastG = [for (var i = 0; i < nb; i++) Logic(name: 'last_g$i')];
    final mGoLast = Logic(name: 'm_go_last');
    final mPreaQ = [for (var r = 0; r < ranks; r++) Logic(name: 'm_prea_q$r')];
    final mRefQ = [for (var r = 0; r < ranks; r++) Logic(name: 'm_ref_q$r')];
    final mZqQ = [for (var r = 0; r < ranks; r++) Logic(name: 'm_zq_q$r')];
    final rankGLast = [
      for (var r = 0; r < ranks; r++) Logic(name: 'rank_g_last$r'),
    ];
    // A row command is picked in one cycle and granted in the next, from
    // these registers. Until then its bank sits out both picks, an ACT
    // holds off other ACT picks of its rank, and maintenance requests wait.
    final iwr = nb <= 1 ? 1 : (nb - 1).bitLength;
    final rowGoQ = Logic(name: 'row_go_q');
    final rowOhQ = [for (var i = 0; i < nb; i++) Logic(name: 'row_oh_q$i')];
    final rowIsActQ = Logic(name: 'row_is_act_q');
    final rowIdxQ = Logic(name: 'row_idx_q', width: iwr);
    final mGoQ = Logic(name: 'm_go_q');
    final mRankQ = Logic(name: 'm_rank_q', width: _w(ranks));
    final mPreaA = Logic(name: 'm_prea_a');
    final mRefA = Logic(name: 'm_ref_a');
    final mZqA = Logic(name: 'm_zq_a');
    final rowRankQ = ranks > 1 ? rowIdxQ.getRange(bw) : Const(0);
    final pendBank = [for (var i = 0; i < nb; i++) rowGoQ & rowOhQ[i]];
    // A CAS is picked in one cycle and granted in the next, from these
    // registers. The bank of a pick sits out both picks in the grant cycle.
    final casPV = Logic(name: 'cas_pick_v');
    final casOhP = [for (var i = 0; i < nb; i++) Logic(name: 'cas_oh_p$i')];
    final casIdxP = Logic(name: 'cas_idx_p', width: iwr);
    final casWP = Logic(name: 'cas_w_p');
    final busyBank = [
      for (var i = 0; i < nb; i++) pendBank[i] | (casPV & casOhP[i]),
    ];
    final actPend = [
      for (var r = 0; r < ranks; r++) rowGoQ & rowIsActQ & rankIs(rowRankQ, r),
    ];
    final mFresh = [
      for (var r = 0; r < ranks; r++)
        ~mGoLast &
            ~rankGLast[r] &
            ~casLast[r] &
            ~mGoQ &
            ~(rowGoQ & rankIs(rowRankQ, r)),
    ];
    final mPreaUse = [for (var r = 0; r < ranks; r++) mPreaQ[r] & mFresh[r]];
    final mRefUse = [for (var r = 0; r < ranks; r++) mRefQ[r] & mFresh[r]];
    final mZqUse = [for (var r = 0; r < ranks; r++) mZqQ[r] & mFresh[r]];
    final mAny = [
      for (var r = 0; r < ranks; r++) mPreaUse[r] | mRefUse[r] | mZqUse[r],
    ];
    final (mHas, mRank) = ddr3First(mAny);
    final mGo = (go & mHas).named('m_go');

    // Bank row commands.
    // Rank timer flags, registered from the next counter values. Each bank
    // has its own kept flag and its own logic in front of it, so no flag
    // net spans the controller.
    final actOkD = [for (var i = 0; i < nb; i++) Logic(name: 'act_ok_d$i')];
    // RD and WR allowed for the rank, before the CAS of last cycle. The
    // direction is applied at the pick, so the flags read no mode logic.
    final rdOkD = [for (var i = 0; i < nb; i++) Logic(name: 'rd_ok_d$i')];
    final wrOkD = [for (var i = 0; i < nb; i++) Logic(name: 'wr_ok_d$i')];
    Logic okFlop(Logic d, String n, int i) =>
        Ddr3KeepFlop(clk, reset, d, init: 1, name: 'keep_$n$i').q;
    final actOk = [for (var i = 0; i < nb; i++) okFlop(actOkD[i], 'act_ok', i)];
    // No direction change in the last cycle.
    final modeSame = Logic(name: 'mode_same');
    final casOk = [
      for (var i = 0; i < nb; i++)
        (mux<Logic>(
                  mode,
                  okFlop(wrOkD[i], 'wr_ok', i),
                  okFlop(rdOkD[i], 'rd_ok', i),
                ) &
                modeSame)
            .named('cas_ok$i'),
    ];
    // The CAS of last cycle holds off the other rank for the rank gap. In
    // the same direction it does not hold off its own rank.
    final kOtherLe1 = ((c.rankGap + ratio - 1) >> shift) <= 1;
    final casRankOk = [
      for (var i = 0; i < nb; i++)
        (casOk[i] &
                ~mBlock[i ~/ banks] &
                (kOtherLe1 || ranks == 1
                    ? Const(1)
                    : ~(tV[i ~/ banks] & ~casLast[i ~/ banks])))
            .named('cas_rank_ok$i'),
    ];
    // A bank granted last cycle offers stale commands, so it sits out one
    // cycle. CAS offers also sit out the cycle after a direction change.
    final rowReq = [
      for (var i = 0; i < nb; i++)
        ((bm[i].actValid & actOk[i] & ~actPend[i ~/ banks]) | bm[i].preValid) &
            ~mBlock[i ~/ banks] &
            ~lastG[i] &
            ~busyBank[i],
    ];
    final urg = [for (final b in bm) b.urgent];
    final rowPtr = Logic(name: 'row_mask', width: nb);
    final (rowAny, rowIdx, rowOh) = _rr(rowReq, rowPtr);
    final rowGo = (go & ~mHas & rowAny).named('row_go');
    final rowIsAct = ddr3AndOr(rowOh, [for (final b in bm) b.actValid]);

    // CAS.
    final casReq = [
      for (var i = 0; i < nb; i++)
        bm[i].casValid & ~lastG[i] & ~busyBank[i] & casRankOk[i],
    ];
    final casPtr = Logic(name: 'cas_mask', width: nb);
    final (casAny, casIdx, casOh) = _rr(casReq, casPtr);
    // Two more entries than the reads in flight: a grant checks for room
    // from a flop of the count, before the pushes of the two CAS in front
    // of it are counted.
    final readFifoDepth = ((pc + 14 + c.tphyRdlat + 4) >> shift) + 5;
    final casGo = Logic(name: 'cas_go');
    final casPick = (go & casAny).named('cas_pick');
    final casColP = Logic(name: 'cas_col_p', width: colW);
    final casTagP = Logic(name: 'cas_tag_p', width: tagWidth);
    Sequential(clk, [
      If(reset, then: [casPV < 0], orElse: [casPV < casPick]),
      for (var i = 0; i < nb; i++) casOhP[i] < casOh[i],
      casIdxP < casIdx,
      casWP < mode,
      casColP < ddr3AndOr(casOh, [for (final b in bm) b.casCol]),
      casTagP < ddr3AndOr(casOh, [for (final b in bm) b.casTag]),
    ]);
    final casRankP = ranks > 1 ? casIdxP.getRange(bw) : Const(0);
    final mRankQBits = ranks > 1 ? mRankQ : Const(0);

    for (var i = 0; i < nb; i++) {
      final r = i ~/ banks;
      // Row grants come from the registered pick.
      actGrant[i] <= pendBank[i] & rowIsActQ;
      preGrant[i] <=
          (pendBank[i] & ~rowIsActQ) | (mGoQ & mPreaA & rankIs(mRankQ, r));
      casGrant[i] <= casGo & casOhP[i];
    }

    // The tag of a CAS goes through a flop after the pick, so the write
    // fetch tag can come from flops.
    final casOhQ = [for (var i = 0; i < nb; i++) Logic(name: 'cas_oh_q$i')];
    final casTagQ = Logic(name: 'cas_tag_q', width: tagWidth);
    Sequential(clk, [casTagQ < casTagP]);
    final rdPush = (casV & ~casW).named('rd_push');
    final retDone = Logic(name: 'ret_done');
    final tagFifo = HarborRegFifo(
      name: 'rd_tags',
      clk: clk,
      reset: reset,
      depth: readFifoDepth,
      pushValid: rdPush,
      pushData: casTagQ,
      popReady: retDone,
    );
    final tagRoom = reg(
      'tag_room3',
      tagFifo.count.lte(Const(readFifoDepth - 3, width: tagFifo.count.width)),
    );
    // A grant reads flops and a few terms only. The pick did not see the CAS
    // of this cycle and the state of this cycle, so the grant checks them:
    // the direction has not changed, the rank is not in maintenance, there
    // is room for the read tag, and the CAS of last cycle was not on the
    // other rank when the rank gap is more than one cycle.
    final mBlockP = ranks > 1
        ? mux<Logic>(casRankP, mBlock[1], mBlock[0])
        : mBlock[0];
    final gapOkP = kOtherLe1 || ranks == 1
        ? Const(1)
        : ~(casV & (casRankQ ^ casRankP));
    casGo <=
        casPV & go & ~(mode ^ casWP) & (casWP | tagRoom) & ~mBlockP & gapOkP;
    for (var r = 0; r < ranks; r++) {
      Logic keep(Logic d, String n) =>
          Ddr3KeepFlop(clk, reset, d, name: 'keep_$n$r').q;
      tV[r] <= keep(casGo, 'cas_v');
      tW[r] <= keep(mode, 'cas_w');
      tRank[r] <=
          [
            for (var b = 0; b < rw; b++)
              keep(ranks > 1 ? casIdxP[bw + b] : Const(0), 'cas_rank${b}_'),
          ].rconcat();
    }
    // The DFI and the round robin pointer read their own copies. Synthesis
    // would merge plain flops into the rank copies.
    Logic keepOne(Logic d, String n) =>
        Ddr3KeepFlop(clk, reset, d, name: 'keep_$n').q;
    final casGoQ = keepOne(casGo, 'cas_go_q');
    casV <= keepOne(casGo, 'cas_v_dfi');
    casW <= keepOne(mode, 'cas_w_dfi');
    casRankQ <=
        [
          for (var b = 0; b < rw; b++)
            keepOne(ranks > 1 ? casIdxP[bw + b] : Const(0), 'cas_rank_dfi$b'),
        ].rconcat();

    // Mode. The queue summary comes from flops, one cycle late, so the
    // bank queue trees do not reach the CAS flags in one cycle.
    final anyRdD = any(bm.map((b) => b.hasRead)).named('any_rd_d');
    final anyWrD = any(bm.map((b) => b.hasWrite)).named('any_wr_d');
    final urgWrD = any(bm.map((b) => b.urgentWrite)).named('urg_wr_d');
    final urgRdD = any(
      bm.map((b) => b.urgent & ~b.urgentWrite),
    ).named('urg_rd_d');
    final anyRd = reg('any_rd_q', anyRdD);
    final anyWr = reg('any_wr_q', anyWrD);
    final urgWr = reg('urg_wr_q', urgWrD);
    final urgRd = reg('urg_rd_q', urgRdD);
    final wcw = (nb * (sched.queueDepth + 1) + 1).bitLength;
    final wcount = Logic(name: 'wcount', width: wcw);
    // A flop of `wcount` at or above the drain mark, or of `wr_flush`.
    final wHigh = Logic(name: 'wcount_high');
    final wHighD = Logic(name: 'wcount_high_d');
    // Writes in and out of the banks count one cycle late.
    final enqWrQ = Logic(name: 'enq_wr_q');
    // With urgent heads both ways, the direction flips once the current one
    // has issued a CAS, so the two take turns.
    final served = Logic(name: 'served');
    final servedD = Logic(name: 'served_d');
    Logic toWriteOf(
      Logic wr,
      Logic rd,
      Logic uw,
      Logic ur,
      Logic hi,
      Logic s,
    ) => wr & ((hi & ~ur) | ~rd | (uw & (~ur | s)));
    Logic toReadOf(Logic wr, Logic rd, Logic uw, Logic ur, Logic s) =>
        rd & (~wr | (ur & (~uw | s)));
    final toWrite = toWriteOf(anyWr, anyRd, urgWr, urgRd, wHigh, served);
    final toRead = toReadOf(anyWr, anyRd, urgWr, urgRd, served);

    // Registered command for the DFI.
    final rowV = Logic(name: 'row_v');
    final rowRas = Logic(name: 'row_ras_n');
    final rowCasN = Logic(name: 'row_cas_n');
    final rowWe = Logic(name: 'row_we_n');
    final rowCs = Logic(name: 'row_cs_n', width: ranks);
    final rowBank = Logic(name: 'row_bank', width: bw);
    final rowAddr = Logic(name: 'row_addr', width: aw);
    final casBankQ = Logic(name: 'cas_bank_q', width: bw);
    final casColQ = Logic(name: 'cas_col_q', width: colW);

    Logic csOf(Logic rank) => ranks > 1
        ? mux<Logic>(rank, Const(1, width: 2), Const(2, width: 2))
        : Const(0, width: 1);
    final a10 = Const(1 << 10, width: aw);
    final mIsPrea = ddr3Pick(mPreaUse, mRank);
    final mIsRef = ddr3Pick(mRefUse, mRank);
    final mIsZq = ddr3Pick(mZqUse, mRank);
    final mRas = ~(mPreaA | mRefA);
    final mCasN = ~mRefA;
    final mWe = mRefA;
    final mAddr = mux<Logic>(mPreaA, a10, Const(0, width: aw));

    final selRow = ddr3AndOr(rowOh, [for (final b in bm) b.actRow]);
    final bankOf = rowIdxQ.getRange(0, bw);

    // Maintenance and update next state.
    final mNext = <Conditional>[];
    for (var r = 0; r < ranks; r++) {
      Const s(_Maint m) => Const(m.index, width: 3);
      final mine = mGoQ & rankIs(mRankQ, r);
      final want =
          enable &
          isU(_Upd.idle) &
          (refresh.refForce[r] |
              ((refresh.refWant[r] | refresh.zqWant[r]) & rankEmpty[r]));
      // Once the banks are closed, pay every REF owed.
      final again = refresh.refWant[r] | refresh.zqWant[r];
      final rankBanks = ofRank(r);
      mNext.add(
        Case(mState[r], [
          CaseItem(s(_Maint.idle), [
            If(want, then: [mState[r] < s(_Maint.drain)]),
          ]),
          // An ACT picked before the drain is granted in the drain, so the
          // rank waits for it. A pending PRE keeps its bank open until its
          // grant, which holds the drain here in the same way.
          CaseItem(s(_Maint.drain), [
            If(
              quietZ[r] & ~actPend[r] & all(rankBanks.map((b) => b.preOk)),
              then: [
                If(
                  ~any(rankBanks.map((b) => b.isOpen)) | (mine & mPreaA),
                  then: [mState[r] < s(_Maint.waitRp)],
                ),
              ],
            ),
          ]),
          CaseItem(s(_Maint.waitRp), [
            If.block([
              Iff(any(rankBanks.map((b) => b.isOpen)), [
                mState[r] < s(_Maint.drain),
              ]),
              ElseIf(all(rankBanks.map((b) => b.idleOk)), [
                mState[r] < s(_Maint.cmd),
              ]),
            ]),
          ]),
          CaseItem(s(_Maint.cmd), [
            If.block([
              Iff(mine & mRefA, [
                mState[r] < s(_Maint.busy),
                mCount[r] < ddr3Dec(kRfc),
              ]),
              ElseIf(mine & mZqA, [
                mState[r] < s(_Maint.busy),
                mCount[r] < ddr3Dec(kZq),
                mZqBusy[r] < 1,
              ]),
              ElseIf(~refresh.refWant[r] & ~refresh.zqWant[r], [
                mState[r] < s(_Maint.idle),
              ]),
            ]),
          ]),
          CaseItem(s(_Maint.busy), [
            If(
              mCount[r].eq(0),
              then: [
                mZqBusy[r] < 0,
                mState[r] < mux<Logic>(again, s(_Maint.cmd), s(_Maint.idle)),
              ],
              orElse: [mCount[r] < mCount[r] - 1],
            ),
          ]),
        ]),
      );
      refDone[r] <= mine & mRefA;
      zqDone[r] <= mine & mZqA;
    }

    final allQuiet =
        (all(quiet.map((q) => q.eq(0))) &
                ~tagFifo.popValid &
                ~casV &
                ~rowGoQ &
                ~mGoQ &
                ~rowV)
            .named('all_quiet');
    const uw = 16;
    final uCount = Logic(name: 'upd_count', width: uw);
    final uAcked = Logic(name: 'upd_acked');
    // Set when the PHY held its request past tUpdMax: the request is not
    // answered again until it falls.
    final phyIgnore = Logic(name: 'phyupd_ignore');
    final pw = sched.ctrlupdPeriod < 2
        ? 1
        : (sched.ctrlupdPeriod - 1).bitLength;
    final pCount = Logic(name: 'ctrlupd_timer', width: pw);
    final pPend = Logic(name: 'ctrlupd_pend');
    final errQ = Logic(name: 'err_q', width: Ddr3SchedErr.values.length);
    final errSet = Logic(name: 'err_set', width: Ddr3SchedErr.values.length);
    Const u(_Upd s) => Const(s.index, width: 3);
    Const e(Ddr3SchedErr x) => Const(1 << x.index, width: errQ.width);
    final uc = (uCount + 1).named('upd_count_inc');
    // Cycles since `dfi_phyupd_req` rose with no ack, also while the
    // request waits for maintenance.
    final rw2 = c.tPhyupdResp.bitLength;
    final phyWait = Logic(name: 'phyupd_wait', width: rw2);
    final phyFull = phyWait.eq(Const(c.tPhyupdResp, width: rw2));
    // No ack after tPhyupdResp cycles.
    final phyLate = (phyFull & ~isU(_Upd.phyAck)).named('phyupd_late');
    // A PHY update waits while a refresh is forced or a rank is in
    // maintenance, so a PHY that keeps asking cannot hold refresh off.
    final maintFree =
        (~refresh.refForce.or() &
                all([for (var r = 0; r < ranks; r++) isM(r, _Maint.idle)]))
            .named('maint_free');
    final updNext = Case(upd, [
      CaseItem(u(_Upd.idle), [
        uCount < 0,
        uAcked < 0,
        If.block([
          Iff(enable & phyupdReq & ~phyIgnore & maintFree, [
            upd < u(_Upd.phyQuiet),
          ]),
          ElseIf(enable & pPend, [upd < u(_Upd.ctrlQuiet)]),
        ]),
      ]),
      CaseItem(u(_Upd.ctrlQuiet), [
        If(allQuiet, then: [upd < u(_Upd.ctrlReq), uCount < 0]),
      ]),
      CaseItem(u(_Upd.ctrlReq), [
        uCount < uc,
        If(ctrlupdAck, then: [uAcked < 1]),
        If.block([
          Iff(uAcked & ~ctrlupdAck, [upd < u(_Upd.idle)]),
          ElseIf(~uAcked & ~ctrlupdAck & uCount.gte(sched.ctrlupdMin - 1), [
            upd < u(_Upd.idle),
          ]),
          ElseIf(uCount.gte(c.tUpdMax + sched.ctrlupdMin), [
            upd < u(_Upd.idle),
          ]),
        ]),
      ]),
      CaseItem(u(_Upd.phyQuiet), [
        uCount < uc,
        If(allQuiet, then: [upd < u(_Upd.phyAck), uCount < 0]),
      ]),
      CaseItem(u(_Upd.phyAck), [
        uCount < uc,
        If.block([
          Iff(~phyupdReq, [upd < u(_Upd.idle)]),
          ElseIf(uCount.gte(c.tUpdMax - 1), [upd < u(_Upd.idle)]),
        ]),
      ]),
    ]);
    errSet <=
        mux<Logic>(
              isU(_Upd.ctrlReq) & uCount.gte(c.tUpdMax + sched.ctrlupdMin),
              e(Ddr3SchedErr.ctrlupdAck),
              Const(0, width: errQ.width),
            ) |
            mux<Logic>(
              phyLate,
              e(Ddr3SchedErr.phyupdLate),
              Const(0, width: errQ.width),
            ) |
            mux<Logic>(
              any([
                for (var r = 0; r < ranks; r++)
                  isM(r, _Maint.waitRp) & any(ofRank(r).map((b) => b.isOpen)),
              ]),
              e(Ddr3SchedErr.maintOpen),
              Const(0, width: errQ.width),
            ) |
            mux<Logic>(
              isU(_Upd.phyAck) & uCount.gte(c.tUpdMax - 1) & phyupdReq,
              e(Ddr3SchedErr.phyupdAck),
              Const(0, width: errQ.width),
            ) |
            mux<Logic>(
              retDone & ~tagFifo.popValid,
              e(Ddr3SchedErr.readData),
              Const(0, width: errQ.width),
            );

    // Rank timer updates. A CAS loads the counters of the ranks one cycle
    // late, from the registered CAS, with each count less two. So a counter
    // and its flag hold every CAS but the one of the cycle before, and
    // `cas_rank_ok` holds that one.
    Logic le1(Logic v) => v.lte(1);
    Logic le2(Logic v) => v.lte(2);
    Logic less2(Logic v) => mux<Logic>(v.gt(2), v - 2, Const(0, width: kw));
    final kRrdLe1 = reg('k_rrd_le1', le1(kRrd));
    final kRrdLe2 = reg('k_rrd_le2', le2(kRrd));
    final kWrSameLe2 = reg('k_wr_same_le2', le2(kWrSame));
    final kWrOtherLe2 = reg('k_wr_other_le2', le2(kWrOther));
    final kRwLe2 = reg('k_rw_le2', le2(kRw));
    final kOtherN = (c.rankGap + ratio - 1) >> shift;
    final kOtherLe2 = Const(kOtherN <= 2 ? 1 : 0);
    final kWrSame2 = reg('k_wr_same_d2', less2(kWrSame));
    final kWrOther2 = reg('k_wr_other_d2', less2(kWrOther));
    final kRw2 = reg('k_rw_d2', less2(kRw));
    final kOther2 = Const(kOtherN > 2 ? kOtherN - 2 : 0, width: kw);
    final kQuiet2 = reg('k_quiet_d2', less2(kQuiet));
    final modeNext = mux<Logic>(mode, ~toRead, toWrite).named('mode_next');
    // The rank flags and their counters read their own kept copies of the
    // row pick and the CAS of last cycle. A flop that the DFI side also
    // loads pulls the flag logic across the chip. Each bank flag also has
    // its own gate and its own copies, so a gate has one load and sits by
    // its flag.
    Logic okc(Logic d, String n) =>
        Ddr3KeepFlop(clk, reset, d, name: 'keep_okc_$n').q;
    final rankNext = <Conditional>[];
    final gapRegs = <Logic>[];
    for (var r = 0; r < ranks; r++) {
      final rowRank = ranks > 1 ? rowIdx.getRange(bw) : Const(0);
      final actD = rowGo & rowIsAct & rankIs(rowRank, r);
      final actHere = okc(actD, 'act$r');
      final casHereD = casGo & rankIs(casRankP, r);
      // The gap counters read their own copies of the CAS, so no logic
      // of the counters is also logic of the flags.
      Logic okg(Logic d, String n) =>
          Ddr3KeepFlop(clk, reset, d, name: 'keep_okg_$n$r').q;
      final gSent = okg(casGo, 'cas_v');
      final gHere = okg(casGo & rankIs(casRankP, r), 'cas_here');
      final gOther = ranks > 1 ? gSent & ~gHere : Const(0);
      final gW = okg(mode, 'cas_w');
      // Gap counters: each loads one count, so a load is never below the
      // value it replaces. A CAS in a direction waits for its counters.
      final gaps = <(String, _GapLoad, Logic, Logic, Logic, bool)>[
        (
          'rd_wsame',
          (s, h, w) => h & w,
          gHere & gW,
          kWrSame2,
          kWrSameLe2,
          false,
        ),
        ('wr_rd', (s, h, w) => s & ~w, gSent & ~gW, kRw2, kRwLe2, true),
        if (ranks > 1) ...[
          (
            'rd_wother',
            (s, h, w) => s & ~h & w,
            gOther & gW,
            kWrOther2,
            kWrOtherLe2,
            false,
          ),
          (
            'rd_rother',
            (s, h, w) => s & ~h & ~w,
            gOther & ~gW,
            kOther2,
            kOtherLe2,
            false,
          ),
          (
            'wr_wother',
            (s, h, w) => s & ~h & w,
            gOther & gW,
            kOther2,
            kOtherLe2,
            true,
          ),
        ],
      ];
      final gapOk = <(_GapLoad, Logic, Logic, bool)>[];
      for (final (n, load, gLoad, k2, kLe2, wr) in gaps) {
        final g = ctr('gap_$n$r');
        gapRegs.add(g);
        final gNext = mux<Logic>(gLoad, k2, ddr3Dec(g));
        rankNext.add(g < gNext);
        // A flop of `g <= 1`, so the flags read no counter. With a load,
        // the next count is at most 1 when the load is at most 1. Else it
        // is at most 1 when the count is at most 2. No decrement is on the
        // path.
        final gLe1 = Ddr3KeepFlop(
          clk,
          reset,
          mux<Logic>(gLoad, le1(k2), le2(g)),
          init: 1,
          name: 'keep_gap_${n}_le1$r',
        ).q;
        gapOk.add((load, kLe2, gLe1, wr));
      }
      // Flops of `<= 1` for the ACT counters of next cycle, so the ACT
      // flags read no counter.
      Logic le1Flop(Logic d, String n) =>
          Ddr3KeepFlop(clk, reset, d, init: 1, name: 'keep_${n}_le1$r').q;
      final rrdLe1 = le1Flop(mux<Logic>(actHere, kRrdLe2, le2(rrd[r])), 'rrd');
      final faw2Le1 = le1Flop(
        mux<Logic>(actHere, le2(faw[r][1]), le2(faw[r][2])),
        'faw2',
      );
      final faw3Le1 = le1Flop(
        mux<Logic>(actHere, le2(faw[r][2]), le2(faw[r][3])),
        'faw3',
      );
      rankNext.addAll([
        rrd[r] < mux<Logic>(actHere, ddr3Dec(kRrd), ddr3Dec(rrd[r])),
        If(
          actHere,
          then: [
            faw[r][0] < ddr3Dec(kFaw),
            for (var j = 1; j < 4; j++) faw[r][j] < ddr3Dec(faw[r][j - 1]),
          ],
          orElse: [for (var j = 0; j < 4; j++) faw[r][j] < ddr3Dec(faw[r][j])],
        ),
        quiet[r] < mux<Logic>(casLast[r], kQuiet2, ddr3Dec(quiet[r])),
      ]);
      // A counter is 0 next cycle when it is at most 1 now and no command
      // loads it with more.
      for (var i = r * banks; i < (r + 1) * banks; i++) {
        final a = okc(actD, 'act_b$i');
        actOkD[i] <=
            mux<Logic>(a, kRrdLe1, rrdLe1) & mux<Logic>(a, faw2Le1, faw3Le1);
        final s = okc(casGo, 'cas_v_b$i');
        final h = ranks > 1 ? okc(casHereD, 'cas_here_b$i') : s;
        final w = okc(mode, 'cas_w_b$i');
        Logic rdOkNext = Const(1);
        Logic wrOkNext = Const(1);
        for (final (load, kLe2, gLe1, wr) in gapOk) {
          // The counter is 0 next cycle.
          final z = mux<Logic>(load(s, h, w), kLe2, gLe1);
          if (wr) {
            wrOkNext = wrOkNext & z;
          } else {
            rdOkNext = rdOkNext & z;
          }
        }
        rdOkD[i] <= rdOkNext;
        wrOkD[i] <= wrOkNext;
      }
      rankNext.addAll([
        mPreaQ[r] < mPrea[r],
        mRefQ[r] < mRef[r],
        mZqQ[r] < mZq[r],
      ]);
    }

    // The round robin masks keep the banks above the last grant.
    Logic above(List<Logic> oh) {
      final g = oh.rconcat().zeroExtend(nb + 1);
      return (~((g << 1) - 1)).getRange(0, nb);
    }

    final wcNext =
        wcount + enqWrQ.zeroExtend(wcw) - (tV[0] & tW[0]).zeroExtend(wcw);
    wHighD <= wcNext.gte(Const(sched.drainHigh, width: wcw));
    servedD <=
        mux<Logic>(mux<Logic>(mode, toRead, toWrite), Const(0), served | casGo);

    Sequential(clk, [
      If(
        reset,
        then: [
          mode < 0,
          modeSame < 1,
          served < 0,
          phyIgnore < 0,
          phyWait < 0,
          for (final g in lastG) g < 0,
          wcount < 0,
          wHigh < 0,
          enqWrQ < 0,
          rowPtr < Const(1, width: nb, fill: true),
          casPtr < Const(1, width: nb, fill: true),
          mGoLast < 0,
          rowGoQ < 0,
          mGoQ < 0,
          for (final g in rankGLast) g < 0,
          for (var r = 0; r < ranks; r++) ...[
            mPreaQ[r] < 0,
            mRefQ[r] < 0,
            mZqQ[r] < 0,
          ],
          rowV < 0,
          upd < 0,
          uCount < 0,
          uAcked < 0,
          pCount < 0,
          pPend < 0,
          errQ < 0,
          for (final g in gapRegs) g < 0,
          for (var r = 0; r < ranks; r++) ...[
            rrd[r] < 0,
            for (var j = 0; j < 4; j++) faw[r][j] < 0,
            quiet[r] < 0,
            mState[r] < 0,
            mCount[r] < 0,
            mZqBusy[r] < 0,
          ],
        ],
        orElse: [
          mode < modeNext,
          modeSame < ~(modeNext ^ mode),
          served < servedD,
          If.block([
            Iff(isU(_Upd.phyAck) & uCount.gte(c.tUpdMax - 1) & phyupdReq, [
              phyIgnore < 1,
            ]),
            ElseIf(~phyupdReq, [phyIgnore < 0]),
          ]),
          If(
            ~phyupdReq | phyIgnore | isU(_Upd.phyAck),
            then: [phyWait < 0],
            orElse: [
              If(~phyFull, then: [phyWait < phyWait + 1]),
            ],
          ),
          for (var i = 0; i < nb; i++)
            lastG[i] < actGrant[i] | preGrant[i] | casGrant[i],
          wcount < wcNext,
          enqWrQ < enqWr,
          wHigh < wHighD | wrFlush,
          // The masks follow the grants one cycle late, which only shifts
          // the rotation.
          rowGoQ < rowGo,
          rowIsActQ < rowIsAct,
          rowIdxQ < rowIdx,
          rowRowQ < selRow,
          mGoQ < mGo,
          mRankQ < mRank,
          mPreaA < mIsPrea,
          mRefA < mIsRef,
          mZqA < mIsZq,
          for (var i = 0; i < nb; i++) ...[
            rowOhQ[i] < rowOh[i],
            casOhQ[i] < casOhP[i],
          ],
          If(rowGoQ, then: [rowPtr < above(rowOhQ)]),
          If(casGoQ, then: [casPtr < above(casOhQ)]),
          mGoLast < mGoQ,
          for (var r = 0; r < ranks; r++)
            rankGLast[r] <
                any([
                  for (var i = r * banks; i < (r + 1) * banks; i++)
                    actGrant[i] | preGrant[i],
                ]),
          ...rankNext,
          ...mNext,
          updNext,
          if (sched.ctrlupdPeriod > 0) ...[
            If(
              enable,
              then: [
                pCount <
                    mux<Logic>(
                      pCount.eq(Const(sched.ctrlupdPeriod - 1, width: pw)),
                      Const(0, width: pw),
                      pCount + 1,
                    ),
              ],
            ),
            If.block([
              Iff(isU(_Upd.ctrlReq), [pPend < 0]),
              ElseIf(
                enable & pCount.eq(Const(sched.ctrlupdPeriod - 1, width: pw)),
                [pPend < 1],
              ),
            ]),
          ],
          errQ < errQ | errSet,
          rowV < mGoQ | rowGoQ,
          rowRas < mux<Logic>(mGoQ, mRas, Const(0)),
          rowCasN < mux<Logic>(mGoQ, mCasN, Const(1)),
          rowWe < mux<Logic>(mGoQ, mWe, rowIsActQ),
          rowCs < mux<Logic>(mGoQ, csOf(mRankQBits), csOf(rowRankQ)),
          rowBank < mux<Logic>(mGoQ, Const(0, width: bw), bankOf),
          rowAddr <
              mux<Logic>(
                mGoQ,
                mAddr,
                mux<Logic>(
                  rowIsActQ,
                  rowRowQ.zeroExtend(aw),
                  Const(0, width: aw),
                ),
              ),
          casBankQ < casIdxP.getRange(0, bw),
          casColQ < casColP,
        ],
      ),
    ]);

    // Column address pins: A0-A9, A11, A13 carry the column, A12 high asks
    // for BL8 when MR0 allows on-the-fly bursts.
    final col = [Const(0, width: 3), casColQ].rconcat();
    final casAddr = [
      for (var i = 0; i < aw; i++)
        if (i < 10)
          col[i]
        else if (i == 11 && c.colWidth > 10)
          col[10]
        else if (i == 13 && c.colWidth > 11)
          col[11]
        else if (i == 12)
          Const(1)
        else
          Const(0),
    ].rconcat();

    // Command phases.
    final allCs = Const((1 << ranks) - 1, width: ranks);
    final csPh = <Logic>[];
    final rasPh = <Logic>[];
    final casPh = <Logic>[];
    final wePh = <Logic>[];
    final bankPh = <Logic>[];
    final addrPh = <Logic>[];
    for (var p = 0; p < ratio; p++) {
      if (p == 0) {
        csPh.add(mux<Logic>(rowV, rowCs, allCs));
        rasPh.add(mux<Logic>(rowV, rowRas, Const(1)));
        casPh.add(mux<Logic>(rowV, rowCasN, Const(1)));
        wePh.add(mux<Logic>(rowV, rowWe, Const(1)));
        bankPh.add(rowBank);
        addrPh.add(rowAddr);
      } else if (p == pc) {
        csPh.add(mux<Logic>(casV, csOf(casRankQ), allCs));
        rasPh.add(Const(1));
        casPh.add(mux<Logic>(casV, Const(0), Const(1)));
        wePh.add(mux<Logic>(casV, ~casW, Const(1)));
        bankPh.add(casBankQ);
        addrPh.add(casAddr);
      } else {
        csPh.add(allCs);
        rasPh.add(Const(1));
        casPh.add(Const(1));
        wePh.add(Const(1));
        bankPh.add(Const(0, width: bw));
        addrPh.add(Const(0, width: aw));
      }
    }
    addOutput('cs_n', width: ranks * ratio) <= csPh.rconcat();
    addOutput('ras_n', width: ratio) <= rasPh.rconcat();
    addOutput('cas_n', width: ratio) <= casPh.rconcat();
    addOutput('we_n', width: ratio) <= wePh.rconcat();
    addOutput('bank', width: bw * ratio) <= bankPh.rconcat();
    addOutput('address', width: aw * ratio) <= addrPh.rconcat();

    // Write data. A WR on phase pc of cycle n starts its data at slot
    // pc + CWL + tphyWrlat - wrdataLead of that cycle.
    final dW =
        (cwl.zeroExtend(8) + Const(pc + c.tphyWrlat - c.wrdataLead, width: 8))
            .named('wr_delay');
    final dcW = (dW >>> shift).named('wr_delay_cycles');
    final dpW = reg('wr_delay_phase', dW.getRange(0, shift));
    final wqLen = (pc + Ddr3TimerField.cwl.maxValue + c.tphyWrlat) >> shift;
    final wqV = [for (var k = 0; k < wqLen; k++) Logic(name: 'wq_v$k')];
    final wqT = [
      for (var k = 0; k < wqLen; k++) Logic(name: 'wq_t$k', width: tagWidth),
    ];
    wqV[0] <= casV & casW;
    wqT[0] <= casTagQ;
    // The fetch valid and tag are flops: their next value is the queue
    // entry one stage before, or the CAS picked now when the fetch is in
    // the cycle of the CAS. The select gates the flop side, so the pick
    // gets no extra level.
    final fetchNow = reg('wr_fetch_now', dcW.eq(1));
    final fetchSel = reg('wr_fetch_sel', ddr3Dec(dcW - 1));
    final fetchV = Logic(name: 'wr_fetch_v');
    final fetchT = Logic(name: 'wr_fetch_t', width: tagWidth);
    final nowW = (fetchNow & casWP).named('wr_fetch_now_w');
    Sequential(clk, [
      If(
        reset,
        then: [fetchV < 0],
        orElse: [
          fetchV < (casGo & nowW) | (ddr3Pick(wqV, fetchSel) & ~fetchNow),
        ],
      ),
      fetchT < mux<Logic>(fetchNow, casTagP, ddr3Pick(wqT, fetchSel)),
    ]);
    addOutput('wr_fetch_tag', width: tagWidth) <= fetchT;
    addOutput('wr_free') <= fetchV;
    addOutput('wr_free_tag', width: tagWidth) <= fetchT;
    final d1 = Logic(name: 'wr_d1', width: burstBits);
    final m1 = Logic(name: 'wr_m1', width: maskBits);
    final v1 = Logic(name: 'wr_v1');
    final d2 = Logic(name: 'wr_d2', width: burstBits);
    final m2 = Logic(name: 'wr_m2', width: maskBits);
    final v2 = Logic(name: 'wr_v2');
    // Data and mask regs start at 0 so the DFI never sees X.
    Sequential(clk, [
      for (var k = 1; k < wqLen; k++) ...[
        wqV[k] < mux<Logic>(reset, Const(0), wqV[k - 1]),
        wqT[k] < wqT[k - 1],
      ],
      If(
        reset,
        then: [v1 < 0, v2 < 0, d1 < 0, m1 < 0, d2 < 0, m2 < 0],
        orElse: [
          v1 < fetchV,
          v2 < v1,
          If(fetchV, then: [d1 < wrData, m1 < wrMask]),
          d2 < d1,
          m2 < m1,
        ],
      ),
    ]);

    final pairBits = 2 * d;
    final pairMask = 2 * c.lanes;
    List<Logic> pairs(Logic v, int w) => [
      for (var k = 0; k < 4; k++) v.getRange(k * w, (k + 1) * w),
    ];
    final d1p = pairs(d1, pairBits);
    final d2p = pairs(d2, pairBits);
    final m1p = pairs(m1, pairMask);
    final m2p = pairs(m2, pairMask);
    final dataPh = <Logic>[];
    final maskPh = <Logic>[];
    final sw = shift + 1;
    final dpx = dpW.zeroExtend(sw);
    for (var p = 0; p < ratio; p++) {
      final pk = Const(p, width: sw);
      final kStart = (pk - dpx).getRange(0, 2);
      final inStart = v1 & dpx.lte(pk) & (pk - dpx).lt(4);
      final kSpill = (pk + Const(ratio, width: sw) - dpx).getRange(0, 2);
      final inSpill =
          v2 & (Const(p + ratio, width: sw + 1) - dpW.zeroExtend(sw + 1)).lt(4);
      dataPh.add(
        harborBitMux(
          inStart,
          ddr3Pick(d1p, kStart),
          harborBitMux(
            inSpill,
            ddr3Pick(d2p, kSpill),
            Const(0, width: pairBits),
          ),
        ),
      );
      maskPh.add(
        harborBitMux(
          inStart,
          ddr3Pick(m1p, kStart),
          harborBitMux(
            inSpill,
            ddr3Pick(m2p, kSpill),
            Const(0, width: pairMask),
          ),
        ),
      );
    }
    // The enables from flops: the same terms one cycle early, from the D
    // of `wr_v1`, `wr_v2` and `wr_delay_phase`.
    final dpN = dW.getRange(0, shift);
    final dpNx = dpN.zeroExtend(sw);
    final enQ = Logic(name: 'wr_en_q', width: ratio);
    final enN = [
      for (var p = 0; p < ratio; p++)
        (fetchV &
                dpNx.lte(Const(p, width: sw)) &
                (Const(p, width: sw) - dpNx).lt(4)) |
            (v1 &
                (Const(p + ratio, width: sw + 1) - dpN.zeroExtend(sw + 1)).lt(
                  4,
                )),
    ].rconcat();
    Sequential(clk, [
      If(reset, then: [enQ < 0], orElse: [enQ < enN]),
    ]);
    addOutput('wrdata_en', width: ratio) <= enQ;
    addOutput('wrdata', width: pairBits * ratio) <= dataPh.rconcat();
    addOutput('wrdata_mask', width: pairMask * ratio) <= maskPh.rconcat();

    // Read enables: from slot pc + CL of the RD cycle, four slots.
    final dR = (cl.zeroExtend(8) + Const(pc, width: 8)).named('rd_delay');
    final dcR = (dR >>> shift).named('rd_delay_cycles');
    final dpR = reg('rd_delay_phase', dR.getRange(0, shift));
    final dcR0 = reg('rd_start_sel', dcR);
    final dcR1 = reg('rd_spill_sel', dcR + 1);
    final rqLen = ((pc + Ddr3TimerField.cl.maxValue) >> shift) + 2;
    final rqV = [for (var k = 0; k < rqLen; k++) Logic(name: 'rq_v$k')];
    final rqR = [
      for (var k = 0; k < rqLen; k++) Logic(name: 'rq_r$k', width: rw),
    ];
    rqV[0] <= casV & ~casW;
    rqR[0] <= casRankQ;
    Sequential(clk, [
      for (var k = 1; k < rqLen; k++) ...[
        rqV[k] < mux<Logic>(reset, Const(0), rqV[k - 1]),
        rqR[k] < rqR[k - 1],
      ],
    ]);
    final rs = ddr3Pick(rqV, dcR0);
    final rsR = ddr3Pick(rqR, dcR0);
    final rp = ddr3Pick(rqV, dcR1);
    final rpR = ddr3Pick(rqR, dcR1);
    final renPh = <Logic>[];
    final rcsPh = <Logic>[];
    final dprx = dpR.zeroExtend(sw);
    for (var p = 0; p < ratio; p++) {
      final pk = Const(p, width: sw);
      final inStart = rs & dprx.lte(pk) & (pk - dprx).lt(4);
      final inSpill =
          rp & (Const(p + ratio, width: sw + 1) - dpR.zeroExtend(sw + 1)).lt(4);
      renPh.add(inStart | inSpill);
      rcsPh.add(
        mux<Logic>(inStart, rsR, mux<Logic>(inSpill, rpR, Const(0, width: rw))),
      );
    }
    addOutput('rddata_en', width: ratio) <= renPh.rconcat();
    addOutput('rddata_cs', width: rw * ratio) <= rcsPh.rconcat();

    // ODT: high for slots WR + 1 to WR + 6 of the target rank.
    final odtPh = List.generate(ratio, (_) => <Logic>[]);
    final kOdt = (6 + pc) ~/ ratio;
    for (var r = 0; r < ranks; r++) {
      final ow = [for (var k = 0; k <= kOdt; k++) Logic(name: 'odt_w${r}_$k')];
      ow[0] <=
          casV &
              casW &
              (ranks > 1 ? casRankQ.eq(Const(r, width: 1)) : Const(1));
      Sequential(clk, [
        for (var k = 1; k <= kOdt; k++)
          ow[k] < mux<Logic>(reset, Const(0), ow[k - 1]),
      ]);
      for (var p = 0; p < ratio; p++) {
        final hits = <Logic>[];
        for (var k = 0; k <= kOdt; k++) {
          final dist = k * ratio + p - pc;
          if (dist >= 1 && dist <= 6) hits.add(ow[k]);
        }
        odtPh[p].add(
          sched.odt && hits.isNotEmpty ? any(hits) & enable : Const(0),
        );
      }
    }
    addOutput('odt', width: ranks * ratio) <=
        [for (final ph in odtPh) ph.rconcat()].rconcat();

    // Read data: two beats per valid slot, four slots per burst. At most one
    // burst ends in a cycle. Bursts go in turn to two banks of four beat
    // registers, so the beats of the next burst never write the burst that
    // ended. A beat register takes the slot of its position, one pick for
    // both banks. `rd_ret_data` is the bank of the last burst that ended,
    // and holds it in the cycle of `rd_ret_valid`.
    final bank = [
      for (var b = 0; b < 2; b++)
        [
          for (var k = 0; k < 4; k++)
            Logic(name: 'rd_b${b}_$k', width: pairBits),
        ],
    ];
    final gPos = Logic(name: 'rd_gpos', width: 2);
    final gBank = Logic(name: 'rd_gbank');
    // The position of slot p is the start position plus the valid slots
    // before it, from one sum, so no slot waits for the one before.
    Logic posAt(int p) => [
      gPos,
      for (var q = 0; q < p; q++) rddataValid[q].zeroExtend(2),
    ].reduce((a, b) => a + b);
    Logic ended = Const(0);
    final at = [for (var k = 0; k < 4; k++) <Logic>[]];
    final atBank = [for (var k = 0; k < 4; k++) <Logic>[]];
    for (var p = 0; p < ratio; p++) {
      final vp = rddataValid[p];
      final pos = posAt(p).named('rd_pos$p');
      for (var k = 0; k < 4; k++) {
        at[k].add(vp & pos.eq(k));
        atBank[k].add(ended);
      }
      ended = ended | (vp & pos.eq(3)).named('rd_end$p');
    }
    final pos = posAt(ratio);
    // At 1:4 a burst ends when the sum of the position and the valid slots
    // passes 3, which is its third bit.
    final done = ratio == 4
        ? [
            gPos.zeroExtend(3),
            for (var q = 0; q < ratio; q++) rddataValid[q].zeroExtend(3),
          ].reduce((a, b) => a + b)[2].named('rd_done')
        : ended;
    retDone <= done;
    final slots = [
      for (var p = 0; p < ratio; p++)
        rddata.getRange(p * pairBits, (p + 1) * pairBits),
    ];
    // A mux tree on the slot number is one LUT6 for each bit at ratio 4.
    final slw = _w(ratio);
    Logic pickSlot(Logic idx, int lo, int n, int bit) => n == 1
        ? slots[lo]
        : mux<Logic>(
            idx[bit],
            pickSlot(idx, lo + n ~/ 2, n - n ~/ 2, bit - 1),
            pickSlot(idx, lo, n ~/ 2, bit - 1),
          );
    final beatWr = <Conditional>[];
    for (var k = 0; k < 4; k++) {
      final any = at[k].reduce((a, b) => a | b);
      final slot = ddr3AndOr(at[k], [
        for (var p = 0; p < ratio; p++) Const(p, width: slw),
      ]);
      final x = pickSlot(slot, 0, ratio, slw - 1);
      // The beat goes to the other bank when a burst ended before its slot.
      final other = ddr3AndOr(at[k], atBank[k]);
      beatWr.addAll([
        If(any & ~(gBank ^ other), then: [bank[0][k] < x]),
        If(any & (gBank ^ other), then: [bank[1][k] < x]),
      ]);
    }
    final retV = Logic(name: 'ret_v');
    final retBank = Logic(name: 'ret_bank');
    final retT = Logic(name: 'ret_t', width: tagWidth);
    Sequential(clk, [
      If(
        reset,
        then: [gPos < 0, gBank < 0, retV < 0],
        orElse: [gPos < pos, gBank < gBank ^ done, retV < done],
      ),
      ...beatWr,
      If(done, then: [retBank < gBank, retT < tagFifo.popData]),
    ]);
    addOutput('rd_ret_valid') <= retV;
    addOutput('rd_ret_next') <= done;
    addOutput('rd_ret_next_tag', width: tagWidth) <= tagFifo.popData;
    addOutput('rd_ret_tag', width: tagWidth) <= retT;
    addOutput('rd_ret_data', width: burstBits) <=
        harborBitMux(retBank, bank[1].rconcat(), bank[0].rconcat());

    // Pulses for the bring-up read check.
    if (events) {
      addOutput('ev_ref') <= refDone.rconcat().or();
      addOutput('ev_zq') <= zqDone.rconcat().or();
      addOutput('ev_prea') <= (mGoQ & mPreaA).named('ev_prea_pulse');
      addOutput('ev_upd') <=
          (allQuiet & (isU(_Upd.ctrlQuiet) | isU(_Upd.phyQuiet))).named(
            'ev_upd_pulse',
          );
    }
    addOutput('ctrlupd_req') <= isU(_Upd.ctrlReq);
    addOutput('phyupd_ack') <= isU(_Upd.phyAck);
    addOutput('refresh_debt', width: ranks * Ddr3Refresh.debtWidth) <=
        refresh.debt;
    addOutput('err', width: errQ.width) <= errQ;
    final qw = (nb * (sched.queueDepth + 1)).bitLength;
    addOutput('queue_count', width: qw) <=
        bm.map((b) => b.count.zeroExtend(qw)).reduce((a, b) => a + b);
    addOutput('mode_write') <= mode;
    addOutput('urgent') <= any(urg);
  }

  /// Round robin pick of [req] from the banks in [mask] up. Gives whether
  /// any is picked, its index and its one-hot.
  static (Logic, Logic, List<Logic>) _rr(List<Logic> req, Logic mask) {
    final n = req.length;
    final w = n <= 2 ? 1 : (n - 1).bitLength;
    final upper = [for (var i = 0; i < n; i++) req[i] & mask[i]];
    final anyUp = upper.reduce((a, b) => a | b);
    // The lowest request comes from a carry chain. Prefix ORs share their
    // terms in synthesis and give a long chain of LUTs.
    final ohUp = ddr3Lowest(upper);
    final ohAll = ddr3Lowest(req);
    final oh = [
      for (var i = 0; i < n; i++) mux<Logic>(anyUp, ohUp[i], ohAll[i]),
    ];
    final idx = ddr3AndOr(oh, [for (var i = 0; i < n; i++) Const(i, width: w)]);
    return (req.reduce((a, b) => a | b), idx, oh);
  }
}
