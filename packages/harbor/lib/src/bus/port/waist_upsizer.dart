import 'package:rohd/rohd.dart';

import 'memory_waist.dart';
import 'reg_fifo.dart';

/// Ties a narrow memory master waist [narrow] to a wider memory master
/// waist [wide] with the same address and ID widths.
///
/// Each narrow request must be an INCR burst of full narrow words, with a
/// word aligned address and SIZE of the narrow word. It goes out on [wide]
/// as one INCR burst of full wide beats, with the same ID. The burst starts
/// at the wide word that holds the first byte and ends at the wide word
/// that holds the last byte, so it stays in the same 4 KB page.
///
/// A narrow write word goes into the lane of its address. The lanes before
/// the first word and after the last word have all strobes low. A wide read
/// beat gives the narrow words of its lanes in the burst, in address order,
/// and each word has the ERR and EXOKAY of its beat. WRESP passes through.
///
/// All requests of [narrow] must use one ID, so the responses come back in
/// request order. The upsizer adds no cycle on any channel. The narrow side
/// takes one word in each cycle, so a wide read beat stays on [wide] for one
/// cycle for each narrow word it gives.
class HarborWaistUpsizer extends Module {
  /// The narrow waist, from the master.
  final HarborMemoryWaist narrow;

  /// The wide waist, to the bus.
  final HarborMemoryWaist wide;

  HarborWaistUpsizer(
    Logic clk,
    Logic reset, {
    required this.narrow,
    required this.wide,
    super.name = 'waist_upsizer',
  }) : super(definitionName: definitionNameFor(narrow, wide)) {
    final nc = narrow.config;
    final wc = wide.config;
    if (wc.dataWidth <= nc.dataWidth ||
        wc.addressWidth != nc.addressWidth ||
        wc.idWidth != nc.idWidth) {
      throw ArgumentError(
        'HarborWaistUpsizer needs a wider data width and the same address '
        'and ID widths, got $nc and $wc',
      );
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    final n = narrow.clone()
      ..pairConnectIO(this, narrow, PairRole.consumer, uniquify: (s) => 'n_$s');
    final w = wide.clone()
      ..pairConnectIO(this, wide, PairRole.provider, uniquify: (s) => 'w_$s');

    final ratio = wc.dataWidth ~/ nc.dataWidth;
    final lb = ratio.bitLength - 1;
    final nb = nc.strbWidth.bitLength - 1;
    const lenW = HarborMemoryWaistConfig.lenWidth;
    final aw = wc.addressWidth;
    final depth = nc.outstanding;

    Logic take(Logic word, Logic lane) {
      final s = word.width ~/ ratio;
      var r = word.getRange(0, s);
      for (var i = 1; i < ratio; i++) {
        r = mux(
          lane.eq(Const(i, width: lb)),
          word.getRange(i * s, i * s + s),
          r,
        );
      }
      return r;
    }

    Logic place(Logic part, Logic lane) => [
      for (var i = ratio - 1; i >= 0; i--)
        part & lane.eq(Const(i, width: lb)).replicate(part.width),
    ].concat();

    // Request: the wide burst from the first lane and the narrow length.
    final lane = n.reqAddr.getRange(nb, nb + lb).named('req_lane');
    final endPos = (lane.zeroExtend(lenW + lb) + n.reqLen.zeroExtend(lenW + lb))
        .named('req_end_pos');
    final endLane = endPos.getRange(0, lb).named('req_end_lane');
    final rdPush = Logic(name: 'rd_push');
    final wrPush = Logic(name: 'wr_push');
    final rdPop = Logic(name: 'rd_pop');
    final wrPop = Logic(name: 'wr_pop');
    final rInfo = HarborRegFifo(
      name: 'rd_info',
      clk: clk,
      reset: reset,
      depth: depth,
      pushValid: rdPush,
      pushData: harborPack([endLane, lane]),
      popReady: rdPop,
    );
    final wInfo = HarborRegFifo(
      name: 'wr_info',
      clk: clk,
      reset: reset,
      depth: depth,
      pushValid: wrPush,
      pushData: harborPack([n.reqLen, lane]),
      popReady: wrPop,
    );
    final space = mux(n.reqWrite, wInfo.pushReady, rInfo.pushReady);
    w.reqValid <= n.reqValid & space;
    n.reqReady <= w.reqReady & space;
    final reqFire = (n.reqValid & n.reqReady).named('req_fire');
    rdPush <= reqFire & ~n.reqWrite;
    wrPush <= reqFire & n.reqWrite;
    w.reqId <= n.reqId;
    w.reqWrite <= n.reqWrite;
    w.reqAddr <= n.reqAddr & ~Const(wc.strbWidth - 1, width: aw);
    w.reqLen <= endPos.getRange(lb, lb + lenW);
    w.reqSize <=
        Const(
          wc.strbWidth.bitLength - 1,
          width: HarborMemoryWaistConfig.sizeWidth,
        );
    w.reqBurst <= n.reqBurst;
    w.reqExclusive <= n.reqExclusive;

    // Write data. A word that fills the last lane, or ends the burst, sends
    // the wide beat. Other words wait in the hold register.
    final [wLen, wStart] = harborUnpack(wInfo.popData, [lenW, lb]);
    final wCnt = Logic(name: 'wr_count', width: lenW);
    final wLaneR = Logic(name: 'wr_lane', width: lb);
    final wHold = Logic(name: 'wr_hold', width: wc.dataWidth);
    final wHoldStrb = Logic(name: 'wr_hold_strb', width: wc.strbWidth);
    final wLane = mux(wCnt.eq(0), wStart, wLaneR).named('wr_lane_now');
    final wLast = wCnt.eq(wLen).named('wr_last');
    final wEmit = (wLane.eq(Const(ratio - 1, width: lb)) | wLast).named(
      'wr_emit',
    );
    final wData = (wHold | place(n.wdataData, wLane)).named('wr_data');
    final wStrb = (wHoldStrb | place(n.wdataStrb, wLane)).named('wr_strb');
    w.wdataValid <= n.wdataValid & wInfo.popValid & wEmit;
    w.wdataData <= wData;
    w.wdataStrb <= wStrb;
    w.wdataLast <= wLast;
    n.wdataReady <= wInfo.popValid & (~wEmit | w.wdataReady);
    final wFire = (n.wdataValid & n.wdataReady).named('wr_fire');
    wrPop <= wFire & wLast;
    Sequential(clk, reset: reset, [
      If(
        wFire,
        then: [
          wLaneR < wLane + 1,
          wCnt < mux(wLast, Const(0, width: lenW), wCnt + 1),
          wHold < mux(wEmit, Const(0, width: wc.dataWidth), wData),
          wHoldStrb < mux(wEmit, Const(0, width: wc.strbWidth), wStrb),
        ],
      ),
    ]);

    // Read data. The wide beat stays until its last lane in the burst goes.
    final [rEnd, rStart] = harborUnpack(rInfo.popData, [lb, lb]);
    final rFirst = Logic(name: 'rd_first');
    final rLaneR = Logic(name: 'rd_lane', width: lb);
    final rLane = mux(rFirst, rStart, rLaneR).named('rd_lane_now');
    final rLast = (w.rdataLast & rLane.eq(rEnd)).named('rd_last');
    final rDone = (rLane.eq(Const(ratio - 1, width: lb)) | rLast).named(
      'rd_beat_done',
    );
    n.rdataValid <= w.rdataValid & rInfo.popValid;
    n.rdataId <= w.rdataId;
    n.rdataData <= take(w.rdataData, rLane);
    n.rdataErr <= w.rdataErr;
    n.rdataLast <= rLast;
    n.rdataExOkay <= w.rdataExOkay;
    w.rdataReady <= n.rdataReady & rInfo.popValid & rDone;
    final rFire = (n.rdataValid & n.rdataReady).named('rd_fire');
    rdPop <= rFire & rLast;
    Sequential(
      clk,
      reset: reset,
      resetValues: {rFirst: Const(1)},
      [
        If(rFire, then: [rLaneR < rLane + 1, rFirst < rLast]),
      ],
    );

    n.wrespValid <= w.wrespValid;
    n.wrespId <= w.wrespId;
    n.wrespErr <= w.wrespErr;
    n.wrespExOkay <= w.wrespExOkay;
    w.wrespReady <= n.wrespReady;
  }

  static String definitionNameFor(
    HarborMemoryWaist narrow,
    HarborMemoryWaist wide,
  ) {
    final c = wide.config;
    return 'HarborWaistUpsizer_a${c.addressWidth}_n${narrow.config.dataWidth}'
        '_d${c.dataWidth}_i${c.idWidth}_o${narrow.config.outstanding}';
  }
}
