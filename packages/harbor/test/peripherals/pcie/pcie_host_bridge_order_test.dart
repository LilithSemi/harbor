import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_host_bridge_bench.dart';
import '../../util/pcie_host_model.dart';
import '../../util/pcie_msi_order_bench.dart';

typedef _B = HarborPcieHostBridge;

const _limit = Timeout(Duration(minutes: 3));
const _hostBase = 0x40000000;
const _ring = 0x50000000;
const _ecamRead = 2 << 15 | 0x10;

/// Cycles from the last RX beat of a CplD to the read beat on the MEM waist.
const _directLatency = 6;

/// Cycles from the last RX beat of the MBOX_ANSWER write to the ECAM read
/// beat.
const _answerLatency = 6;

/// Cycles from the change of `bar_retired` to the read beat.
const _releaseLatency = 5;

({bool Function() done}) _watch(Future<Object?> future) {
  var finished = false;
  unawaited(future.then((_) => finished = true));
  return (done: () => finished);
}

Future<BridgeBench> _bench() async {
  final b = await BridgeBench.create(
    const BridgeConfig(barCounters: true),
    gapChance: 0,
    readyChance: 1,
  );
  await b.start();
  await b.setWindow(0, offset: 0x10000, size: 0x10000, host: _hostBase);
  b.seedHost(_hostBase, 0x1000);
  await b.mboxSetup(ring: _ring);
  return b;
}

/// Holds for [cycles] cycles and checks that [access] does not end. A BAR4
/// read in that time shows that RX still takes packets.
Future<void> _expectHeld(
  BridgeBench b,
  ({bool Function() done}) access, {
  int cycles = 100,
}) async {
  for (var i = 0; i < cycles; i++) {
    await b.clk.nextPosedge;
    expect(access.done(), isFalse, reason: 'cycle $i');
  }
  expect(await b.readReg(_B.registerId), _B.identifier);
  expect(access.done(), isFalse);
}

Future<int> _mboxSeq(MsiOrderBench b) async {
  bool isRecord(PcieTlp t) =>
      (t.kind == PcieTlpKind.memWrite32 || t.kind == PcieTlpKind.memWrite64) &&
      t.address == _ring;
  await b.waitUntil(() => b.sink.received.any(isRecord));
  final d = b.sink.received.firstWhere(isRecord).data;
  return d[0] | d[1] << 8;
}

extension on MsiOrderBench {
  Future<void> waitUntil(bool Function() done, {int timeout = 20000}) async {
    for (var i = 0; !done(); i++) {
      if (i >= timeout) fail('timeout');
      await clk.nextPosedge;
    }
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  group('counters', () {
    test('a direct read waits until retired reaches the count of its '
        'completion', () async {
      final b = await _bench();
      b.barAccepted.inject(5);
      b.barRetired.inject(3);
      await b.cycles(2);
      final read = b.memPort.read(0x10040);
      final w = _watch(read);
      await b.waitUntil(() => b.reads.isNotEmpty, what: 'MRd');
      await _expectHeld(b, w);
      b.barAccepted.inject(9);
      b.barRetired.inject(4);
      await _expectHeld(b, w, cycles: 40);
      final at = b.cycle;
      b.barRetired.inject(5);
      final r = await b.within(read, timeout: 100);
      expect(r.errs, [false]);
      expect(r.data.single, b.hostWord(_hostBase + 0x40));
      expect(r.cycles.single - at, _releaseLatency);
      await b.finish();
    }, timeout: _limit);

    test('equal counters release a held direct read', () async {
      final b = await _bench();
      b.barAccepted.inject(9);
      b.barRetired.inject(3);
      await b.cycles(2);
      final read = b.memPort.read(0x10080);
      final w = _watch(read);
      await _expectHeld(b, w);
      b.barAccepted.inject(4);
      b.barRetired.inject(4);
      final r = await b.within(read, timeout: 100);
      expect(r.data.single, b.hostWord(_hostBase + 0x80));
      await b.finish();
    }, timeout: _limit);

    test('a mailbox answer waits for retired, also over the wrap', () async {
      final b = await _bench();
      final read = b.ecamPort.read(_ecamRead, size: 2);
      final w = _watch(read);
      await b.waitRecord(1);
      b.barAccepted.inject(0x0001);
      b.barRetired.inject(0xfffe);
      await b.cycles(2);
      await b.mboxAnswer(b.record(0).seq, 0x12345678, 0);
      await _expectHeld(b, w);
      expect(await b.mboxStatus() & _B.mboxStatusBusy, isNonZero);
      for (final retired in [0xffff, 0x0000]) {
        b.barRetired.inject(retired);
        await _expectHeld(b, w, cycles: 20);
      }
      final at = b.cycle;
      b.barRetired.inject(0x0001);
      final r = await b.within(read, timeout: 100);
      expect(r.errs, [false]);
      expect(r.data.single & BigInt.from(0xffffffff), BigInt.from(0x12345678));
      expect(r.cycles.single - at, _releaseLatency);
      expect(await b.mboxStatus(), 0);
      await b.finish();
    }, timeout: _limit);

    test('a config write answer also waits for retired', () async {
      final b = await _bench();
      final write = b.ecamPort.write(
        _ecamRead,
        [BigInt.from(0x5a)],
        strb: [0x01],
        size: 0,
      );
      final w = _watch(write);
      await b.waitRecord(1);
      b.barAccepted.inject(2);
      b.barRetired.inject(1);
      await b.cycles(2);
      await b.mboxAnswer(b.record(0).seq, 0, 0);
      await _expectHeld(b, w);
      b.barRetired.inject(2);
      final r = await b.within(write, timeout: 100);
      expect(r.err, isFalse);
      await b.finish();
    }, timeout: _limit);

    test('with no BAR2 write in flight the latency does not change', () async {
      final b = await _bench();
      b.barAccepted.inject(7);
      b.barRetired.inject(7);
      await b.cycles(2);
      final r = await b.within(b.memPort.read(0x100c0));
      expect(r.data.single, b.hostWord(_hostBase + 0xc0));
      expect(r.cycles.single - b.rxLastCycles.last, _directLatency);

      final read = b.ecamPort.read(_ecamRead, size: 2);
      await b.waitRecord(1);
      await b.mboxAnswer(b.record(0).seq, 0x0badf00d, 0);
      final a = await b.within(read);
      expect(a.cycles.single - b.rxLastCycles.last, _answerLatency);
      await b.finish();
    }, timeout: _limit);
  });

  // On Wishbone a long hold of write responses ends in a completer timeout,
  // so the slow memory test below covers Wishbone.
  test('BAR2 writes before a CplD and a mailbox answer retire before '
      'the CPU read ends', () async {
    final b = await MsiOrderBench.create();
    await b.start();
    const sub = _B.registerSubWindow;
    await b.bar4Write(sub + _B.subOffsetLow, 0x10000);
    await b.bar4Write(sub + _B.subSizeLow, 0x10000);
    await b.bar4Write(sub + _B.subHostLow, _hostBase);
    await b.bar4Write(sub + _B.subMode, _B.modeEnable);
    await b.bar4Write(_B.registerMboxRingLow, _ring);
    await b.bar4Write(_B.registerMboxRingSize, 8);
    await b.bar4Write(_B.registerMboxCtrl, 1);
    await b.cycles(20);
    const n = 4;

    final read = b.memPort.read(0x10040);
    final w = _watch(read);
    await b.waitUntil(
      () => b.sink.received.any((t) => t.kind == PcieTlpKind.memRead32),
    );
    final mrd = b.sink.received.firstWhere(
      (t) => t.kind == PcieTlpKind.memRead32,
    );
    b.memory.holdResponses = true;
    for (var i = 0; i < n; i++) {
      await b.bar2Write(0x100 + 4 * i, 0x01010101 * (i + 1));
    }
    final (begin, end) = pcieReadSpan(mrd);
    await b.driver.send(
      PcieTlp.completion(
        completerId: 0,
        requesterId: mrd.requesterId,
        tag: mrd.tag,
        byteCount: end - begin,
        lowerAddress: begin & 0x7f,
        data: [for (var i = 0; i < end - begin; i++) i + 1],
      ),
      user: 0,
    );
    for (var i = 0; i < 200; i++) {
      await b.clk.nextPosedge;
      expect(w.done(), isFalse, reason: 'cycle $i');
    }
    expect(b.accepted - b.retired, n);
    b.memory.holdResponses = false;
    await b.waitUntil(w.done);
    final r = await read;
    expect(r.errs, [false]);
    expect(b.responseCycles, hasLength(n));
    expect(r.cycles.single, greaterThan(b.responseCycles.last));

    final cfg = b.ecamPort.read(_ecamRead, size: 2);
    final c = _watch(cfg);
    final seq = await _mboxSeq(b);
    b.memory.holdResponses = true;
    for (var i = 0; i < n; i++) {
      await b.bar2Write(0x200 + 4 * i, 0x02020202 * (i + 1));
    }
    await b.bar4Write(_B.registerMboxAnswerLow, 0x5a5a);
    await b.bar4Write(_B.registerMboxAnswerHigh, 0);
    await b.bar4Write(_B.registerMboxAnswer, seq);
    for (var i = 0; i < 200; i++) {
      await b.clk.nextPosedge;
      expect(c.done(), isFalse, reason: 'cycle $i');
    }
    expect(b.accepted - b.retired, n);
    b.memory.holdResponses = false;
    await b.waitUntil(c.done);
    final a = await cfg;
    expect(a.errs, [false]);
    expect(a.data.single & BigInt.from(0xffff), BigInt.from(0x5a5a));
    expect(b.responseCycles, hasLength(2 * n));
    expect(a.cycles.single, greaterThan(b.responseCycles.last));
    await b.finish();
  }, timeout: _limit);

  for (final kind in [HarborFabricKind.axi4, HarborFabricKind.wishbone]) {
    test(
      '12 BAR2 writes to a slow ${kind.name} memory retire before the CPU read ends',
      () async {
        final b = await MsiOrderBench.create(kind: kind, rate: 0.1);
        await b.start();
        await b.bar4Write(_B.registerMboxRingLow, _ring);
        await b.bar4Write(_B.registerMboxRingSize, 8);
        await b.bar4Write(_B.registerMboxCtrl, 1);
        await b.cycles(20);
        final cfg = b.ecamPort.read(_ecamRead, size: 2);
        final c = _watch(cfg);
        final seq = await _mboxSeq(b);
        unawaited(() async {
          for (var i = 0; i < 12; i++) {
            await b.bar2Write(0x100 + 8 * i, 0x11111111 * (i + 1));
          }
          await b.bar4Write(_B.registerMboxAnswerLow, 0x5a5a);
          await b.bar4Write(_B.registerMboxAnswerHigh, 0);
          await b.bar4Write(_B.registerMboxAnswer, seq);
        }());
        await b.waitUntil(c.done);
        final a = await cfg;
        expect(a.errs, [false]);
        expect(a.data.single & BigInt.from(0xffff), BigInt.from(0x5a5a));
        expect(b.responseCycles, hasLength(12));
        expect(a.cycles.single, greaterThan(b.responseCycles.last));
        expect(b.accepted, b.retired);
        await b.finish();
      },
      timeout: _limit,
    );
  }
}
