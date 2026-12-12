import 'package:rohd/rohd.dart';

import '../../bus/port/memory_waist.dart';

/// A bring-up check after calibration: one write of a pattern to the first
/// [bytes] of memory, then [passes] reads of the same bytes.
class Ddr3ReadCheckConfig {
  /// Bytes from address 0, a power of two.
  final int bytes;

  /// Reads of the bytes, 1 to 255.
  final int passes;

  /// Write each request twice, the low half of the DRAM burst and then the
  /// high half, with the byte strobes of the other half low.
  final bool maskedWrites;

  /// Address blocks of [bytes] / [blocks] bytes each, a power of two from 1
  /// to 64. Above 1, `rdchk_block` counts the wrong bits of each block in
  /// the first pass.
  final int blocks;

  /// Adds `rdchk_ff_word`, `rdchk_ff_xor` and `rdchk_ff_valid`: the first
  /// wrong word of the first pass and its wrong bits.
  final bool firstFail;

  /// Logs controller events in the write phase, see [Ddr3ReadCheck].
  final bool events;

  const Ddr3ReadCheckConfig({
    this.bytes = 65536,
    this.passes = 16,
    this.maskedWrites = false,
    this.blocks = 1,
    this.firstFail = false,
    this.events = false,
  });

  String get tag =>
      'rc${bytes}_$passes${maskedWrites ? '_m' : ''}'
      '${blocks > 1 ? '_b$blocks' : ''}${firstFail ? '_ff' : ''}'
      '${events ? '_ev' : ''}';

  void validate() {
    if (bytes < 16 || bytes & (bytes - 1) != 0) {
      throw ArgumentError.value(bytes, 'bytes', 'not a power of two >= 16');
    }
    if (blocks < 1 || blocks > 64 || blocks & (blocks - 1) != 0) {
      throw ArgumentError.value(blocks, 'blocks', 'not a power of two to 64');
    }
    if (passes < 1 || passes > 255) {
      throw ArgumentError.value(passes, 'passes', 'not 1 to 255');
    }
  }
}

/// Runs a [Ddr3ReadCheckConfig] on [waist] as a master when [start] is high,
/// one request at a time, and counts the wrong bits of each DQ.
///
/// The word at byte address a, of [HarborMemoryWaistConfig.dataWidth] bits,
/// is a hash of a / bytes per word. Bit i of a word is on DQ i mod
/// [dqWidth]. Each request is one DRAM burst or one word, whichever is more.
///
/// A write error is in memory, so every pass sees it: the count of a DQ is
/// the same in each pass. A read error changes from pass to pass. The
/// outputs, each 16 bits per DQ with DQ d at bits 16d, saturating:
///
/// - `rdchk_total`: wrong bits of all passes.
/// - `rdchk_min`, `rdchk_max`: the fewest and the most wrong bits in one
///   pass. Equal and not 0 means the same errors in every pass.
///
/// With [Ddr3ReadCheckConfig.blocks] above 1, `rdchk_block` has the wrong
/// bits of all DQ in the first pass for each block of addresses, 16 bits per
/// block, saturating. With [Ddr3ReadCheckConfig.firstFail], `rdchk_ff_word`
/// is the word index of the first wrong word of the first pass,
/// `rdchk_ff_xor` its wrong bits, and `rdchk_ff_valid` tells they are set.
///
/// With [Ddr3ReadCheckConfig.events], the controller gives the pulses
/// [evRef], [evZq], [evUpd] and [evPrea] when it issues a REF, a ZQCS, a
/// DFI update handshake or a PRECHARGE ALL. In the write phase the check
/// counts each kind and keeps the word index of the current request, one
/// request at the first word, for the first 8 events of each kind:
/// `rdchk_ev_zq_n`, `rdchk_ev_upd_n`, `rdchk_ev_pre_n` (16 bits,
/// saturating), `rdchk_ev_zq_word`, `rdchk_ev_upd_word`, `rdchk_ev_pre_word`
/// (8 word indexes, the first at bit 0) and `rdchk_ev_ref_count` (24 bits).
/// The pulses go through one flop first, so a word index can be one request
/// late.
///
/// `rdchk_done` goes high after the last pass, and `rdchk_bus_err` is high
/// when a response had ERR.
///
/// Every output to [waist] comes from a flop. Each input goes into a flop
/// through at most its handshake gate, and the check works on those flops
/// only, so no path goes through the check from one side to the other.
class Ddr3ReadCheck extends Module {
  Ddr3ReadCheck(
    Logic clk,
    Logic reset, {
    required Logic start,
    required HarborMemoryWaist waist,
    required int dqWidth,
    required Ddr3ReadCheckConfig config,
    Logic? evRef,
    Logic? evZq,
    Logic? evUpd,
    Logic? evPrea,
    super.name = 'ddr3_read_check',
  }) : super(
         definitionName:
             'Ddr3ReadCheck_${waist.config.dataWidth}_'
             '${waist.config.addressWidth}_${waist.config.idWidth}_'
             '${dqWidth}_${config.tag}',
       ) {
    config.validate();
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    start = addInput('start', start);
    if (config.events &&
        (evRef == null || evZq == null || evUpd == null || evPrea == null)) {
      throw ArgumentError('events need the four event pulses');
    }
    if (config.events) {
      evRef = addInput('ev_ref', evRef!);
      evZq = addInput('ev_zq', evZq!);
      evUpd = addInput('ev_upd', evUpd!);
      evPrea = addInput('ev_prea', evPrea!);
    }
    final w = HarborMemoryWaist(waist.config)
      ..connectIO(
        this,
        waist,
        inputTags: {PairDirection.fromConsumer},
        outputTags: {PairDirection.fromProvider},
        uniquify: (n) => 'chk_$n',
      );
    final cw = waist.config.dataWidth;
    if (cw % dqWidth != 0) {
      throw ArgumentError.value(dqWidth, 'dqWidth', 'does not divide $cw');
    }
    final wordBytes = cw ~/ 8;
    final reqBytes = dqWidth > wordBytes ? dqWidth : wordBytes;
    if (config.bytes < reqBytes) {
      throw ArgumentError.value(config.bytes, 'bytes', 'below one request');
    }
    final beats = reqBytes ~/ wordBytes;
    final reqs = config.bytes ~/ reqBytes;
    final aw = waist.config.addressWidth;
    if (config.bytes > 1 << aw) {
      throw ArgumentError.value(config.bytes, 'bytes', 'past the address');
    }
    if (config.blocks > 1 && (reqs & (reqs - 1) != 0 || config.blocks > reqs)) {
      throw ArgumentError.value(config.blocks, 'blocks', 'too many blocks');
    }
    final rw = (reqs - 1).bitLength.clamp(1, 32);
    final bw = (beats - 1).bitLength.clamp(1, 8);
    final ww = (reqs * beats - 1).bitLength.clamp(1, 32);

    const stW = 4;
    const sIdle = 0;
    const sWReq = 1;
    const sWReqWait = 2;
    const sWData = 3;
    const sWDataWait = 4;
    const sWResp = 5;
    const sRReq = 6;
    const sRReqWait = 7;
    const sRData = 8;
    const sAcc = 9;
    const sPass1 = 10;
    const sPass2 = 11;
    const sPass3 = 12;
    const sDone = 13;
    final st = Logic(name: 'chk_state', width: stW);
    Conditional go(int v) => st < Const(v, width: stW);
    final req = Logic(name: 'chk_req', width: rw);
    final beat = Logic(name: 'chk_beat', width: bw);
    final pass = Logic(name: 'chk_pass', width: 8);
    final busErr = Logic(name: 'chk_bus_err');
    final done = Logic(name: 'chk_done');

    final word =
        ((req.zeroExtend(ww + bw) << (beats.bitLength - 1)) |
                beat.zeroExtend(ww + bw))
            .getRange(0, ww)
            .named('chk_word');
    // xorshift32 of the word index, once for each 32-bit part.
    Logic part(int j) {
      var x =
          word.zeroExtend(32) ^
          Const(0x9E3779B9 * (j + 1) & 0xFFFFFFFF, width: 32);
      x = x ^ (x << 13);
      x = x ^ (x >>> 17);
      x = x ^ (x << 5);
      return x;
    }

    final pat = [
      for (var j = 0; j < (cw + 31) ~/ 32; j++) part(j),
    ].rconcat().getRange(0, cw).named('chk_pattern');
    final lastBeat = beat.eq(Const(beats - 1, width: bw));
    final lastReq = req.eq(Const(reqs - 1, width: rw));
    final lastPass = pass.eq(Const(config.passes - 1, width: 8));

    // Waist outputs, all flops.
    final reqV = Logic(name: 'chk_req_valid_q');
    final reqW = Logic(name: 'chk_req_write_q');
    final addr = Logic(name: 'chk_req_addr_q', width: aw);
    final wV = Logic(name: 'chk_wdata_valid_q');
    final wData = Logic(name: 'chk_wdata_q', width: cw);
    final wLast = Logic(name: 'chk_wdata_last_q');
    final masked = config.maskedWrites;
    if (masked && reqBytes.isOdd) {
      throw ArgumentError.value(dqWidth, 'dqWidth', 'burst half is not bytes');
    }
    // Strobe of beat k in the write of half h: the bytes in that half of
    // the burst.
    Const strbOf(int h, int k) {
      var m = 0;
      for (var i = 0; i < wordBytes; i++) {
        if ((k * wordBytes + i >= reqBytes ~/ 2 ? 1 : 0) == h) m |= 1 << i;
      }
      return Const(m, width: wordBytes);
    }

    final wStrb = Logic(name: 'chk_wdata_strb_q', width: wordBytes);
    final half = Logic(name: 'chk_half');
    Logic strbNext = Const(0, width: wordBytes);
    if (masked) {
      for (var k = 0; k < beats; k++) {
        strbNext = mux<Logic>(
          beat.eq(Const(k, width: bw)),
          mux<Logic>(half, strbOf(1, k), strbOf(0, k)),
          strbNext,
        );
      }
    }
    final rRdy = Logic(name: 'chk_rdata_ready_q');
    final bRdy = Logic(name: 'chk_wresp_ready_q');
    // Input stage: transfers and response fields.
    final startQ = Logic(name: 'chk_start_q');
    final reqXfer = Logic(name: 'chk_req_xfer_q');
    final wXfer = Logic(name: 'chk_wdata_xfer_q');
    final bGot = Logic(name: 'chk_wresp_got_q');
    final bErr = Logic(name: 'chk_wresp_err_q');
    final rGot = Logic(name: 'chk_rdata_got_q');
    final rData = Logic(name: 'chk_rdata_q', width: cw);
    final rLast = Logic(name: 'chk_rdata_last_q');
    final rErr = Logic(name: 'chk_rdata_err_q');
    final bTake = (bRdy & w.wrespValid).named('chk_wresp_take');
    final rTake = (rRdy & w.rdataValid).named('chk_rdata_take');
    Sequential(clk, [
      startQ < start,
      reqXfer < reqV & w.reqReady,
      wXfer < wV & w.wdataReady,
      bGot < bTake,
      rGot < rTake,
      If(bTake, then: [bErr < w.wrespErr]),
      If(
        rTake,
        then: [rData < w.rdataData, rLast < w.rdataLast, rErr < w.rdataErr],
      ),
    ]);

    w.reqValid <= reqV;
    w.reqWrite <= reqW;
    w.reqAddr <= addr;
    w.reqId <= Const(0, width: waist.config.idWidth);
    w.reqLen <= Const(beats - 1, width: HarborMemoryWaistConfig.lenWidth);
    w.reqSize <=
        Const(
          wordBytes.bitLength - 1,
          width: HarborMemoryWaistConfig.sizeWidth,
        );
    w.reqBurst <=
        Const(
          HarborMemoryBurst.incr.value,
          width: HarborMemoryWaistConfig.burstWidth,
        );
    w.reqExclusive <= Const(0);
    w.wdataValid <= wV;
    w.wdataData <= wData;
    w.wdataStrb <=
        (masked ? wStrb : Const((1 << wordBytes) - 1, width: wordBytes));
    w.wdataLast <= wLast;
    w.rdataReady <= rRdy;
    w.wrespReady <= bRdy;

    // Wrong bits of each DQ in a beat, from the registered read data.
    final per = cw ~/ dqWidth;
    final bad = (rData ^ pat).named('chk_bad');
    final cntW = per.bitLength;
    final beatBad = [
      for (var d = 0; d < dqWidth; d++)
        [
          for (var k = 0; k < per; k++) bad[k * dqWidth + d].zeroExtend(cntW),
        ].reduce((a, b) => a + b),
    ];
    const max16 = 0xFFFF;
    Logic sat(Logic a, Logic b) {
      final s = a.zeroExtend(17) + b.zeroExtend(17);
      return mux<Logic>(s[16], Const(max16, width: 16), s.getRange(0, 16));
    }

    List<Logic> per16(String n) => [
      for (var d = 0; d < dqWidth; d++) Logic(name: '${n}_$d', width: 16),
    ];
    final bb = [
      for (var d = 0; d < dqWidth; d++) Logic(name: 'chk_bb_$d', width: cntW),
    ];
    final cur = per16('chk_cur');
    final pc = per16('chk_pass_cnt');
    final total = per16('chk_total');
    final lo = per16('chk_min');
    final hi = per16('chk_max');
    final lt = [for (var d = 0; d < dqWidth; d++) Logic(name: 'chk_lt_$d')];
    final gt = [for (var d = 0; d < dqWidth; d++) Logic(name: 'chk_gt_$d')];

    // One cycle after the beat is counted, the first pass adds the wrong bits
    // of the beat to its block and may set the first wrong word.
    final extraOut = <String, Logic>{};
    if (config.blocks > 1 || config.firstFail) {
      final sw = cntW + dqWidth.bitLength;
      final lb = config.blocks.bitLength - 1;
      final bsum = Logic(name: 'chk_bsum_q', width: sw);
      final bV = Logic(name: 'chk_bad_valid_q');
      final bBlk = Logic(name: 'chk_blk_q', width: lb < 1 ? 1 : lb);
      final bWord = Logic(name: 'chk_bad_word_q', width: ww);
      final bXor = Logic(name: 'chk_bad_xor_q', width: cw);
      final inAcc =
          (st.eq(Const(sAcc, width: stW)) & pass.eq(Const(0, width: 8))).named(
            'chk_first_acc',
          );
      Sequential(clk, [
        bsum < bb.map((b) => b.zeroExtend(sw)).reduce((a, b) => a + b),
        bBlk < (lb == 0 ? Const(0) : req.getRange(rw - lb, rw)),
        bWord < word,
        bXor < bad,
      ]);
      Sequential(clk, reset: reset, resetValues: {bV: 0}, [bV < inAcc]);
      if (config.blocks > 1) {
        final blk = [
          for (var b = 0; b < config.blocks; b++)
            Logic(name: 'chk_block_$b', width: 16),
        ];
        final hits = [
          for (var b = 0; b < config.blocks; b++)
            (bV & bBlk.eq(Const(b, width: bBlk.width))).named('chk_hit_$b'),
        ];
        Sequential(
          clk,
          reset: reset,
          resetValues: {for (final x in blk) x: 0},
          [
            for (var b = 0; b < config.blocks; b++)
              If(hits[b], then: [blk[b] < sat(blk[b], bsum.zeroExtend(16))]),
          ],
        );
        extraOut['rdchk_block'] = blk.rconcat();
      }
      if (config.firstFail) {
        final ffV = Logic(name: 'chk_ff_valid_q');
        final ffWord = Logic(name: 'chk_ff_word_q', width: ww);
        final ffXor = Logic(name: 'chk_ff_xor_q', width: cw);
        final take = (bV & bsum.or() & ~ffV).named('chk_ff_take');
        Sequential(
          clk,
          reset: reset,
          resetValues: {ffV: 0, ffWord: 0, ffXor: 0},
          [
            If(take, then: [ffV < 1, ffWord < bWord, ffXor < bXor]),
          ],
        );
        extraOut['rdchk_ff_word'] = ffWord;
        extraOut['rdchk_ff_xor'] = ffXor;
        extraOut['rdchk_ff_valid'] = ffV;
      }
    }

    if (config.events) {
      final inWrite =
          (st.gte(Const(sWReq, width: stW)) & st.lte(Const(sWResp, width: stW)))
              .named('chk_in_write');
      final reqWord = (req.zeroExtend(ww) << (beats.bitLength - 1))
          .getRange(0, ww)
          .named('chk_req_word');
      final refQ = Logic(name: 'chk_ev_ref_q');
      Sequential(clk, [refQ < evRef!]);
      final refN = Logic(name: 'chk_ev_ref_n', width: 24);
      final refHit = (refQ & inWrite).named('chk_ev_ref_hit');
      Sequential(
        clk,
        reset: reset,
        resetValues: {refN: 0},
        [
          If(refHit & ~refN.and(), then: [refN < refN + 1]),
        ],
      );
      extraOut['rdchk_ev_ref_count'] = refN;
      void kind(String n, Logic pulse) {
        final q = Logic(name: 'chk_ev_${n}_q');
        Sequential(clk, [q < pulse]);
        final hit = (q & inWrite).named('chk_ev_${n}_hit');
        final cnt = Logic(name: 'chk_ev_${n}_n', width: 16);
        final slots = [
          for (var j = 0; j < 8; j++)
            Logic(name: 'chk_ev_${n}_word$j', width: ww),
        ];
        final at = [
          for (var j = 0; j < 8; j++)
            (hit & cnt.eq(Const(j, width: 16))).named('chk_ev_${n}_at$j'),
        ];
        Sequential(
          clk,
          reset: reset,
          resetValues: {cnt: 0, for (final x in slots) x: 0},
          [
            If(hit & ~cnt.and(), then: [cnt < cnt + 1]),
            for (var j = 0; j < 8; j++) If(at[j], then: [slots[j] < reqWord]),
          ],
        );
        extraOut['rdchk_ev_${n}_n'] = cnt;
        extraOut['rdchk_ev_${n}_word'] = slots.rconcat();
      }

      kind('zq', evZq!);
      kind('upd', evUpd!);
      kind('pre', evPrea!);
    }

    Sequential(
      clk,
      reset: reset,
      resetValues: {
        st: sIdle,
        req: 0,
        beat: 0,
        pass: 0,
        busErr: 0,
        done: 0,
        reqV: 0,
        wV: 0,
        rRdy: 0,
        bRdy: 0,
        if (masked) ...{half: 0, wStrb: 0},
        for (var d = 0; d < dqWidth; d++) ...{
          cur[d]: 0,
          total[d]: 0,
          lo[d]: max16,
          hi[d]: 0,
        },
      },
      [
        // Each handshake flop drops on its own transfer.
        If(reqV & w.reqReady, then: [reqV < 0]),
        If(wV & w.wdataReady, then: [wV < 0]),
        If(bTake, then: [bRdy < 0]),
        If(rTake, then: [rRdy < 0]),
        Case(st, [
          CaseItem(Const(sIdle, width: stW), [
            If(startQ, then: [go(sWReq)]),
          ]),
          CaseItem(Const(sWReq, width: stW), [
            reqV < 1,
            reqW < 1,
            addr <
                (req.zeroExtend(aw + 32) << (reqBytes.bitLength - 1)).getRange(
                  0,
                  aw,
                ),
            beat < 0,
            go(sWReqWait),
          ]),
          CaseItem(Const(sWReqWait, width: stW), [
            If(reqXfer, then: [go(sWData)]),
          ]),
          CaseItem(Const(sWData, width: stW), [
            wV < 1,
            wData < pat,
            if (masked) wStrb < strbNext,
            wLast < lastBeat,
            go(sWDataWait),
          ]),
          CaseItem(Const(sWDataWait, width: stW), [
            If(
              wXfer,
              then: [
                beat < beat + 1,
                If(
                  lastBeat,
                  then: [bRdy < 1, go(sWResp)],
                  orElse: [go(sWData)],
                ),
              ],
            ),
          ]),
          CaseItem(Const(sWResp, width: stW), [
            If(
              bGot,
              then: [
                busErr < busErr | bErr,
                if (masked)
                  If(
                    ~half,
                    then: [half < 1, go(sWReq)],
                    orElse: [
                      half < 0,
                      req < req + 1,
                      If(
                        lastReq,
                        then: [req < 0, go(sRReq)],
                        orElse: [go(sWReq)],
                      ),
                    ],
                  )
                else ...[
                  req < req + 1,
                  If(lastReq, then: [req < 0, go(sRReq)], orElse: [go(sWReq)]),
                ],
              ],
            ),
          ]),
          CaseItem(Const(sRReq, width: stW), [
            reqV < 1,
            reqW < 0,
            addr <
                (req.zeroExtend(aw + 32) << (reqBytes.bitLength - 1)).getRange(
                  0,
                  aw,
                ),
            beat < 0,
            go(sRReqWait),
          ]),
          CaseItem(Const(sRReqWait, width: stW), [
            If(reqXfer, then: [rRdy < 1, go(sRData)]),
          ]),
          CaseItem(Const(sRData, width: stW), [
            If(
              rGot,
              then: [
                for (var d = 0; d < dqWidth; d++) bb[d] < beatBad[d],
                busErr < busErr | rErr,
                go(sAcc),
              ],
            ),
          ]),
          CaseItem(Const(sAcc, width: stW), [
            for (var d = 0; d < dqWidth; d++)
              cur[d] < sat(cur[d], bb[d].zeroExtend(16)),
            beat < beat + 1,
            If(
              rLast,
              then: [
                req < req + 1,
                If(lastReq, then: [go(sPass1)], orElse: [go(sRReq)]),
              ],
              orElse: [rRdy < 1, go(sRData)],
            ),
          ]),
          // The pass count, then the compares of registered values, then
          // the updates.
          CaseItem(Const(sPass1, width: stW), [
            for (var d = 0; d < dqWidth; d++) ...[pc[d] < cur[d], cur[d] < 0],
            go(sPass2),
          ]),
          CaseItem(Const(sPass2, width: stW), [
            for (var d = 0; d < dqWidth; d++) ...[
              lt[d] < pc[d].lt(lo[d]),
              gt[d] < pc[d].gt(hi[d]),
              total[d] < sat(total[d], pc[d]),
            ],
            go(sPass3),
          ]),
          CaseItem(Const(sPass3, width: stW), [
            for (var d = 0; d < dqWidth; d++) ...[
              If(lt[d], then: [lo[d] < pc[d]]),
              If(gt[d], then: [hi[d] < pc[d]]),
            ],
            req < 0,
            pass < pass + 1,
            If(lastPass, then: [done < 1, go(sDone)], orElse: [go(sRReq)]),
          ]),
        ]),
      ],
    );

    addOutput('rdchk_done') <= done;
    addOutput('rdchk_bus_err') <= busErr;
    addOutput('rdchk_total', width: 16 * dqWidth) <= total.rconcat();
    addOutput('rdchk_min', width: 16 * dqWidth) <= lo.rconcat();
    addOutput('rdchk_max', width: 16 * dqWidth) <= hi.rconcat();
    for (final e in extraOut.entries) {
      addOutput(e.key, width: e.value.width) <= e.value;
    }
  }
}
