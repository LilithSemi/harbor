/// DDR3 front end: memory waists to burst requests and back.
library;

import 'dart:math';

import 'package:rohd/rohd.dart';

import '../../bus/port/memory_waist.dart';
import '../../bus/port/reg_fifo.dart';
import 'ddr3_bank_machine.dart';
import 'ddr3_dfi.dart';
import 'ddr3_timers.dart';

int _w(int n) => n <= 2 ? 1 : (n - 1).bitLength;

int _log2(int n) => n.bitLength - 1;

/// Build options of [Ddr3Front].
class Ddr3FrontConfig {
  /// Read bursts each waist holds for reorder.
  final int robDepth;

  /// Write bursts waist 0 holds until the scheduler sends them.
  final int writeSlots;

  const Ddr3FrontConfig({this.robDepth = 8, this.writeSlots = 4});

  String get tag => 'o${robDepth}_s$writeSlots';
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
/// WRESP goes out when every burst of the write is in a bank queue. A bank
/// queue never holds a read and a write to one address together, so a read
/// the scheduler takes later sees the write.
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
  Logic get enqRow => output('enq_row');
  Logic get enqCol => output('enq_col');
  Logic get enqTag => output('enq_tag');
  Logic get wrData => output('wr_data');
  Logic get wrMask => output('wr_mask');
  Logic get addrErr => output('addr_err');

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
         definitionName:
             'Ddr3Front_${dfi.tag}_a${waist.first.config.addressWidth}'
             '_d${waist.first.config.dataWidth}'
             '_i${waist.first.config.idWidth}_w${waist.length}_${front.tag}',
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

    // Size in bursts, registered.
    final ax = max(wc.addressWidth, lb + ba + 1);
    final lw = max(ax - lb, 16 + 20 - lb) + 1;
    final limit = Logic(name: 'size_bursts', width: lw);
    Sequential(clk, [limit < (gSize.zeroExtend(lw) << (20 - lb))]);

    // Entries: write, null, last of a write, burst address, slot.
    final entryW = 3 + ba + iw;
    final outs = <HarborRegFifo>[];
    final outPop = [for (var k = 0; k < waists; k++) Logic(name: 'out_pop$k')];
    final accLast = [
      for (var k = 0; k < waists; k++) Logic(name: 'acc_last$k'),
    ];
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
        accLast: accLast[k],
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
        inv: inv,
      );
      outs.add(r.out);
      errs.add(r.err);
      if (k == 0) {
        wrDataOut = r.wrData!;
        wrMaskOut = r.wrMask!;
        invPush <= r.inv;
        invPushAddr <= r.invAddr;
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
    final picked = ddr3AndOr(oh, [for (final o in outs) o.popData]);
    final selIdx = ddr3AndOr(oh, [
      for (var k = 0; k < waists; k++) Const(k, width: pw),
    ]);
    final stagePop = Logic(name: 'stage_pop');
    final stage = HarborRegFifo(
      name: 'stage',
      clk: clk,
      reset: reset,
      depth: 2,
      pushValid: anyV,
      pushData: [picked, selIdx].rconcat(),
      popReady: stagePop,
    );
    for (var k = 0; k < waists; k++) {
      outPop[k] <= anyV & stage.pushReady & oh[k];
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
    final hLast = e[2];
    final hAddr = e.getRange(3, 3 + ba);
    final hIdx = e.getRange(3 + ba, 3 + ba + iw);
    final hWaist = e.getRange(entryW, entryW + pw);
    stagePop <= stage.popValid & enqReady;
    for (var k = 0; k < waists; k++) {
      accLast[k] <= stagePop & hWrite & hLast & hWaist.eq(Const(k, width: pw));
    }
    nullFree <= stagePop & hWrite & hNull & hWaist.eq(Const(0, width: pw));
    nullSlot <= hIdx;
    invEnq <= stagePop & hWrite & ~hNull;
    invEnqAddr <= hAddr.zeroExtend(ax);

    // Decode with the run time geometry. Each column and row width the
    // build allows is one mux leg.
    final bw = m.bankBits;
    final cMax = dfi.colWidth - 3;
    final rMax = dfi.rowWidth;
    final (cLo, _) = Ddr3GeomField.colWidth.range(
      Ddr3Geometry.fromConfigDfi(dfi),
    );
    final (rLo, _) = Ddr3GeomField.rowWidth.range(
      Ddr3Geometry.fromConfigDfi(dfi),
    );
    final padded = hAddr.zeroExtend(ba + cMax + rMax + 2);
    final colLegs = <Logic>[];
    final colSel = <Logic>[];
    final rowLegs = <Logic>[];
    for (var cw = cLo; cw <= dfi.colWidth; cw++) {
      final cb = cw - 3;
      colSel.add(gCol.eq(Const(cw, width: gCol.width)));
      colLegs.add(padded.getRange(bw, bw + cb).zeroExtend(cMax));
      rowLegs.add(padded.getRange(bw + cb, bw + cb + rMax));
    }
    final rowSel = <Logic>[];
    final rowMasks = <Logic>[];
    for (var rw = rLo; rw <= rMax; rw++) {
      rowSel.add(gRow.eq(Const(rw, width: gRow.width)));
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
          legs.add(colSel[ci] & rowSel[ri] & padded[bit]);
        }
      }
      dRank = (legs.reduce((a, b) => a | b) & gRanks.gt(1)).named('dec_rank');
    }

    addOutput('enq_valid') <= stage.popValid;
    addOutput('enq_null') <= hNull;
    addOutput('enq_write') <= hWrite;
    addOutput('enq_rank', width: dfi.rankWidth) <=
        dRank.zeroExtend(dfi.rankWidth);
    addOutput('enq_bank', width: bw) <= hAddr.getRange(0, bw);
    addOutput('enq_row', width: rMax) <= dRow;
    addOutput('enq_col', width: cMax) <= dCol;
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
  })
  _waist(
    int k,
    HarborMemoryWaist w,
    Logic clk,
    Logic reset, {
    required bool readOnly,
    required Logic outPop,
    required Logic accLast,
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
    final rData = [for (var i = 0; i < robN; i++) n('rob_data$i', burstBits)];
    final robFree = cnt.lt(robN);

    final room = (Const(words, width: mw + 1) - wi.zeroExtend(mw + 1)).named(
      '${p}_room',
    );
    final toWrap = (((~cur & wmask) >>> size) + 1).named('${p}_to_wrap');
    Logic minOf(Logic a, Logic b) => mux<Logic>(a.lt(b), a, b);
    final leftW = left.zeroExtend(max(10, aw + 1)) + 1;
    final roomX = room.zeroExtend(leftW.width);
    var nr = minOf(roomX, leftW);
    nr = mux<Logic>(wrap, minOf(nr, toWrap.zeroExtend(leftW.width)), nr);
    nr = mux<Logic>(
      fixed | ~full,
      Const(1, width: leftW.width),
      nr,
    ).named('${p}_rd_beats');
    final nrSmall = nr.getRange(0, mw + 1);
    final lastRd = leftW.eq(nr).named('${p}_rd_last');
    final outReady = n('out_ready');
    // The last burst this waist read. A read of it needs no DRAM command.
    final hValid = n('hold_valid');
    final hAddr = n('hold_addr', ax);
    final hData = n('hold_data', burstBits);
    final hit = (hValid & hAddr.eq(bAddr) & ~bad).named('${p}_hold_hit_now');
    // The last read sent to DRAM. A read of the same burst while it is out
    // follows it and takes its data.
    final lValid = n('lead_valid');
    final lAddr = n('lead_addr', ax);
    final lIdx = n('lead_idx', rw);
    final follow = n('follow');
    final rdStep = (busy & ~isWr & robFree & (bad | hit | follow | outReady))
        .named('${p}_rd_step');

    // Response side.
    final headOh = ddr3Decode(head, robN);
    final hDone = ddr3AndOr(headOh, done);
    final bk = n('beat', mw);
    final hFirst = ddr3AndOr(headOh, mFirst);
    final hLastN = ddr3AndOr(headOh, mLast);
    final hEnd = ddr3AndOr(headOh, mEnd);
    final hErr = ddr3AndOr(headOh, mErr);
    final hId = ddr3AndOr(headOh, mId);
    final headData = ddr3AndOr(headOh, rData);
    final word = words == 1
        ? Const(0)
        : (hFirst + bk).getRange(0, mw).named('${p}_word');
    final wordsOf = [
      for (var j = 0; j < words; j++)
        headData.getRange(j * wBits, (j + 1) * wBits),
    ];
    final beatData = words == 1 ? wordsOf[0] : ddr3Pick(wordsOf, word);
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
    final wrLast = left.eq(0);
    Logic wrSlot = Const(0, width: iw);
    final wrespPush = n('wresp_push');
    final wrespFifo = HarborRegFifo(
      name: '${p}_wresp',
      clk: clk,
      reset: reset,
      depth: 4,
      pushValid: wrespPush,
      pushData: [id, readOnly ? Const(1) : errAcc | bad].rconcat(),
      popReady: w.wrespValid & w.wrespReady,
    );
    final acc = n('wresp_ok', 4);
    if (!readOnly) {
      final sN = front.writeSlots;
      final sw = _w(sN);
      final free = [for (var i = 0; i < sN; i++) n('slot_free$i')];
      final open = n('wr_open');
      final slot = n('wr_slot', sw);
      final used = n('wr_used', m.burstBytes);
      final (anyFree, freeIdx) = ddr3First(free);
      final sData = [
        for (var i = 0; i < sN; i++)
          [for (var j = 0; j < words; j++) n('slot${i}_w$j', wBits)],
      ];
      final sMask = [
        for (var i = 0; i < sN; i++)
          [for (var j = 0; j < words; j++) n('slot${i}_m$j', wBytes)],
      ];
      // Bytes of the burst a beat at [a] covers.
      Logic burstBytesOf(Logic a, Logic wIdx) {
        final lanes = harborLaneMask(a, size, wBytes);
        return [
          for (var j = 0; j < words; j++)
            lanes &
                (words == 1 ? Const(1) : wIdx.eq(Const(j, width: mw)))
                    .replicate(wBytes),
        ].rconcat();
      }

      final next1 = advance(Const(1, width: 1));
      final nextX = next1.zeroExtend(ax);
      final nextWi = words == 1 ? Const(0) : (next1 >>> lw).getRange(0, mw);
      final bytesNow = burstBytesOf(cur, wi).named('${p}_bytes_now');
      final usedNow =
          (mux<Logic>(open, used, Const(0, width: m.burstBytes)) | bytesNow)
              .named('${p}_used_now');
      final newBurst =
          ~(nextX >>> lb).eq(bAddr) |
          (burstBytesOf(next1, nextWi) & usedNow).or();
      wrClose = (wrLast | newBurst).named('${p}_wr_close');
      final useSlot = mux<Logic>(open, slot, freeIdx).named('${p}_use_slot');
      final wready =
          (busy &
                  isWr &
                  (open | anyFree) &
                  (~wrClose | outReady) &
                  (~wrLast | wrespFifo.pushReady))
              .named('${p}_wdata_ready');
      w.wdataReady <= wready;
      wrStep = (wready & w.wdataValid).named('${p}_wr_step');
      wrSlot = useSlot.zeroExtend(iw);
      final strbBits = [
        for (var b = 0; b < wBytes; b++) w.wdataStrb[b].replicate(8),
      ].rconcat();
      final fetchIdx = wrFetchTag.getRange(0, sw);
      final freeIdx2 = wrFreeTag.getRange(0, sw);
      final nullIdx = nullSlot.getRange(0, sw);
      for (var i = 0; i < sN; i++) {
        final ic = Const(i, width: sw);
        final here = wrStep & useSlot.eq(ic);
        for (var j = 0; j < words; j++) {
          final jc = Const(j, width: mw);
          final hitWord = words == 1 ? Const(1) : wi.eq(jc);
          wrConds.add(
            If.block([
              Iff(here & hitWord, [
                sData[i][j] <
                    (sData[i][j] & ~strbBits) | (w.wdataData & strbBits),
                sMask[i][j] <
                    mux<Logic>(
                          open,
                          sMask[i][j],
                          Const(1, width: wBytes, fill: true),
                        ) &
                        ~w.wdataStrb,
              ]),
              ElseIf(here & ~open, [
                sMask[i][j] < Const(1, width: wBytes, fill: true),
              ]),
            ]),
          );
        }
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
      wrConds.addAll([
        If(
          wrStep,
          then: [
            open < ~wrClose,
            used < usedNow,
            If(~open, then: [slot < freeIdx]),
          ],
        ),
      ]);
      wrResets.addAll([open < 0, slot < 0, used < 0]);
      final slotData = [for (var i = 0; i < sN; i++) sData[i].rconcat()];
      final slotMask = [for (var i = 0; i < sN; i++) sMask[i].rconcat()];
      final fetchOh = ddr3Decode(fetchIdx, sN);
      final md = ddr3AndOr(fetchOh, slotMask);
      final dd = ddr3AndOr(fetchOh, slotData);
      final keepBits = [
        for (var b = 0; b < m.burstBytes; b++) (~md[b]).replicate(8),
      ].rconcat();
      wrDataOut = (dd & keepBits).named('${p}_wr_data');
      wrMaskOut = md;
    } else {
      // A write here gets WRESP_ERR once its beats are in.
      final wready = (busy & isWr & (~wrLast | wrespFifo.pushReady)).named(
        '${p}_wdata_ready',
      );
      w.wdataReady <= wready;
      wrStep = (wready & w.wdataValid).named('${p}_wr_step');
    }

    // Burst entries to the stage: write, null, last of a write, burst
    // address, slot.
    final step = (rdStep | (wrStep & wrClose)).named('${p}_step');
    final isNull = bad;
    outFifoPush <=
        (readOnly ? Const(0) : step & (isWr | (~bad & ~hit & ~follow))) |
            (readOnly ? rdStep & ~bad & ~hit & ~follow : Const(0));
    outData <=
        [
          isWr,
          isNull,
          isWr & wrLast,
          bAddr.getRange(0, ba),
          mux<Logic>(isWr, wrSlot, allocIdx.zeroExtend(iw)),
        ].rconcat();
    final out = HarborRegFifo(
      name: '${p}_out',
      clk: clk,
      reset: reset,
      depth: 2,
      pushValid: outFifoPush,
      pushData: outData,
      popReady: outPop,
    );
    outReady <= out.pushReady;
    wrespPush <= wrStep & wrLast;
    final accDec = w.wrespValid & w.wrespReady;
    w.wrespValid <=
        (readOnly ? wrespFifo.popValid : wrespFifo.popValid & acc.gt(0));
    w.wrespId <= wrespFifo.popData.getRange(0, wc.idWidth);
    w.wrespErr <= wrespFifo.popData[wc.idWidth];
    w.wrespExOkay <= Const(0);

    // Requests.
    final rdFinish = rdStep & lastRd;
    final reqReady = (~busy | (~isWr & rdFinish)).named('${p}_req_ready');
    w.reqReady <= reqReady;
    final reqBytes = (Const(1, width: 8) << w.reqSize).zeroExtend(aw);
    final reqWrap = ((w.reqLen.zeroExtend(aw) << w.reqSize) | (reqBytes - 1))
        .named('${p}_req_wrap');

    final nextCur = advance(nrSmall);
    final mAddr = [for (var i = 0; i < robN; i++) n('rob_addr$i', ax)];
    final mStale = [for (var i = 0; i < robN; i++) n('rob_stale$i')];
    final mFol = [for (var i = 0; i < robN; i++) n('rob_follow$i')];
    final mLead = [for (var i = 0; i < robN; i++) n('rob_lead$i', rw)];
    Logic invHits(Logic a) =>
        inv.map((e) => e.$1 & e.$2.eq(a)).reduce((x, y) => x | y);
    final leadFill = (retMine & retIdx.eq(lIdx)).named('${p}_lead_fill');
    follow <= lValid & lAddr.eq(bAddr) & ~bad & ~hit & ~leadFill;
    final toDram = (rdStep & ~bad & ~hit & ~follow).named('${p}_to_dram');
    final retOh = ddr3Decode(retIdx, robN);
    Logic fills(int i) =>
        retMine & (retOh[i] | (mFol[i] & ~done[i] & mLead[i].eq(retIdx)));
    final rdNext = <Conditional>[];
    for (var i = 0; i < robN; i++) {
      final ic = Const(i, width: rw);
      // A write to the burst while its read is out makes the read data
      // too old to keep. Allocation below wins.
      rdNext.add(If(invHits(mAddr[i]), then: [mStale[i] < 1]));
      rdNext.add(
        If.block([
          Iff(rdStep & allocIdx.eq(ic), [
            done[i] < bad | hit,
            mAddr[i] < bAddr,
            mStale[i] < invHits(bAddr),
            mFol[i] < follow,
            mLead[i] < lIdx,
            mFirst[i] < wi,
            mLast[i] < (nrSmall - 1).getRange(0, mw),
            mEnd[i] < lastRd,
            mErr[i] < bad,
            mId[i] < id,
          ]),
          ElseIf(fills(i), [done[i] < 1, mFol[i] < 0]),
          ElseIf(retire & head.eq(ic), [done[i] < 0, mFol[i] < 0]),
        ]),
      );
    }
    final retAddr = ddr3AndOr(retOh, mAddr);
    final retStale = ddr3AndOr(retOh, mStale);
    rdNext.add(
      If.block([
        Iff(retMine, [
          hData < rdRetData,
          hAddr < retAddr,
          hValid < ~retStale & ~invHits(retAddr),
        ]),
        ElseIf(invHits(hAddr), [hValid < 0]),
      ]),
    );
    rdNext.add(
      If.block([
        Iff(toDram, [lValid < 1, lAddr < bAddr, lIdx < allocIdx]),
        ElseIf(leadFill | invHits(lAddr), [lValid < 0]),
      ]),
    );
    Sequential(clk, [
      for (var i = 0; i < robN; i++)
        If.block([
          Iff(fills(i), [rData[i] < rdRetData]),
          ElseIf(rdStep & hit & allocIdx.eq(Const(i, width: rw)), [
            rData[i] < hData,
          ]),
        ]),
    ]);

    Sequential(clk, [
      If(
        reset,
        then: [
          busy < 0,
          isWr < 0,
          errAcc < 0,
          head < 0,
          tail < 0,
          cnt < 0,
          bk < 0,
          acc < 0,
          for (final d in done) d < 0,
          hValid < 0,
          hAddr < 0,
          for (final a in mAddr) a < 0,
          for (final x in mStale) x < 0,
          for (final x in mFol) x < 0,
          for (final x in mLead) x < 0,
          lValid < 0,
          lAddr < 0,
          lIdx < 0,
          ...wrResets,
        ],
        orElse: [
          ...rdNext,
          ...wrConds,
          If(rdStep, then: [tail < tail + 1]),
          If(retire, then: [head < head + 1]),
          cnt <
              cnt + rdStep.zeroExtend(cnt.width) - retire.zeroExtend(cnt.width),
          If(
            rdFire,
            then: [bk < mux<Logic>(finalBeat, Const(0, width: mw), bk + 1)],
          ),
          acc < acc + accLast.zeroExtend(4) - accDec.zeroExtend(4),
          If.block([
            Iff(reqFire, [
              busy < 1,
              isWr < w.reqWrite,
              id < w.reqId,
              cur < w.reqAddr,
              left < w.reqLen.zeroExtend(9),
              size < w.reqSize,
              burst < w.reqBurst,
              wmask < reqWrap,
              errAcc < 0,
            ]),
            ElseIf(rdStep, [
              cur < nextCur,
              left < (left - nrSmall.zeroExtend(9)),
              If(lastRd, then: [busy < 0]),
            ]),
            ElseIf(wrStep, [
              cur < advance(Const(1, width: 1)),
              left < left - 1,
              errAcc < errAcc | bad,
              If(wrLast, then: [busy < 0]),
            ]),
          ]),
        ],
      ),
    ]);

    final err = ((rdStep | (wrStep & ~Const(readOnly ? 1 : 0))) & bad).named(
      '${p}_addr_err',
    );
    final pushW = (wrStep & wrClose & ~bad).named('${p}_wr_push');
    return (
      out: out,
      err: err,
      wrData: wrDataOut,
      wrMask: wrMaskOut,
      inv: readOnly ? Const(0) : pushW,
      invAddr: bAddr,
    );
  }
}
