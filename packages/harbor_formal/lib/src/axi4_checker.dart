import 'package:rohd/rohd.dart';

import 'formal_checker.dart';

// A queue of burst lengths in registers.
class _LenQueue {
  final Logic empty;
  final Logic full;
  final Logic head;

  _LenQueue._(this.empty, this.full, this.head);

  factory _LenQueue(
    Logic clk,
    Logic reset, {
    required Logic push,
    required Logic pop,
    required Logic data,
    required int depth,
    required String name,
  }) {
    final ptrW = (depth - 1).bitLength.clamp(1, 32);
    final cntW = depth.bitLength;
    final wp = Logic(name: '${name}_wp', width: ptrW);
    final rp = Logic(name: '${name}_rp', width: ptrW);
    final count = Logic(name: '${name}_count', width: cntW);
    final entries = [
      for (var i = 0; i < depth; i++)
        Logic(name: '${name}_e$i', width: data.width),
    ];
    final empty = count.eq(0).named('${name}_empty');
    final full = count.eq(depth).named('${name}_full');
    final doPop = (pop & ~empty).named('${name}_pop');
    final doPush = (push & (~full | doPop)).named('${name}_push');
    Logic next(Logic p) => mux(p.eq(depth - 1), Const(0, width: ptrW), p + 1);
    Logic head = entries.first;
    for (var i = 1; i < depth; i++) {
      head = mux(rp.eq(i), entries[i], head);
    }
    Sequential(clk, reset: reset, [
      If(doPush, then: [wp < next(wp)]),
      If(doPop, then: [rp < next(rp)]),
      If.block([
        Iff(doPush & ~doPop, [count < count + 1]),
        ElseIf(doPop & ~doPush, [count < count - 1]),
      ]),
      for (var i = 0; i < depth; i++)
        If(doPush & wp.eq(i), then: [entries[i] < data]),
    ]);
    return _LenQueue._(empty, full, head.named('${name}_head'));
  }
}

/// Checks the AXI4 channel rules of [intf], an AXI4, AXI4 read-only or
/// AXI4-Lite interface, by its AXI4 port names.
///
/// For each channel that the interface has (AW, W, B, AR, R), VALID stays
/// high until READY and the payload does not change while VALID is high and
/// READY is low.
///
/// With AWLEN, beat AWLEN of a write burst has WLAST and an earlier beat does
/// not. The check is on the beat when its AW is in. When W leads AW, the
/// burst length is checked when the AW comes. A B response must have a
/// write with its AW and its last W beat done. With ARLEN, beat ARLEN of a
/// read burst has RLAST and an earlier beat does not. An R beat must have a
/// read in flight for its RID. Bursts of one ID come back in order.
///
/// The checker holds at most [depth] bursts in flight for each of the AW
/// lengths, the early W bursts, the open B responses and the reads. Each
/// one is a [limit], so more traffic gives a [FormalCapacityExceeded] in
/// simulation and an assumption in a formal run.
class Axi4Checker extends FormalChecker {
  Axi4Checker(
    super.clk,
    super.reset,
    Interface<Enum> intf, {
    String prefix = '',
    int depth = 16,
    super.name = 'axi4_check',
  }) : super(definitionName: 'HarborAxi4Checker') {
    if (depth < 1) throw ArgumentError.value(depth, 'depth', 'must be >= 1');
    final ports = {
      for (final MapEntry(:key, :value) in intf.getPorts().entries)
        key: probe(value, key),
    };
    for (final n in ['AWLEN', 'ARLEN']) {
      if ((ports[n]?.width ?? 0) > 8) {
        throw ArgumentError('$n of ${ports[n]!.width} bits is not AXI4');
      }
    }

    void channel(String ch, List<String> payload) {
      final valid = ports['${ch}VALID'];
      final ready = ports['${ch}READY'];
      if (valid == null || ready == null) return;
      handshake(valid, ready, [
        for (final n in payload)
          if (ports['$ch$n'] != null) ports['$ch$n']!,
      ], '$prefix${ch.toLowerCase()}_');
    }

    const addr = [
      'ID',
      'ADDR',
      'LEN',
      'SIZE',
      'BURST',
      'LOCK',
      'CACHE',
      'PROT',
      'QOS',
    ];
    channel('AW', addr);
    channel('W', ['DATA', 'STRB', 'LAST']);
    channel('B', ['ID', 'RESP']);
    channel('AR', addr);
    channel('R', ['ID', 'DATA', 'RESP', 'LAST']);

    Logic fire(String ch) => ports['${ch}VALID']! & ports['${ch}READY']!;
    final cntW = depth.bitLength;

    final awLen = ports['AWLEN'];
    final wLast = ports['WLAST'];
    if (awLen != null && wLast != null) {
      final awHs = fire('AW');
      final wHs = fire('W');
      final wDone = (wHs & wLast).named('w_done');
      final beat = Logic(name: 'w_beat', width: 8);
      final known = Logic(name: 'w_known');
      final pair = Logic(name: 'w_pair');
      final awPop = (pair | known & wDone).named('aw_pop');
      final awQ = _LenQueue(
        clk,
        reset,
        push: awHs,
        pop: awPop,
        data: awLen.zeroExtend(8),
        depth: depth,
        name: 'aw_len',
      );
      final wQ = _LenQueue(
        clk,
        reset,
        push: wDone & ~known,
        pop: pair,
        data: beat,
        depth: depth,
        name: 'w_len',
      );
      known <= ~awQ.empty & wQ.empty;
      pair <= ~awQ.empty & ~wQ.empty;
      Sequential(clk, reset: reset, [
        If(wHs, then: [beat < mux(wLast, Const(0, width: 8), beat + 1)]),
      ]);
      assertAlways(
        ~(known & wHs) | beat.lte(awQ.head) & wLast.eq(beat.eq(awQ.head)),
        '${prefix}w_last',
      );
      assertAlways(~pair | awQ.head.eq(wQ.head), '${prefix}w_len');
      assertAlways(~(wHs & ~wLast & beat.eq(255)), '${prefix}w_burst_long');
      limit(~(awHs & awQ.full & ~awPop), '${prefix}aw_track_full');
      limit(~(wDone & ~known & wQ.full & ~pair), '${prefix}w_track_full');

      if (ports['BVALID'] != null && ports['BREADY'] != null) {
        final bHs = fire('B');
        final pend = Logic(name: 'b_pend', width: cntW);
        Sequential(clk, reset: reset, [
          If.block([
            Iff(awPop & ~bHs, [pend < pend + 1]),
            ElseIf(bHs & ~awPop & pend.neq(0), [pend < pend - 1]),
          ]),
        ]);
        // A pair this cycle is a write that was done before this cycle.
        assertAlways(~(bHs & pend.eq(0) & ~pair), '${prefix}b_unexpected');
        limit(~(awPop & pend.eq(depth) & ~bHs), '${prefix}b_track_full');
      }
    }

    final arLen = ports['ARLEN'];
    final rLast = ports['RLAST'];
    if (arLen != null && rLast != null) {
      final arId = ports['ARID'] ?? Const(0);
      final rId = ports['RID'] ?? Const(0);
      if (arId.width != rId.width) {
        throw ArgumentError(
          'ARID of ${arId.width} bits and RID of ${rId.width} bits differ',
        );
      }
      final arHs = fire('AR');
      final rHs = fire('R');

      // One entry per read in flight. ahead counts the older reads of the
      // same ID, so the entry with ahead 0 owns the next R beat of its ID.
      final v = <Logic>[];
      final id = <Logic>[];
      final len = <Logic>[];
      final beat = <Logic>[];
      final ahead = <Logic>[];
      final cur = <Logic>[];
      for (var i = 0; i < depth; i++) {
        v.add(Logic(name: 'r_v$i'));
        id.add(Logic(name: 'r_id$i', width: rId.width));
        len.add(Logic(name: 'r_len$i', width: 8));
        beat.add(Logic(name: 'r_beat$i', width: 8));
        ahead.add(Logic(name: 'r_ahead$i', width: cntW));
        cur.add((v[i] & id[i].eq(rId) & ahead[i].eq(0)).named('r_cur$i'));
      }
      Logic pick(List<Logic> sel, List<Logic> vals) {
        var out = vals.first;
        for (var i = 1; i < sel.length; i++) {
          out = mux(sel[i], vals[i], out);
        }
        return out;
      }

      final found = cur.rconcat().or().named('r_found');
      final curLen = pick(cur, len).named('r_cur_len');
      final curBeat = pick(cur, beat).named('r_cur_beat');
      final rDone = (rHs & rLast & found).named('r_done');
      final free = [
        for (var i = 0; i < depth; i++)
          (~v[i] | rDone & cur[i]).named('r_free$i'),
      ];
      final take = <Logic>[];
      var before = Const(0) as Logic;
      for (var i = 0; i < depth; i++) {
        take.add((free[i] & ~before).named('r_take$i'));
        before = before | free[i];
      }
      Logic same = Const(0, width: cntW);
      for (var i = 0; i < depth; i++) {
        final stay = v[i] & ~(rDone & cur[i]) & id[i].eq(arId);
        same += stay.zeroExtend(cntW);
      }
      Sequential(clk, reset: reset, [
        for (var i = 0; i < depth; i++)
          If.block([
            Iff(arHs & take[i], [
              v[i] < 1,
              id[i] < arId,
              len[i] < arLen.zeroExtend(8),
              beat[i] < 0,
              ahead[i] < same,
            ]),
            ElseIf(rDone & cur[i], [v[i] < 0]),
            ElseIf(rHs & ~rLast & cur[i], [beat[i] < beat[i] + 1]),
            ElseIf(rDone & v[i] & id[i].eq(rId), [ahead[i] < ahead[i] - 1]),
          ]),
      ]);
      assertAlways(~(rHs & ~found), '${prefix}r_unexpected');
      assertAlways(
        ~(rHs & found) | rLast.eq(curBeat.eq(curLen)),
        '${prefix}r_last',
      );
      limit(~(arHs & ~before), '${prefix}ar_track_full');
    }
  }
}
