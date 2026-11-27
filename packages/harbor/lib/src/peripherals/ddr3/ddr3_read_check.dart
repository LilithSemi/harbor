import 'package:rohd/rohd.dart';

import '../../bus/port/memory_waist.dart';

/// A bring-up check after calibration: one write of a pattern to the first
/// [bytes] of memory, then [passes] reads of the same bytes.
class Ddr3ReadCheckConfig {
  /// Bytes from address 0, a power of two.
  final int bytes;

  /// Reads of the bytes, 1 to 255.
  final int passes;

  const Ddr3ReadCheckConfig({this.bytes = 65536, this.passes = 16});

  String get tag => 'rc${bytes}_$passes';

  void validate() {
    if (bytes < 16 || bytes & (bytes - 1) != 0) {
      throw ArgumentError.value(bytes, 'bytes', 'not a power of two >= 16');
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
/// `rdchk_done` goes high after the last pass, and `rdchk_bus_err` is high
/// when a response had ERR.
class Ddr3ReadCheck extends Module {
  Ddr3ReadCheck(
    Logic clk,
    Logic reset, {
    required Logic start,
    required HarborMemoryWaist waist,
    required int dqWidth,
    required Ddr3ReadCheckConfig config,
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
    final rw = (reqs - 1).bitLength.clamp(1, 32);
    final bw = (beats - 1).bitLength.clamp(1, 8);
    final words = reqs * beats;
    final ww = (words - 1).bitLength.clamp(1, 32);

    // States: idle, write request, write data, write response, read
    // request, read data, done.
    const sIdle = 0;
    const sWReq = 1;
    const sWData = 2;
    const sWResp = 3;
    const sRReq = 4;
    const sRData = 5;
    const sDone = 6;
    final st = Logic(name: 'chk_state', width: 3);
    final req = Logic(name: 'chk_req', width: rw);
    final beat = Logic(name: 'chk_beat', width: bw);
    final pass = Logic(name: 'chk_pass', width: 8);
    final busErr = Logic(name: 'chk_bus_err');
    Logic isSt(int v) => st.eq(Const(v, width: 3));

    final beatBits = beats.bitLength - 1;
    final word =
        ((req.zeroExtend(ww + bw) << beatBits) | beat.zeroExtend(ww + bw))
            .getRange(0, ww)
            .named('chk_word');
    // xorshift32 of the word index, once for each 32-bit part.
    Logic part(int j) {
      var x =
          (word.zeroExtend(32) ^
          Const(0x9E3779B9 * (j + 1) & 0xFFFFFFFF, width: 32));
      x = x ^ (x << 13);
      x = x ^ (x >>> 17);
      x = x ^ (x << 5);
      return x;
    }

    final parts = (cw + 31) ~/ 32;
    final pat = [
      for (var j = 0; j < parts; j++) part(j),
    ].rconcat().getRange(0, cw).named('chk_pattern');
    final lastBeat = beat.eq(Const(beats - 1, width: bw));
    final lastReq = req.eq(Const(reqs - 1, width: rw));
    final lastPass = pass.eq(Const(config.passes - 1, width: 8));

    w.reqValid <= isSt(sWReq) | isSt(sRReq);
    w.reqWrite <= isSt(sWReq);
    w.reqAddr <=
        (req.zeroExtend(aw + 32) << (reqBytes.bitLength - 1)).getRange(0, aw);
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
    w.wdataValid <= isSt(sWData);
    w.wdataData <= pat;
    w.wdataStrb <= Const((1 << wordBytes) - 1, width: wordBytes);
    w.wdataLast <= lastBeat;
    w.rdataReady <= isSt(sRData);
    w.wrespReady <= isSt(sWResp);

    // Wrong bits of each DQ in this beat.
    final per = cw ~/ dqWidth;
    final bad = (w.rdataData ^ pat).named('chk_bad');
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

    final cur = [
      for (var d = 0; d < dqWidth; d++) Logic(name: 'chk_cur_$d', width: 16),
    ];
    final total = [
      for (var d = 0; d < dqWidth; d++) Logic(name: 'chk_total_$d', width: 16),
    ];
    final lo = [
      for (var d = 0; d < dqWidth; d++) Logic(name: 'chk_min_$d', width: 16),
    ];
    final hi = [
      for (var d = 0; d < dqWidth; d++) Logic(name: 'chk_max_$d', width: 16),
    ];
    final curNext = [
      for (var d = 0; d < dqWidth; d++)
        sat(cur[d], beatBad[d].zeroExtend(16)).named('chk_cur_next_$d'),
    ];
    final rTake = (isSt(sRData) & w.rdataValid).named('chk_r_take');
    final passEnd = (rTake & w.rdataLast & lastReq).named('chk_pass_end');

    Sequential(
      clk,
      reset: reset,
      resetValues: {
        st: sIdle,
        req: 0,
        beat: 0,
        pass: 0,
        busErr: 0,
        for (var d = 0; d < dqWidth; d++) ...{
          cur[d]: 0,
          total[d]: 0,
          lo[d]: max16,
          hi[d]: 0,
        },
      },
      [
        Case(st, [
          CaseItem(Const(sIdle, width: 3), [
            If(start, then: [st < sWReq]),
          ]),
          CaseItem(Const(sWReq, width: 3), [
            If(w.reqReady, then: [st < sWData, beat < 0]),
          ]),
          CaseItem(Const(sWData, width: 3), [
            If(
              w.wdataReady,
              then: [
                beat < beat + 1,
                If(lastBeat, then: [st < sWResp]),
              ],
            ),
          ]),
          CaseItem(Const(sWResp, width: 3), [
            If(
              w.wrespValid,
              then: [
                busErr < busErr | w.wrespErr,
                req < req + 1,
                If(lastReq, then: [st < sRReq, req < 0], orElse: [st < sWReq]),
              ],
            ),
          ]),
          CaseItem(Const(sRReq, width: 3), [
            If(w.reqReady, then: [st < sRData, beat < 0]),
          ]),
          CaseItem(Const(sRData, width: 3), [
            If(
              rTake,
              then: [
                busErr < busErr | w.rdataErr,
                beat < beat + 1,
                for (var d = 0; d < dqWidth; d++) cur[d] < curNext[d],
                If(w.rdataLast, then: [req < req + 1, st < sRReq]),
                If(
                  passEnd,
                  then: [
                    for (var d = 0; d < dqWidth; d++) ...[
                      cur[d] < 0,
                      total[d] < sat(total[d], curNext[d]),
                      If(curNext[d].lt(lo[d]), then: [lo[d] < curNext[d]]),
                      If(curNext[d].gt(hi[d]), then: [hi[d] < curNext[d]]),
                    ],
                    req < 0,
                    pass < pass + 1,
                    If(lastPass, then: [st < sDone]),
                  ],
                ),
              ],
            ),
          ]),
        ]),
      ],
    );

    addOutput('rdchk_done') <= isSt(sDone);
    addOutput('rdchk_bus_err') <= busErr;
    addOutput('rdchk_total', width: 16 * dqWidth) <= total.rconcat();
    addOutput('rdchk_min', width: 16 * dqWidth) <= lo.rconcat();
    addOutput('rdchk_max', width: 16 * dqWidth) <= hi.rconcat();
  }
}
