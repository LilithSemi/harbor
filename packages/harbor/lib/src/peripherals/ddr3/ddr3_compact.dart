/// DDR3 compact core: memory waists to DFI commands, one burst at a time.
library;

import 'dart:math';

import 'package:rohd/rohd.dart';

import '../../bus/port/memory_waist.dart';
import '../../bus/port/reg_fifo.dart' show harborBitMux;
import 'ddr3_bank_machine.dart';
import 'ddr3_dfi.dart';
import 'ddr3_front.dart' show Ddr3AddressMap, ddr3CheckWrap;
import 'ddr3_refresh.dart';
import 'ddr3_scheduler.dart' show Ddr3SchedConfig, Ddr3SchedErr;
import 'ddr3_timers.dart';
import 'ddr3_train.dart' show Ddr3TrainRam;

/// The request path of a DDR3 controller.
enum HarborDdr3Scheduler {
  /// [Ddr3Front] and [Ddr3Scheduler]: bank queues, reorder across IDs, read
  /// reorder slots.
  full,

  /// [Ddr3Compact]: one burst at a time in request order, open page, for
  /// small parts.
  compact,
}

int _w(int n) => n <= 2 ? 1 : (n - 1).bitLength;

int _log2(int n) => n.bitLength - 1;

enum _St { idle, pre, act, cas, maint }

enum _Upd { idle, ctrlQuiet, ctrlReq, phyQuiet, phyAck }

/// Takes the place of [Ddr3Front] and [Ddr3Scheduler] in a small build.
///
/// The waists take turns. One request runs at a time, and its bursts go to
/// the DRAM one at a time in address order. A read burst lands in one burst
/// register, and the beats of the request read it. A later read of the same
/// burst reads the register and sends no command. A write burst to the DRAM
/// clears the register. Write beats fill one burst register with DM set on
/// the bytes no beat wrote, and the burst goes to the DRAM when the request
/// leaves it. WRESP goes out when the WR of the last burst and its data are
/// out. Waists 1 and up only read, and answer a write with WRESP_ERR. A
/// burst at or above `geo_size_mb` gives RDATA_ERR or WRESP_ERR and an
/// `addr_err` pulse, and sends no command.
///
/// Each bank keeps its row open until a request needs another row of the
/// bank, or a refresh closes the rank. One counter for each command kind
/// holds off the next ACT, PRE, RD and WR. Each takes the largest wait of
/// every earlier command, over all banks, so the waits are never shorter
/// than JESD79-3 asks. A PRE waits at least tRC - tRP after the last ACT,
/// and an ACT waits at least tFAW / 4 after the last ACT.
///
/// The DFI timing is that of [Ddr3Scheduler]: row commands on phase 0, RD
/// and WR on phase `ratio / 2`, the same write data, read enable and ODT
/// slots, and the same refresh, ZQCS and update rules. The outputs have the
/// names of the [Ddr3Scheduler] outputs. `queue_count` is high while a burst
/// is at the DRAM, and `urgent` is always low.
class Ddr3Compact extends Module {
  final Ddr3DfiConfig dfi;
  final Ddr3SchedConfig sched;
  final HarborMemoryWaistConfig waistConfig;
  final int waists;

  /// Phase of the RD and WR commands.
  int get casPhase => dfi.ratio ~/ 2;

  Logic get refreshDebt => output('refresh_debt');
  Logic get err => output('err');
  Logic get queueCount => output('queue_count');
  Logic get addrErr => output('addr_err');

  Ddr3Compact(
    Logic clk,
    Logic reset, {
    required Logic enable,
    required Ddr3Timers timers,
    required List<HarborMemoryWaist> waist,
    Logic? geoSizeMb,
    required Logic rddata,
    required Logic rddataValid,
    required Logic ctrlupdAck,
    required Logic phyupdReq,
    required this.dfi,
    this.sched = const Ddr3SchedConfig(),
    bool events = false,
    super.name = 'ddr3_compact',
  }) : waistConfig = waist.first.config,
       waists = waist.length,
       super(
         definitionName: ddr3DefinitionName(
           'Ddr3Compact',
           '${dfi.tag}_${sched.tag}_a${waist.first.config.addressWidth}'
               '_d${waist.first.config.dataWidth}'
               '_i${waist.first.config.idWidth}_w${waist.length}'
               '${events ? '_ev' : ''}',
         ),
       ) {
    dfi.validate();
    sched.validate();
    final c = dfi;
    final zqPeriod =
        sched.zqPeriod ??
        (throw ArgumentError.value(null, 'zqPeriod', 'not resolved'));
    final ratio = c.ratio;
    final shift = c.ratioShift;
    final ranks = c.ranks;
    final banks = c.banks;
    final nb = ranks * banks;
    final rkw = c.rankWidth;
    final bw = c.bankWidth;
    final aw = c.addressWidth;
    final colW = c.colWidth - 3;
    final rowW = c.rowWidth;
    final d = c.dataWidth;
    final pc = casPhase;
    const kw = 12;

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    enable = addInput('enable', enable);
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
    Logic g(Ddr3GeomField f) =>
        addInput(f.portName, timers.geo(f), width: f.width);
    final gCol = g(Ddr3GeomField.colWidth);
    final gRow = g(Ddr3GeomField.rowWidth);
    final gRanks = g(Ddr3GeomField.ranks);
    final gSize = geoSizeMb == null
        ? g(Ddr3GeomField.sizeMb)
        : addInput(
            Ddr3GeomField.sizeMb.portName,
            geoSizeMb,
            width: Ddr3GeomField.sizeMb.width,
          );
    rddata = addInput('rddata', rddata, width: 2 * d * ratio);
    rddataValid = addInput('rddata_valid', rddataValid, width: ratio);
    ctrlupdAck = addInput('ctrlupd_ack', ctrlupdAck);
    phyupdReq = addInput('phyupd_req', phyupdReq);
    final rankEn = [
      for (var r = 0; r < ranks; r++) gRanks.gt(Const(r, width: gRanks.width)),
    ].rconcat();
    final ws = [
      for (var k = 0; k < waists; k++)
        HarborMemoryWaist(waistConfig)..connectIO(
          this,
          waist[k],
          inputTags: {PairDirection.fromProvider},
          outputTags: {PairDirection.fromConsumer},
          uniquify: (n) => 'w${k}_$n',
        ),
    ];
    for (var k = 0; k < waists; k++) {
      ddr3CheckWrap(clk, reset, ws[k], k);
    }

    // Waits in controller cycles less one, from tCK counts. A count of 0
    // still waits one cycle.
    const xw = 16;
    Logic x(Logic v) => v.zeroExtend(xw);
    Logic cx(int v) => Const(v, width: xw);
    Logic m1(Logic slots) =>
        ddr3Dec((slots + cx(ratio - 1)) >>> shift).getRange(0, kw);
    final kRp = m1(x(tRp));
    final kRc = m1(x(tRc));
    // PRE after the last ACT: tRAS, and tRC less the tRP that follows.
    final rcLeft = mux<Logic>(
      kRc.gt(kRp),
      kRc - kRp - Const(1, width: kw),
      Const(0, width: kw),
    );
    final wrRdPhy = mux<Logic>(
      (x(cwl) + cx(6 + c.wrRdGap)).gt(x(cl)),
      x(cwl) + cx(6 + c.wrRdGap) - x(cl),
      cx(0),
    );
    final wrRdJedec = x(cwl) + cx(4) + x(tWtr);
    final rdLat = x(cl);
    final wrLat = x(cwl) + cx(c.tphyWrlat);
    // CAS to CAS of one direction: tCCD, and the rank gap with two ranks.
    final ccd = max(
      (4 + ratio - 1) >> shift,
      ranks > 1 ? (c.rankGap + ratio - 1) >> shift : 0,
    );
    final waits = {
      'k_rcd': m1(mux<Logic>(x(tRcd).gt(cx(pc)), x(tRcd) - cx(pc), cx(0))),
      'k_rp': kRp,
      'k_pre': ddr3Max(m1(x(tRas)), rcLeft),
      // ACT after the last ACT: tRRD, and a quarter of tFAW so that four
      // ACT span at least tFAW.
      'k_act': ddr3Max(m1(x(tRrd)), m1(x(tFaw)) >>> 2),
      'k_rtp': m1(x(tRtp) + cx(pc)),
      'k_wr_pre': m1(x(cwl) + cx(4 + pc) + x(tWr)),
      'k_rfc': m1(x(tRfc)),
      'k_zqcs': m1(x(tZqCs)),
      'k_rw': m1(x(cl) + cx(7 + c.rdWrGap) - x(cwl)),
      'k_wr_rd': m1(mux<Logic>(wrRdPhy.gt(wrRdJedec), wrRdPhy, wrRdJedec)),
      'k_ccd': Const(ccd - 1, width: kw),
      'k_quiet':
          m1(mux<Logic>(rdLat.gt(wrLat), rdLat, wrLat) + cx(pc + 4)) +
          Const(1, width: kw),
    };
    // With fixed timers the waits are known now, and the counters take only
    // the bits they need.
    final cw = timers.fixed
        ? waits.values.map((v) => v.value.toInt().bitLength).reduce(max)
        : kw;
    final k = <String, Logic>{};
    for (final MapEntry(:key, :value) in waits.entries) {
      final q = k[key] = Logic(name: key, width: cw);
      Sequential(clk, [q < value.getRange(0, cw)]);
    }

    // Request state.
    final wc = waistConfig;
    final waw = wc.addressWidth;
    final wBits = wc.dataWidth;
    final wBytes = wBits ~/ 8;
    final lw = _log2(wBytes);
    final am = Ddr3AddressMap(c);
    if (wBytes > am.burstBytes) {
      throw ArgumentError('waist data is wider than one burst');
    }
    final lb = am.byteBits;
    final ba = am.burstAddrBits;
    final words = am.burstBytes ~/ wBytes;
    final mw = _w(words);
    final ax = max(waw, lb + ba + 1);
    final pw = _w(waists);

    final busy = Logic(name: 'busy');
    final isWr = Logic(name: 'is_write');
    final sel = Logic(name: 'sel', width: pw);
    final ptr = Logic(name: 'arb_ptr', width: pw);
    final id = Logic(name: 'id', width: wc.idWidth);
    final cur = Logic(name: 'cur', width: waw);
    final left = Logic(name: 'left', width: 8);
    final size = Logic(name: 'size', width: 3);
    final burst = Logic(name: 'burst', width: 2);
    // A WRAP has at most 16 beats, so its mask has the low bits only.
    final wmw = min(waw, lw + 4);
    final wmask = Logic(name: 'wrap_mask', width: wmw);
    final errAcc = Logic(name: 'err_acc');
    final respV = Logic(name: 'resp_v');

    final selOh = waists == 1 ? [Const(1)] : ddr3Decode(sel, waists);
    final grant = [
      for (var k = 0; k < waists; k++)
        ~busy & (waists == 1 ? Const(1) : ptr.eq(Const(k, width: pw))),
    ];
    for (var k = 0; k < waists; k++) {
      ws[k].reqReady <= grant[k];
    }
    final reqFires = [
      for (var k = 0; k < waists; k++) grant[k] & ws[k].reqValid,
    ];
    final reqFire = reqFires.reduce((a, b) => a | b).named('req_fire');
    Logic req(Logic Function(HarborMemoryWaist w) f) =>
        ddr3AndOr(grant, [for (final w in ws) f(w)]);

    // Size in bursts, registered.
    final lmw = max(ax - lb, 16 + 20 - lb) + 1;
    final limit = Logic(name: 'size_bursts', width: lmw);
    Sequential(clk, [limit < (gSize.zeroExtend(lmw) << (20 - lb))]);

    final curX = cur.zeroExtend(ax);
    final bAddr = (curX >>> lb).named('baddr');
    final bad = bAddr
        .zeroExtend(max(ax, lmw))
        .gte(limit.zeroExtend(max(ax, lmw)))
        .named('bad');
    final wi = words == 1
        ? Const(0, width: mw)
        : (cur >>> lw).getRange(0, mw).named('wi');
    final bytes = (Const(1, width: 8) << size).zeroExtend(waw);
    final fixed = burst.eq(0);
    final wrap = burst.eq(2);
    // A WRAP address is aligned to its beat, so one sum serves both kinds.
    final sum = ((cur & ~(bytes - 1)) + bytes).named('next_sum');
    final wm = wmask.zeroExtend(waw);
    final next = mux<Logic>(
      fixed,
      cur,
      mux<Logic>(wrap, (cur & ~wm) | (sum & wm), sum),
    ).named('next');
    final lastBeat = left.eq(0).named('last_beat');
    final crosses = ((next.zeroExtend(ax) >>> lb).neq(bAddr)).named('crosses');
    final reqSize = req((w) => w.reqSize);
    final reqWrap =
        ((req((w) => w.reqLen).getRange(0, 4).zeroExtend(wmw + 4) << reqSize) |
                ((Const(1, width: wmw + 4) << reqSize) - 1))
            .getRange(0, wmw);

    // The burst at the DRAM: decode of the burst address with the run time
    // geometry, as in [Ddr3Front].
    final pAddr = bAddr.getRange(0, ba);
    final cMax = colW;
    final gMax = Ddr3Geometry.fromConfigDfi(c);
    final (cLo, _) = Ddr3GeomField.colWidth.range(gMax);
    final (rLo, _) = Ddr3GeomField.rowWidth.range(gMax);
    final padded = pAddr.zeroExtend(ba + cMax + rowW + 2);
    final colLegs = <Logic>[];
    final colSel = <Logic>[];
    final rowLegs = <Logic>[];
    for (var cw = cLo; cw <= c.colWidth; cw++) {
      final cb = cw - 3;
      colSel.add(gCol.eq(Const(cw, width: gCol.width)));
      colLegs.add(padded.getRange(bw, bw + cb).zeroExtend(cMax));
      rowLegs.add(padded.getRange(bw + cb, bw + cb + rowW));
    }
    final rowSel = <Logic>[];
    final rowMasks = <Logic>[];
    for (var rw = rLo; rw <= rowW; rw++) {
      rowSel.add(gRow.eq(Const(rw, width: gRow.width)));
      rowMasks.add(Const((1 << rw) - 1, width: rowW));
    }
    final dCol = ddr3AndOr(colSel, colLegs).named('dec_col');
    final dRow = (ddr3AndOr(colSel, rowLegs) & ddr3AndOr(rowSel, rowMasks))
        .named('dec_row');
    Logic dRank = Const(0, width: rkw);
    if (ranks > 1) {
      final legs = <Logic>[];
      for (var ci = 0; ci < colSel.length; ci++) {
        for (var ri = 0; ri < rowSel.length; ri++) {
          final bit = bw + (cLo + ci - 3) + (rLo + ri);
          legs.add(colSel[ci] & rowSel[ri] & padded[bit]);
        }
      }
      dRank = (legs.reduce((a, b) => a | b) & gRanks.gt(1)).named('dec_rank');
    }

    final jV = Logic(name: 'job_v');
    final jW = Logic(name: 'job_w');
    final jSent = Logic(name: 'job_sent');
    final jAddr = Logic(name: 'job_addr', width: ba);
    final jRank = Logic(name: 'job_rank', width: rkw);
    final jBank = Logic(name: 'job_bank', width: bw);
    final jRow = Logic(name: 'job_row', width: rowW);
    final jCol = Logic(name: 'job_col', width: colW);
    final iw = _w(nb);
    final jIdx = ranks > 1
        ? [jBank, jRank].rconcat().named('job_idx')
        : jBank.zeroExtend(iw).named('job_idx');

    // Read burst register: the gather registers of the read data.
    final pairBits = 2 * d;
    final rb = [
      for (var k = 0; k < 4; k++) Logic(name: 'rd_b$k', width: pairBits),
    ];
    final rbV = Logic(name: 'rd_buf_v');
    final rbAddr = Logic(name: 'rd_buf_addr', width: ba);
    final rbData = rb.rconcat();
    final hit = (rbV & rbAddr.eq(pAddr)).named('rd_hit');
    final rdBeat = (busy & ~isWr & (bad | hit)).named('rd_beat');
    final rdMiss = (busy & ~isWr & ~bad & ~hit & ~jV).named('rd_miss');
    final rbWords = [
      for (var j = 0; j < words; j++)
        rbData.getRange(j * wBits, (j + 1) * wBits),
    ];
    final beatData = words == 1 ? rbWords[0] : ddr3Pick(rbWords, wi);
    final rdReady = ddr3AndOr(selOh, [for (final w in ws) w.rdataReady]);
    final rdFire = (rdBeat & rdReady).named('rd_fire');
    for (var k = 0; k < waists; k++) {
      final w = ws[k];
      w.rdataValid <= rdBeat & selOh[k];
      w.rdataId <= id;
      w.rdataData <= beatData & (~bad).replicate(wBits);
      w.rdataErr <= bad;
      w.rdataLast <= lastBeat;
      w.rdataExOkay <= Const(0);
    }

    // Write burst register. DM is high on the bytes no beat wrote.
    final wbBytes = [
      for (var b = 0; b < d; b++) Logic(name: 'wr_buf$b', width: 8),
    ];
    final wb = wbBytes.rconcat();
    final wbMask = Logic(name: 'wr_buf_mask', width: d);
    final wrBusy = (jV & jW).named('wr_busy');
    final wReady = (busy & isWr & ~respV & ~wrBusy).named('wdata_ready');
    for (var k = 0; k < waists; k++) {
      ws[k].wdataReady <= wReady & selOh[k];
    }
    final wValid = ddr3AndOr(selOh, [for (final w in ws) w.wdataValid]);
    final wData = ddr3AndOr(selOh, [for (final w in ws) w.wdataData]);
    final wStrb = ddr3AndOr(selOh, [for (final w in ws) w.wdataStrb]);
    final wrFire = (wReady & wValid).named('wr_fire');
    final readOnly = waists == 1 ? Const(0) : sel.neq(0);
    final noDram = (bad | readOnly).named('no_dram');
    final wrClose = (wrFire & (lastBeat | crosses)).named('wr_close');
    final wrJob = (wrClose & ~noDram).named('wr_job');
    for (var k = 0; k < waists; k++) {
      final w = ws[k];
      w.wrespValid <= respV & ~jV & selOh[k];
      w.wrespId <= id;
      w.wrespErr <= errAcc;
      w.wrespExOkay <= Const(0);
    }
    final wrespReady = ddr3AndOr(selOh, [for (final w in ws) w.wrespReady]);
    final wrespFire = (respV & ~jV & wrespReady).named('wresp_fire');

    // Sequencer.
    final st = Logic(name: 'seq_state', width: 3);
    Logic isS(_St s) => st.eq(Const(s.index, width: 3));
    final upd = Logic(name: 'upd_state', width: 3);
    Logic isU(_Upd s) => upd.eq(Const(s.index, width: 3));
    final go = (enable & isU(_Upd.idle)).named('go');
    final open = [for (var i = 0; i < nb; i++) Logic(name: 'open$i')];
    final actIssue = Logic(name: 'act_issue');
    final rowRam = Ddr3TrainRam(
      clk,
      width: rowW,
      depth: nb,
      wrEn: actIssue,
      wrAddr: jIdx,
      wrData: jRow,
      rdAddr: jIdx,
      name: 'open_row_ram',
    );
    final isOpen = ddr3Pick(open, jIdx).named('is_open');
    final rowHit = rowRam.rdData.eq(jRow).named('row_hit');

    Logic ctr(String n) => Logic(name: n, width: cw);
    final actW = ctr('act_wait');
    final preW = ctr('pre_wait');
    final rdW = ctr('rd_wait');
    final wrW = ctr('wr_wait');
    final quiet = ctr('quiet');
    final mRank = Logic(name: 'm_rank', width: rkw);

    final refDone = Logic(name: 'ref_done', width: ranks);
    final zqDone = Logic(name: 'zq_done', width: ranks);
    final refresh = Ddr3Refresh(
      clk,
      reset,
      enable: enable,
      tRefi: tRefi,
      refDone: refDone,
      zqDone: zqDone,
      rankEn: rankEn,
      ranks: ranks,
      ratio: ratio,
      postponeMax: sched.postponeMax,
      zqPeriod: zqPeriod,
    );
    Logic any(Iterable<Logic> l) => l.reduce((a, b) => a | b);
    final wantR = [
      for (var r = 0; r < ranks; r++) refresh.refWant[r] | refresh.zqWant[r],
    ];
    final maintNeed = (refresh.refForce.or() | (any(wantR) & ~jV)).named(
      'maint_need',
    );
    final (_, wantRank) = ddr3First(wantR);
    Logic rankIs(Logic rk, int r) =>
        ranks > 1 ? rk.eq(Const(r, width: rk.width)) : Const(1);
    final mWantRef = ddr3AndOr(
      [for (var r = 0; r < ranks; r++) rankIs(mRank, r)],
      [for (var r = 0; r < ranks; r++) refresh.refWant[r]],
    );
    final mWantZq = ddr3AndOr(
      [for (var r = 0; r < ranks; r++) rankIs(mRank, r)],
      [for (var r = 0; r < ranks; r++) refresh.zqWant[r]],
    );
    final mOpen = any([
      for (var i = 0; i < nb; i++) open[i] & rankIs(mRank, i ~/ banks),
    ]).named('m_open');
    final inFlight = (jV & jSent).named('in_flight');
    final mQuiet = (quiet.eq(0) & ~inFlight).named('m_quiet');

    // Commands this cycle.
    final preIssue = (go & isS(_St.pre) & preW.eq(0)).named('pre_issue');
    actIssue <= go & isS(_St.act) & actW.eq(0);
    final casIssue = (go & isS(_St.cas) & mux<Logic>(jW, wrW.eq(0), rdW.eq(0)))
        .named('cas_issue');
    final mStep = (go & isS(_St.maint) & mQuiet).named('m_step');
    final preaIssue = (mStep & mOpen & preW.eq(0)).named('prea_issue');
    final mReady = (mStep & ~mOpen & actW.eq(0)).named('m_ready');
    final refIssue = (mReady & mWantRef).named('ref_issue');
    final zqIssue = (mReady & ~mWantRef & mWantZq).named('zq_issue');
    final mEnd = (mReady & ~mWantRef & ~mWantZq).named('m_end');
    refDone <=
        [for (var r = 0; r < ranks; r++) refIssue & rankIs(mRank, r)].rconcat();
    zqDone <=
        [for (var r = 0; r < ranks; r++) zqIssue & rankIs(mRank, r)].rconcat();

    Logic up(Logic now, List<(Logic, Logic)> loads) {
      Logic v = Const(0, width: cw);
      for (final (ev, k) in loads.reversed) {
        v = mux<Logic>(ev, k, v);
      }
      return ddr3Max(ddr3Dec(now), v);
    }

    final rdIssue = (casIssue & ~jW).named('rd_issue');
    final wrIssue = (casIssue & jW).named('wr_issue');

    // Registered command for the DFI. One command goes out per cycle.
    final rowV = Logic(name: 'row_v');
    final rowRas = Logic(name: 'row_ras_n');
    final rowCasN = Logic(name: 'row_cas_n');
    final rowWe = Logic(name: 'row_we_n');
    final rowCs = Logic(name: 'row_cs_n', width: ranks);
    final rowBank = Logic(name: 'row_bank', width: bw);
    final rowAddr = Logic(name: 'row_addr', width: aw);
    final casV = Logic(name: 'cas_v');
    final casW = Logic(name: 'cas_w');
    final casRankQ = Logic(name: 'cas_rank_q', width: rkw);
    final casBankQ = Logic(name: 'cas_bank_q', width: bw);
    final casColQ = Logic(name: 'cas_col_q', width: colW);
    Logic csOf(Logic rank) => ranks > 1
        ? mux<Logic>(rank, Const(1, width: 2), Const(2, width: 2))
        : Const(0, width: 1);
    final mCmd = (preaIssue | refIssue | zqIssue).named('m_cmd');
    final rowIssue = (preIssue | actIssue | mCmd).named('row_issue');

    // Update handshakes, as in [Ddr3Scheduler].
    final allQuiet = (quiet.eq(0) & ~inFlight & ~casV & ~rowV).named(
      'all_quiet',
    );
    const uw = 16;
    final uCount = Logic(name: 'upd_count', width: uw);
    final uAcked = Logic(name: 'upd_acked');
    final phyIgnore = Logic(name: 'phyupd_ignore');
    final ppw = sched.ctrlupdPeriod < 2
        ? 1
        : (sched.ctrlupdPeriod - 1).bitLength;
    final pCount = Logic(name: 'ctrlupd_timer', width: ppw);
    final pPend = Logic(name: 'ctrlupd_pend');
    final errQ = Logic(name: 'err_q', width: Ddr3SchedErr.values.length);
    Const u(_Upd s) => Const(s.index, width: 3);
    Const e(Ddr3SchedErr x) => Const(1 << x.index, width: errQ.width);
    final uc = (uCount + 1).named('upd_count_inc');
    final rw2 = c.tPhyupdResp.bitLength;
    final phyWait = Logic(name: 'phyupd_wait', width: rw2);
    final phyFull = phyWait.eq(Const(c.tPhyupdResp, width: rw2));
    final phyLate = (phyFull & ~isU(_Upd.phyAck)).named('phyupd_late');
    final maintFree = (~refresh.refForce.or() & ~isS(_St.maint)).named(
      'maint_free',
    );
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

    // Write data: as in [Ddr3Scheduler], with the write burst register as
    // the data of both cycles.
    final dW =
        (cwl.zeroExtend(8) + Const(pc + c.tphyWrlat - c.wrdataLead, width: 8))
            .named('wr_delay');
    final dcW = (dW >>> shift).named('wr_delay_cycles');
    final dpW = dW.getRange(0, shift).named('wr_delay_phase');
    final wqLen = (pc + Ddr3TimerField.cwl.maxValue + c.tphyWrlat) >> shift;
    final wqV = [for (var k = 0; k < wqLen; k++) Logic(name: 'wq_v$k')];
    wqV[0] <= casV & casW;
    final fetchV = ddr3Pick(
      wqV,
      (dcW - 1).named('wr_fetch_sel'),
    ).named('wr_fetch_v');
    final v1 = Logic(name: 'wr_v1');
    final v2 = Logic(name: 'wr_v2');
    Sequential(clk, [
      for (var k = 1; k < wqLen; k++)
        wqV[k] < mux<Logic>(reset, Const(0), wqV[k - 1]),
      If(reset, then: [v1 < 0, v2 < 0], orElse: [v1 < fetchV, v2 < v1]),
    ]);
    final wrDone = v2;
    final pairMask = 2 * c.lanes;
    List<Logic> pairs(Logic v, int w) => [
      for (var k = 0; k < 4; k++) v.getRange(k * w, (k + 1) * w),
    ];
    final dp = pairs(wb, pairBits);
    final mp = pairs(wbMask, pairMask);
    final enPh = <Logic>[];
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
      enPh.add(inStart | inSpill);
      final k = mux<Logic>(inStart, kStart, kSpill);
      dataPh.add(
        harborBitMux(
          inStart | inSpill,
          ddr3Pick(dp, k),
          Const(0, width: pairBits),
        ),
      );
      maskPh.add(
        harborBitMux(
          inStart | inSpill,
          ddr3Pick(mp, k),
          Const(0, width: pairMask),
        ),
      );
    }
    addOutput('wrdata_en', width: ratio) <= enPh.rconcat();
    addOutput('wrdata', width: pairBits * ratio) <= dataPh.rconcat();
    addOutput('wrdata_mask', width: pairMask * ratio) <= maskPh.rconcat();

    // Read enables: as in [Ddr3Scheduler].
    final dR = (cl.zeroExtend(8) + Const(pc, width: 8)).named('rd_delay');
    final dcR = (dR >>> shift).named('rd_delay_cycles');
    final dpR = dR.getRange(0, shift).named('rd_delay_phase');
    final rqLen = ((pc + Ddr3TimerField.cl.maxValue) >> shift) + 2;
    final rqV = [for (var k = 0; k < rqLen; k++) Logic(name: 'rq_v$k')];
    final rqR = [
      for (var k = 0; k < rqLen; k++) Logic(name: 'rq_r$k', width: rkw),
    ];
    rqV[0] <= casV & ~casW;
    rqR[0] <= casRankQ;
    Sequential(clk, [
      for (var k = 1; k < rqLen; k++) ...[
        rqV[k] < mux<Logic>(reset, Const(0), rqV[k - 1]),
        rqR[k] < rqR[k - 1],
      ],
    ]);
    final rs = ddr3Pick(rqV, dcR);
    final rsR = ddr3Pick(rqR, dcR);
    final rp = ddr3Pick(rqV, dcR + 1);
    final rpR = ddr3Pick(rqR, dcR + 1);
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
        mux<Logic>(
          inStart,
          rsR,
          mux<Logic>(inSpill, rpR, Const(0, width: rkw)),
        ),
      );
    }
    addOutput('rddata_en', width: ratio) <= renPh.rconcat();
    addOutput('rddata_cs', width: rkw * ratio) <= rcsPh.rconcat();

    // ODT: high for slots WR + 1 to WR + 6 of the target rank.
    final odtPh = List.generate(ratio, (_) => <Logic>[]);
    final kOdt = (6 + pc) ~/ ratio;
    for (var r = 0; r < ranks; r++) {
      final ow = [for (var k = 0; k <= kOdt; k++) Logic(name: 'odt_w${r}_$k')];
      ow[0] <= casV & casW & rankIs(casRankQ, r);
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

    // Read data: two beats per valid slot, four slots per burst, into the
    // read burst register.
    final gPos = Logic(name: 'rd_gpos', width: 2);
    var pos = gPos;
    Logic ended = Const(0);
    final at = [for (var k = 0; k < 4; k++) <Logic>[]];
    for (var p = 0; p < ratio; p++) {
      final vp = rddataValid[p];
      for (var k = 0; k < 4; k++) {
        at[k].add(vp & pos.eq(k));
      }
      ended = ended | (vp & pos.eq(3));
      pos = mux<Logic>(vp, pos + 1, pos);
    }
    final rdDone = ended.named('rd_done');
    final slots = [
      for (var p = 0; p < ratio; p++)
        rddata.getRange(p * pairBits, (p + 1) * pairBits),
    ];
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
      final slot = ddr3AndOr(at[k], [
        for (var p = 0; p < ratio; p++) Const(p, width: slw),
      ]);
      beatWr.add(
        If(any(at[k]), then: [rb[k] < pickSlot(slot, 0, ratio, slw - 1)]),
      );
    }

    // Write beats into the write burst register.
    final beatWrites = <Conditional>[];
    for (var j = 0; j < words; j++) {
      final inWord = words == 1 ? Const(1) : wi.eq(Const(j, width: mw));
      for (var l = 0; l < wBytes; l++) {
        final b = j * wBytes + l;
        beatWrites.add(
          If(
            inWord & wStrb[l],
            then: [wbBytes[b] < wData.getRange(8 * l, 8 * l + 8)],
          ),
        );
      }
    }

    final errSet =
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
          isU(_Upd.phyAck) & uCount.gte(c.tUpdMax - 1) & phyupdReq,
          e(Ddr3SchedErr.phyupdAck),
          Const(0, width: errQ.width),
        ) |
        mux<Logic>(
          rdDone & ~(inFlight & ~jW),
          e(Ddr3SchedErr.readData),
          Const(0, width: errQ.width),
        );

    final a10 = Const(1 << 10, width: aw);
    final ones = Const((1 << d) - 1, width: d);
    Const s(_St x) => Const(x.index, width: 3);
    final strbMask = [
      for (var j = 0; j < words; j++)
        for (var l = 0; l < wBytes; l++)
          (words == 1 ? Const(1) : wi.eq(Const(j, width: mw))) & wStrb[l],
    ].rconcat();

    Sequential(clk, [
      If(
        reset,
        then: [
          busy < 0,
          isWr < 0,
          sel < 0,
          ptr < 0,
          left < 0,
          errAcc < 0,
          respV < 0,
          rbV < 0,
          rbAddr < 0,
          for (final r in rb) r < 0,
          gPos < 0,
          for (final b in wbBytes) b < 0,
          id < 0,
          cur < 0,
          size < 0,
          burst < 0,
          wmask < 0,
          jAddr < 0,
          jRow < 0,
          jCol < 0,
          wbMask < ones,
          jV < 0,
          jW < 0,
          jSent < 0,
          jRank < 0,
          jBank < 0,
          st < 0,
          mRank < 0,
          for (final o in open) o < 0,
          actW < 0,
          preW < 0,
          rdW < 0,
          wrW < 0,
          quiet < 0,
          rowV < 0,
          casV < 0,
          upd < 0,
          uCount < 0,
          uAcked < 0,
          pCount < 0,
          pPend < 0,
          errQ < 0,
          phyIgnore < 0,
          phyWait < 0,
        ],
        orElse: [
          // Requests. The pointer moves on after a grant too, so a waist
          // that always asks does not keep the others out.
          if (waists > 1)
            If(
              ~busy,
              then: [
                ptr <
                    mux<Logic>(
                      ptr.eq(Const(waists - 1, width: pw)),
                      Const(0, width: pw),
                      ptr + 1,
                    ),
              ],
            ),
          If.block([
            Iff(reqFire, [
              busy < 1,
              if (waists > 1) sel < ptr,
              isWr < req((w) => w.reqWrite),
              id < req((w) => w.reqId),
              cur < req((w) => w.reqAddr),
              left < req((w) => w.reqLen),
              size < reqSize,
              burst < req((w) => w.reqBurst),
              wmask < reqWrap,
              errAcc < 0,
            ]),
            ElseIf(rdFire, [
              cur < next,
              left < left - 1,
              If(lastBeat, then: [busy < 0]),
            ]),
            ElseIf(wrFire, [
              cur < next,
              left < left - 1,
              errAcc < errAcc | noDram,
              If(lastBeat, then: [respV < 1]),
            ]),
            ElseIf(wrespFire, [respV < 0, busy < 0]),
          ]),
          If(wrFire, then: beatWrites),
          If.block([
            Iff(wrClose & noDram, [wbMask < ones]),
            ElseIf(wrFire, [wbMask < wbMask & ~strbMask]),
            ElseIf(jV & jW & wrDone, [wbMask < ones]),
          ]),
          // The burst at the DRAM.
          If.block([
            Iff(rdMiss | wrJob, [
              jV < 1,
              jW < wrJob,
              jSent < 0,
              jAddr < pAddr,
              jRank < dRank,
              jBank < pAddr.getRange(0, bw),
              jRow < dRow,
              jCol < dCol,
              rbV < 0,
            ]),
            ElseIf(jV & ~jW & rdDone, [jV < 0, rbV < 1, rbAddr < jAddr]),
            ElseIf(jV & jW & wrDone, [jV < 0]),
          ]),
          If(casIssue, then: [jSent < 1]),
          gPos < pos,
          ...beatWr,
          // Sequencer state.
          Case(st, [
            CaseItem(s(_St.idle), [
              If.block([
                Iff(go & maintNeed, [st < s(_St.maint), mRank < wantRank]),
                ElseIf(go & jV & ~jSent, [
                  If(
                    isOpen,
                    then: [st < mux<Logic>(rowHit, s(_St.cas), s(_St.pre))],
                    orElse: [st < s(_St.act)],
                  ),
                ]),
              ]),
            ]),
            CaseItem(s(_St.pre), [
              If(preIssue, then: [st < s(_St.act)]),
            ]),
            CaseItem(s(_St.act), [
              If(actIssue, then: [st < s(_St.cas)]),
            ]),
            CaseItem(s(_St.cas), [
              If(casIssue, then: [st < s(_St.idle)]),
            ]),
            CaseItem(s(_St.maint), [
              If(mEnd, then: [st < s(_St.idle)]),
            ]),
          ]),
          for (var i = 0; i < nb; i++)
            If.block([
              Iff(actIssue & jIdx.eq(Const(i, width: iw)), [open[i] < 1]),
              ElseIf(preIssue & jIdx.eq(Const(i, width: iw)), [open[i] < 0]),
              ElseIf(preaIssue & rankIs(mRank, i ~/ banks), [open[i] < 0]),
            ]),
          actW <
              up(actW, [
                (preIssue | preaIssue, k['k_rp']!),
                (actIssue, k['k_act']!),
                (refIssue, k['k_rfc']!),
                (zqIssue, k['k_zqcs']!),
              ]),
          preW <
              up(preW, [
                (actIssue, k['k_pre']!),
                (rdIssue, k['k_rtp']!),
                (wrIssue, k['k_wr_pre']!),
              ]),
          rdW <
              up(rdW, [
                (actIssue, k['k_rcd']!),
                (rdIssue, k['k_ccd']!),
                (wrIssue, k['k_wr_rd']!),
              ]),
          wrW <
              up(wrW, [
                (actIssue, k['k_rcd']!),
                (rdIssue, k['k_rw']!),
                (wrIssue, k['k_ccd']!),
              ]),
          quiet < mux<Logic>(casIssue, k['k_quiet']!, ddr3Dec(quiet)),
          // Command registers.
          rowV < rowIssue,
          rowRas < zqIssue,
          rowCasN < ~refIssue,
          rowWe < actIssue | refIssue,
          rowCs < mux<Logic>(mCmd, csOf(mRank), csOf(jRank)),
          rowBank < mux<Logic>(mCmd, Const(0, width: bw), jBank),
          rowAddr <
              mux<Logic>(
                actIssue,
                jRow.zeroExtend(aw),
                mux<Logic>(preaIssue, a10, Const(0, width: aw)),
              ),
          casV < casIssue,
          casW < jW,
          casRankQ < jRank,
          casBankQ < jBank,
          casColQ < jCol,
          // Updates.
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
          updNext,
          if (sched.ctrlupdPeriod > 0) ...[
            If(
              enable,
              then: [
                pCount <
                    mux<Logic>(
                      pCount.eq(Const(sched.ctrlupdPeriod - 1, width: ppw)),
                      Const(0, width: ppw),
                      pCount + 1,
                    ),
              ],
            ),
            If.block([
              Iff(isU(_Upd.ctrlReq), [pPend < 0]),
              ElseIf(
                enable & pCount.eq(Const(sched.ctrlupdPeriod - 1, width: ppw)),
                [pPend < 1],
              ),
            ]),
          ],
          errQ < errQ | errSet,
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

    // Pulses for the bring-up read check.
    if (events) {
      addOutput('ev_ref') <= refIssue;
      addOutput('ev_zq') <= zqIssue;
      addOutput('ev_prea') <= preaIssue;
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
    addOutput('queue_count') <= jV;
    addOutput('mode_write') <= jV & jW;
    addOutput('urgent') <= Const(0);
    addOutput('addr_err') <= ((rdFire | wrFire) & bad).named('addr_err_pulse');
  }
}
