import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/bus/guard/tilelink_master_guard.dart';
import 'package:harbor/src/bus/guard/master_guard.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _get = 4;
const _putFull = 0;
const _putPartial = 1;
const _accessAck = 0;
const _accessAckData = 1;
const _arithmeticData = 2;
const _intent = 5;
const _hintAck = 2;

// Put, ArithmeticData and LogicalData carry data on A. Get, ArithmeticData
// and LogicalData get data on D.
bool _aData(int op) => op < 4;
bool _dData(int op) => op == _get || op == 2 || op == 3;

typedef _Beat = ({
  int op,
  int data,
  int size,
  bool denied,
  bool corrupt,
  int cycle,
});

int _beats(int size) => size <= 2 ? 1 : 1 << (size - 2);

int _data(int addr, int beat) => 0x10000000 | addr << 8 | beat;

class _Msg {
  _Msg(this.op, this.src, this.addr, this.size, this.data);
  _Msg.get(int src, int addr, int size) : this(_get, src, addr, size, const []);
  _Msg.put(int src, int addr, int size, {bool partial = false})
    : this(partial ? _putPartial : _putFull, src, addr, size, [
        for (var k = 0; k < _beats(size); k++) 0x20000000 | addr << 8 | k,
      ]);
  final int op;
  final int src;
  final int addr;
  final int size;
  final List<int> data;
  bool get isGet => op == _get;
  int get aBeats => _aData(op) ? _beats(size) : 1;
  int get dBeats => _dData(op) ? _beats(size) : 1;
  final beats = <_Beat>[];
  bool get done => beats.length == dBeats;
}

class _SlaveMsg {
  _SlaveMsg(this.op, this.src, this.addr, this.size);
  final int op;
  final int src;
  final int addr;
  final int size;
  int aBeat = 0;
  int dBeat = 0;
  bool get isGet => op == _get;
  int get aBeats => _aData(op) ? _beats(size) : 1;
  int get dBeats => _dData(op) ? _beats(size) : 1;
}

/// A TileLink master on `up` and a slave model on `down`. Every call to
/// [step] is one clock. Inputs change after the falling edge and the bench
/// reads the cycle on the rising edge.
class _Bench {
  _Bench({HarborMasterGuardConfig? guardConfig, int seed = 1})
    : rng = Random(seed) {
    guard = HarborTileLinkMasterGuard(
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
  final up = TileLinkInterface(
    const TileLinkConfig(addressWidth: 32, dataWidth: 32, sourceWidth: 2),
  );
  late final HarborTileLinkMasterGuard guard;
  TileLinkInterface get down => guard.down;

  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset')..inject(1);
  final fabricReset = Logic(name: 'fabric_reset')..inject(0);
  final resetRequest = Logic(name: 'reset_request')..inject(0);

  int fr = 0;
  int rq = 0;
  int cycle = 0;

  // Master.
  final aQ = <_Msg>[];
  _Msg? aCur;
  int aIdx = 0;

  /// The master sends no more A beats when this many are sent.
  int? aStopAt;
  int aSentTotal = 0;
  bool? dReady = true;
  bool randomGaps = false;
  final inflight = <int, _Msg>{};
  final unexpected = <String>[];
  final upA = <int>[];
  final upD = <int>[];

  // Slave.
  bool? aReady = true;
  bool dHold = false;
  bool interleave = false;

  /// D beats the slave may still send. Null has no limit.
  int? dBudget;
  _SlaveMsg? sCur;
  final sQ = <_SlaveMsg>[];
  _SlaveMsg? dCur;
  final downA = <int>[];
  final downAData = <int>[];
  final downAMask = <int>[];
  final downACorrupt = <bool>[];
  final downD = <int>[];

  bool masterReset = false;
  bool resetDone = false;
  bool timedOut = false;
  bool upDValid = false;
  int upDData = 0;
  bool downAValid = false;
  int downAAddr = 0;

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
      aQ.clear();
      inflight.clear();
      aCur = null;
      aIdx = 0;
    }
    final gap = randomGaps && rng.nextInt(3) == 0;
    if (aCur == null &&
        aQ.isNotEmpty &&
        !gap &&
        !inflight.containsKey(aQ.first.src)) {
      aCur = aQ.removeAt(0);
    }
    final m = aCur;
    final stopped = aStopAt != null && aSentTotal >= aStopAt!;
    final on = m != null && !stopped;
    up.aValid.inject(on ? 1 : 0);
    up.aOpcode.inject(m?.op ?? 0);
    up.aParam.inject(0);
    up.aSize.inject(m?.size ?? 0);
    up.aSource.inject(m?.src ?? 0);
    up.aAddress.inject(m?.addr ?? 0);
    up.aMask.inject(0xf);
    up.aData.inject(m == null || !_aData(m.op) ? 0 : m.data[aIdx]);
    up.aCorrupt.inject(0);
    up.dReady.inject(_pick(dReady) ? 1 : 0);
  }

  void _driveSlave() {
    if (fr == 1) {
      sCur = null;
      sQ.clear();
      dCur = null;
    }
    down.aReady.inject(_pick(aReady) ? 1 : 0);
    if (dCur == null && !dHold && (dBudget ?? 1) > 0 && sQ.isNotEmpty) {
      dCur = interleave ? sQ[rng.nextInt(sQ.length)] : sQ.first;
    }
    final d = dCur;
    final on = d != null && (dBudget ?? 1) > 0;
    down.dValid.inject(on ? 1 : 0);
    down.dOpcode.inject(d == null || !d.isGet ? _accessAck : _accessAckData);
    down.dParam.inject(0);
    down.dSize.inject(d?.size ?? 0);
    down.dSource.inject(d?.src ?? 0);
    down.dSink.inject(0);
    down.dData.inject(d == null || !d.isGet ? 0 : _data(d.addr, d.dBeat));
    down.dCorrupt.inject(0);
    down.dDenied.inject(0);
  }

  static bool _p(Logic l) => l.previousValue!.toBool();
  static int _v(Logic l) => l.previousValue!.toInt();

  void _observeMaster() {
    if (_p(up.aValid) && _p(up.aReady)) {
      final m = aCur!;
      upA.add(cycle);
      aSentTotal++;
      if (aIdx == 0) inflight[m.src] = m;
      aIdx++;
      if (aIdx == m.aBeats) {
        aCur = null;
        aIdx = 0;
      }
    }
    upDValid = _p(up.dValid);
    upDData = _v(up.dData);
    if (_p(up.dValid) && _p(up.dReady)) {
      upD.add(cycle);
      final src = _v(up.dSource);
      final m = inflight[src];
      if (m == null) {
        unexpected.add('D source $src at $cycle');
      } else {
        m.beats.add((
          op: _v(up.dOpcode),
          data: _v(up.dData),
          size: _v(up.dSize),
          denied: _p(up.dDenied),
          corrupt: _p(up.dCorrupt),
          cycle: cycle,
        ));
        if (m.done) inflight.remove(src);
      }
    }
    masterReset = _p(guard.masterReset);
    resetDone = _p(guard.resetDone);
    timedOut = _p(guard.drainTimedOut);
  }

  void _observeSlave() {
    downAValid = _p(down.aValid);
    downAAddr = _v(down.aAddress);
    if (_p(down.aValid) && _p(down.aReady)) {
      downA.add(cycle);
      downAData.add(_v(down.aData));
      downAMask.add(_v(down.aMask));
      downACorrupt.add(_p(down.aCorrupt));
      final s = sCur ??= _SlaveMsg(
        _v(down.aOpcode),
        _v(down.aSource),
        _v(down.aAddress),
        _v(down.aSize),
      );
      s.aBeat++;
      if (s.aBeat == s.aBeats) {
        sQ.add(s);
        sCur = null;
      }
    }
    if (_p(down.dValid) && _p(down.dReady)) {
      downD.add(cycle);
      final d = dCur!;
      if (dBudget != null) dBudget = dBudget! - 1;
      d.dBeat++;
      if (d.dBeat == d.dBeats) {
        sQ.remove(d);
        dCur = null;
      }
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
}

List<_Msg> _traffic(Random rng, int count) => [
  for (var i = 0; i < count; i++)
    rng.nextBool()
        ? _Msg.get(rng.nextInt(4), i * 16, rng.nextInt(5))
        : _Msg.put(
            rng.nextInt(4),
            i * 16,
            rng.nextInt(5),
            partial: rng.nextBool(),
          ),
];

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('pass through keeps every handshake on the fabric cycle', () async {
    final b = _Bench(seed: 7)
      ..aReady = null
      ..dReady = null
      ..interleave = true
      ..randomGaps = true;
    await b.start();
    final msgs = _traffic(Random(3), 32);
    b.aQ.addAll(msgs);
    await b.run(() => msgs.every((m) => m.done), limit: 3000);
    expect(b.upA, b.downA);
    expect(b.upD, b.downD);
    expect(b.unexpected, isEmpty);
    for (final m in msgs) {
      for (var k = 0; k < m.dBeats; k++) {
        final x = m.beats[k];
        expect(x.op, m.isGet ? _accessAckData : _accessAck);
        expect(x.data, m.isGet ? _data(m.addr, k) : 0);
        expect(x.size, m.size);
        expect(x.denied, isFalse);
        expect(x.corrupt, isFalse);
      }
    }
    expect(b.downAData, [
      for (final m in msgs) ...m.isGet ? [0] : m.data,
    ]);
    expect(b.timedOut, isFalse);
    await Simulator.endSimulation();
  });

  for (final seed in [11, 12, 13]) {
    test(
      'random traffic cut by fabric_reset ends every message, seed $seed',
      () async {
        final b = _Bench(seed: seed)
          ..aReady = null
          ..dReady = null
          ..interleave = true
          ..randomGaps = true;
        await b.start();
        final rng = Random(seed);
        final msgs = _traffic(rng, 24);
        b.aQ.addAll(msgs);
        await b.steps(20 + rng.nextInt(20));
        b.dHold = true;
        await b.steps(6);
        b.fr = 1;
        await b.steps(1 + rng.nextInt(3));
        b.fr = 0;
        b.dHold = false;
        await b.run(() => msgs.every((m) => m.done), limit: 3000);
        expect(b.unexpected, isEmpty);
        var cutBeats = 0;
        for (final m in msgs) {
          expect(m.beats.length, m.dBeats);
          expect(m.beats.map((x) => x.denied).toSet().length, 1);
          for (final x in m.beats) {
            expect(x.op, m.isGet ? _accessAckData : _accessAck);
            expect(x.size, m.size);
            if (x.denied || x.corrupt) cutBeats++;
            if (x.denied && m.isGet) expect(x.corrupt, isTrue);
          }
        }
        expect(cutBeats, greaterThan(0));
        await b.steps(10);
        expect(b.unexpected, isEmpty);
        await Simulator.endSimulation();
      },
    );
  }

  test('fabric_reset cuts a 4 beat Get with 4 denied corrupt beats', () async {
    final b = _Bench()..dHold = true;
    await b.start();
    final m = _Msg.get(3, 0x100, 4);
    b.aQ.add(m);
    await b.run(() => b.downA.length == 1);
    await b.steps(2);
    b.fr = 1;
    await b.steps(2);
    b.fr = 0;
    b.dHold = false;
    await b.run(() => m.done, limit: 10);
    expect(m.beats.map((x) => x.op), everyElement(_accessAckData));
    expect(m.beats.map((x) => x.denied), everyElement(isTrue));
    expect(m.beats.map((x) => x.corrupt), everyElement(isTrue));
    expect(m.beats.map((x) => x.size), everyElement(4));
    expect(b.downD, isEmpty);
    await b.steps(5);
    expect(b.unexpected, isEmpty);
    await Simulator.endSimulation();
  });

  test('fabric_reset after beat 1 of a Get ends it with corrupt beats '
      'and the first beat denied value', () async {
    final b = _Bench()..dBudget = 1;
    await b.start();
    final m = _Msg.get(2, 0x140, 4);
    b.aQ.add(m);
    await b.run(() => m.beats.length == 1);
    await b.steps(3);
    b.fr = 1;
    await b.step();
    b.fr = 0;
    await b.run(() => m.done, limit: 10);
    expect(m.beats[0].data, _data(0x140, 0));
    expect(m.beats[0].corrupt, isFalse);
    expect(m.beats.map((x) => x.denied), everyElement(isFalse));
    for (var k = 1; k < 4; k++) {
      expect(m.beats[k].corrupt, isTrue);
      expect(m.beats[k].data, 0);
    }
    expect(b.downD.length, 1);
    await Simulator.endSimulation();
  });

  test('fabric_reset in a Put takes the A beats and sends a denied '
      'AccessAck', () async {
    final b = _Bench()..aStopAt = 2;
    await b.start();
    final m = _Msg.put(1, 0x40, 4);
    b.aQ.add(m);
    await b.run(() => b.aSentTotal == 2);
    await b.steps(2);
    b.fr = 1;
    await b.step();
    expect(b.downAValid, isFalse);
    b.aStopAt = null;
    await b.step();
    b.fr = 0;
    await b.run(() => m.done, limit: 20);
    expect(b.aSentTotal, 4);
    expect(b.downA.length, 2);
    expect(b.downD, isEmpty);
    expect(m.beats.single.op, _accessAck);
    expect(m.beats.single.denied, isTrue);
    expect(m.beats.single.corrupt, isFalse);
    expect(m.beats.single.cycle, greaterThan(b.upA.last));

    final p = _Msg.put(1, 0x80, 2, partial: true);
    b.aQ.add(p);
    await b.run(() => p.done, limit: 20);
    expect(p.beats.single.denied, isFalse);
    expect(b.downA.length, 3);
    expect(b.unexpected, isEmpty);
    await Simulator.endSimulation();
  });

  test('fabric_reset answers ArithmeticData and Intent with their D '
      'opcodes', () async {
    final b = _Bench()..dHold = true;
    await b.start();
    final a = _Msg(_arithmeticData, 1, 0x180, 3, [7, 8]);
    final h = _Msg(_intent, 2, 0x1c0, 4, const []);
    b.aQ.addAll([a, h]);
    await b.run(() => b.downA.length == 3);
    await b.step();
    b.fr = 1;
    await b.step();
    b.fr = 0;
    b.dHold = false;
    await b.run(() => a.done && h.done, limit: 20);
    expect(a.beats.length, 2);
    expect(a.beats.map((x) => x.op), everyElement(_accessAckData));
    expect(a.beats.map((x) => x.denied), everyElement(isTrue));
    expect(a.beats.map((x) => x.corrupt), everyElement(isTrue));
    expect(a.beats.map((x) => x.size), everyElement(3));
    expect(h.beats.single.op, _hintAck);
    expect(h.beats.single.denied, isTrue);
    expect(h.beats.single.corrupt, isFalse);
    expect(h.beats.single.size, 4);
    expect(b.downD, isEmpty);
    expect(b.unexpected, isEmpty);
    await Simulator.endSimulation();
  });

  test('two Gets of other sources are both answered after a cut', () async {
    final b = _Bench(seed: 4)
      ..interleave = true
      ..dBudget = 2;
    await b.start();
    final a = _Msg.get(1, 0x200, 4);
    final c = _Msg.get(2, 0x300, 3);
    b.aQ.addAll([a, c]);
    await b.run(() => b.downD.length == 2);
    await b.steps(2);
    b.fr = 1;
    await b.step();
    b.fr = 0;
    await b.run(() => a.done && c.done, limit: 20);
    for (final m in [a, c]) {
      expect(m.beats.length, m.dBeats);
      expect(m.beats.map((x) => x.denied).toSet().length, 1);
    }
    // The beats of one message do not interleave with the other.
    final order = [
      for (final x in [
        ...a.beats.map((x) => (x.cycle, 1)),
        ...c.beats.map((x) => (x.cycle, 2)),
      ]..sort((p, q) => p.$1 - q.$1))
        x.$2,
    ];
    var switches = 0;
    for (var k = 1; k < order.length; k++) {
      if (order[k] != order[k - 1]) switches++;
    }
    expect(switches, 1);
    expect(b.unexpected, isEmpty);
    await Simulator.endSimulation();
  });

  test(
    'a D beat that waits on up stays the same through fabric_reset',
    () async {
      final b = _Bench()..dReady = false;
      await b.start();
      final m = _Msg.get(3, 0x500, 3);
      b.aQ.add(m);
      await b.steps(6);
      expect(b.upDValid, isTrue);
      expect(b.upDData, _data(0x500, 0));
      b.fr = 1;
      for (var i = 0; i < 3; i++) {
        await b.step();
        expect(b.upDValid, isTrue);
        expect(b.upDData, _data(0x500, 0));
      }
      b.fr = 0;
      b.dReady = true;
      await b.run(() => m.done, limit: 10);
      expect(m.beats.map((x) => x.corrupt), [false, true]);
      expect(m.beats.map((x) => x.denied), [false, false]);
      expect(m.beats[0].data, _data(0x500, 0));
      await Simulator.endSimulation();
    },
  );

  test('an A_VALID held during fabric_reset is not taken', () async {
    final b = _Bench();
    await b.start();
    b.fr = 1;
    final m = _Msg.get(2, 0x600, 3);
    b.aQ.add(m);
    for (var i = 0; i < 6; i++) {
      await b.step();
      expect(b.downAValid, isFalse);
    }
    expect(b.upA, isEmpty);
    b.fr = 0;
    await b.run(() => m.done, limit: 20);
    expect(m.beats.map((x) => x.denied), [false, false]);
    expect(m.beats.map((x) => x.data), [_data(0x600, 0), _data(0x600, 1)]);
    await Simulator.endSimulation();
  });

  test(
    'an A beat waiting on down at reset_request stays until taken',
    () async {
      final b = _Bench()..aReady = false;
      await b.start();
      final m = _Msg.get(1, 0x640, 2);
      b.aQ.add(m);
      await b.steps(3);
      expect(b.downAValid, isTrue);
      b.rq = 1;
      await b.step();
      b.rq = 0;
      for (var i = 0; i < 4; i++) {
        await b.step();
        expect(b.downAValid, isTrue);
        expect(b.downAAddr, 0x640);
      }
      b.aReady = true;
      await b.run(() => m.done, limit: 20);
      expect(m.beats.single.denied, isFalse);
      expect(b.timedOut, isFalse);
      await Simulator.endSimulation();
    },
  );

  test('reset_request drains the messages in flight then holds', () async {
    final b = _Bench()..dHold = true;
    await b.start();
    final m = _Msg.get(1, 0x800, 4);
    b.aQ.add(m);
    await b.steps(3);
    b.rq = 1;
    await b.step();
    b.rq = 0;
    final late = _Msg.get(2, 0x900, 2);
    b.aQ.add(late);
    await b.steps(5);
    expect(b.downA.length, 1, reason: 'no new A in the drain');
    b.dHold = false;
    var holdCycles = 0;
    var donePulses = 0;
    for (var i = 0; i < 60; i++) {
      await b.step();
      if (b.masterReset) holdCycles++;
      if (b.resetDone) donePulses++;
    }
    expect(m.beats.map((x) => x.denied), everyElement(isFalse));
    expect(m.beats.length, 4);
    expect(holdCycles, 16);
    expect(donePulses, 1);
    expect(b.timedOut, isFalse);
    await Simulator.endSimulation();
  });

  test('a drain timeout swallows the orphan D and a new A waits', () async {
    final b = _Bench(
      guardConfig: const HarborMasterGuardConfig(drainTimeout: 8),
    )..dHold = true;
    await b.start();
    b.aQ.add(_Msg.get(1, 0xa00, 4));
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

    final n = _Msg.get(1, 0xc00, 2);
    b.aQ.add(n);
    for (var i = 0; i < 5; i++) {
      await b.step();
      expect(b.downAValid, isFalse, reason: 'the orphan stalls A');
    }
    b.dHold = false;
    b.dReady = false;
    await b.run(() => b.downD.length == 4, limit: 20);
    expect(b.upD, isEmpty, reason: 'the late beats do not reach up');
    b.dReady = true;
    await b.run(() => n.done, limit: 20);
    expect(b.downA.length, 2);
    expect(n.beats.single.data, _data(0xc00, 0));
    expect(n.beats.single.denied, isFalse);
    expect(b.unexpected, isEmpty);
    expect(b.timedOut, isTrue, reason: 'sticky');
    await Simulator.endSimulation();
  });

  test('a drain timeout ends an open Put with corrupt beats', () async {
    final b =
        _Bench(guardConfig: const HarborMasterGuardConfig(drainTimeout: 8))
          ..aStopAt = 2
          ..dHold = true;
    await b.start();
    b.aQ.add(_Msg.put(2, 0xd00, 4, partial: true));
    await b.run(() => b.aSentTotal == 2);
    b.rq = 1;
    await b.step();
    b.rq = 0;
    await b.run(() => b.timedOut && !b.masterReset, limit: 60);
    expect(b.downA.length, 4);
    expect(b.downACorrupt, [false, false, true, true]);
    expect(b.downAMask, [0xf, 0xf, 0, 0]);
    b.dHold = false;
    await b.run(() => b.downD.length == 1, limit: 10);
    await b.steps(2);
    expect(b.upD, isEmpty);
    expect(b.unexpected, isEmpty);

    b.aStopAt = null;
    final n = _Msg.put(2, 0xd40, 2);
    b.aQ.add(n);
    await b.run(() => n.done, limit: 20);
    expect(n.beats.single.denied, isFalse);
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

  test('the factory builds the tilelink guard and a TL-C port throws', () {
    const c = HarborMasterGuardConfig();
    TileLinkInterface port({bool bce = false}) => TileLinkInterface(
      TileLinkConfig(addressWidth: 32, dataWidth: 32, withBCE: bce),
    );
    final g = harborMasterGuard(
      HarborFabricKind.tilelink,
      port(),
      config: c,
      name: 'g',
      outstanding: 2,
    );
    expect(g, isA<HarborTileLinkMasterGuard>());
    expect((g as HarborTileLinkMasterGuard).outstanding, 2);
    expect(
      () => HarborTileLinkMasterGuard(port(bce: true)),
      throwsArgumentError,
    );
    expect(
      () => HarborTileLinkMasterGuard(port(), outstanding: 0),
      throwsArgumentError,
    );
  });
}
