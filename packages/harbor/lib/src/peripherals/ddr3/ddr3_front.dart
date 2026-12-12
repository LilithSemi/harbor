/// DDR3 front end: memory waists to burst requests and back.
library;

import 'dart:math';

import 'package:rohd/rohd.dart';

import '../../bus/port/memory_waist.dart';
import '../../bus/port/reg_fifo.dart';
import 'ddr3_bank_machine.dart';
import 'ddr3_dfi.dart';
import 'ddr3_lane_ram.dart';
import 'ddr3_phy_xilinx.dart' show Ddr3KeepFlop;
import 'ddr3_train.dart' show Ddr3TrainRam;
import 'ddr3_timers.dart';

int _w(int n) => n <= 2 ? 1 : (n - 1).bitLength;

int _log2(int n) => n.bitLength - 1;

/// Stops the simulation on a WRAP request that breaks the AXI rules: a
/// length other than 2, 4, 8 or 16 beats, or a beat wider than the waist.
/// The hardware does not check this.
void ddr3CheckWrap(Logic clk, Logic reset, HarborMemoryWaist w, int k) {
  final busSize = _log2(w.config.dataWidth ~/ 8);
  clk.glitch.listen((a) {
    if (!LogicValue.isPosedge(
          a.previousValue,
          a.newValue,
          ignoreInvalid: true,
        ) ||
        reset.value != LogicValue.zero ||
        w.reqValid.value != LogicValue.one ||
        !w.reqBurst.value.isValid ||
        w.reqBurst.value.toInt() != HarborMemoryBurst.wrap.value ||
        !w.reqLen.value.isValid ||
        !w.reqSize.value.isValid) {
      return;
    }
    final beats = w.reqLen.value.toInt() + 1;
    final size = w.reqSize.value.toInt();
    final String? why = ![2, 4, 8, 16].contains(beats)
        ? 'length $beats beats is not 2, 4, 8 or 16'
        : size > busSize
        ? 'size ${1 << size} bytes is above the bus of ${1 << busSize} bytes'
        : null;
    if (why == null) return;
    Simulator.throwException(
      Exception('ddr3 front waist $k: WRAP request $why'),
      StackTrace.current,
    );
  });
}

/// What the DQ lines carry in a masked byte of a write burst. DM is high in
/// all three modes, so the DRAM does not store the byte.
enum Ddr3MaskedFill {
  /// 0x00.
  zero,

  /// 0xFF.
  ones,

  /// The data of the write slot, with no mask applied.
  raw,
}

/// Build options of [Ddr3Front].
class Ddr3FrontConfig {
  /// Read bursts each waist holds for reorder.
  final int robDepth;

  /// Write bursts waist 0 holds until the scheduler sends them.
  final int writeSlots;

  /// The DQ data of masked bytes, for bring-up.
  final Ddr3MaskedFill maskedFill;

  const Ddr3FrontConfig({
    this.robDepth = 8,
    this.writeSlots = 4,
    this.maskedFill = Ddr3MaskedFill.zero,
  });

  String get tag =>
      'o${robDepth}_s$writeSlots'
      '${maskedFill == Ddr3MaskedFill.zero ? '' : '_mf${maskedFill.name}'}';
}

/// The address map. From the low bits of a byte address: the byte in the
/// burst, bank, column above the burst, row, then rank. Bursts at
/// sequential addresses go to the banks in turn, and the rank bit is the top
/// bit, so a size of one rank never uses rank 1. The column, row and rank
/// widths are the run time geometry, the build sets their largest values.
class Ddr3AddressMap {
  final Ddr3DfiConfig dfi;
  final int colWidth;
  final int rowWidth;
  final int ranks;

  Ddr3AddressMap(this.dfi, {int? colWidth, int? rowWidth, int? ranks})
    : colWidth = colWidth ?? dfi.colWidth,
      rowWidth = rowWidth ?? dfi.rowWidth,
      ranks = ranks ?? dfi.ranks;

  /// Bytes in one BL8 burst.
  int get burstBytes => dfi.dataWidth;

  int get byteBits => _log2(burstBytes);

  int get bankBits => dfi.bankWidth;

  int get colBits => colWidth - 3;

  int get rowBits => rowWidth;

  int get rankBits => ranks > 1 ? 1 : 0;

  /// Bits of a burst number at the largest geometry of the build.
  int get burstAddrBits =>
      bankBits + dfi.colWidth - 3 + dfi.rowWidth + (dfi.ranks > 1 ? 1 : 0);

  /// (rank, bank, row, column burst) of byte address [addr].
  (int, int, int, int) decode(int addr) {
    var b = addr >> byteBits;
    final bank = b & ((1 << bankBits) - 1);
    b >>= bankBits;
    final col = b & ((1 << colBits) - 1);
    b >>= colBits;
    final row = b & ((1 << rowBits) - 1);
    b >>= rowBits;
    return (rankBits == 0 ? 0 : b & 1, bank, row, col);
  }

  /// Byte address of the burst at [rank], [bank], [row] and [col].
  int encode(int rank, int bank, int row, int col) =>
      ((((rank << rowBits | row) << colBits | col) << bankBits) | bank) <<
      byteBits;
}

/// Turns memory slave waists into burst requests for [Ddr3Scheduler] and
/// returns their responses.
///
/// Waist 0 reads and writes. Waists 1 and up only read, and answer a write
/// with WRESP_ERR after they take its beats. Each waist splits a request into
/// BL8 bursts. Beats of one request share a burst while they stay in it and
/// do not write a byte twice, so a narrow INCR store fills one burst. A
/// write burst goes out when its beats are in, with DM set on the bytes no
/// beat wrote. A read burst takes a reorder slot first, so read data returns
/// in request order whatever order the bursts run in.
///
/// The bursts of all waists meet in one register stage. The burst address
/// turns into rank, bank, row and column there with the run time geometry
/// (`geo_*` from [Ddr3Timers]). A burst at or above `geo_size_mb` does not
/// reach the scheduler. It gives RDATA_ERR or WRESP_ERR and an `addr_err`
/// pulse.
///
/// WRESP goes out when the last write data of every burst of the write is
/// on the DFI, so writes are never posted. When a WRESP has waited 16
/// cycles for its bursts and waist 0 takes no write beats, `wr_flush` asks
/// the scheduler to drain the writes. A bank queue never holds a read and a
/// write to one address together, so a read the scheduler takes later sees
/// the write.
///
/// Each read waist keeps the last burst it read from DRAM, and a read of it
/// sends no command. A read of a burst whose DRAM read is still out waits
/// for that data. A write burst drops the kept burst and marks every read of
/// that burst still out as too old to keep, both when the write leaves its
/// waist and when it enters a bank queue. So kept data is never older than a
/// write that has its WRESP.
///
/// Responses keep acceptance order per direction on each waist, which is the
/// slave waist rule. That also keeps AXI4 ID order.
class Ddr3Front extends Module {
  final Ddr3DfiConfig dfi;
  final HarborMemoryWaistConfig waistConfig;
  final int waists;
  final Ddr3FrontConfig front;

  late final int tagWidth;

  Ddr3AddressMap get map => Ddr3AddressMap(dfi);

  Logic get enqValid => output('enq_valid');
  Logic get enqNull => output('enq_null');
  Logic get enqWrite => output('enq_write');
  Logic get enqRank => output('enq_rank');
  Logic get enqBank => output('enq_bank');
  Logic get enqOh => output('enq_oh');
  Logic get enqRow => output('enq_row');
  Logic get enqCol => output('enq_col');
  Logic get enqTag => output('enq_tag');
  Logic get wrData => output('wr_data');
  Logic get wrMask => output('wr_mask');
  Logic get addrErr => output('addr_err');
  Logic get wrFlush => output('wr_flush');

  /// The waist number of a [tag], 1 bit wide with one waist.
  static Logic tagWaist(Logic tag, int waists, Ddr3FrontConfig front) =>
      waists > 1
      ? tag.getRange(_w(max(front.robDepth, front.writeSlots)))
      : Const(0);

  /// Tag width for [waists] waists with [front].
  static int tagWidthFor(int waists, Ddr3FrontConfig front) =>
      _w(max(front.robDepth, front.writeSlots)) + (waists > 1 ? _w(waists) : 0);

  Ddr3Front(
    Logic clk,
    Logic reset, {
    required List<HarborMemoryWaist> waist,
    required Logic enqReady,
    required Logic wrFetchTag,
    required Logic wrFree,
    required Logic wrFreeTag,
    required Logic rdRetValid,
    required Logic rdRetTag,
    required Logic rdRetData,
    required Logic rdRetNext,
    required Logic rdRetNextTag,
    required Logic geoColWidth,
    required Logic geoRowWidth,
    required Logic geoRanks,
    required Logic geoSizeMb,
    required this.dfi,
    this.front = const Ddr3FrontConfig(),
    super.name = 'ddr3_front',
  }) : waistConfig = waist.first.config,
       waists = waist.length,
       super(
         definitionName: ddr3DefinitionName(
           'Ddr3Front',
           '${dfi.tag}_a${waist.first.config.addressWidth}'
               '_d${waist.first.config.dataWidth}'
               '_i${waist.first.config.idWidth}_w${waist.length}_${front.tag}',
         ),
       ) {
    final m = map;
    final wc = waistConfig;
    final wBytes = wc.dataWidth ~/ 8;
    if (wBytes > m.burstBytes) {
      throw ArgumentError('waist data is wider than one burst');
    }
    if (front.robDepth < 1 || front.writeSlots < 1) {
      throw ArgumentError('robDepth and writeSlots must be at least 1');
    }
    final iw = _w(max(front.robDepth, front.writeSlots));
    final ww = waists > 1 ? _w(waists) : 0;
    tagWidth = iw + ww;
    final ba = m.burstAddrBits;
    final lb = m.byteBits;

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    enqReady = addInput('enq_ready', enqReady);
    wrFetchTag = addInput('wr_fetch_tag', wrFetchTag, width: tagWidth);
    wrFree = addInput('wr_free', wrFree);
    wrFreeTag = addInput('wr_free_tag', wrFreeTag, width: tagWidth);
    rdRetValid = addInput('rd_ret_valid', rdRetValid);
    rdRetTag = addInput('rd_ret_tag', rdRetTag, width: tagWidth);
    rdRetData = addInput('rd_ret_data', rdRetData, width: 8 * dfi.dataWidth);
    rdRetNext = addInput('rd_ret_next', rdRetNext);
    rdRetNextTag = addInput('rd_ret_next_tag', rdRetNextTag, width: tagWidth);
    Logic g(Ddr3GeomField f, Logic v) =>
        addInput(f.portName, v, width: f.width);
    final gCol = g(Ddr3GeomField.colWidth, geoColWidth);
    final gRow = g(Ddr3GeomField.rowWidth, geoRowWidth);
    final gRanks = g(Ddr3GeomField.ranks, geoRanks);
    final gSize = g(Ddr3GeomField.sizeMb, geoSizeMb);

    final ws = [
      for (var k = 0; k < waists; k++)
        HarborMemoryWaist(wc)..connectIO(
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

    // Size in bursts, registered.
    final ax = max(wc.addressWidth, lb + ba + 1);
    final lw = max(ax - lb, 16 + 20 - lb) + 1;
    final limit = Logic(name: 'size_bursts', width: lw);
    Sequential(clk, [limit < (gSize.zeroExtend(lw) << (20 - lb))]);

    // Entries: write, null, burst address, slot.
    final entryW = 2 + ba + iw;
    final outs = <HarborRegFifo>[];
    final outPop = [for (var k = 0; k < waists; k++) Logic(name: 'out_pop$k')];
    final nullFree = Logic(name: 'null_free');
    final nullSlot = Logic(name: 'null_slot', width: iw);
    final inv = <(Logic, Logic)>[];
    final invPush = Logic(name: 'inv_push');
    final invPushAddr = Logic(name: 'inv_push_addr', width: ax);
    final invEnq = Logic(name: 'inv_enq');
    final invEnqAddr = Logic(name: 'inv_enq_addr', width: ax);
    inv.addAll([(invPush, invPushAddr), (invEnq, invEnqAddr)]);
    final errs = <Logic>[];
    late Logic wrDataOut;
    late Logic wrMaskOut;
    for (var k = 0; k < waists; k++) {
      final r = _waist(
        k,
        ws[k],
        clk,
        reset,
        readOnly: k > 0,
        outPop: outPop[k],
        nullFree: k == 0 ? nullFree : Const(0),
        nullSlot: nullSlot,
        entryW: entryW,
        iw: iw,
        ww: ww,
        ax: ax,
        limit: limit,
        wrFetchTag: wrFetchTag,
        wrFree: wrFree,
        wrFreeTag: wrFreeTag,
        rdRetValid: rdRetValid,
        rdRetTag: rdRetTag,
        rdRetData: rdRetData,
        rdRetNext: rdRetNext,
        rdRetNextTag: rdRetNextTag,
        inv: inv,
      );
      outs.add(r.out);
      errs.add(r.err);
      if (k == 0) {
        wrDataOut = r.wrData!;
        wrMaskOut = r.wrMask!;
        invPush <= r.inv;
        invPushAddr <= r.invAddr;
        final flush = Logic(name: 'wr_flush_q');
        Sequential(clk, [flush < mux<Logic>(reset, Const(0), r.flush)]);
        addOutput('wr_flush') <= flush;
      }
    }

    // Round robin over the waists into one register stage. The pointer
    // moves on every cycle.
    final pw = _w(waists);
    final ptr = Logic(name: 'arb_ptr', width: pw);
    final valids = [for (final o in outs) o.popValid];
    final upper = [
      for (var k = 0; k < waists; k++) valids[k] & Const(k, width: pw).gte(ptr),
    ];
    final anyUp = upper.reduce((a, b) => a | b);
    final ohUp = ddr3Lowest(upper);
    final ohAll = ddr3Lowest(valids);
    final oh = [
      for (var k = 0; k < waists; k++) mux<Logic>(anyUp, ohUp[k], ohAll[k]),
    ];
    final anyV = valids.reduce((a, b) => a | b);
    // The pick lands in a register, and the decode runs from it into the
    // stage.
    final preV = Logic(name: 'pre_v');
    final preData = Logic(name: 'pre_data', width: entryW + pw);
    final stageReady = Logic(name: 'stage_ready');
    final take = (~preV | stageReady).named('arb_take');
    final pickedNow = ddr3AndOr(oh, [for (final o in outs) o.popData]);
    final selNow = ddr3AndOr(oh, [
      for (var k = 0; k < waists; k++) Const(k, width: pw),
    ]);
    Sequential(clk, [
      If(
        reset,
        then: [preV < 0],
        orElse: [
          If(
            take,
            then: [
              preV < anyV,
              If(
                anyV,
                then: [
                  preData < [pickedNow, selNow].rconcat(),
                ],
              ),
            ],
          ),
        ],
      ),
    ]);
    final picked = preData.getRange(0, entryW);
    final selIdx = preData.getRange(entryW, entryW + pw);
    // Decode with the run time geometry. Each column and row width the build
    // allows is one mux leg. The leg selects are flops, as the geometry is
    // set before the first request.
    final selRegs = <Conditional>[];
    Logic selQ(Logic d, String n) {
      final q = Logic(name: n);
      selRegs.add(q < d);
      return q;
    }

    final pAddr = picked.getRange(2, 2 + ba);
    final bw = m.bankBits;
    final cMax = dfi.colWidth - 3;
    final rMax = dfi.rowWidth;
    final gMax = Ddr3Geometry.fromConfigDfi(dfi);
    final (cLo, _) = Ddr3GeomField.colWidth.range(gMax);
    final (rLo, _) = Ddr3GeomField.rowWidth.range(gMax);
    final padded = pAddr.zeroExtend(ba + cMax + rMax + 2);
    final colLegs = <Logic>[];
    final colSel = <Logic>[];
    final rowLegs = <Logic>[];
    for (var cw = cLo; cw <= dfi.colWidth; cw++) {
      final cb = cw - 3;
      colSel.add(selQ(gCol.eq(Const(cw, width: gCol.width)), 'dec_col_sel$cw'));
      colLegs.add(padded.getRange(bw, bw + cb).zeroExtend(cMax));
      rowLegs.add(padded.getRange(bw + cb, bw + cb + rMax));
    }
    final rowSel = <Logic>[];
    final rowMasks = <Logic>[];
    for (var rw = rLo; rw <= rMax; rw++) {
      rowSel.add(selQ(gRow.eq(Const(rw, width: gRow.width)), 'dec_row_sel$rw'));
      rowMasks.add(Const((1 << rw) - 1, width: rMax));
    }
    final dCol = ddr3AndOr(colSel, colLegs).named('dec_col');
    final dRow = (ddr3AndOr(colSel, rowLegs) & ddr3AndOr(rowSel, rowMasks))
        .named('dec_row');
    Logic dRank = Const(0);
    if (dfi.ranks > 1) {
      final legs = <Logic>[];
      for (var ci = 0; ci < colSel.length; ci++) {
        for (var ri = 0; ri < rowSel.length; ri++) {
          final bit = bw + (cLo + ci - 3) + (rLo + ri);
          final cw = cLo + ci;
          final rw = rLo + ri;
          final on = selQ(
            gCol.eq(Const(cw, width: gCol.width)) &
                gRow.eq(Const(rw, width: gRow.width)) &
                gRanks.gt(1),
            'dec_rank_sel${cw}_$rw',
          );
          legs.add(on & padded[bit]);
        }
      }
      dRank = legs.reduce((a, b) => a | b).named('dec_rank');
    }
    Sequential(clk, selRegs);
    final rkw = dfi.rankWidth;
    // The bank of the entry, one-hot and kept in the entry, for the ready
    // check of the scheduler only. So the ready does not wait for a decode
    // that also drives the bank machines.
    final nb = dfi.ranks * dfi.banks;
    final pBank = pAddr.getRange(0, bw);
    final dOh = [
      for (var i = 0; i < nb; i++)
        pBank.eq(Const(i % dfi.banks, width: bw)) &
            (dfi.ranks > 1
                ? dRank.eq(Const(i ~/ dfi.banks, width: 1))
                : Const(1)),
    ].rconcat();

    final stagePop = Logic(name: 'stage_pop');
    final stage = HarborRegFifo(
      name: 'stage',
      clk: clk,
      reset: reset,
      depth: 2,
      pushValid: preV,
      pushData: [
        picked,
        selIdx,
        dRank.zeroExtend(rkw),
        dRow,
        dCol,
        dOh,
      ].rconcat(),
      popReady: stagePop,
      // Entries in place load only on a push, so the pop, which waits for
      // the bank ready of the scheduler, does not enable every entry bit.
      inPlace: true,
    );
    for (var k = 0; k < waists; k++) {
      outPop[k] <= anyV & take & oh[k];
    }
    Sequential(clk, [
      If(
        reset,
        then: [ptr < 0],
        orElse: [
          if (waists > 1)
            ptr <
                mux<Logic>(
                  ptr.eq(Const(waists - 1, width: pw)),
                  Const(0, width: pw),
                  ptr + 1,
                ),
        ],
      ),
    ]);

    final e = stage.popData;
    final hWrite = e[0];
    final hNull = e[1];
    final hAddr = e.getRange(2, 2 + ba);
    final hIdx = e.getRange(2 + ba, 2 + ba + iw);
    var lo = entryW;
    Logic field(int w) {
      final v = e.getRange(lo, lo + w);
      lo += w;
      return v;
    }

    final hWaist = field(pw);
    final hRank = field(rkw);
    final hRow = field(rMax);
    final hCol = field(cMax);
    final hOh = field(nb);
    stagePop <= stage.popValid & enqReady;
    stageReady <= stage.pushReady;
    // Events of a burst entering its bank land one cycle later from flops:
    // the null slot free and the hold invalidation. They keep their order
    // with each other, so the coherence proof holds with E_W one cycle after
    // the stage pop.
    final nullFreeQ = Logic(name: 'null_free_q');
    final nullSlotQ = Logic(name: 'null_slot_q', width: iw);
    final invEnqQ = Logic(name: 'inv_enq_q');
    final invEnqAddrQ = Logic(name: 'inv_enq_addr_q', width: ax);
    Sequential(clk, [
      If(
        reset,
        then: [nullFreeQ < 0, invEnqQ < 0],
        orElse: [
          nullFreeQ <
              stagePop & hWrite & hNull & hWaist.eq(Const(0, width: pw)),
          nullSlotQ < hIdx,
          invEnqQ < stagePop & hWrite & ~hNull,
          invEnqAddrQ < hAddr.zeroExtend(ax),
        ],
      ),
    ]);
    nullFree <= nullFreeQ;
    nullSlot <= nullSlotQ;
    invEnq <= invEnqQ;
    invEnqAddr <= invEnqAddrQ;

    addOutput('enq_valid') <= stage.popValid;
    addOutput('enq_null') <= hNull;
    addOutput('enq_write') <= hWrite;
    addOutput('enq_rank', width: rkw) <= hRank;
    addOutput('enq_bank', width: bw) <= hAddr.getRange(0, bw);
    addOutput('enq_oh', width: nb) <= hOh;
    addOutput('enq_row', width: rMax) <= hRow;
    addOutput('enq_col', width: cMax) <= hCol;
    addOutput('enq_tag', width: tagWidth) <=
        (ww == 0 ? hIdx : [hIdx, hWaist.getRange(0, ww)].rconcat());
    addOutput('wr_data', width: 8 * dfi.dataWidth) <= wrDataOut;
    addOutput('wr_mask', width: dfi.dataWidth) <= wrMaskOut;
    addOutput('addr_err') <= errs.reduce((a, b) => a | b);
  }

  ({
    HarborRegFifo out,
    Logic err,
    Logic? wrData,
    Logic? wrMask,
    Logic inv,
    Logic invAddr,
    Logic flush,
  })
  _waist(
    int k,
    HarborMemoryWaist w,
    Logic clk,
    Logic reset, {
    required bool readOnly,
    required Logic outPop,
    required Logic nullFree,
    required Logic nullSlot,
    required int entryW,
    required int iw,
    required int ww,
    required int ax,
    required Logic limit,
    required Logic wrFetchTag,
    required Logic wrFree,
    required Logic wrFreeTag,
    required Logic rdRetValid,
    required Logic rdRetTag,
    required Logic rdRetData,
    required Logic rdRetNext,
    required Logic rdRetNextTag,
    required List<(Logic, Logic)> inv,
  }) {
    final m = map;
    final wc = waistConfig;
    final aw = wc.addressWidth;
    final wBits = wc.dataWidth;
    final wBytes = wBits ~/ 8;
    final lw = _log2(wBytes);
    final lb = m.byteBits;
    final ba = m.burstAddrBits;
    final words = m.burstBytes ~/ wBytes;
    final mw = _w(words);
    final burstBits = 8 * dfi.dataWidth;
    final p = 'w$k';
    Logic n(String s, [int width = 1]) => Logic(name: '${p}_$s', width: width);

    // Request state.
    final busy = n('busy');
    final isWr = n('is_write');
    final id = n('id', wc.idWidth);
    final cur = n('cur', aw);
    final left = n('left', 9);
    final size = n('size', 3);
    final burst = n('burst', 2);
    final wmask = n('wrap_mask', aw);
    final errAcc = n('err_acc');

    // Beat geometry at cur.
    final curX = cur.zeroExtend(ax);
    final bAddr = (curX >>> lb).named('${p}_baddr');
    final wi = words == 1
        ? Const(0)
        : (cur >>> lw).getRange(0, mw).named('${p}_wi');
    final bad = bAddr
        .zeroExtend(max(ax, limit.width))
        .gte(limit.zeroExtend(max(ax, limit.width)))
        .named('${p}_bad');
    final bytes = (Const(1, width: 8) << size).zeroExtend(aw);
    final fixed = burst.eq(0);
    final wrap = burst.eq(2);
    final full = size.gte(lw);

    Logic advance(Logic nBeats) {
      final step = (nBeats.zeroExtend(aw) << size).named('${p}_step');
      final aligned = cur & ~(bytes - 1);
      final incr = aligned + step;
      final wrapped = (cur & ~wmask) | ((cur + step) & wmask);
      return mux<Logic>(fixed, cur, mux<Logic>(wrap, wrapped, incr));
    }

    final reqFire = w.reqValid & w.reqReady;
    final reqFireEarly = reqFire;
    final reqWrapEarly =
        ((w.reqLen.zeroExtend(aw) << w.reqSize) |
                ((Const(1, width: 8) << w.reqSize).zeroExtend(aw) - 1))
            .named('${p}_req_wrap');
    final outFifoPush = n('out_push');
    final outData = n('out_data', entryW);

    // Read side: one burst per cycle.
    final robN = front.robDepth;
    final rw = _w(robN);
    final head = n('rob_head', rw);
    final tail = n('rob_tail', rw);
    final cnt = n('rob_count', robN.bitLength);
    final done = [for (var i = 0; i < robN; i++) n('rob_done$i')];
    final mFirst = [for (var i = 0; i < robN; i++) n('rob_first$i', mw)];
    final mLast = [for (var i = 0; i < robN; i++) n('rob_last_n$i', mw)];
    final mEnd = [for (var i = 0; i < robN; i++) n('rob_end$i')];
    final mErr = [for (var i = 0; i < robN; i++) n('rob_err$i')];
    final mId = [for (var i = 0; i < robN; i++) n('rob_id$i', wc.idWidth)];
    // Read data sits in LUT RAM slots, one more than the entries. An entry
    // keeps the slot of its data, a follower the slot of its leader and a hit
    // on the hold the slot of the hold.
    final slotN = robN + 1;
    final slw = _w(slotN);
    final src = [for (var i = 0; i < robN; i++) n('rob_src$i', slw)];
    final occ = [for (var i = 0; i < robN; i++) n('rob_occ$i')];
    final holdSlot = n('hold_slot', slw);
    final robFree = cnt.lt(robN);

    final room = (Const(words, width: mw + 1) - wi.zeroExtend(mw + 1)).named(
      '${p}_room',
    );
    // Beats to the wrap bound. Only a full width WRAP uses it, so the shift
    // is by the waist width. A WRAP has at most 16 beats.
    final toWrap =
        ((((~cur & wmask) >>> lw).getRange(0, min(5, aw - lw)).zeroExtend(6)) +
                1)
            .named('${p}_to_wrap');
    Logic minOf(Logic a, Logic b) => mux<Logic>(a.lt(b), a, b);
    // Beats this burst may take: to the burst end, and to the wrap bound for
    // WRAP. The request ends here when fewer beats are left.
    final xw = max(10, aw + 1);
    // The span of the current burst is a flop. A request sets it from its
    // fields, and a step that leaves the request open recomputes it from the
    // new cur in the next cycle, before the next step.
    const spw = 6;
    final spanQ = n('span_q', spw);
    final spanV = n('span_v');
    Logic spanOf(Logic a, Logic wm, Logic fx, Logic fl, Logic wr) {
      final aw2 = min(a.width, 12);
      final al = a.getRange(0, aw2);
      final wml = wm.getRange(0, aw2);
      final wiA = words == 1 ? Const(0, width: mw) : al.getRange(lw, lw + mw);
      final roomA = Const(words, width: spw) - wiA.zeroExtend(spw);
      final twA =
          ((((~al & wml) >>> lw)
                      .getRange(0, min(5, aw2 - lw))
                      .zeroExtend(spw)) +
                  1)
              .named('${p}_span_wrap');
      return mux<Logic>(
        fx | ~fl,
        Const(1, width: spw),
        mux<Logic>(wr, minOf(roomA, twA), roomA),
      );
    }

    // A request takes the span of an INCR or FIXED burst at once. A WRAP
    // request leaves the span to the step after it, from the flops.
    final spanReq = spanOf(
      w.reqAddr,
      Const(0, width: aw),
      w.reqBurst.eq(0),
      w.reqSize.gte(lw),
      Const(0),
    ).named('${p}_span_req');
    final spanCur = spanOf(
      cur,
      wmask,
      fixed,
      full,
      wrap,
    ).named('${p}_span_cur');
    // Whether the burst of [spanQ] ends the request is a flop, set with the
    // span, so the request ready and the output pop wait for no compare.
    final lastRd = n('rd_last_q');
    final nrSmall = mux<Logic>(
      lastRd,
      (left.zeroExtend(xw) + 1).getRange(0, mw + 1),
      spanQ.getRange(0, mw + 1),
    ).named('${p}_rd_beats');
    // The address after a read step, without the beat count: the next burst
    // for INCR, the wrap bound or the next burst inside it for WRAP.
    final nextBurst = (((curX >>> lb) + 1) << lb)
        .getRange(0, aw)
        .named('${p}_next_burst');
    final wrapLow = (cur & ~wmask).named('${p}_wrap_low');
    final wrapHit = toWrap
        .zeroExtend(max(toWrap.width, room.width))
        .lte(room.zeroExtend(max(toWrap.width, room.width)));
    final fullNext = mux<Logic>(
      wrap,
      mux<Logic>(wrapHit, wrapLow, wrapLow | (nextBurst & wmask)),
      nextBurst,
    );
    final outReady = n('out_ready');
    // The last burst this waist read. A read of it needs no DRAM command.
    final hValid = n('hold_valid');
    final hAddr = n('hold_addr', ax);
    // The last read sent to DRAM. A read of the same burst while it is out
    // follows it and takes its data.
    final lValid = n('lead_valid');
    final lAddr = n('lead_addr', ax);
    final lIdx = n('lead_idx', rw);
    // A read step only records the burst. The next cycle decides from flops
    // whether it is past the size, takes the kept burst, follows the read
    // out, or goes to DRAM, and pushes it then. So a step needs room for two
    // entries in the out FIFO.
    final rdStep = (busy & ~isWr & robFree & outReady & spanV).named(
      '${p}_rd_step',
    );
    final aV = n('alloc_v');
    final aIdx = n('alloc_idx', rw);
    final aAddr = n('alloc_addr', ax);
    final aStale = n('alloc_stale');
    final aFirst = n('alloc_first', mw);
    final aLast = n('alloc_last_n', mw);
    final aEnd = n('alloc_end');
    final aId = n('alloc_id', wc.idWidth);
    final toDram = n('to_dram');

    // Response side. The head and the word in it are one-hot flops.
    final headOh = [for (var i = 0; i < robN; i++) n('head_oh$i')];
    final wordOh = [for (var j = 0; j < words; j++) n('word_oh$j')];
    final hDone = ddr3AndOr(headOh, done);
    final bk = n('beat', mw);
    final hLastN = ddr3AndOr(headOh, mLast);
    final hEnd = ddr3AndOr(headOh, mEnd);
    final hErr = ddr3AndOr(headOh, mErr);
    final hId = ddr3AndOr(headOh, mId);
    final headSrc = ddr3AndOr(headOh, src);
    final headData = n('head_data', burstBits);
    final wordsOf = [
      for (var j = 0; j < words; j++)
        headData.getRange(j * wBits, (j + 1) * wBits),
    ];
    final beatData = words == 1 ? wordsOf[0] : ddr3AndOr(wordOh, wordsOf);
    final finalBeat = bk.eq(hLastN);
    w.rdataValid <= hDone;
    w.rdataId <= hId;
    w.rdataData <= beatData & (hDone & ~hErr).replicate(wBits);
    w.rdataErr <= hErr;
    w.rdataLast <= hEnd & finalBeat;
    w.rdataExOkay <= Const(0);
    final rdFire = w.rdataValid & w.rdataReady;
    final retire = rdFire & finalBeat;

    final retMine = ww == 0
        ? rdRetValid
        : rdRetValid & rdRetTag.getRange(iw).eq(Const(k, width: ww));
    final retIdx = rdRetTag.getRange(0, rw);
    final allocIdx = tail;

    // Write side.
    Logic? wrDataOut;
    Logic? wrMaskOut;
    final wrConds = <Conditional>[];
    final wrResets = <Conditional>[];
    Logic wrStep = Const(0);
    Logic wrClose = Const(0);
    // The last beat of a write is a flop, so the take of a beat does not
    // wait for a compare of the beat count.
    final wrLast = n('wr_last_q');
    wrResets.add(wrLast < 0);
    Logic wrSlot = Const(0, width: iw);
    final wrespPush = n('wresp_push');
    const wrespDepth = 4;
    final wrespFifo = HarborRegFifo(
      name: '${p}_wresp',
      clk: clk,
      reset: reset,
      depth: wrespDepth,
      pushValid: wrespPush,
      pushData: [id, readOnly ? Const(1) : errAcc | bad].rconcat(),
      popReady: w.wrespValid & w.wrespReady,
    );
    Logic wrespDone = Const(1);
    if (!readOnly) {
      final sN = front.writeSlots;
      final sw = _w(sN);
      final free = [for (var i = 0; i < sN; i++) n('slot_free$i')];
      final open = n('wr_open');
      final slot = n('wr_slot', sw);
      final (anyFree, freeIdx) = ddr3First(free);
      // Beats a whole burst takes, and the beats of the first burst of a
      // request. A beat that would write a byte twice starts a new burst:
      // FIXED has one beat in a burst, a WRAP inside one burst has the beats
      // of its window, and INCR or a wider WRAP has the beats to the burst
      // end.
      final sw2 = lb + 1;
      (Logic, Logic) spans(Logic low, Logic sz, Logic fx, Logic wr, Logic wm) {
        final whole = (Const(m.burstBytes, width: sw2) >>> sz).named(
          '${p}_span_whole',
        );
        final inWin =
            wr &
            wm
                .zeroExtend(max(wm.width, sw2))
                .lt(Const(m.burstBytes, width: max(wm.width, sw2)));
        final win = ((wm.getRange(0, sw2) + Const(1, width: sw2)) >>> sz);
        final fullN = mux<Logic>(
          fx,
          Const(1, width: sw2),
          mux<Logic>(inWin, win, whole),
        );
        final firstN = mux<Logic>(
          fx | inWin,
          fullN,
          whole - (low.zeroExtend(sw2) >>> sz),
        );
        return (fullN, firstN);
      }

      // Beats left in the open burst, this one included, and the close of
      // the current beat. Both are flops, so a take does not wait for a
      // compare.
      final closeQ = n('close_q');
      final beatsLeft = n('beats_left', sw2);
      final beatsFull = n('beats_full', sw2);
      final (reqFull, reqFirst) = spans(
        w.reqAddr.getRange(0, lb),
        w.reqSize,
        w.reqBurst.eq(0),
        w.reqBurst.eq(2),
        reqWrapEarly,
      );
      wrClose = (wrLast | closeQ).named('${p}_wr_close');
      final useSlot = mux<Logic>(open, slot, freeIdx).named('${p}_use_slot');
      final wready =
          (busy &
                  isWr &
                  (open | anyFree) &
                  outReady &
                  ~aV &
                  (~wrLast | wrespFifo.pushReady))
              .named('${p}_wdata_ready');
      w.wdataReady <= wready;
      wrStep = (wready & w.wdataValid).named('${p}_wr_step');
      wrConds.add(
        If.block([
          Iff(reqFireEarly, [
            beatsFull < reqFull,
            beatsLeft < reqFirst,
            closeQ < reqFirst.eq(1),
          ]),
          ElseIf(wrStep, [
            If(
              closeQ,
              then: [beatsLeft < beatsFull, closeQ < beatsFull.eq(1)],
              orElse: [beatsLeft < beatsLeft - 1, closeQ < beatsLeft.eq(2)],
            ),
          ]),
        ]),
      );
      wrResets.addAll([closeQ < 0, beatsLeft < 0, beatsFull < 0]);
      wrSlot = useSlot.zeroExtend(iw);
      // A beat lands in its slot one cycle after it is taken, from these
      // registers, so the take does not fan out to every slot bit. The
      // scheduler fetches a slot only after its burst is in a bank queue,
      // which is later.
      final bV = n('beat_v');
      final bSlot = n('beat_slot', sw);
      final bWi = n('beat_wi', mw);
      final bOpen = n('beat_open');
      final bData = n('beat_data', wBits);
      final bStrb = n('beat_strb', wBytes);
      wrConds.addAll([
        bV < wrStep,
        If(
          wrStep,
          then: [
            bSlot < useSlot,
            bWi < wi,
            bOpen < open,
            bData < w.wdataData,
            bStrb < w.wdataStrb,
          ],
        ),
      ]);
      wrResets.add(bV < 0);
      final fetchIdx = wrFetchTag.getRange(0, sw);
      final freeIdx2 = wrFreeTag.getRange(0, sw);
      final nullIdx = nullSlot.getRange(0, sw);
      for (var i = 0; i < sN; i++) {
        final ic = Const(i, width: sw);
        wrConds.add(
          If.block([
            Iff(wrStep & ~open & freeIdx.eq(ic), [free[i] < 0]),
            ElseIf((wrFree & freeIdx2.eq(ic)) | (nullFree & nullIdx.eq(ic)), [
              free[i] < 1,
            ]),
          ]),
        );
        wrResets.add(free[i] < 1);
      }
      // Each WRESP entry keeps the slots in use when its last beat came in.
      // The scheduler fetches the data of a slot one cycle before the data
      // goes on the DFI, and a burst past the size frees its slot. The entry
      // is done one cycle after its mask is clear, when the last data of
      // the write is on the DFI. Masks only clear, so the flag stays true.
      final gone = [
        for (var i = 0; i < sN; i++)
          (wrFree & freeIdx2.eq(Const(i, width: sw))) |
              (nullFree & nullIdx.eq(Const(i, width: sw))),
      ].rconcat();
      final taken = [
        for (var i = 0; i < sN; i++) ~free[i] | useSlot.eq(Const(i, width: sw)),
      ].rconcat();
      const rN = wrespDepth;
      final pend = [for (var e = 0; e < rN; e++) n('wresp_pend$e', sN)];
      final clear = [for (var e = 0; e < rN; e++) n('wresp_clear$e')];
      final pushAt = ddr3Decode(wrespFifo.writeIndex, rN);
      wrConds.addAll([
        for (var e = 0; e < rN; e++) ...[
          pend[e] < mux<Logic>(wrespPush & pushAt[e], taken, pend[e]) & ~gone,
          clear[e] < ~(wrespPush & pushAt[e]) & ~pend[e].or(),
        ],
      ]);
      wrResets.addAll([
        for (final x in pend) x < 0,
        for (final x in clear) x < 0,
      ]);
      wrespDone = ddr3Pick(clear, wrespFifo.readIndex);
      wrConds.addAll([
        If(
          wrStep,
          then: [
            open < ~wrClose,
            If(~open, then: [slot < freeIdx]),
          ],
        ),
      ]);
      wrResets.addAll([open < 0, slot < 0]);
      // The slots are LUT RAM, one data and one mask RAM for each word of the
      // burst, with an enable for each byte. A beat lands one cycle after it
      // is taken, from the beat registers. The first beat of a burst sets
      // the mask of every byte, a later beat clears the mask of its bytes.
      final dataWords = <Logic>[];
      final maskWords = <Logic>[];
      for (var j = 0; j < words; j++) {
        final hitWord = words == 1 ? Const(1) : bWi.eq(Const(j, width: mw));
        final dEn = [
          for (var l = 0; l < wBytes; l++) bV & hitWord & bStrb[l],
        ].rconcat();
        final mEn = [
          for (var l = 0; l < wBytes; l++)
            bV & mux<Logic>(hitWord, ~bOpen | bStrb[l], ~bOpen),
        ].rconcat();
        final mData = [
          for (var l = 0; l < wBytes; l++) ~(hitWord & bStrb[l]),
        ].rconcat();
        dataWords.add(
          Ddr3LaneRam(
            clk,
            laneWidth: 8,
            lanes: wBytes,
            depth: sN,
            wrEn: dEn,
            wrAddr: bSlot,
            wrData: bData,
            rdAddr: fetchIdx,
            name: '${p}_slot_data$j',
          ).rdData,
        );
        maskWords.add(
          Ddr3LaneRam(
            clk,
            laneWidth: 1,
            lanes: wBytes,
            depth: sN,
            wrEn: mEn,
            wrAddr: bSlot,
            wrData: mData,
            rdAddr: fetchIdx,
            name: '${p}_slot_mask$j',
          ).rdData,
        );
      }
      final md = maskWords.rconcat();
      final dd = dataWords.rconcat();
      final keepBits = [
        for (var b = 0; b < m.burstBytes; b++) (~md[b]).replicate(8),
      ].rconcat();
      wrDataOut = (switch (front.maskedFill) {
        Ddr3MaskedFill.zero => dd & keepBits,
        Ddr3MaskedFill.ones => dd | ~keepBits,
        Ddr3MaskedFill.raw => dd,
      }).named('${p}_wr_data');
      wrMaskOut = md;
    } else {
      // A write here gets WRESP_ERR once its beats are in.
      final wready = (busy & isWr & (~wrLast | wrespFifo.pushReady)).named(
        '${p}_wdata_ready',
      );
      w.wdataReady <= wready;
      wrStep = (wready & w.wdataValid).named('${p}_wr_step');
    }

    // Burst entries to the stage: write, null, burst address, slot.
    // Every read step pushes an entry, marked null when the burst needs no
    // DRAM read, so the push does not wait on the hold and lead compares.
    outFifoPush <= (readOnly ? Const(0) : wrStep & wrClose) | aV;
    outData <=
        mux<Logic>(
          aV,
          [
            Const(0),
            ~toDram,
            aAddr.getRange(0, ba),
            aIdx.zeroExtend(iw),
          ].rconcat(),
          [Const(1), bad, bAddr.getRange(0, ba), wrSlot].rconcat(),
        );
    final out = HarborRegFifo(
      name: '${p}_out',
      clk: clk,
      reset: reset,
      depth: 3,
      pushValid: outFifoPush,
      pushData: outData,
      popReady: outPop,
    );
    outReady <= out.count.lt(2);
    wrespPush <= wrStep & wrLast;
    w.wrespValid <= wrespFifo.popValid & wrespDone;
    w.wrespId <= wrespFifo.popData.getRange(0, wc.idWidth);
    w.wrespErr <= wrespFifo.popData[wc.idWidth];
    w.wrespExOkay <= Const(0);

    // Requests.
    final rdFinish = rdStep & lastRd;
    final reqReady = (~busy | (~isWr & rdFinish)).named('${p}_req_ready');
    w.reqReady <= reqReady;
    final reqWrap = reqWrapEarly;

    final mStale = [for (var i = 0; i < robN; i++) n('rob_stale$i')];
    // A write drops kept data and marks reads out too old. Only the low
    // burst address bits are compared. A hit on other bits drops data that
    // was fine, and never keeps data that was not.
    const invBits = 12;
    final ib = min(ax, invBits);
    // The entries keep the low bits for the compares in flops, and the whole
    // address in a LUT RAM that the returned read reads.
    final mAddr = [for (var i = 0; i < robN; i++) n('rob_addr$i', ib)];
    Logic invHits(Logic a) => inv
        .map((e) => e.$1 & e.$2.getRange(0, ib).eq(a.getRange(0, ib)))
        .reduce((x, y) => x | y);
    final leadFill = (retMine & retIdx.eq(lIdx)).named('${p}_lead_fill');
    final retOh = ddr3Decode(retIdx, robN);
    final retSlot = ddr3AndOr(retOh, src);
    // The RAM write takes its slot and enable from the tag of the cycle
    // before, in kept flop copies, one copy for each group of RAM bits. The
    // slot of an entry does not change while its read is out.
    final nextMine = ww == 0
        ? rdRetNext
        : rdRetNext & rdRetNextTag.getRange(iw).eq(Const(k, width: ww));
    final nextSlot = ddr3AndOr(
      ddr3Decode(rdRetNextTag.getRange(0, rw), robN),
      src,
    );
    const groupBits = 64;
    final groups = <Logic>[];
    for (var lo = 0; lo < burstBits; lo += groupBits) {
      final gw = min(groupBits, burstBits - lo);
      final gi = lo ~/ groupBits;
      Logic keep(Logic d, String s) =>
          Ddr3KeepFlop(clk, reset, d, name: '${p}_rob_${s}_g$gi').q;
      final en = keep(nextMine, 'we');
      final addr = [
        for (var b = 0; b < slw; b++) keep(nextSlot[b], 'wa$b'),
      ].rconcat();
      groups.add(
        Ddr3TrainRam(
          clk,
          width: gw,
          depth: slotN,
          wrEn: en,
          wrAddr: addr,
          wrData: rdRetData.getRange(lo, lo + gw),
          rdAddr: headSrc,
          name: '${p}_rob_ram$gi',
        ).rdData,
      );
    }
    headData <= groups.rconcat();
    Logic fills(int i) => retMine & occ[i] & ~done[i] & src[i].eq(retSlot);
    // A reorder entry is written one cycle after its step, from these
    // registers, so the step does not fan out to every entry.
    final aOh = ddr3Decode(aIdx, robN);
    final aBad = n('alloc_bad');
    final hit = (aV & hValid & hAddr.eq(aAddr) & ~aBad).named('${p}_hold_hit');
    final follow = (aV & lValid & lAddr.eq(aAddr) & ~aBad & ~hit & ~leadFill)
        .named('${p}_follow');
    toDram <= aV & ~aBad & ~hit & ~follow;
    // The slot a new entry takes: the first slot that no entry and not the
    // hold uses, the slot of the leader it follows, or the slot of the hold.
    final live = [
      for (var sl = 0; sl < slotN; sl++)
        [
          for (var i = 0; i < robN; i++) occ[i] & src[i].eq(sl),
          holdSlot.eq(sl),
        ].reduce((a, b) => a | b),
    ];
    final (_, freeSlot) = ddr3First([for (final l in live) ~l]);
    final leadSlot = ddr3AndOr(ddr3Decode(lIdx, robN), src);
    final srcNew = mux<Logic>(
      hit,
      holdSlot,
      mux<Logic>(follow, leadSlot, freeSlot),
    ).named('${p}_src_new');
    final rdNext = <Conditional>[
      aV < rdStep,
      If(
        rdStep,
        then: [
          aIdx < allocIdx,
          aAddr < bAddr,
          aBad < bad,
          aStale < invHits(bAddr),
          aFirst < wi,
          aLast < (nrSmall - 1).getRange(0, mw),
          aEnd < lastRd,
          aId < id,
        ],
      ),
    ];
    for (var i = 0; i < robN; i++) {
      // A write to the burst while its read is out makes the read data
      // too old to keep. Allocation below wins.
      rdNext.add(
        If.block([
          Iff(aV & aOh[i], [occ[i] < 1]),
          ElseIf(retire & headOh[i], [occ[i] < 0]),
        ]),
      );
      rdNext.add(If(invHits(mAddr[i]), then: [mStale[i] < 1]));
      rdNext.add(
        If.block([
          Iff(aV & aOh[i], [
            done[i] < aBad | hit,
            mAddr[i] < aAddr.getRange(0, ib),
            mStale[i] < aStale | invHits(aAddr),
            src[i] < srcNew,
            mFirst[i] < aFirst,
            mLast[i] < aLast,
            mEnd[i] < aEnd,
            mErr[i] < aBad,
            mId[i] < aId,
          ]),
          ElseIf(fills(i), [done[i] < 1]),
          ElseIf(retire & headOh[i], [done[i] < 0]),
        ]),
      );
    }
    final retAddr = Ddr3TrainRam(
      clk,
      width: ax,
      depth: robN,
      wrEn: aV,
      wrAddr: aIdx,
      wrData: aAddr,
      rdAddr: retIdx,
      name: '${p}_rob_addr_ram',
    ).rdData;
    final retStale = ddr3AndOr(retOh, mStale);
    rdNext.add(
      If.block([
        Iff(retMine, [
          holdSlot < retSlot,
          hAddr < retAddr,
          hValid < ~retStale & ~invHits(retAddr),
        ]),
        ElseIf(invHits(hAddr), [hValid < 0]),
      ]),
    );
    rdNext.add(
      If.block([
        Iff(toDram, [lValid < 1, lAddr < aAddr, lIdx < aIdx]),
        ElseIf(leadFill | invHits(lAddr), [lValid < 0]),
      ]),
    );
    // Next head and word, from the values the entries have next cycle.
    final nextHeadOh = [
      for (var i = 0; i < robN; i++)
        mux<Logic>(retire, headOh[(i + robN - 1) % robN], headOh[i]),
    ];
    final firstNext = ddr3AndOr(nextHeadOh, [
      for (var i = 0; i < robN; i++) mux<Logic>(aV & aOh[i], aFirst, mFirst[i]),
    ]);
    final bkNext = mux<Logic>(
      retire,
      Const(0, width: mw),
      mux<Logic>(rdFire, bk + 1, bk),
    );
    final nextWordOh = ddr3Decode((firstNext + bkNext).getRange(0, mw), words);
    Sequential(clk, [
      If(
        reset,
        then: [
          busy < 0,
          isWr < 0,
          errAcc < 0,
          head < 0,
          for (var i = 0; i < robN; i++) headOh[i] < (i == 0 ? 1 : 0),
          for (var j = 0; j < words; j++) wordOh[j] < 0,
          tail < 0,
          cnt < 0,
          bk < 0,
          for (final d in done) d < 0,
          hValid < 0,
          hAddr < 0,
          for (final a in mAddr) a < 0,
          for (final x in mStale) x < 0,
          for (final x in src) x < 0,
          for (final x in occ) x < 0,
          holdSlot < 0,
          lValid < 0,
          lAddr < 0,
          lIdx < 0,
          aV < 0,
          aAddr < 0,
          ...wrResets,
        ],
        orElse: [
          ...rdNext,
          ...wrConds,
          If(
            rdStep,
            then: [
              tail <
                  mux<Logic>(tail.eq(robN - 1), Const(0, width: rw), tail + 1),
            ],
          ),
          If(
            retire,
            then: [
              head <
                  mux<Logic>(head.eq(robN - 1), Const(0, width: rw), head + 1),
            ],
          ),
          for (var i = 0; i < robN; i++) headOh[i] < nextHeadOh[i],
          if (words > 1)
            for (var j = 0; j < words; j++) wordOh[j] < nextWordOh[j],
          cnt <
              cnt + rdStep.zeroExtend(cnt.width) - retire.zeroExtend(cnt.width),
          If(
            rdFire,
            then: [bk < mux<Logic>(finalBeat, Const(0, width: mw), bk + 1)],
          ),
          If.block([
            Iff(reqFire, [
              busy < 1,
              isWr < w.reqWrite,
              id < w.reqId,
              cur < w.reqAddr,
              left < w.reqLen.zeroExtend(9),
              wrLast < w.reqLen.eq(0),
              size < w.reqSize,
              burst < w.reqBurst,
              wmask < reqWrap,
              errAcc < 0,
            ]),
            ElseIf(rdStep, [
              cur <
                  mux<Logic>(
                    fixed | ~full,
                    advance(Const(1, width: 1)),
                    fullNext,
                  ),
              left < (left - spanQ.zeroExtend(9)),
              If(lastRd, then: [busy < 0]),
            ]),
            ElseIf(wrStep, [
              cur < advance(Const(1, width: 1)),
              left < left - 1,
              wrLast < left.eq(1),
              errAcc < errAcc | bad,
              If(wrLast, then: [busy < 0]),
            ]),
          ]),
        ],
      ),
    ]);

    Sequential(clk, [
      If(
        reset,
        then: [spanV < 0, spanQ < 1, lastRd < 0],
        orElse: [
          If.block([
            Iff(reqFire, [
              spanQ < spanReq,
              spanV < ~w.reqBurst.eq(2),
              lastRd < w.reqLen.zeroExtend(xw).lt(spanReq.zeroExtend(xw)),
            ]),
            ElseIf(rdStep & ~lastRd, [spanV < 0]),
            ElseIf(~spanV, [
              spanQ < spanCur,
              spanV < 1,
              lastRd < left.zeroExtend(xw).lt(spanCur.zeroExtend(xw)),
            ]),
          ]),
        ],
      ),
    ]);

    final err = ((aV & aBad) | (wrStep & ~Const(readOnly ? 1 : 0) & bad)).named(
      '${p}_addr_err',
    );
    final pushW = (wrStep & wrClose & ~bad).named('${p}_wr_push');
    // The head WRESP asks for a drain after it waited flushWait cycles, so
    // writes that come close together still go out in one drain.
    const flushWait = 16;
    final waitN = n('wresp_wait', _w(flushWait + 1));
    final waiting = wrespFifo.popValid & ~wrespDone & ~(busy & isWr);
    final flush = waitN.eq(flushWait);
    Sequential(clk, [
      waitN <
          mux<Logic>(
            reset | ~waiting,
            Const(0, width: waitN.width),
            mux<Logic>(flush, waitN, waitN + 1),
          ),
    ]);
    return (
      out: out,
      err: err,
      wrData: wrDataOut,
      wrMask: wrMaskOut,
      inv: readOnly ? Const(0) : pushW,
      invAddr: bAddr,
      flush: flush,
    );
  }
}
