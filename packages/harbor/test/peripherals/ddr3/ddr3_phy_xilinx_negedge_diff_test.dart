// The stand-in PHY with the aligned CLKDIV against a model of its write
// words before the falling edge flops took their words from rising edge
// flops. The model takes the window of the stream of this cycle with the
// shift of this cycle, and 0 while the falling edge flop sees reset, as the
// PHY did then.
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../../bus/port/port_harness.dart';
import 'ddr3_train_kc705_333.dart';

class _Top extends BridgeModule {
  late final Ddr3PhyXilinx phy;

  _Top(HarborDdrConfig cfg, Ddr3PhyXilinxConfig p, String n)
    : super('PhyNegDiff_$n') {
    final c = Ddr3PhyXilinx.dfiFor(cfg, p);
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final dfi = Ddr3Dfi(c);
    final inner = dfi.clone()
      ..connectIO(
        this,
        dfi,
        inputTags: {PairDirection.fromConsumer},
        outputTags: {PairDirection.fromProvider},
      );
    phy = Ddr3PhyXilinx(
      input('clk'),
      input('reset'),
      dfi: inner,
      config: p,
      standIn: true,
    );
    for (final i in phy.inputs.values) {
      if (!i.name.startsWith('sim_')) continue;
      createPort(i.name, PortDirection.input, width: i.width);
      i.srcConnection! <= input(i.name);
    }
    for (final o in phy.outputs.values) {
      if (!o.name.startsWith('sim_')) continue;
      addOutput(o.name, width: o.width) <= o;
    }
  }
}

BigInt _bits(BigInt v, int lo, int n) =>
    (v >> lo) & ((BigInt.one << n) - BigInt.one);

/// One cycle as the rising edge after it sees it.
class _Cycle {
  final bool rst;
  final BigInt data;
  final BigInt mask;
  final int en;
  final List<int> shift;
  final List<int> rank;
  final int tSrc;
  final BigInt dq;
  final BigInt dm;
  final int t;
  final bool lvl;
  final bool req;
  final bool wrOverlap;
  _Cycle(
    this.rst,
    this.data,
    this.mask,
    this.en,
    this.shift,
    this.rank,
    this.tSrc,
    this.dq,
    this.dm,
    this.t,
    this.lvl,
    this.req,
    this.wrOverlap,
  );
}

Future<void> _run(
  String name,
  HarborDdrConfig cfg,
  Ddr3PhyXilinxConfig p, {
  int seed = 1,
}) async {
  final top = _Top(cfg, p, name);
  final c = top.phy.dfiConfig;
  final lanes = c.lanes;
  final ranks = c.ranks;
  final dw = c.dataWidth;
  final dynRank = ranks > 1 && p.hasOdelay;
  final s = Sim(top);
  final rnd = Random(seed);
  Logic sig(String n) => top.phy.signals.firstWhere((x) => x.name == n);

  void put(String port, BigInt v) {
    final l = top.input(port).srcConnection!;
    l.inject(LogicValue.ofBigInt(v, l.width));
  }

  BigInt pre(Logic l) => l.previousValue!.toBigInt();

  await s.start();
  Simulator.setMaxSimTime(10000000);
  final shiftSig = [for (var i = 0; i < ranks * lanes; i++) sig('shift_$i')];
  final rankSig = [for (var l = 0; l < lanes; l++) sig('w_srank_$l')];
  final dataQ = sig('dfi_wrdata_q');
  final maskQ = sig('dfi_wrdata_mask_q');
  final enQ = sig('dfi_wrdata_en_q');
  final lvlQ = sig('dfi_wrlvl_en_q');
  final reqQ = sig('dfi_dly_req_q');
  final wrOverlap = top.phy.output('phy_wr_dly_overlap');

  final log = <_Cycle>[];
  var cycle = 0;
  var reqOn = false;
  final acks = <int>[];
  s.onRise(() {
    cycle++;
    if (top.output('dfi_dly_ack').previousValue == LogicValue.one && reqOn) {
      acks.add(cycle - 1);
    }
    log.add(
      _Cycle(
        top.input('reset').srcConnection!.previousValue!.toInt() == 1,
        pre(dataQ),
        pre(maskQ),
        pre(enQ).toInt(),
        [for (final x in shiftSig) pre(x).toInt()],
        [for (final x in rankSig) pre(x).toInt()],
        pre(top.output('sim_dq_t_src')).toInt(),
        top.output('sim_dq_d').previousValue!.isValid
            ? pre(top.output('sim_dq_d'))
            : BigInt.from(-1),
        top.output('sim_dm_d').previousValue!.isValid
            ? pre(top.output('sim_dm_d'))
            : BigInt.from(-1),
        top.output('sim_dq_t').previousValue!.isValid
            ? pre(top.output('sim_dq_t')).toInt()
            : -1,
        pre(lvlQ) == BigInt.one,
        pre(reqQ) == BigInt.one,
        wrOverlap.previousValue == LogicValue.one,
      ),
    );
  });

  // Requests: every write latency with three write DQS values, on each
  // lane and rank, so the shift takes all 8 values.
  final reqs = <(int, int, int, int)>[];
  final vMask = (1 << c.delayWidth) - 1;
  for (var r = 0; r < ranks; r++) {
    for (var l = 0; l < lanes; l++) {
      for (final q in [0, 30, 50]) {
        for (var lat = -4; lat <= 3; lat++) {
          reqs
            ..add((r, l, Ddr3DlySel.writeDqs.index, q))
            ..add((r, l, Ddr3DlySel.writeLat.index, lat & vMask));
        }
      }
    }
  }
  reqs.shuffle(rnd);

  // Bursts: a CAS of a random rank, back to back on one rank, the minimum
  // rank gap on a change of rank, and sometimes idle slots. The data
  // enables follow each CAS by 8 slots.
  final cas = <int, int>{};
  final enSlots = <int>{};
  var nextCas = 4 * 120;
  var lastRank = 0;
  var reqIx = 0;
  var wait = 0;
  var resetAt = -1;
  var resetDone = false;
  var stop = false;
  // Write leveling after every 7th request: no new CAS until the writes
  // are out, then dfi_wrlvl_en for 8 cycles, then a CAS at once. The PHY
  // takes the rank of the last writeDqs request while leveling.
  var lvl = 0;
  var lvlLeft = 0;
  final ones = (BigInt.one << c.ranks * 4) - BigInt.one;
  s.onFall(() {
    final k = cycle;
    if (lvl == 1 &&
        cas.keys.every((x) => x < 4 * k) &&
        enSlots.every((x) => x < 4 * k)) {
      lvl = 2;
      lvlLeft = 8;
    } else if (lvl == 2 && --lvlLeft == 0) {
      lvl = 0;
      nextCas = 4 * (k + 1);
    }
    put('dfi_wrlvl_en', BigInt.from(lvl == 2 ? 1 : 0));
    while (lvl == 0 && nextCas < 4 * (k + 4)) {
      final r = rnd.nextInt(ranks);
      if (r != lastRank) {
        nextCas += c.rankGap - 4;
      }
      if (rnd.nextInt(6) == 0) nextCas += rnd.nextInt(12);
      cas[nextCas] = r;
      for (var j = 0; j < 4; j++) {
        enSlots.add(nextCas + 8 + j);
      }
      lastRank = r;
      nextCas += 4;
    }
    var csN = ones;
    var cmdN = 0xF;
    var en = 0;
    for (var q = 0; q < 4; q++) {
      final r = cas[4 * k + q];
      if (r != null) {
        csN &= ~(BigInt.one << (q * ranks + r));
        cmdN &= ~(1 << q);
      }
      if (enSlots.contains(4 * k + q)) en |= 1 << q;
    }
    put('dfi_cs_n', csN);
    put('dfi_ras_n', BigInt.from(0xF));
    put('dfi_cas_n', BigInt.from(cmdN));
    put('dfi_we_n', BigInt.from(cmdN));
    put('dfi_wrdata_en', BigInt.from(en));
    var d = BigInt.zero;
    for (var i = 0; i < 2 * dw * 4; i += 32) {
      d |= BigInt.from(rnd.nextInt(1 << 32)) << i;
    }
    put('dfi_wrdata', d);
    put('dfi_wrdata_mask', BigInt.from(rnd.nextInt(1 << (2 * lanes * 4))));

    // A reset in the middle of a burst, once, halfway through.
    if (!resetDone && reqIx >= reqs.length ~/ 2 && en != 0 && resetAt < 0) {
      resetAt = k;
      put('reset', BigInt.one);
    } else if (resetAt >= 0 && !resetDone && k >= resetAt + 3) {
      put('reset', BigInt.zero);
      resetDone = true;
    }

    // One delay request at a time: hold it to the ack, then let traffic
    // run.
    if (reqOn) {
      if (acks.isNotEmpty && acks.last == k - 1) {
        reqOn = false;
        put('dfi_dly_req', BigInt.zero);
        wait = 6 + rnd.nextInt(20);
        if (reqIx % 7 == 0) lvl = 1;
      }
    } else if (wait > 0) {
      wait--;
    } else if (reqIx < reqs.length) {
      final (r, l, sel, v) = reqs[reqIx++];
      if (ranks > 1) put('dfi_dly_rank', BigInt.from(r));
      put('dfi_dly_lane', BigInt.from(l));
      put('dfi_dly_bit', BigInt.zero);
      put('dfi_dly_sel', BigInt.from(sel));
      put('dfi_dly_op', BigInt.from(Ddr3DlyOp.load.index));
      put('dfi_dly_value', BigInt.from(v));
      put('dfi_dly_req', BigInt.one);
      reqOn = true;
    } else {
      stop = true;
    }
  });
  s.set('dfi_init_start', 1);
  s.set('sim_idelay_rdy', 1);
  while (!stop) {
    await s.cycles(50);
  }
  await s.cycles(20);
  await s.stop();
  expect(resetDone, isTrue);
  expect(acks, hasLength(reqs.length));

  // The model. x0 is the input register, x1 and x2 the words before it.
  const off = 10;
  final seen = [for (var l = 0; l < lanes; l++) <int>{}];
  var lagCycles = 0;
  var rankSwitches = 0;
  var lvlSwitches = 0;
  var resetEntries = 0;
  for (var k = 2; k < log.length; k++) {
    final now = log[k];
    final last = log[k - 1];
    // Before the first write traffic the falling edge flops may not have
    // a value yet.
    if (k < 100) continue;
    List<BigInt> words(BigInt Function(_Cycle) f) {
      final x0 = f(now);
      final x1 = last.rst ? BigInt.zero : f(last);
      final x2 = last.rst || log[k - 2].rst ? BigInt.zero : f(log[k - 2]);
      return [x2, x1, x0];
    }

    final dq = words((e) => e.data);
    final dm = words((e) => e.mask);
    final en = words((e) => BigInt.from(e.en));
    int beatEn(int b) => (en[b ~/ 8] >> ((b % 8) ~/ 2)).toInt() & 1;
    BigInt beatDq(int b, int l) {
      final j = b % 8;
      return _bits(dq[b ~/ 8], (j >> 1) * 2 * dw + (j & 1) * dw + l * 8, 8);
    }

    int beatDm(int b, int l) {
      final j = b % 8;
      return _bits(
        dm[b ~/ 8],
        (j >> 1) * 2 * lanes + (j & 1) * lanes + l,
        1,
      ).toInt();
    }

    // DQ pin order of sim_dq_d: lane, bit, then beat.
    (BigInt, int) laneWord(int l, int sh) {
      var q = BigInt.zero;
      var m = 0;
      for (var i = 0; i < 8; i++) {
        final b = off - sh + i;
        final v = beatDq(b, l);
        for (var bit = 0; bit < 8; bit++) {
          if ((v >> bit) & BigInt.one == BigInt.one) {
            q |= BigInt.one << ((l * 8 + bit) * 8 + i);
          }
        }
        if (!p.forceDmLow) m |= (beatDm(b, l) & beatEn(b)) << i;
      }
      return (q, m);
    }

    var wantDq = BigInt.zero;
    var oldDq = BigInt.zero;
    var wantDm = 0;
    var oldDm = 0;
    var wantT = 0;
    var newT = 0;
    for (var l = 0; l < lanes; l++) {
      final r = dynRank ? now.rank[l] : 0;
      if (dynRank && r != last.rank[l]) {
        rankSwitches++;
        if (now.lvl) lvlSwitches++;
      }
      final sh = now.shift[r * lanes + l];
      seen[l].add(sh);
      final (q, m) = laneWord(l, sh);
      final (oq, om) = laneWord(l, last.shift[r * lanes + l]);
      wantDq |= q;
      oldDq |= oq;
      wantDm |= m << (l * 8);
      oldDm |= om << (l * 8);
      final src = (now.tSrc >> l) & 1;
      final srcLast = (last.tSrc >> l) & 1;
      wantT |= (now.rst ? 1 : src & srcLast) << l;
      newT |= (last.rst ? 1 : src & srcLast) << l;
    }
    expect(now.dq, isNot(BigInt.from(-1)), reason: 'DQ is X in cycle $k');
    expect(now.dm, isNot(BigInt.from(-1)), reason: 'DM is X in cycle $k');
    expect(now.t, isNot(-1), reason: 'T is X in cycle $k');
    final changed = [
      for (var i = 0; i < now.shift.length; i++)
        if (now.shift[i] != last.shift[i]) i,
    ].isNotEmpty;
    // The falling edge flops took reset in the cycle it came.
    final parentDq = now.rst ? BigInt.zero : wantDq;
    final parentDm = BigInt.from(now.rst ? 0 : wantDm);
    if (now.rst && !last.rst) {
      // The falling edge flops have no reset now: in the first reset cycle
      // they hold the window, a cycle later the rising edge flops before
      // them are at reset. T is high on the pins from the first cycle.
      expect(now.dq, anyOf(wantDq, oldDq), reason: 'reset cycle $k');
      expect(
        now.dm,
        anyOf(BigInt.from(wantDm), BigInt.from(oldDm)),
        reason: 'reset cycle $k',
      );
      resetEntries++;
    } else if (now.dq != parentDq || now.dm != parentDm) {
      // The new shift is in the words one cycle after it loads.
      expect(changed, isTrue, reason: 'cycle $k');
      expect(now.dq, oldDq, reason: 'cycle $k');
      expect(now.dm, BigInt.from(oldDm), reason: 'cycle $k');
      lagCycles++;
    }
    // The drive is the same, but it takes a reset one cycle later.
    expect(now.t, newT, reason: 'T in cycle $k');
    if (!(now.rst && !last.rst)) {
      expect(now.t, wantT, reason: 'T in cycle $k');
    }
  }
  // Each shift load is in the words on or before its ack.
  for (var k = 1; k < log.length; k++) {
    final changed = [
      for (var i = 0; i < log[k].shift.length; i++)
        if (log[k].shift[i] != log[k - 1].shift[i]) i,
    ].isNotEmpty;
    if (!changed || log[k - 1].rst) continue;
    final a = acks.firstWhere((x) => x >= k - 1, orElse: () => -1);
    expect(a, greaterThan(k), reason: 'shift load in cycle $k');
  }
  for (var l = 0; l < lanes; l++) {
    expect(seen[l], containsAll([0, 1, 2, 3, 4, 5, 6, 7]), reason: 'lane $l');
  }
  if (dynRank) {
    expect(rankSwitches, greaterThan(20));
    expect(lvlSwitches, greaterThan(0), reason: 'rank switches in leveling');
  }
  expect(resetEntries, 1);

  // The bench sends write data while write delay requests wait for their
  // ack, so phy_wr_dly_overlap sets. It sets only on write data that came
  // with a request at the input register, and the reset clears it.
  var wrSets = 0;
  for (var k = 1; k < log.length; k++) {
    if (log[k].wrOverlap && !log[k - 1].wrOverlap) {
      wrSets++;
      expect(log[k - 1].en, isNot(0), reason: 'flag set in cycle $k');
      expect(log[k - 1].req, isTrue, reason: 'flag set in cycle $k');
    }
    if (log[k].wrOverlap && log[k - 1].rst) fail('flag after reset, $k');
  }
  expect(wrSets, 2, reason: 'once before the reset and once after');
  print(
    '$name seed $seed: ${log.length} cycles, $lagCycles cycles with the '
    'shift lag, $rankSwitches rank switches, $lvlSwitches in leveling',
  );
}

/// Sends one cycle of write data [off] cycles after a delay request of class
/// [sel], for every [offs], and checks phy_wr_dly_overlap against the three
/// parts of the write delay window: a request at the input register, the
/// running request and the cycle of the ack. Each part has to set the flag
/// alone for a write delay request. A read delay request, and data after the
/// ack, have to leave it low.
Future<void> _flagByPart(
  HarborDdrConfig cfg,
  Ddr3PhyXilinxConfig p,
  List<Ddr3DlySel> sels,
  List<int> offs,
) async {
  final top = _Top(cfg, p, 'flag');
  final s = Sim(top);
  Logic sig(String n) => top.phy.signals.firstWhere((x) => x.name == n);
  void put(String port, int v) {
    final l = top.input(port).srcConnection!;
    l.inject(LogicValue.ofInt(v, l.width));
  }

  bool one(Logic l) => l.previousValue == LogicValue.one;

  await s.start();
  final idle = sig('dly_idle');
  final run = sig('dly_run');
  final ackP = sig('dly_ack_p');
  final cWr = [sig('dly_c_wrdqs'), sig('dly_c_lat')];
  final reqQ = sig('dfi_dly_req_q');
  final enQ = sig('dfi_wrdata_en_q');
  final flag = top.phy.output('phy_wr_dly_overlap');
  Simulator.setMaxSimTime(100000000);
  s.set('dfi_init_start', 1);
  s.set('sim_idelay_rdy', 1);

  const total = 90;
  var t = -1;
  var sel = Ddr3DlySel.writeDqs;
  var off = 0;
  var reqOn = false;
  var ackAt = -1;
  // Per cycle: reset, data, idle part, run part, ack part, flag.
  final log = <(bool, bool, bool, bool, bool, bool)>[];
  final wrSel = {Ddr3DlySel.writeDqs, Ddr3DlySel.writeLat};
  s.onFall(() {
    if (t == 0) put('reset', 1);
    if (t == 3) put('reset', 0);
    if (t == 10) {
      put('dfi_dly_lane', 0);
      put('dfi_dly_bit', 0);
      put('dfi_dly_sel', sel.index);
      put('dfi_dly_op', Ddr3DlyOp.load.index);
      put('dfi_dly_value', 0);
      put('dfi_dly_req', 1);
      reqOn = true;
    }
    if (reqOn && top.output('dfi_dly_ack').value == LogicValue.one) {
      reqOn = false;
      ackAt = t;
      put('dfi_dly_req', 0);
    }
    put('dfi_wrdata_en', t == 10 + off ? 1 : 0);
  });
  s.onRise(() {
    final w = wrSel.contains(sel);
    final cls = w && cWr.any(one);
    log.add((
      top.input('reset').srcConnection!.previousValue == LogicValue.one,
      enQ.previousValue!.isValid && enQ.previousValue!.toInt() != 0,
      w && one(idle) && one(reqQ),
      one(run) && cls,
      one(ackP) && cls,
      one(flag),
    ));
    t++;
  });

  final sets = {'idle': 0, 'run': 0, 'ack': 0};
  var readData = 0;
  var lateData = 0;
  for (final q in sels) {
    for (final o in offs) {
      sel = q;
      off = o;
      // The first rising edge after this makes it cycle 0.
      t = -1;
      reqOn = false;
      ackAt = -1;
      log.clear();
      await s.cycles(total);
      expect(ackAt, greaterThan(0), reason: '$q ack');
      for (var k = 6; k < log.length; k++) {
        final (rst, en, a, r, c, f) = log[k - 1];
        final want = !rst && (log[k - 1].$6 || (en && (a || r || c)));
        expect(log[k].$6, want, reason: '$q data at $o, cycle $k');
        if (en && !rst && !f) {
          if (a) sets['idle'] = sets['idle']! + 1;
          if (r) sets['run'] = sets['run']! + 1;
          if (c) sets['ack'] = sets['ack']! + 1;
          if (!wrSel.contains(q)) readData++;
        }
      }
      if (10 + o > ackAt + 5) {
        lateData++;
        expect(log.last.$6, isFalse, reason: '$q data at $o, after the ack');
      }
      if (!wrSel.contains(q)) {
        expect(log.last.$6, isFalse, reason: '$q is a read delay request');
      }
    }
  }
  expect(sets['idle'], greaterThan(0), reason: 'request at the input');
  expect(sets['run'], greaterThan(0), reason: 'running request');
  expect(sets['ack'], greaterThan(0), reason: 'cycle of the ack');
  expect(readData, greaterThan(0), reason: 'data with a read delay request');
  expect(lateData, greaterThan(0), reason: 'data after the ack');
  await s.stop();
}

void main() {
  tearDown(Simulator.reset);

  final arty = HarborDdr3Board.artyS7().xilinx!;
  final kc705 = HarborDdr3Board.kc705().xilinx!;

  test('Arty S7, 1 rank', () async {
    for (final seed in [1, 2]) {
      await _run('arty', const HarborDdrConfig.artyS7(), arty, seed: seed);
      await Simulator.reset();
    }
  }, timeout: const Timeout(Duration(minutes: 20)));

  test(
    'Arty S7 with forceDmLow',
    () => _run(
      'arty_dm0',
      const HarborDdrConfig.artyS7(),
      Ddr3PhyXilinxConfig(
        bank: arty.bank,
        tCkPs: arty.tCkPs,
        maxRoundTripPs: arty.maxRoundTripPs,
        idelayLocs: arty.idelayLocs,
        writePhase: arty.writePhase,
        alignedDqClkDiv: true,
        forceDmLow: true,
      ),
    ),
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test('KC705, 1 rank', () async {
    for (final seed in [1, 2]) {
      await _run('kc705_1', kc705Small1At333, kc705, seed: seed);
      await Simulator.reset();
    }
  }, timeout: const Timeout(Duration(minutes: 20)));

  test(
    'KC705, 2 ranks with rank changes at the minimum gap',
    () async {
      for (final seed in [1, 2, 3]) {
        await _run('kc705_2', kc705SmallAt333, kc705, seed: seed);
        await Simulator.reset();
      }
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'write delay overlap flag, each part of the window alone',
    () => _flagByPart(kc705Small1At333, kc705, [
      Ddr3DlySel.writeDqs,
      Ddr3DlySel.writeLat,
      Ddr3DlySel.readDqs,
      Ddr3DlySel.readDq,
    ], [for (var o = 0; o < 40; o++) o] + [75]),
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
