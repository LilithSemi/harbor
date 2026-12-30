import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/bus/guard/axi4_master_guard.dart';
import 'package:harbor/src/bus/guard/master_guard.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

typedef _Beat = ({int data, int resp, bool last, int cycle});

class _Read {
  _Read(this.id, this.addr, this.len);
  final int id;
  final int addr;
  final int len;
  final beats = <_Beat>[];
  bool get done => beats.isNotEmpty && beats.last.last;
}

class _Write {
  _Write(this.id, this.addr, this.data);
  final int id;
  final int addr;
  final List<int> data;
  int get len => data.length - 1;
  bool awSent = false;
  int? resp;
}

class _SlaveRead {
  _SlaveRead(this.id, this.addr, this.len);
  final int id;
  final int addr;
  final int len;
  int beat = 0;
}

int _data(int addr, int beat) => 0x10000000 | addr << 8 | beat;

/// An AXI4 master on `up` and a slave model on `down`. Every call to [step]
/// is one clock. Inputs change after the falling edge and the bench reads
/// the cycle on the rising edge.
class _Bench {
  _Bench({HarborMasterGuardConfig? guardConfig, int seed = 1})
    : rng = Random(seed) {
    guard = HarborAxi4MasterGuard(
      up,
      config: guardConfig ?? const HarborMasterGuardConfig(),
      name: 'guard',
    );
    for (final s in up.getPorts([PairDirection.fromProvider]).values) {
      s.inject(0);
    }
    for (final s in down.getPorts([PairDirection.fromConsumer]).values) {
      s.inject(0);
    }
    guard.input('clk').srcConnection! <= clk;
    guard.input('reset').srcConnection! <= reset;
    guard.input('fabric_reset').srcConnection! <= fabricReset;
    guard.input('reset_request').srcConnection! <= resetRequest;
  }

  final Random rng;
  final up = Axi4Interface(addressWidth: 32, dataWidth: 32, idWidth: 4);
  late final HarborAxi4MasterGuard guard;
  Axi4Interface get down => guard.down;

  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset')..inject(1);
  final fabricReset = Logic(name: 'fabric_reset')..inject(0);
  final resetRequest = Logic(name: 'reset_request')..inject(0);

  int fr = 0;
  int rq = 0;
  int cycle = 0;

  // Master.
  final arQ = <_Read>[];
  final awQ = <_Write>[];
  final wQ = <_Write>[];
  _Read? arCur;
  _Write? awCur;
  int wIdx = 0;
  bool wLead = false;
  bool awGate = true;

  /// The master sends no more W beats when this many are sent.
  int? wStopAt;
  int wSentTotal = 0;
  bool? rReady = true;
  bool randomGaps = false;
  final inflightR = <_Read>[];
  final inflightW = <_Write>[];
  final unexpected = <String>[];
  final upAr = <int>[];
  final upR = <int>[];
  final upAw = <int>[];
  final upW = <int>[];
  final upB = <int>[];

  // Slave.
  bool? arReady = true;
  bool? awReady = true;
  bool? wReady = true;
  bool rHold = false;
  bool bHold = false;
  bool interleave = false;

  /// R beats the slave may still send. Null has no limit.
  int? rBudget;
  final sReads = <_SlaveRead>[];
  _SlaveRead? rCur;
  final sAw = <int>[];
  int sWBursts = 0;
  final bQ = <int>[];
  final downAr = <int>[];
  final downR = <int>[];
  final downAw = <int>[];
  final downW = <int>[];
  final downWStrb = <int>[];
  final downWLast = <bool>[];
  final downB = <int>[];

  bool masterReset = false;
  bool resetDone = false;
  bool timedOut = false;
  bool upRValid = false;
  int upRData = 0;
  bool downArValid = false;
  bool downWValid = false;
  bool downRReady = false;

  Future<void> start() async {
    await guard.build();
    Simulator.setMaxSimTime(4000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
  }

  bool _pick(bool? b) => b ?? rng.nextBool();

  void _driveMaster() {
    if (masterReset) {
      arQ.clear();
      awQ.clear();
      wQ.clear();
      inflightR.clear();
      inflightW.clear();
      arCur = null;
      awCur = null;
      wIdx = 0;
    }
    final gap = randomGaps && rng.nextInt(3) == 0;
    if (arCur == null && arQ.isNotEmpty && !gap) arCur = arQ.removeAt(0);
    final ar = arCur;
    up.arValid.inject(ar == null ? 0 : 1);
    up.arId.inject(ar?.id ?? 0);
    up.arAddr.inject(ar?.addr ?? 0);
    up.arLen.inject(ar?.len ?? 0);
    up.arSize.inject(2);
    up.arBurst.inject(1);

    if (awCur == null && awGate && awQ.isNotEmpty && !gap) {
      awCur = awQ.removeAt(0);
    }
    final aw = awCur;
    up.awValid.inject(aw == null ? 0 : 1);
    up.awId.inject(aw?.id ?? 0);
    up.awAddr.inject(aw?.addr ?? 0);
    up.awLen.inject(aw?.len ?? 0);
    up.awSize.inject(2);
    up.awBurst.inject(1);

    final w = wQ.isEmpty ? null : wQ.first;
    final stopped = wStopAt != null && wSentTotal >= wStopAt!;
    final wOn = w != null && (wLead || w.awSent) && !stopped;
    up.wValid.inject(wOn ? 1 : 0);
    up.wData.inject(wOn ? w.data[wIdx] : 0);
    up.wStrb.inject(wOn ? 0xf : 0);
    up.wLast.inject(wOn && wIdx == w.len ? 1 : 0);
    up.rReady.inject(_pick(rReady) ? 1 : 0);
    up.bReady.inject(1);
  }

  void _driveSlave() {
    if (fr == 1) {
      sReads.clear();
      rCur = null;
      sAw.clear();
      sWBursts = 0;
      bQ.clear();
    }
    down.arReady.inject(_pick(arReady) ? 1 : 0);
    down.awReady.inject(_pick(awReady) ? 1 : 0);
    down.wReady.inject(_pick(wReady) ? 1 : 0);
    if (rCur == null && !rHold && (rBudget ?? 1) > 0 && sReads.isNotEmpty) {
      final heads = <_SlaveRead>[];
      for (final r in sReads) {
        if (!heads.any((h) => h.id == r.id)) heads.add(r);
      }
      rCur = interleave ? heads[rng.nextInt(heads.length)] : heads.first;
    }
    final r = rCur;
    down.rValid.inject(r == null ? 0 : 1);
    down.rId.inject(r?.id ?? 0);
    down.rData.inject(r == null ? 0 : _data(r.addr, r.beat));
    down.rResp.inject(0);
    down.rLast.inject(r != null && r.beat == r.len ? 1 : 0);
    final b = !bHold && bQ.isNotEmpty;
    down.bValid.inject(b ? 1 : 0);
    down.bId.inject(b ? bQ.first : 0);
    down.bResp.inject(0);
  }

  static bool _p(Logic l) => l.previousValue!.toBool();
  static int _v(Logic l) => l.previousValue!.toInt();

  void _observeMaster() {
    if (_p(up.arValid) && _p(up.arReady)) {
      inflightR.add(arCur!);
      arCur = null;
      upAr.add(cycle);
    }
    upRValid = _p(up.rValid);
    upRData = _v(up.rData);
    if (_p(up.rValid) && _p(up.rReady)) {
      upR.add(cycle);
      final id = _v(up.rId);
      final i = inflightR.indexWhere((r) => r.id == id);
      if (i < 0) {
        unexpected.add('R id $id at $cycle');
      } else {
        final r = inflightR[i];
        final last = _p(up.rLast);
        r.beats.add((
          data: _v(up.rData),
          resp: _v(up.rResp),
          last: last,
          cycle: cycle,
        ));
        if (last) inflightR.removeAt(i);
      }
    }
    if (_p(up.awValid) && _p(up.awReady)) {
      awCur!.awSent = true;
      inflightW.add(awCur!);
      awCur = null;
      upAw.add(cycle);
    }
    if (_p(up.wValid) && _p(up.wReady)) {
      upW.add(cycle);
      wSentTotal++;
      if (_p(up.wLast)) {
        wQ.removeAt(0);
        wIdx = 0;
      } else {
        wIdx++;
      }
    }
    if (_p(up.bValid) && _p(up.bReady)) {
      upB.add(cycle);
      final id = _v(up.bId);
      final i = inflightW.indexWhere((w) => w.id == id);
      if (i < 0) {
        unexpected.add('B id $id at $cycle');
      } else {
        inflightW.removeAt(i).resp = _v(up.bResp);
      }
    }
    masterReset = _p(guard.masterReset);
    resetDone = _p(guard.resetDone);
    timedOut = _p(guard.drainTimedOut);
  }

  void _observeSlave() {
    downArValid = _p(down.arValid);
    downWValid = _p(down.wValid);
    downRReady = _p(down.rReady);
    if (_p(down.arValid) && _p(down.arReady)) {
      sReads.add(_SlaveRead(_v(down.arId), _v(down.arAddr), _v(down.arLen)));
      downAr.add(cycle);
    }
    if (_p(down.rValid) && _p(down.rReady)) {
      downR.add(cycle);
      final r = rCur!;
      if (rBudget != null) rBudget = rBudget! - 1;
      if (r.beat == r.len) sReads.remove(r);
      r.beat++;
      rCur = null;
    }
    if (_p(down.awValid) && _p(down.awReady)) {
      sAw.add(_v(down.awId));
      downAw.add(cycle);
    }
    if (_p(down.wValid) && _p(down.wReady)) {
      downW.add(cycle);
      downWStrb.add(_v(down.wStrb));
      downWLast.add(_p(down.wLast));
      if (_p(down.wLast)) sWBursts++;
    }
    while (sAw.isNotEmpty && sWBursts > 0) {
      bQ.add(sAw.removeAt(0));
      sWBursts--;
    }
    if (_p(down.bValid) && _p(down.bReady)) {
      downB.add(cycle);
      bQ.removeAt(0);
    }
  }

  Future<void> step() async {
    await clk.nextNegedge;
    fabricReset.inject(fr);
    resetRequest.inject(rq);
    _driveMaster();
    _driveSlave();
    await clk.nextPosedge;
    _observeMaster();
    _observeSlave();
    cycle++;
  }

  Future<void> run(bool Function() done, {int limit = 400}) async {
    for (var i = 0; i < limit; i++) {
      if (done()) return;
      await step();
    }
    throw StateError('bench did not finish');
  }

  Future<void> steps(int count) async {
    for (var i = 0; i < count; i++) {
      await step();
    }
  }

  void write(_Write w) {
    awQ.add(w);
    wQ.add(w);
  }
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('pass through keeps every handshake on the fabric cycle', () async {
    final b = _Bench(seed: 7)
      ..arReady = null
      ..awReady = null
      ..wReady = null
      ..rReady = null
      ..interleave = true
      ..wLead = true
      ..randomGaps = true;
    await b.start();
    final rng = Random(3);
    final reads = <_Read>[];
    final writes = <_Write>[];
    for (var i = 0; i < 24; i++) {
      final r = _Read(rng.nextInt(4), i * 16, rng.nextInt(4));
      reads.add(r);
      b.arQ.add(r);
      final w = _Write(rng.nextInt(4), i * 16, [
        for (var k = 0; k <= rng.nextInt(4); k++) rng.nextInt(1 << 32),
      ]);
      writes.add(w);
      b.write(w);
    }
    await b.run(
      () => reads.every((r) => r.done) && writes.every((w) => w.resp != null),
      limit: 2000,
    );
    expect(b.upAr, b.downAr);
    expect(b.upR, b.downR);
    expect(b.upAw, b.downAw);
    expect(b.upW, b.downW);
    expect(b.upB, b.downB);
    expect(b.unexpected, isEmpty);
    for (final r in reads) {
      expect(r.beats.length, r.len + 1);
      for (var k = 0; k <= r.len; k++) {
        expect(r.beats[k].data, _data(r.addr, k));
        expect(r.beats[k].resp, 0);
        expect(r.beats[k].last, k == r.len);
      }
    }
    expect(writes.map((w) => w.resp), everyElement(0));
    expect(b.timedOut, isFalse);
    await Simulator.endSimulation();
  });

  for (final seed in [11, 12, 13]) {
    test(
      'random traffic cut by fabric_reset ends every access, seed $seed',
      () async {
        final b = _Bench(seed: seed)
          ..arReady = null
          ..awReady = null
          ..wReady = null
          ..rReady = null
          ..interleave = true
          ..wLead = true
          ..randomGaps = true;
        await b.start();
        final rng = Random(seed);
        final reads = <_Read>[];
        final writes = <_Write>[];
        for (var i = 0; i < 16; i++) {
          final r = _Read(rng.nextInt(4), i * 16, rng.nextInt(4));
          reads.add(r);
          b.arQ.add(r);
          final w = _Write(rng.nextInt(4), i * 16, [
            for (var k = 0; k <= rng.nextInt(4); k++) k,
          ]);
          writes.add(w);
          b.write(w);
        }
        await b.steps(20 + rng.nextInt(20));
        b.fr = 1;
        await b.steps(1 + rng.nextInt(3));
        b.fr = 0;
        await b.run(
          () =>
              reads.every((r) => r.done) && writes.every((w) => w.resp != null),
          limit: 2000,
        );
        expect(b.unexpected, isEmpty);
        for (final r in reads) {
          expect(r.beats.length, r.len + 1);
          expect(r.beats.where((x) => x.last).length, 1);
          expect(r.beats.last.last, isTrue);
        }
        expect(reads.expand((r) => r.beats).any((x) => x.resp == 2), isTrue);
        expect(writes.map((w) => w.resp), everyElement(anyOf(0, 2)));
        await b.steps(10);
        expect(b.unexpected, isEmpty);
        await Simulator.endSimulation();
      },
    );
  }

  test('fabric_reset after beat 1 of a 4 beat read sends beats 2 to 4 '
      'with SLVERR', () async {
    final b = _Bench()..rBudget = 1;
    await b.start();
    final r = _Read(3, 0x100, 3);
    b.arQ.add(r);
    await b.run(() => r.beats.length == 1);
    await b.steps(3);
    expect(r.beats.length, 1);
    b.fr = 1;
    await b.steps(2);
    b.fr = 0;
    await b.run(() => r.done, limit: 10);
    expect(r.beats.length, 4);
    expect(r.beats[0].data, _data(0x100, 0));
    expect(r.beats[0].resp, 0);
    for (var k = 1; k < 4; k++) {
      expect(r.beats[k].resp, 2);
      expect(r.beats[k].data, 0);
      expect(r.beats[k].last, k == 3);
    }
    expect(b.unexpected, isEmpty);
    expect(b.downR.length, 1);
    await Simulator.endSimulation();
  });

  test(
    'fabric_reset before WLAST takes the W beats and sends one SLVERR B',
    () async {
      final b = _Bench()..wStopAt = 2;
      await b.start();
      final w = _Write(5, 0x40, [1, 2, 3, 4]);
      b.write(w);
      await b.run(() => b.wSentTotal == 2);
      await b.steps(2);
      b.fr = 1;
      await b.step();
      expect(b.downWValid, isFalse);
      b.wStopAt = null;
      await b.step();
      b.fr = 0;
      await b.run(() => w.resp != null, limit: 20);
      expect(w.resp, 2);
      expect(b.wSentTotal, 4);
      expect(b.downW.length, 2);
      expect(b.downB, isEmpty);
      expect(b.upB.length, 1);
      await b.steps(5);
      expect(b.upB.length, 1);
      expect(b.unexpected, isEmpty);

      final n = _Write(6, 0x80, [9]);
      b.write(n);
      await b.run(() => n.resp != null, limit: 20);
      expect(n.resp, 0);
      await Simulator.endSimulation();
    },
  );

  test(
    'two reads with different IDs in flight are both answered in order',
    () async {
      final b = _Bench(seed: 4)
        ..interleave = true
        ..rBudget = 2;
      await b.start();
      final a = _Read(1, 0x200, 3);
      final c = _Read(2, 0x300, 2);
      b.arQ.addAll([a, c]);
      await b.run(() => b.downR.length == 2);
      await b.steps(2);
      b.fr = 1;
      await b.step();
      b.fr = 0;
      await b.run(() => a.done && c.done, limit: 20);
      for (final r in [a, c]) {
        expect(r.beats.length, r.len + 1);
        expect(r.beats.where((x) => x.last).length, 1);
        expect(r.beats.last.last, isTrue);
      }
      final cutA = a.beats.where((x) => x.resp == 2).map((x) => x.cycle);
      final cutC = c.beats.where((x) => x.resp == 2).map((x) => x.cycle);
      expect(cutA.length + cutC.length, 5);
      expect(cutA.last, lessThan(cutC.first), reason: 'oldest read first');
      expect(b.unexpected, isEmpty);
      await Simulator.endSimulation();
    },
  );

  test(
    'an R beat that waits on up stays the same through fabric_reset',
    () async {
      final b = _Bench()..rReady = false;
      await b.start();
      final r = _Read(7, 0x500, 1);
      b.arQ.add(r);
      await b.steps(6);
      expect(b.upRValid, isTrue);
      expect(b.upRData, _data(0x500, 0));
      b.fr = 1;
      for (var i = 0; i < 3; i++) {
        await b.step();
        expect(b.upRValid, isTrue);
        expect(b.upRData, _data(0x500, 0));
      }
      b.fr = 0;
      b.rReady = true;
      await b.run(() => r.done, limit: 10);
      expect(r.beats.map((x) => x.resp), [0, 2]);
      expect(r.beats[0].data, _data(0x500, 0));
      expect(r.beats[1].last, isTrue);
      await Simulator.endSimulation();
    },
  );

  test('an ARVALID held during fabric_reset is not taken', () async {
    final b = _Bench();
    await b.start();
    b.fr = 1;
    final r = _Read(2, 0x600, 1);
    b.arQ.add(r);
    for (var i = 0; i < 6; i++) {
      await b.step();
      expect(b.downArValid, isFalse);
    }
    expect(b.upAr, isEmpty);
    expect(r.beats, isEmpty);
    b.fr = 0;
    await b.run(() => r.done, limit: 20);
    expect(r.beats.map((x) => x.resp), [0, 0]);
    expect(r.beats.map((x) => x.data), [_data(0x600, 0), _data(0x600, 1)]);
    await Simulator.endSimulation();
  });

  test('a write with W before AW pairs on the fabric and on a cut', () async {
    final b = _Bench()
      ..wLead = true
      ..awGate = false;
    await b.start();
    final w = _Write(3, 0x700, [1, 2]);
    b.write(w);
    await b.run(() => b.downW.length == 2);
    await b.steps(2);
    b.awGate = true;
    await b.run(() => w.resp != null, limit: 20);
    expect(w.resp, 0);
    expect(b.downAw.length, 1);

    final c = _Write(4, 0x710, [5, 6]);
    b.awGate = false;
    b.write(c);
    await b.run(() => b.downW.length == 4);
    b.fr = 1;
    await b.steps(2);
    b.fr = 0;
    b.awGate = true;
    await b.run(() => c.resp != null, limit: 20);
    expect(c.resp, 2);
    expect(b.downAw.length, 1, reason: 'the guard takes the cut AW');

    final d = _Write(4, 0x720, [7]);
    b.write(d);
    await b.run(() => d.resp != null, limit: 20);
    expect(d.resp, 0);
    expect(b.downAw.length, 2);
    expect(b.unexpected, isEmpty);
    await Simulator.endSimulation();
  });

  test('reset_request drains the reads in flight then holds', () async {
    final b = _Bench()..rHold = true;
    await b.start();
    final r = _Read(1, 0x800, 3);
    b.arQ.add(r);
    await b.steps(3);
    b.rq = 1;
    await b.step();
    b.rq = 0;
    final late = _Read(2, 0x900, 0);
    b.arQ.add(late);
    await b.steps(5);
    expect(b.downAr.length, 1, reason: 'no new AR in the drain');
    b.rHold = false;
    var holdCycles = 0;
    var donePulses = 0;
    for (var i = 0; i < 60; i++) {
      await b.step();
      if (b.masterReset) holdCycles++;
      if (b.resetDone) donePulses++;
    }
    expect(r.beats.map((x) => x.resp), [0, 0, 0, 0]);
    expect(holdCycles, 16);
    expect(donePulses, 1);
    expect(b.timedOut, isFalse);
    await Simulator.endSimulation();
  });

  test('a drain timeout swallows the orphan R burst', () async {
    final b = _Bench(
      guardConfig: const HarborMasterGuardConfig(drainTimeout: 8),
    )..rHold = true;
    await b.start();
    b.arQ.add(_Read(1, 0xa00, 3));
    await b.steps(3);
    b.rq = 1;
    await b.step();
    final drainStart = b.cycle;
    b.rq = 0;
    int? timedOutAt;
    var holdCycles = 0;
    while (timedOutAt == null || b.masterReset) {
      await b.step();
      if (b.timedOut) timedOutAt ??= b.cycle - 1;
      if (b.masterReset) holdCycles++;
      if (b.cycle > drainStart + 60) fail('no release');
    }
    expect(timedOutAt - drainStart, 8);
    expect(holdCycles, 16);
    b.rHold = false;
    b.rReady = false;
    await b.run(() => b.downR.length == 4, limit: 20);
    await b.steps(3);
    expect(b.upR, isEmpty, reason: 'the late beats do not reach up');
    expect(b.unexpected, isEmpty);
    expect(b.timedOut, isTrue, reason: 'sticky');
    await Simulator.endSimulation();
  });

  test('a new AR waits for the orphans and a write does not', () async {
    final b = _Bench(
      guardConfig: const HarborMasterGuardConfig(drainTimeout: 8),
    )..rHold = true;
    await b.start();
    b.arQ.add(_Read(1, 0xb00, 1));
    await b.steps(3);
    b.rq = 1;
    await b.step();
    b.rq = 0;
    await b.run(() => b.timedOut && !b.masterReset, limit: 60);
    final r = _Read(1, 0xc00, 0);
    final w = _Write(1, 0xc00, [3]);
    b.arQ.add(r);
    b.write(w);
    await b.run(() => w.resp != null, limit: 20);
    expect(w.resp, 0);
    for (var i = 0; i < 5; i++) {
      await b.step();
      expect(b.downArValid, isFalse, reason: 'the orphan read stalls AR');
    }
    expect(b.downAr.length, 1);
    b.rHold = false;
    await b.run(() => r.done, limit: 20);
    expect(b.downAr.length, 2);
    expect(r.beats.single.data, _data(0xc00, 0));
    expect(r.beats.single.resp, 0);
    expect(b.unexpected, isEmpty);
    await Simulator.endSimulation();
  });

  test('a drain timeout ends an open W burst with empty strobes', () async {
    final b =
        _Bench(guardConfig: const HarborMasterGuardConfig(drainTimeout: 8))
          ..wStopAt = 2
          ..bHold = true;
    await b.start();
    b.write(_Write(2, 0xd00, [1, 2, 3, 4]));
    await b.run(() => b.wSentTotal == 2);
    b.rq = 1;
    await b.step();
    b.rq = 0;
    await b.run(() => b.timedOut && !b.masterReset, limit: 60);
    expect(b.downW.length, 4);
    expect(b.downWStrb, [0xf, 0xf, 0, 0]);
    expect(b.downWLast, [false, false, false, true]);
    b.bHold = false;
    await b.run(() => b.downB.length == 1, limit: 10);
    await b.steps(2);
    expect(b.upB, isEmpty);
    expect(b.unexpected, isEmpty);

    b.wStopAt = null;
    final n = _Write(2, 0xd40, [8]);
    b.write(n);
    await b.run(() => n.resp != null, limit: 20);
    expect(n.resp, 0);
    await Simulator.endSimulation();
  });

  test('fabric_reset in the hold keeps the full hold and reset_done', () async {
    final b = _Bench();
    await b.start();
    b.rq = 1;
    await b.step();
    b.rq = 0;
    var holdCycles = 0;
    var donePulses = 0;
    for (var i = 0; i < 40; i++) {
      b.fr = holdCycles >= 5 && holdCycles < 8 ? 1 : 0;
      await b.step();
      if (b.masterReset) holdCycles++;
      if (b.resetDone) donePulses++;
    }
    expect(holdCycles, 16);
    expect(donePulses, 1);
    await Simulator.endSimulation();
  });

  test('the factory builds the axi4 guard and checks outstanding', () {
    final port = Axi4Interface(addressWidth: 32, dataWidth: 32, idWidth: 4);
    const c = HarborMasterGuardConfig();
    final g = harborMasterGuard(
      HarborFabricKind.axi4,
      port,
      config: c,
      name: 'g',
      outstanding: 2,
    );
    expect(g, isA<HarborAxi4MasterGuard>());
    expect((g as HarborAxi4MasterGuard).outstanding, 2);
    expect(
      () => HarborAxi4MasterGuard(
        Axi4Interface(addressWidth: 32, dataWidth: 32, idWidth: 4),
        outstanding: 0,
      ),
      throwsArgumentError,
    );
  });
}
