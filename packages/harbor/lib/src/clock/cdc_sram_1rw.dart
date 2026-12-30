import 'package:rohd/rohd.dart';

import '../pdk/pdk_provider.dart';
import '../peripherals/sram_core.dart';
import 'cdc.dart';

/// Words that must be visible on the read side before `rd_empty` falls
/// while the macros on the write clock hold words that the read side counts.
/// The macros then refill the lanes before the reader gets to their end.
const _leadWr = 6;

int _log2(int v) => (v - 1).bitLength;

int _pow2AtLeast(int v) {
  var p = 1;
  while (p < v) {
    p <<= 1;
  }
  return p;
}

Logic _gray(Logic b) => b ^ (b >>> 1);

Logic _bin(Logic g) {
  final bits = List<Logic?>.filled(g.width, null);
  bits[g.width - 1] = g[g.width - 1];
  for (var i = g.width - 2; i >= 0; i--) {
    bits[i] = bits[i + 1]! ^ g[i];
  }
  return bits.reversed.map((b) => b!).toList().concat();
}

Logic _pick(List<Logic> items, Logic? index) {
  var out = items.first;
  for (var i = 1; i < items.length; i++) {
    out = mux(index!.eq(i), items[i], out);
  }
  return out;
}

Logic _min(Logic a, Logic b) => mux(a.lt(b), a, b);

/// The flop storage of the lanes in [HarborCdcSram1rw]. Entry `e` of the
/// stream is in lane `e % lanes`, so `lanes` entries can go in or out in one
/// clock. With [cross], each lane is an asynchronous FIFO with gray pointers.
class _Lanes {
  final List<Logic> we = [];
  final List<Logic> wd = [];
  final List<Logic> re = [];

  /// Entries for each lane as the write side sees them. Never too few.
  final List<Logic> wCount = [];

  /// [wCount] with the read pointer that the write side sees on the next
  /// clock. Only for [cross] lanes.
  final List<Logic> wCountSoon = [];

  /// Entries for each lane as the read side sees them. Never too many.
  final List<Logic> rCount = [];

  /// [rCount] is not zero in the next clock if no clear comes. Only for
  /// [cross] lanes.
  final List<Logic> rAnyNext = [];
  final List<Logic> head = [];

  /// The lane is full on the write side in the next clock if this clock
  /// writes no entry to it.
  final List<Logic> fullNext = [];

  /// The lane is full on the write side in the next clock if this clock
  /// writes an entry to it.
  final List<Logic> fullNextWrite = [];
  final int depth;

  _Lanes(
    String name, {
    required int lanes,
    required this.depth,
    required int width,
    required Logic wClk,
    required Logic wClear,
    required Logic rClk,
    required Logic rClear,
    required bool cross,
  }) {
    final aw = _log2(depth);
    final pw = aw + 1;
    for (var j = 0; j < lanes; j++) {
      final n = '$name$j';
      final weJ = Logic(name: '${n}_we');
      final wdJ = Logic(name: '${n}_wd', width: width);
      final reJ = Logic(name: '${n}_re');
      we.add(weJ);
      wd.add(wdJ);
      re.add(reJ);
      final wp = Logic(name: '${n}_wp', width: pw);
      final rp = Logic(name: '${n}_rp', width: pw);
      final mem = [
        for (var i = 0; i < depth; i++) Logic(name: '${n}_m$i', width: width),
      ];
      final wpNext = mux(weJ, wp + 1, wp).named('${n}_wp_next');
      final rpNext = mux(reJ, rp + 1, rp).named('${n}_rp_next');
      final store = If(
        weJ,
        then: [
          for (var i = 0; i < depth; i++)
            If(wp.getRange(0, aw).eq(i), then: [mem[i] < wdJ]),
        ],
      );
      if (cross) {
        final wg = Logic(name: '${n}_wg', width: pw);
        final rg = Logic(name: '${n}_rg', width: pw);
        final rs0 = Logic(name: '${n}_rg_sync0', width: pw);
        final rs1 = Logic(name: '${n}_rg_sync', width: pw);
        final rb = Logic(name: '${n}_rp_seen', width: pw);
        final ws0 = Logic(name: '${n}_wg_sync0', width: pw);
        final ws1 = Logic(name: '${n}_wg_sync', width: pw);
        final wb = Logic(name: '${n}_wp_seen', width: pw);
        final wbNext = _bin(ws1);
        // The read enable only selects between two compares of flops.
        final anyNext = ((reJ & wbNext.neq(rp + 1)) | (~reJ & wbNext.neq(rp)))
            .named('${n}_rd_any_next');
        Sequential(wClk, [
          If(
            wClear,
            then: [wp < 0, wg < 0, rs0 < 0, rs1 < 0, rb < 0],
            orElse: [
              wp < wpNext,
              wg < _gray(wpNext),
              rs0 < rg,
              rs1 < rs0,
              rb < _bin(rs1),
              store,
            ],
          ),
        ]);
        Sequential(rClk, [
          If(
            rClear,
            then: [rp < 0, rg < 0, ws0 < 0, ws1 < 0, wb < 0],
            orElse: [
              rp < rpNext,
              rg < _gray(rpNext),
              ws0 < wg,
              ws1 < ws0,
              wb < wbNext,
            ],
          ),
        ]);
        // Each side sees the pointer of the other side one clock late. So a
        // lane fills early on the write side and gives words late.
        wCount.add((wp - rb).named('${n}_wcount'));
        final soon = (wp - _bin(rs1)).named('${n}_wcount_soon');
        wCountSoon.add(soon);
        fullNext.add(soon.gte(depth).named('${n}_full_next'));
        fullNextWrite.add(soon.gte(depth - 1).named('${n}_full_next_we'));
        rCount.add((wb - rp).named('${n}_rcount'));
        rAnyNext.add(anyNext);
      } else {
        Sequential(wClk, [
          If(
            wClear,
            then: [wp < 0, rp < 0],
            orElse: [wp < wpNext, rp < rpNext, store],
          ),
        ]);
        final c = (wp - rp).named('${n}_count');
        wCount.add(c);
        rCount.add(c);
        // The count is never more than depth, so a read always frees a slot.
        fullNext.add((~reJ & c.gte(depth)).named('${n}_full_next'));
        fullNextWrite.add(
          mux(reJ, c.gte(depth), c.gte(depth - 1)).named('${n}_full_next_we'),
        );
      }
      head.add(_pick(mem, rp.getRange(0, aw)).named('${n}_head'));
    }
  }
}

/// The reset handshake of one side. A side that resets asks the other side
/// to clear, and keeps its users out until the other side has cleared. Then
/// both sides clear their state together. A clock that stops holds the
/// handshake of the other side until it runs again.
class _ResetSide {
  final Logic req;
  final Logic ackOut;
  final Logic block;

  /// [block] in the next clock when the reset input is low in this clock.
  final Logic blockNext;
  final Logic clear;

  _ResetSide._(this.req, this.ackOut, this.block, this.blockNext, this.clear);

  static (_ResetSide, _ResetSide) build(
    Logic aClk,
    Logic aReset,
    String aName,
    Logic bClk,
    Logic bReset,
    String bName,
  ) {
    final aReq = Logic(name: '${aName}_rst_req');
    final bReq = Logic(name: '${bName}_rst_req');
    final aAck = Logic(name: '${aName}_rst_ack');
    final bAck = Logic(name: '${bName}_rst_ack');
    _ResetSide side(
      Logic clk,
      Logic reset,
      String name,
      Logic req,
      Logic ack,
      Logic otherReq,
      Logic otherAck,
    ) {
      final ackS0 = Logic(name: '${name}_rst_ack_sync0');
      final ackS = Logic(name: '${name}_rst_ack_sync');
      final reqS0 = Logic(name: '${name}_rst_peer_sync0');
      final reqS = Logic(name: '${name}_rst_peer_sync');
      // Flops hold the clear state and the blocked state less the reset
      // input. Their values are the same as the values from the handshake
      // flops, and they have no gate before them.
      final clear = Logic(name: '${name}_clear');
      final blockReg = Logic(name: '${name}_block_reg');
      final blockNext = ((req & ~ackS) | ackS0 | reqS0).named(
        '${name}_block_next',
      );
      Sequential(clk, [
        If(
          reset,
          then: [
            req < 1,
            ackS0 < 0,
            ackS < 0,
            reqS0 < 0,
            reqS < 0,
            ack < 0,
            clear < 0,
            blockReg < 1,
          ],
          orElse: [
            If(ackS, then: [req < 0]),
            ackS0 < otherAck,
            ackS < ackS0,
            reqS0 < otherReq,
            reqS < reqS0,
            ack < reqS,
            clear < ackS0 | reqS0,
            blockReg < blockNext,
          ],
        ),
      ]);
      return _ResetSide._(
        req,
        ack,
        (reset | blockReg).named('${name}_block'),
        blockNext,
        clear,
      );
    }

    return (
      side(aClk, aReset, aName, aReq, aAck, bReq, bAck),
      side(bClk, bReset, bName, bReq, bAck, aReq, aAck),
    );
  }
}

/// Builds the storage of a [HarborCdcFifo] from single port SRAM macros that
/// run on the clock of one side.
///
/// The macros keep [pack] entries in one word. Flop lanes cross the clock
/// domains. Entries go around the macros while the lanes after them have
/// space, and into the macros when they do not.
class HarborCdcSram1rw {
  /// Lanes of the asynchronous FIFO, and entries in one macro word.
  final int pack;

  /// Entries in each lane of the asynchronous FIFO.
  final int crossDepth;

  /// Entries in each lane of the flop buffer before the macros (macros on
  /// the write side) or after them (macros on the read side).
  final int localDepth;

  HarborCdcSram1rw._(this.pack, this.crossDepth, this.localDepth);

  /// The depth of each lane for [pack] lanes.
  static (int, int) laneDepths({
    required int pack,
    required bool macroOnWrite,
  }) {
    int perLane(int entries) => _pow2AtLeast(
      [2, (entries + pack - 1) ~/ pack].reduce((a, b) => a > b ? a : b),
    );
    final cross = perLane([16, 2 * pack].reduce(_max));
    final local = macroOnWrite ? perLane(pack + 3) : (pack == 1 ? 8 : 4);
    return (cross, local);
  }

  static int _max(int a, int b) => a > b ? a : b;

  /// Builds the storage into [fifo].
  static HarborCdcSram1rw build(
    HarborCdcFifo fifo, {
    required PdkProvider pdk,
    required HarborSramMacroShape shape,
    required int pack,
    required bool macroOnWrite,
  }) {
    final k = pack;
    final lk = _log2(k);
    final w = fifo.dataWidth;
    final depth = fifo.depth;
    final margin = fifo.almostFullMargin;
    final (crossDepth, localDepth) = laneDepths(
      pack: k,
      macroOnWrite: macroOnWrite,
    );
    final pw = _log2(depth) + 2;
    final cw = pw + 3;
    Logic ext(Logic x) => x.width < cw ? x.zeroExtend(cw) : x;
    Logic c(int v) => Const(v, width: cw);

    final wrClk = fifo.input('wr_clk');
    final rdClk = fifo.input('rd_clk');
    final mClk = macroOnWrite ? wrClk : rdClk;
    final nClk = macroOnWrite ? rdClk : wrClk;
    final mReset = macroOnWrite
        ? fifo.input('wr_reset')
        : fifo.input('rd_reset');
    final (m, n) = _ResetSide.build(
      mClk,
      mReset,
      'sram',
      nClk,
      macroOnWrite ? fifo.input('rd_reset') : fifo.input('wr_reset'),
      'peer',
    );
    final wrSide = macroOnWrite ? m : n;
    final rdSide = macroOnWrite ? n : m;

    // The lanes that cross from the write clock to the read clock.
    final cross = _Lanes(
      'cross',
      lanes: k,
      depth: crossDepth,
      width: w,
      wClk: wrClk,
      wClear: wrSide.clear,
      rClk: rdClk,
      rClear: rdSide.clear,
      cross: true,
    );
    // The flop buffer on the macro clock: before the macros when they run on
    // the write clock, after them when they run on the read clock.
    final local = _Lanes(
      macroOnWrite ? 'stage' : 'prefetch',
      lanes: k,
      depth: localDepth,
      width: w,
      wClk: mClk,
      wClear: m.clear,
      rClk: mClk,
      rClear: m.clear,
      cross: false,
    );
    final into = macroOnWrite ? local : cross;
    final outOf = macroOnWrite ? cross : local;
    final front = macroOnWrite ? local : cross;
    final back = macroOnWrite ? cross : local;

    // The write side puts entry e in lane e % k of [front].
    final wrLane = k == 1 ? null : Logic(name: 'wr_lane', width: lk);
    // A flop holds the blocked or full state of this clock. It gets its value
    // from the next state of the handshake and the lanes.
    final wrReset = fifo.input('wr_reset');
    final wrFullReg = Logic(name: 'wr_full_reg');
    final wrFull = (wrReset | wrFullReg).named('wr_full_int');
    final push = (fifo.input('wr_en') & ~wrFull).named('wr_push');
    // With more than one lane, a push moves to the next lane, which gets no
    // write in this clock.
    final laneFullNext =
        (k == 1
                ? mux(push, front.fullNextWrite.first, front.fullNext.first)
                : mux(
                    push,
                    _pick([
                      for (var j = 0; j < k; j++) front.fullNext[(j + 1) % k],
                    ], wrLane),
                    _pick(front.fullNext, wrLane),
                  ))
            .named('wr_lane_full_next');
    Sequential(wrClk, [
      If(
        wrReset,
        then: [wrFullReg < 1],
        orElse: [wrFullReg < wrSide.blockNext | (~wrSide.clear & laneFullNext)],
      ),
    ]);
    for (var j = 0; j < k; j++) {
      front.we[j] <= (k == 1 ? push : push & wrLane!.eq(j));
      front.wd[j] <= fifo.input('wr_data');
    }
    if (wrLane != null) {
      Sequential(wrClk, [
        If(
          wrSide.clear,
          then: [wrLane < 0],
          orElse: [
            If(push, then: [wrLane < wrLane + 1]),
          ],
        ),
      ]);
    }
    fifo.output('wr_full') <= wrFull;

    // The macro side moves entries from [into] to [outOf]. Entries in
    // [outPtr, macPtr) are in the macros.
    final outPtr = Logic(name: 'sram_out_ptr', width: pw);
    final macPtr = Logic(name: 'sram_mac_ptr', width: pw);
    // A fetch goes through three clocks: the macro input flops, the macro,
    // and the flops on Q. Stage i holds the lanes of the fetch it carries.
    final land = [for (var i = 1; i <= 3; i++) Logic(name: 'sram_land$i')];
    final landMask = [
      for (var i = 1; i <= 3; i++) Logic(name: 'sram_land_mask$i', width: k),
    ];
    final landing = land.last;
    final inFlight = (land[0] | land[1] | land[2]).named('sram_in_flight');
    final sOut = k == 1 ? null : outPtr.getRange(0, lk);
    final sMac = k == 1 ? null : macPtr.getRange(0, lk);
    final words = depth ~/ k;
    final wordBits = _log2(words);
    // The macro side moves k entries at most in a clock, so its counts are
    // narrow. Its decisions compare the pointers and do not subtract them.
    final nw = lk + 1;
    Logic cn(int v) => Const(v, width: nw);
    final macHi = macPtr.getRange(lk, pw);
    final outHi = outPtr.getRange(lk, pw);
    final macEmpty = macPtr.eq(outPtr).named('sram_empty');
    final sameWord = macHi.eq(outHi).named('sram_same_word');
    // The macros hold all words when the word pointers are one lap apart.
    final macFull =
        ((wordBits == 0
                    ? Const(1)
                    : macHi
                          .getRange(0, wordBits)
                          .eq(outHi.getRange(0, wordBits))) &
                (macHi[wordBits] ^ outHi[wordBits]))
            .named('sram_full');

    Logic contig(List<Logic> counts, Logic? start, String name) {
      if (k == 1) return ext(counts.first).named(name);
      Logic? best;
      for (var i = 0; i < k; i++) {
        final rot = _pick([
          for (var s = 0; s < k; s++) counts[(s + i) % k],
        ], start);
        final t = (ext(rot) << lk) + c(i);
        best = best == null ? t : _min(t, best);
      }
      return best!.named(name);
    }

    Logic leading(List<Logic> ok, Logic? start, String name) {
      var count = cn(k);
      for (var i = k - 1; i >= 0; i--) {
        final rot = _pick([for (var s = 0; s < k; s++) ok[(s + i) % k]], start);
        count = mux(rot, count, cn(i));
      }
      return count.named(name);
    }

    Logic lanesFrom(Logic? start, Logic count, String name) {
      if (k == 1) return count.gt(0).named(name);
      return [
        for (var j = k - 1; j >= 0; j--)
          (Const(j, width: lk) - start!).zeroExtend(nw).lt(count),
      ].concat().named(name);
    }

    // The flags that block gates are flops that also hold the next blocked
    // state less the reset input. Thus only the reset input goes from the
    // handshake to the decisions.
    final holdNext = (mReset | m.blockNext).named('sram_hold_next');
    final inOk = [for (var j = 0; j < k; j++) Logic(name: 'sram_in_ok_reg$j')];
    if (!macroOnWrite) {
      Sequential(mClk, [
        If(
          m.clear,
          then: [for (final o in inOk) o < 0],
          orElse: [
            for (var j = 0; j < k; j++) inOk[j] < into.rAnyNext[j] & ~holdNext,
          ],
        ),
      ]);
    }
    final availOk = [
      for (var j = 0; j < k; j++)
        (macroOnWrite ? into.rCount[j].neq(0) : inOk[j] & ~mReset).named(
          'sram_in_ok$j',
        ),
    ];
    final held = [
      for (var j = 0; j < k; j++)
        (ext((macroOnWrite ? outOf.wCountSoon : outOf.wCount)[j]) +
                ext(land[0] & landMask[0][j]) +
                ext(land[1] & landMask[1][j]) +
                ext(land[2] & landMask[2][j]))
            .named('sram_held$j'),
    ];
    // With the macros on the write clock, the room of a lane comes from
    // flops. A clock adds one entry to a lane at most, from a bypass or a
    // fetch, so a flag for each case is set one clock before from the
    // read pointer that the lane sees in the next clock. The room is the same
    // as a sum in the same clock.
    final bypassQ = [
      for (var j = 0; j < k; j++) Logic(name: 'sram_bypass_q$j'),
    ];
    final roomIdle = [
      for (var j = 0; j < k; j++) Logic(name: 'sram_room_idle$j'),
    ];
    final roomStep = [
      for (var j = 0; j < k; j++) Logic(name: 'sram_room_step$j'),
    ];
    final room = [
      for (var j = 0; j < k; j++)
        (macroOnWrite
                ? mux(bypassQ[j] | landMask[0][j], roomStep[j], roomIdle[j])
                : held[j].lt(outOf.depth))
            .named('sram_room$j'),
    ];
    final roomOk = [
      for (var j = 0; j < k; j++)
        (macroOnWrite ? room[j] & ~mReset : room[j]).named('sram_room_ok$j'),
    ];
    final roomN = leading(roomOk, sOut, 'sram_room_n');
    // A bypass needs empty macros, so then the two pointers have the same
    // lane.
    final bypassOk = (macEmpty & ~inFlight).named('sram_bypass_ok');
    final bothOk = [for (var j = 0; j < k; j++) availOk[j] & roomOk[j]];
    final bypassN = mux(
      bypassOk,
      leading(bothOk, sMac, 'sram_bypass_lead'),
      cn(0),
    ).named('sram_bypass_n');
    final need = (k == 1 ? cn(1) : cn(k) - sMac!.zeroExtend(nw)).named(
      'sram_need',
    );
    // The lanes from the macro pointer to the end of its word all have an
    // entry.
    final tail = List<Logic>.of(availOk);
    for (var j = k - 2; j >= 0; j--) {
      tail[j] = availOk[j] & tail[j + 1];
    }
    final wantFlush =
        (_pick(tail, sMac) &
                ~macFull &
                ~(bypassOk & _pick(bothOk, sMac)) &
                (~macEmpty | ~_pick(roomOk, sOut)))
            .named('sram_want_flush');
    // A fetch takes the entries from the out pointer to the end of its word,
    // or to the macro pointer when the two are in the same word.
    final nFetch =
        (k == 1
                ? ~sameWord
                : mux(sameWord, sMac!.zeroExtend(nw), cn(k)) -
                      sOut!.zeroExtend(nw))
            .named('sram_fetch_n');
    final wantFetch = (~macEmpty & roomN.gte(nFetch)).named('sram_want_fetch');
    // Reads go first, so that a drain gives one macro word on each clock
    // while the flop lanes before the macros hold the new words. A clear
    // resets each flop that these two signals go to, and the macros get no
    // select on the clock after a clear.
    final doFetch = wantFetch.named('sram_fetch');
    final doFlush = (wantFlush & ~doFetch).named('sram_flush');
    final bypassMask = lanesFrom(sMac, bypassN, 'sram_bypass_mask');
    final flushMask = lanesFrom(sMac, need, 'sram_flush_mask');
    final fetchMask = lanesFrom(sOut, nFetch, 'sram_fetch_mask');

    final wordAddr = mux(
      doFetch,
      outPtr.getRange(lk, lk + wordBits),
      macPtr.getRange(lk, lk + wordBits),
    ).named('sram_word_addr');
    final q = _buildMacros(
      fifo,
      pdk,
      shape,
      lanes: k,
      words: words,
      clk: mClk,
      clear: m.clear,
      wordAddr: wordAddr,
      read: doFetch,
      write: doFlush,
      writeLanes: flushMask,
      data: into.head,
    );

    for (var j = 0; j < k; j++) {
      into.re[j] <= bypassMask[j] | (doFlush & flushMask[j]);
      outOf.we[j] <= (landing & landMask.last[j]) | bypassMask[j];
      outOf.wd[j] <= mux(landing, q[j], into.head[j]);
    }

    // The word part takes the carry of the narrow lane add, so the increment
    // does not wait for the advance.
    Logic step(Logic ptr, Logic by) {
      if (lk == 0) return mux(by, ptr + 1, ptr);
      final low = ptr.getRange(0, lk).zeroExtend(nw) + by;
      final hi = ptr.getRange(lk, pw);
      return [mux(low[lk], hi + 1, hi), low.getRange(0, lk)].concat();
    }

    Sequential(mClk, [
      If(
        m.clear,
        then: [
          outPtr < 0,
          macPtr < 0,
          for (final l in land) l < 0,
          for (final l in landMask) l < 0,
        ],
        orElse: [
          outPtr < step(outPtr, mux(doFetch, nFetch, bypassN)),
          macPtr < step(macPtr, mux(doFlush, need, bypassN)),
          land[0] < doFetch,
          land[1] < land[0],
          land[2] < land[1],
          landMask[0] < mux(doFetch, fetchMask, Const(0, width: k)),
          landMask[1] < landMask[0],
          landMask[2] < landMask[1],
        ],
      ),
    ]);
    if (macroOnWrite) {
      Sequential(mClk, [
        If(
          m.clear,
          then: [
            for (var j = 0; j < k; j++) ...[
              bypassQ[j] < 0,
              roomIdle[j] < 0,
              roomStep[j] < 0,
            ],
          ],
          orElse: [
            for (var j = 0; j < k; j++) ...[
              bypassQ[j] < bypassMask[j],
              roomIdle[j] < held[j].lt(outOf.depth) & ~holdNext,
              roomStep[j] < held[j].lt(outOf.depth - 1) & ~holdNext,
            ],
          ],
        ),
      ]);
    }

    // The write side counts its pushes. The count crosses one write clock
    // after the push and goes through four read flops, one more than the
    // lane pointers. So the read side never counts a word before it can see
    // it when the word goes around the macros.
    final pushCount = Logic(name: 'wr_push_count', width: cw);
    final pushGray = Logic(name: 'wr_push_gray', width: cw);
    Sequential(wrClk, [
      If(
        wrSide.clear,
        then: [pushCount < 0, pushGray < 0],
        orElse: [
          If(push, then: [pushCount < pushCount + 1]),
          pushGray < _gray(pushCount),
        ],
      ),
    ]);

    // The read side.
    final rdLane = k == 1 ? null : Logic(name: 'rd_lane', width: lk);
    final rdEmpty = Logic(name: 'rd_empty_reg');
    final pop = (fifo.input('rd_en') & ~rdEmpty).named('rd_pop');
    for (var j = 0; j < k; j++) {
      back.re[j] <= (k == 1 ? pop : pop & rdLane!.eq(j));
    }
    final pushSync = [
      for (var i = 0; i < 2; i++) Logic(name: 'wr_push_sync$i', width: cw),
    ];
    // The third read flop holds the push count in binary, decoded from the
    // synchronizer. So the decode is not on the path into `rd_push_left`.
    final pushSeen = Logic(name: 'rd_push_seen', width: cw);
    // The words that the read side counts and has not popped. It is the
    // decoded push count less the pop count, after the pops of this clock.
    final pushLeft = Logic(name: 'rd_push_left', width: cw);
    final popCount = Logic(name: 'rd_pop_count', width: cw);
    final Logic visible;
    final Logic headNext;
    final vw = (crossDepth * k + k).bitLength;
    Logic? vis;
    if (macroOnWrite) {
      visible = contig(back.rCount, rdLane, 'rd_visible');
      if (vw >= cw - 1) throw StateError('the visible count is too wide');
      // The visible count is narrow, so the compares use its live bits only.
      vis = visible.getRange(0, vw).named('rd_visible_live');
      headNext = mux(pop, vis.gte(2), vis.gte(1));
    } else {
      var fetched = c(0);
      for (var i = 0; i < 3; i++) {
        for (var j = 0; j < k; j++) {
          fetched += ext(landMask[i][j]);
        }
      }
      final macCount = ext(macPtr - outPtr).named('sram_count');
      final avail = mux(
        m.block,
        c(0),
        contig(into.rCount, sMac, 'sram_in_avail'),
      ).named('sram_in_open');
      visible =
          (contig(back.rCount, rdLane, 'rd_prefetched') +
                  fetched +
                  macCount +
                  avail)
              .named('rd_visible');
      final countNext = [
        for (var j = 0; j < k; j++)
          ext(back.wCount[j]) + ext(back.we[j]) - ext(back.re[j]),
      ];
      final laneNext = rdLane == null
          ? null
          : mux(pop, rdLane + 1, rdLane).named('rd_lane_next');
      headNext = contig(countNext, laneNext, 'rd_prefetched_next').gte(1);
    }
    // `rd_empty` falls when the read side sees every word it counts. With
    // the macros on the write clock it also falls on [_leadWr] words, while
    // the macros hold the rest.
    final Logic seesAll;
    if (vis == null) {
      final missing = (pushLeft - visible).named('rd_missing');
      seesAll = (missing[cw - 1] | missing.eq(0)).named('rd_sees_all');
    } else {
      seesAll =
          (pushLeft[cw - 1] |
                  (pushLeft.getRange(vw, cw - 1).eq(0) &
                      pushLeft.getRange(0, vw).lte(vis)))
              .named('rd_sees_all');
    }
    // Both results come from flops and the pop selects them with AND and OR
    // gates. Synthesis can merge two adders that feed one mux into a single
    // adder that has the pop at its carry in.
    final leftHold = (pushSeen - popCount).named('rd_push_left_hold');
    final leftPop = (pushSeen + ~popCount).named('rd_push_left_pop');
    final popAll = pop.replicate(cw);
    final leftNext = ((popAll & leftPop) | (~popAll & leftHold)).named(
      'rd_push_left_next',
    );
    final fall =
        (headNext &
                (vis == null
                    ? seesAll
                    : seesAll |
                          mux(pop, vis.gte(_leadWr + 1), vis.gte(_leadWr))))
            .named('rd_fall');
    Sequential(rdClk, [
      If(
        rdSide.clear,
        then: [
          if (rdLane != null) rdLane < 0,
          for (final f in pushSync) f < 0,
          pushSeen < 0,
          pushLeft < 0,
          popCount < 0,
        ],
        orElse: [
          if (rdLane != null) If(pop, then: [rdLane < rdLane + 1]),
          pushSync[0] < pushGray,
          pushSync[1] < pushSync[0],
          pushSeen < _bin(pushSync[1]),
          pushLeft < leftNext,
          If(pop, then: [popCount < popCount + 1]),
        ],
      ),
      If(
        rdSide.block,
        then: [rdEmpty < 1],
        orElse: [rdEmpty < mux(rdEmpty, ~fall, ~headNext)],
      ),
    ]);
    // Almost full counts each word that the write side has not seen popped,
    // so it can only be high too early.
    final popGray = Logic(name: 'rd_pop_gray', width: cw);
    Sequential(rdClk, [
      If(
        rdSide.clear,
        then: [popGray < 0],
        orElse: [popGray < _gray(popCount)],
      ),
    ]);
    final popSync = [
      for (var i = 0; i < 2; i++) Logic(name: 'rd_pop_sync$i', width: cw),
    ];
    Sequential(wrClk, [
      If(
        wrSide.clear,
        then: [for (final f in popSync) f < 0],
        orElse: [popSync[0] < popGray, popSync[1] < popSync[0]],
      ),
    ]);
    // The decoded pop count and the compare result are flops. A push can land
    // in the clock where the flag is old, so the threshold is one lower than
    // the margin. The flag can only rise early. A margin of depth means not
    // empty. Then the flag gets the next counts, so it has no early rise.
    final threshold = depth - margin - 1;
    final popSeen = Logic(name: 'wr_pop_seen', width: cw);
    final popSeenNext = _bin(popSync.last).named('wr_pop_seen_next');
    final almostFull = Logic(name: 'wr_almost_full_reg');
    Sequential(wrClk, [
      If(
        wrSide.clear,
        then: [popSeen < 0, almostFull < 0],
        orElse: [
          popSeen < popSeenNext,
          almostFull <
              (threshold >= 0
                  ? (pushCount - popSeen).named('wr_occupancy').gt(threshold)
                  : mux(
                      push,
                      (pushCount + 1).neq(popSeenNext),
                      pushCount.neq(popSeenNext),
                    )),
        ],
      ),
    ]);
    fifo.output('wr_almost_full') <= wrFull | almostFull;
    fifo.output('rd_empty') <= rdEmpty;
    fifo.output('rd_data') <= _pick(back.head, rdLane);
    return HarborCdcSram1rw._(k, crossDepth, localDepth);
  }

  /// Builds the macros of `words` words of `lanes` entries, and returns the
  /// lanes of the word that a read gives three clocks after its request.
  ///
  /// Flops drive all macro inputs, so an operation gets to the macros one
  /// clock after its request. Flops take Q before any logic.
  static List<Logic> _buildMacros(
    HarborCdcFifo fifo,
    PdkProvider pdk,
    HarborSramMacroShape shape, {
    required int lanes,
    required int words,
    required Logic clk,
    required Logic clear,
    required Logic wordAddr,
    required Logic read,
    required Logic write,
    required Logic writeLanes,
    required List<Logic> data,
  }) {
    final w = fifo.dataWidth;
    final macro = pdk.sramMacro(words: shape.words, width: shape.width)!;
    String pin(String name) => macro.pinMapping[name] ?? name;
    final addrWidth = _log2(shape.words);
    final rows = (words + shape.words - 1) ~/ shape.words;
    final cols = (lanes * w + shape.width - 1) ~/ shape.width;
    final rowBits = rows > 1 ? _log2(rows) : 0;
    final local = wordAddr.width >= addrWidth
        ? wordAddr.getRange(0, addrWidth)
        : wordAddr.zeroExtend(addrWidth);
    final row = rowBits == 0
        ? null
        : wordAddr.getRange(addrWidth, addrWidth + rowBits);
    final dWidth = cols * shape.width;
    final maskBits = macro.params['writeMaskBits'] ?? shape.width;
    final hasMask = macro.pinMapping.containsKey('writeMask');
    // A data bit is written when its lane is written. Bits above the lanes
    // are not written.
    final bitOn = [
      for (var b = 0; b < dWidth; b += maskBits)
        b < lanes * w ? writeLanes[b ~/ w] : Const(0),
    ];

    final aReg = Logic(name: 'sram_a', width: addrWidth);
    final dReg = Logic(name: 'sram_d', width: dWidth);
    final weReg = Logic(name: 'sram_gwen');
    final maskReg = hasMask
        ? Logic(name: 'sram_wen', width: bitOn.length)
        : null;
    final csReg = [for (var r = 0; r < rows; r++) Logic(name: 'sram_cen$r')];
    Logic off(String name, int width) =>
        macro.level(name, Const(0, width: width));
    Sequential(clk, [
      aReg < local,
      dReg < data.rconcat().zeroExtend(dWidth),
      If(
        clear,
        then: [
          weReg < off('writeEnable', 1),
          if (maskReg != null) maskReg < off('writeMask', maskReg.width),
          for (final cs in csReg) cs < off('chipSelect', 1),
        ],
        orElse: [
          weReg < macro.level('writeEnable', write),
          if (maskReg != null)
            maskReg < macro.level('writeMask', bitOn.rconcat()),
          for (var r = 0; r < rows; r++)
            csReg[r] <
                macro.level(
                  'chipSelect',
                  (read | write) & (row == null ? Const(1) : row.eq(r)),
                ),
        ],
      ),
    ]);

    final rowData = <Logic>[];
    for (var r = 0; r < rows; r++) {
      final slices = <Logic>[];
      for (var cIdx = 0; cIdx < cols; cIdx++) {
        final m = fifo.addSubModule(
          HarborPdkSramMacro(
            macro: macro,
            addrWidth: addrWidth,
            dataWidth: shape.width,
            holdsOutput: pdk.sramHoldsOutput(
              words: shape.words,
              width: shape.width,
            ),
            name: 'storage_${r}_$cIdx',
          ),
        );
        void drive(String name, Logic value) =>
            m.input(pin(name)).srcConnection! <= value;
        drive('clk', clk);
        drive('addr', aReg);
        drive(
          'dataIn',
          dReg.getRange(cIdx * shape.width, (cIdx + 1) * shape.width),
        );
        drive('chipSelect', csReg[r]);
        drive('writeEnable', weReg);
        if (maskReg != null) {
          final per = shape.width ~/ maskBits;
          drive('writeMask', maskReg.getRange(cIdx * per, (cIdx + 1) * per));
        }
        final q = Logic(name: 'sram_q_${r}_$cIdx', width: shape.width);
        Sequential(clk, [q < m.output(pin('dataOut'))]);
        slices.add(q);
      }
      rowData.add(slices.rconcat());
    }

    // The row of a read goes with it until its data leaves the Q flops.
    Logic port = rowData.first;
    if (row != null) {
      final rowPipe = [
        for (var i = 1; i <= 3; i++)
          Logic(name: 'sram_read_row$i', width: rowBits),
      ];
      Sequential(clk, [
        rowPipe[0] < row,
        rowPipe[1] < rowPipe[0],
        rowPipe[2] < rowPipe[1],
      ]);
      port = _pick(rowData, rowPipe.last);
    }
    port = port.named('sram_port_data');
    return [for (var j = 0; j < lanes; j++) port.getRange(j * w, (j + 1) * w)];
  }
}
