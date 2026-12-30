import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/bus/guard/wishbone_master_guard.dart';
import 'package:harbor/src/bus/guard/master_guard.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

class _Op {
  _Op(this.write, this.addr, [this.data = 0]);
  final bool write;
  final int addr;
  final int data;
  int? result;
  bool err = false;
  int? doneCycle;
}

/// A classic master on `up` and a slave model on `down`. Every call to
/// [step] is one clock. Inputs change after the falling edge and the bench
/// reads the cycle on the rising edge. The slave answers one clock or more
/// after it sees STB.
class _Bench {
  _Bench(WishboneConfig cfg, {HarborMasterGuardConfig? guardConfig})
    : up = WishboneInterface(cfg) {
    guard = HarborWishboneMasterGuard(
      up,
      config: guardConfig ?? const HarborMasterGuardConfig(),
      name: 'guard',
    );
    for (final s in [up.cyc, up.stb, up.we, up.adr, up.datMosi, up.sel]) {
      s.inject(0);
    }
    for (final s in [down.ack, down.datMiso, if (down.err != null) down.err!]) {
      s.inject(0);
    }
    guard.input('clk').srcConnection! <= clk;
    guard.input('reset').srcConnection! <= reset;
    guard.input('fabric_reset').srcConnection! <= fabricReset;
    guard.input('reset_request').srcConnection! <= resetRequest;
  }

  final WishboneInterface up;
  late final HarborWishboneMasterGuard guard;
  WishboneInterface get down => guard.down;

  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset')..inject(1);
  final fabricReset = Logic(name: 'fabric_reset')..inject(0);
  final resetRequest = Logic(name: 'reset_request')..inject(0);

  /// fabric_reset and reset_request for the next steps.
  int fr = 0;
  int rq = 0;

  int cycle = 0;
  final mem = <int, int>{};
  final queue = <_Op>[];
  _Op? current;
  bool gap = false;

  /// Cycles the slave waits with STB high before ACK. Null never acks.
  int? delay = 0;
  int _count = 0;
  bool _ackNext = false;
  int _dataNext = 0;
  final slaveAcks = <int>[];

  bool upAck = false;
  bool upErr = false;
  bool downStb = false;
  int downAdr = 0;
  bool masterReset = false;
  bool resetDone = false;
  bool timedOut = false;

  Future<void> start() async {
    await guard.build();
    Simulator.setMaxSimTime(2000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
  }

  void _drive() {
    fabricReset.inject(fr);
    resetRequest.inject(rq);
    if (masterReset) {
      current = null;
    } else if (current == null && !gap && queue.isNotEmpty) {
      current = queue.removeAt(0);
    }
    final op = current;
    up.cyc.inject(op == null ? 0 : 1);
    up.stb.inject(op == null ? 0 : 1);
    up.we.inject(op?.write == true ? 1 : 0);
    up.adr.inject(op?.addr ?? 0);
    up.datMosi.inject(op?.data ?? 0);
    up.sel.inject(op == null ? 0 : (1 << up.sel.width) - 1);
    down.ack.inject(_ackNext ? 1 : 0);
    down.datMiso.inject(_dataNext);
    gap = false;
  }

  static bool _p(Logic l) => l.previousValue!.toBool();

  void _observe() {
    upAck = _p(guard.output('up_ACK'));
    final err = guard.tryOutput('up_ERR');
    upErr = err != null && _p(err);
    downStb = _p(down.cyc) && _p(down.stb);
    downAdr = down.adr.previousValue!.toInt();
    masterReset = _p(guard.masterReset);
    resetDone = _p(guard.resetDone);
    timedOut = _p(guard.drainTimedOut);
    final op = current;
    if (op != null && (upAck || upErr)) {
      op.err = upErr;
      op.result = guard.output('up_DAT_MISO').previousValue!.toInt();
      op.doneCycle = cycle;
      current = null;
      gap = true;
    }
  }

  void _slave() {
    final we = _p(down.we);
    _ackNext = false;
    if (downStb && _p(down.ack)) {
      slaveAcks.add(cycle);
      if (we) mem[downAdr] = down.datMosi.previousValue!.toInt();
      _count = 0;
    } else if (downStb) {
      _count++;
      final d = delay;
      _ackNext = d != null && _count > d;
    } else {
      _count = 0;
    }
    _dataNext = _ackNext && !we ? mem[downAdr] ?? 0 : 0;
  }

  Future<void> step() async {
    await clk.nextNegedge;
    _drive();
    await clk.nextPosedge;
    _observe();
    _slave();
    cycle++;
  }

  Future<void> run(bool Function() done, {int limit = 400}) async {
    for (var i = 0; i < limit; i++) {
      if (done()) return;
      await step();
    }
    throw StateError('bench did not finish');
  }
}

void main() {
  const cfg = WishboneConfig(addressWidth: 16, dataWidth: 32, useErr: true);

  tearDown(() async {
    await Simulator.reset();
  });

  test('pass through keeps every ACK on the slave cycle', () async {
    final b = _Bench(cfg);
    await b.start();
    final rng = Random(5);
    final ops = <_Op>[];
    final model = <int, int>{};
    for (var i = 0; i < 20; i++) {
      final addr = rng.nextInt(8) * 4;
      final op = rng.nextBool()
          ? _Op(true, addr, rng.nextInt(1 << 32))
          : _Op(false, addr);
      ops.add(op);
    }
    for (final op in ops) {
      b.delay = rng.nextInt(5);
      b.queue.add(op);
      await b.run(() => op.doneCycle != null);
    }
    expect(
      ops.map((o) => o.doneCycle).toList(),
      b.slaveAcks,
      reason: 'the guard adds no cycles',
    );
    for (final op in ops) {
      expect(op.err, isFalse);
      if (op.write) {
        model[op.addr] = op.data;
      } else {
        expect(op.result, model[op.addr] ?? 0);
      }
    }
    expect(b.timedOut, isFalse);
    await Simulator.endSimulation();
  });

  test('fabric_reset cuts a waiting read with ERR', () async {
    final b = _Bench(cfg);
    await b.start();
    b.delay = null;
    final a = _Op(false, 0x10);
    b.queue.add(a);
    for (var i = 0; i < 5; i++) {
      await b.step();
    }
    expect(b.downStb, isTrue);
    b.fr = 1;
    final rose = b.cycle;
    final stbInReset = <bool>[];
    for (var i = 0; i < 6; i++) {
      await b.step();
      stbInReset.add(b.downStb);
    }
    expect(a.err, isTrue);
    expect(a.doneCycle! - rose, lessThanOrEqualTo(1));
    expect(stbInReset, everyElement(isFalse));
    b.fr = 0;
    b.mem[0x20] = 0x5a5a1234;
    b.delay = 2;
    final r = _Op(false, 0x20);
    b.queue.add(r);
    await b.run(() => r.doneCycle != null);
    expect(r.err, isFalse);
    expect(r.result, 0x5a5a1234);
    expect(b.slaveAcks, [r.doneCycle]);
    await Simulator.endSimulation();
  });

  test('reset_request drains the read in flight then holds', () async {
    final b = _Bench(cfg);
    await b.start();
    b.mem[0x10] = 0x11112222;
    b.mem[0x14] = 0x33334444;
    b.delay = 10;
    final a = _Op(false, 0x10);
    final n = _Op(false, 0x14);
    b.queue.addAll([a, n]);
    for (var i = 0; i < 3; i++) {
      await b.step();
    }
    b.rq = 1;
    await b.step();
    b.rq = 0;
    var holdCycles = 0;
    var donePulses = 0;
    int? doneCycle;
    int? firstNextStb;
    for (var i = 0; i < 80 && n.doneCycle == null; i++) {
      await b.step();
      if (b.masterReset) holdCycles++;
      if (b.resetDone) {
        donePulses++;
        doneCycle = b.cycle;
      }
      if (b.downStb && b.downAdr == 0x14) firstNextStb ??= b.cycle;
    }
    expect(a.err, isFalse);
    expect(a.result, 0x11112222);
    expect(a.doneCycle, b.slaveAcks.first, reason: 'the ACK reaches up');
    expect(n.result, 0x33334444);
    expect(holdCycles, 16);
    expect(donePulses, 1);
    expect(firstNextStb, greaterThan(doneCycle!));
    expect(b.timedOut, isFalse);
    await Simulator.endSimulation();
  });

  test('drain timeout orphans the access and swallows the late ACK', () async {
    final b = _Bench(
      cfg,
      guardConfig: const HarborMasterGuardConfig(drainTimeout: 8),
    );
    await b.start();
    b.delay = null;
    final a = _Op(false, 0x10);
    b.queue.add(a);
    for (var i = 0; i < 3; i++) {
      await b.step();
    }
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
      expect(b.downStb, isTrue, reason: 'STB stays up until ACK');
      expect(b.downAdr, 0x10);
      if (b.cycle > drainStart + 60) fail('no release');
    }
    expect(timedOutAt - drainStart, 8);
    expect(holdCycles, 16);
    expect(a.doneCycle, isNull);

    b.mem[0x20] = 0xabcd0123;
    final n = _Op(false, 0x20);
    b.queue.add(n);
    for (var i = 0; i < 5; i++) {
      await b.step();
      expect(b.downAdr, 0x10, reason: 'the orphan holds the bus');
      expect(n.doneCycle, isNull);
    }
    b.delay = 0;
    await b.run(() => b.slaveAcks.isNotEmpty, limit: 4);
    expect(b.downAdr, 0x10, reason: 'the slave acks the orphan');
    expect(b.upAck, isFalse, reason: 'the late ACK is swallowed');
    expect(n.doneCycle, isNull);
    await b.run(() => n.doneCycle != null, limit: 10);
    expect(n.err, isFalse);
    expect(n.result, 0xabcd0123);
    expect(b.slaveAcks.last, n.doneCycle);
    expect(b.timedOut, isTrue, reason: 'sticky');
    await Simulator.endSimulation();
  });

  test('without ERR a cut access ends with ACK and poison data', () async {
    final b = _Bench(cfg.copyWith(useErr: false));
    await b.start();
    b.delay = null;
    final a = _Op(false, 0x10);
    b.queue.add(a);
    for (var i = 0; i < 4; i++) {
      await b.step();
    }
    b.fr = 1;
    final rose = b.cycle;
    await b.run(() => a.doneCycle != null, limit: 4);
    expect(a.doneCycle! - rose, lessThanOrEqualTo(1));
    expect(a.err, isFalse);
    expect(a.result, wishbonePoisonWord);
    await Simulator.endSimulation();
  });

  test('fabric_reset in the hold keeps the full hold and reset_done', () async {
    final b = _Bench(cfg);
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

  test('fabric_reset drops the STB of an orphan', () async {
    final b = _Bench(
      cfg,
      guardConfig: const HarborMasterGuardConfig(drainTimeout: 4),
    );
    await b.start();
    b.delay = null;
    b.queue.add(_Op(false, 0x10));
    for (var i = 0; i < 3; i++) {
      await b.step();
    }
    b.rq = 1;
    await b.step();
    b.rq = 0;
    await b.run(() => b.timedOut && !b.masterReset, limit: 60);
    expect(b.downStb, isTrue, reason: 'the orphan holds the bus');
    b.fr = 1;
    for (var i = 0; i < 3; i++) {
      await b.step();
      expect(b.downStb, isFalse);
    }
    b.fr = 0;
    await b.step();
    expect(b.downStb, isFalse, reason: 'fabric_reset clears the orphan');
    expect(b.timedOut, isFalse);
    await Simulator.endSimulation();
  });

  test('the factory throws for axi4 and tilelink', () {
    final port = WishboneInterface(cfg);
    const c = HarborMasterGuardConfig();
    expect(
      harborMasterGuard(HarborFabricKind.wishbone, port, config: c, name: 'g'),
      isA<HarborWishboneMasterGuard>(),
    );
    for (final k in [HarborFabricKind.axi4, HarborFabricKind.tilelink]) {
      expect(
        () => harborMasterGuard(k, port, config: c, name: 'g'),
        throwsUnimplementedError,
      );
    }
    expect(
      () => HarborWishboneMasterGuard(
        WishboneInterface(cfg),
        config: const HarborMasterGuardConfig(drainTimeout: 0),
        name: 'g',
      ),
      throwsArgumentError,
    );
  });
}
