import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/bus/guard/axi4_lite_master_guard.dart';
import 'package:harbor/src/bus/guard/master_guard.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

class _Read {
  _Read(this.addr);
  final int addr;
  int? data;
  int? resp;
}

class _Write {
  _Write(this.addr, this.data);
  final int addr;
  final int data;
  bool awSent = false;
  bool wSent = false;
  int? resp;
}

int _data(int addr) => 0x20000000 | addr;

/// An AXI4-Lite master on `up` and an in-order slave model on `down`. Every
/// call to [step] is one clock. Inputs change after the falling edge and the
/// bench reads the cycle on the rising edge.
class _Bench {
  _Bench({
    HarborMasterGuardConfig? guardConfig,
    int outstanding = 4,
    int seed = 1,
  }) : rng = Random(seed) {
    guard = HarborAxi4LiteMasterGuard(
      up,
      config: guardConfig ?? const HarborMasterGuardConfig(),
      outstanding: outstanding,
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
  final up = Axi4LiteInterface(addressWidth: 32, dataWidth: 32);
  late final HarborAxi4LiteMasterGuard guard;
  Axi4LiteInterface get down => guard.down;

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
  _Write? wCur;
  bool wLead = false;
  bool awGate = true;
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
  bool? rOn = true;
  bool bHold = false;
  bool rOffered = false;
  final sReads = <int>[];
  final sAw = <int>[];
  final sW = <int>[];
  final bQ = <int>[];
  final downAr = <int>[];
  final downR = <int>[];
  final downAw = <int>[];
  final downW = <int>[];
  final downWStrb = <int>[];
  final downB = <int>[];

  bool masterReset = false;
  bool resetDone = false;
  bool timedOut = false;
  bool upRValid = false;
  int upRData = 0;
  bool downArValid = false;
  bool downWValid = false;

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
      wCur = null;
    }
    final gap = randomGaps && rng.nextInt(3) == 0;
    if (arCur == null && arQ.isNotEmpty && !gap) arCur = arQ.removeAt(0);
    up.arValid.inject(arCur == null ? 0 : 1);
    up.arAddr.inject(arCur?.addr ?? 0);

    if (awCur == null && awGate && awQ.isNotEmpty && !gap) {
      awCur = awQ.removeAt(0);
    }
    up.awValid.inject(awCur == null ? 0 : 1);
    up.awAddr.inject(awCur?.addr ?? 0);

    if (wCur == null && wQ.isNotEmpty && (wLead || wQ.first.awSent)) {
      wCur = wQ.removeAt(0);
    }
    up.wValid.inject(wCur == null ? 0 : 1);
    up.wData.inject(wCur?.data ?? 0);
    up.wStrb.inject(wCur == null ? 0 : 0xf);
    up.rReady.inject(_pick(rReady) ? 1 : 0);
    up.bReady.inject(1);
  }

  void _driveSlave() {
    if (fr == 1) {
      sReads.clear();
      rOffered = false;
      sAw.clear();
      sW.clear();
      bQ.clear();
    }
    down.arReady.inject(_pick(arReady) ? 1 : 0);
    down.awReady.inject(_pick(awReady) ? 1 : 0);
    down.wReady.inject(_pick(wReady) ? 1 : 0);
    final r = sReads.isNotEmpty && (rOffered || _pick(rOn));
    rOffered = r;
    down.rValid.inject(r ? 1 : 0);
    down.rData.inject(r ? _data(sReads.first) : 0);
    down.rResp.inject(0);
    final b = !bHold && bQ.isNotEmpty;
    down.bValid.inject(b ? 1 : 0);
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
      if (inflightR.isEmpty) {
        unexpected.add('R at $cycle');
      } else {
        inflightR.removeAt(0)
          ..data = _v(up.rData)
          ..resp = _v(up.rResp);
      }
    }
    if (_p(up.awValid) && _p(up.awReady)) {
      awCur!.awSent = true;
      awCur = null;
      upAw.add(cycle);
    }
    if (_p(up.wValid) && _p(up.wReady)) {
      upW.add(cycle);
      wCur!.wSent = true;
      inflightW.add(wCur!);
      wCur = null;
    }
    if (_p(up.bValid) && _p(up.bReady)) {
      upB.add(cycle);
      final i = inflightW.indexWhere((w) => w.awSent);
      if (i != 0) {
        unexpected.add('B at $cycle');
      } else {
        inflightW.removeAt(0).resp = _v(up.bResp);
      }
    }
    masterReset = _p(guard.masterReset);
    resetDone = _p(guard.resetDone);
    timedOut = _p(guard.drainTimedOut);
  }

  void _observeSlave() {
    downArValid = _p(down.arValid);
    downWValid = _p(down.wValid);
    if (_p(down.arValid) && _p(down.arReady)) {
      sReads.add(_v(down.arAddr));
      downAr.add(cycle);
    }
    if (_p(down.rValid) && _p(down.rReady)) {
      downR.add(cycle);
      sReads.removeAt(0);
      rOffered = false;
    }
    if (_p(down.awValid) && _p(down.awReady)) {
      sAw.add(_v(down.awAddr));
      downAw.add(cycle);
    }
    if (_p(down.wValid) && _p(down.wReady)) {
      sW.add(_v(down.wData));
      downW.add(cycle);
      downWStrb.add(_v(down.wStrb));
    }
    while (sAw.isNotEmpty && sW.isNotEmpty) {
      bQ.add(sAw.removeAt(0));
      sW.removeAt(0);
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
      ..rOn = null
      ..wLead = true
      ..randomGaps = true;
    await b.start();
    final reads = [for (var i = 0; i < 24; i++) _Read(i * 4)];
    final writes = [for (var i = 0; i < 24; i++) _Write(i * 4, i)];
    b.arQ.addAll(reads);
    writes.forEach(b.write);
    await b.run(
      () =>
          reads.every((r) => r.resp != null) &&
          writes.every((w) => w.resp != null),
      limit: 2000,
    );
    expect(b.upAr, b.downAr);
    expect(b.upR, b.downR);
    expect(b.upAw, b.downAw);
    expect(b.upW, b.downW);
    expect(b.upB, b.downB);
    expect(b.unexpected, isEmpty);
    for (final r in reads) {
      expect(r.data, _data(r.addr));
      expect(r.resp, 0);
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
          ..rOn = null
          ..wLead = true
          ..randomGaps = true;
        await b.start();
        final rng = Random(seed);
        final reads = [for (var i = 0; i < 16; i++) _Read(i * 4)];
        final writes = [for (var i = 0; i < 16; i++) _Write(i * 4, i)];
        b.arQ.addAll(reads);
        writes.forEach(b.write);
        await b.steps(10 + rng.nextInt(10));
        b.fr = 1;
        await b.steps(1 + rng.nextInt(3));
        b.fr = 0;
        await b.run(
          () =>
              reads.every((r) => r.resp != null) &&
              writes.every((w) => w.resp != null),
          limit: 2000,
        );
        expect(b.unexpected, isEmpty);
        expect(reads.any((r) => r.resp == 2), isTrue);
        for (final r in reads.where((r) => r.resp == 0)) {
          expect(r.data, _data(r.addr));
        }
        expect(writes.map((w) => w.resp), everyElement(anyOf(0, 2)));
        await b.steps(10);
        expect(b.unexpected, isEmpty);
        await Simulator.endSimulation();
      },
    );
  }

  test(
    'fabric_reset answers the reads in flight in order with SLVERR',
    () async {
      final b = _Bench()..rOn = false;
      await b.start();
      final reads = [_Read(0x100), _Read(0x104), _Read(0x108)];
      b.arQ.addAll(reads);
      await b.run(() => b.downAr.length == 3);
      await b.steps(2);
      b.fr = 1;
      await b.step();
      b.fr = 0;
      await b.run(() => reads.every((r) => r.resp != null), limit: 10);
      expect(reads.map((r) => r.resp), [2, 2, 2]);
      expect(reads.map((r) => r.data), [0, 0, 0]);
      expect(b.downR, isEmpty);
      expect(b.unexpected, isEmpty);

      b.rOn = true;
      final n = _Read(0x10c);
      b.arQ.add(n);
      await b.run(() => n.resp != null, limit: 20);
      expect(n.resp, 0);
      expect(n.data, _data(0x10c));
      await Simulator.endSimulation();
    },
  );

  test(
    'fabric_reset before the W beat takes it and sends one SLVERR B',
    () async {
      final b = _Bench();
      await b.start();
      final w = _Write(0x40, 1);
      b.awQ.add(w);
      await b.run(() => w.awSent);
      await b.steps(2);
      b.fr = 1;
      await b.step();
      b.wQ.add(w);
      await b.step();
      expect(b.downWValid, isFalse);
      b.fr = 0;
      await b.run(() => w.resp != null, limit: 20);
      expect(w.resp, 2);
      expect(b.downW, isEmpty);
      expect(b.downB, isEmpty);
      expect(b.upB.length, 1);
      await b.steps(5);
      expect(b.upB.length, 1);
      expect(b.unexpected, isEmpty);

      final n = _Write(0x80, 9);
      b.write(n);
      await b.run(() => n.resp != null, limit: 20);
      expect(n.resp, 0);
      await Simulator.endSimulation();
    },
  );

  test(
    'an R beat that waits on up stays the same through fabric_reset',
    () async {
      final b = _Bench()..rReady = false;
      await b.start();
      final r = _Read(0x500);
      b.arQ.add(r);
      await b.steps(6);
      expect(b.upRValid, isTrue);
      expect(b.upRData, _data(0x500));
      b.fr = 1;
      for (var i = 0; i < 3; i++) {
        await b.step();
        expect(b.upRValid, isTrue);
        expect(b.upRData, _data(0x500));
      }
      b.fr = 0;
      b.rReady = true;
      await b.run(() => r.resp != null, limit: 10);
      expect(r.resp, 0);
      expect(r.data, _data(0x500));
      await b.steps(5);
      expect(b.upR.length, 1);
      expect(b.unexpected, isEmpty);
      await Simulator.endSimulation();
    },
  );

  test('an ARVALID held during fabric_reset is not taken', () async {
    final b = _Bench();
    await b.start();
    b.fr = 1;
    final r = _Read(0x600);
    b.arQ.add(r);
    for (var i = 0; i < 6; i++) {
      await b.step();
      expect(b.downArValid, isFalse);
    }
    expect(b.upAr, isEmpty);
    b.fr = 0;
    await b.run(() => r.resp != null, limit: 20);
    expect(r.resp, 0);
    expect(r.data, _data(0x600));
    await Simulator.endSimulation();
  });

  test('a write with W before AW pairs on the fabric and on a cut', () async {
    final b = _Bench()
      ..wLead = true
      ..awGate = false;
    await b.start();
    final w = _Write(0x700, 1);
    b.write(w);
    await b.run(() => b.downW.length == 1);
    await b.steps(2);
    b.awGate = true;
    await b.run(() => w.resp != null, limit: 20);
    expect(w.resp, 0);
    expect(b.downAw.length, 1);

    final c = _Write(0x710, 5);
    b.awGate = false;
    b.write(c);
    await b.run(() => b.downW.length == 2);
    b.fr = 1;
    await b.steps(2);
    b.fr = 0;
    b.awGate = true;
    await b.run(() => c.resp != null, limit: 20);
    expect(c.resp, 2);
    expect(b.downAw.length, 1, reason: 'the guard takes the cut AW');

    final d = _Write(0x720, 7);
    b.write(d);
    await b.run(() => d.resp != null, limit: 20);
    expect(d.resp, 0);
    expect(b.downAw.length, 2);
    expect(b.unexpected, isEmpty);
    await Simulator.endSimulation();
  });

  test('the guard keeps at most outstanding reads in flight', () async {
    final b = _Bench(outstanding: 2)..rOn = false;
    await b.start();
    final reads = [for (var i = 0; i < 4; i++) _Read(0x200 + i * 4)];
    b.arQ.addAll(reads);
    await b.steps(10);
    expect(b.downAr.length, 2);
    b.rOn = true;
    await b.run(() => reads.every((r) => r.resp != null), limit: 20);
    expect(reads.map((r) => r.data), [for (final r in reads) _data(r.addr)]);
    expect(b.unexpected, isEmpty);
    await Simulator.endSimulation();
  });

  test('reset_request drains the reads in flight then holds', () async {
    final b = _Bench()..rOn = false;
    await b.start();
    final r = _Read(0x800);
    b.arQ.add(r);
    await b.steps(3);
    b.rq = 1;
    await b.step();
    b.rq = 0;
    b.arQ.add(_Read(0x900));
    await b.steps(5);
    expect(b.downAr.length, 1, reason: 'no new AR in the drain');
    b.rOn = true;
    var holdCycles = 0;
    var donePulses = 0;
    for (var i = 0; i < 60; i++) {
      await b.step();
      if (b.masterReset) holdCycles++;
      if (b.resetDone) donePulses++;
    }
    expect(r.resp, 0);
    expect(r.data, _data(0x800));
    expect(holdCycles, 16);
    expect(donePulses, 1);
    expect(b.timedOut, isFalse);
    await Simulator.endSimulation();
  });

  test(
    'a drain timeout swallows the orphan R and a new AR waits for it',
    () async {
      final b = _Bench(
        guardConfig: const HarborMasterGuardConfig(drainTimeout: 8),
      )..rOn = false;
      await b.start();
      b.arQ.add(_Read(0xa00));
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

      final r = _Read(0xc00);
      final w = _Write(0xc00, 3);
      b.arQ.add(r);
      b.write(w);
      await b.run(() => w.resp != null, limit: 20);
      expect(w.resp, 0);
      for (var i = 0; i < 5; i++) {
        await b.step();
        expect(b.downArValid, isFalse, reason: 'the orphan read stalls AR');
      }
      b.rOn = true;
      await b.run(() => r.resp != null, limit: 20);
      expect(b.downR.length, 2);
      expect(b.upR.length, 1, reason: 'the late R does not reach up');
      expect(r.data, _data(0xc00));
      expect(r.resp, 0);
      expect(b.unexpected, isEmpty);
      expect(b.timedOut, isTrue, reason: 'sticky');
      await Simulator.endSimulation();
    },
  );

  test('a drain timeout sends an open AW its W with no strobes', () async {
    final b = _Bench(
      guardConfig: const HarborMasterGuardConfig(drainTimeout: 8),
    )..bHold = true;
    await b.start();
    b.awQ.add(_Write(0xd00, 1));
    await b.run(() => b.downAw.length == 1);
    b.rq = 1;
    await b.step();
    b.rq = 0;
    await b.run(() => b.timedOut && !b.masterReset, limit: 60);
    expect(b.downWStrb, [0]);
    b.bHold = false;
    await b.run(() => b.downB.length == 1, limit: 10);
    await b.steps(2);
    expect(b.upB, isEmpty);
    expect(b.unexpected, isEmpty);

    final n = _Write(0xd40, 8);
    b.write(n);
    await b.run(() => n.resp != null, limit: 20);
    expect(n.resp, 0);
    await Simulator.endSimulation();
  });

  test('the factory builds the lite guard for a lite port', () {
    final g = harborMasterGuard(
      HarborFabricKind.axi4,
      Axi4LiteInterface(addressWidth: 32, dataWidth: 32),
      config: const HarborMasterGuardConfig(),
      name: 'g',
      outstanding: 2,
    );
    expect(g, isA<HarborAxi4LiteMasterGuard>());
    expect((g as HarborAxi4LiteMasterGuard).outstanding, 2);
    expect(g.down, isA<Axi4LiteInterface>());
    expect(
      () => HarborAxi4LiteMasterGuard(
        Axi4LiteInterface(addressWidth: 32, dataWidth: 32),
        outstanding: 0,
      ),
      throwsArgumentError,
    );
  });
}
