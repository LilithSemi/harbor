import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_host_bridge_bench.dart';
import '../../util/pcie_host_model.dart';

typedef _Bridge = HarborPcieHostBridge;

final _ones = (BigInt.one << 64) - BigInt.one;

int _ecam(int device, int function, int register) =>
    device << 15 | function << 12 | register;

Future<BridgeBench> _open({
  HarborFabricKind kind = HarborFabricKind.axi4,
  int dataWidth = 64,
  int ringSize = 8,
  int vector = 3,
  bool enable = true,
  int timeoutUs = 0,
  int prefBytes = 1 << 20,
  int ring = 0x50000000,
}) async {
  final b = await BridgeBench.create(
    BridgeConfig(kind: kind, dataWidth: dataWidth, prefBytes: prefBytes),
    seed: 5,
  );
  await b.start();
  await b.setWindow(
    0,
    offset: 0x10000,
    size: 0x1000,
    host: 0x40000000,
    trapped: true,
  );
  await b.setWindow(
    2,
    offset: 0x20000,
    size: 0x2000,
    host: 0x41000000,
    trapped: true,
  );
  await b.setWindow(
    1,
    offset: 0x30000,
    size: 0x1000,
    host: 0x42000000,
    trapped: true,
  );
  await b.setWindow(
    6,
    offset: 0x40000,
    size: 0x1000,
    host: 0x43000000,
    trapped: true,
  );
  await b.setWindow(3, offset: 0x60000, size: 0x1000, host: 0x44000000);
  await b.mboxSetup(ring: ring, size: ringSize, vector: vector, enable: enable);
  if (timeoutUs != 0) {
    await b.writeReg(_Bridge.registerMboxTimeout, timeoutUs);
  }
  return b;
}

Future<int> _prod(BridgeBench b) => b.readReg(_Bridge.registerMboxProd);

Future<int> _ctrl(BridgeBench b) => b.readReg(_Bridge.registerMboxCtrl);

Future<int> _outStatus(BridgeBench b) => b.readReg(_Bridge.registerOutStatus);

/// Starts [future] and records when it ends.
({bool Function() done}) _watch(Future<Object?> future) {
  var finished = false;
  unawaited(future.then((_) => finished = true));
  return (done: () => finished);
}

void main() {
  tearDown(() async => Simulator.reset());

  test('config read and config write are answered', () async {
    final b = await _open();
    expect(await b.readReg(_Bridge.registerCaps) >> 20 & 1, 1);
    final read = b.ecamPort.read(_ecam(5, 3, 0x1f4), size: 2);
    await b.waitRecord(1);
    expect(
      b.record(0).dw,
      MboxRecord.expected(
        seq: 0,
        kind: _Bridge.kindConfigRead,
        be: 0xf0,
        cfgDevice: 5,
        cfgFunction: 3,
        offset: 0x1f0,
      ),
    );
    expect(await _prod(b), 1);
    expect(await b.mboxStatus() & _Bridge.mboxStatusBusy, isNonZero);
    await b.mboxAnswer(0, 0x11111111, 0xcafe1234);
    final r = await b.within(read);
    expect(r.errs, [false]);
    expect(r.data.single >> 32, BigInt.from(0xcafe1234));
    expect(await b.mboxStatus(), 0);

    await b.writeReg(_Bridge.registerMboxCons, 1);
    final write = b.ecamPort.write(
      _ecam(0, 1, 0x40),
      [BigInt.from(0x89abcdef)],
      strb: [0x0f],
      size: 2,
    );
    await b.waitRecord(2);
    expect(
      b.record(1).dw,
      MboxRecord.expected(
        seq: 1,
        kind: _Bridge.kindConfigWrite,
        be: 0x0f,
        cfgDevice: 0,
        cfgFunction: 1,
        offset: 0x40,
        data: 0x89abcdef,
      ),
    );
    await b.mboxAnswer(1, 0, 0);
    final w = await b.within(write);
    expect(w.err, isFalse);
    expect(await _prod(b), 2);
    expect(b.irqPulses.map((p) => p.$2), everyElement(3));
    await b.finish();
  });

  test('every record DW for each kind', () async {
    final b = await _open();
    var seq = 0;
    Future<void> check(
      Future<Object?> access,
      List<int> expected,
      int low,
      int high,
    ) async {
      await b.waitRecord(seq + 1);
      expect(b.record(seq).dw, expected);
      await b.writeReg(_Bridge.registerMboxCons, seq);
      if (expected[0] >> 16 & 0xf != 3) await b.mboxAnswer(seq, low, high);
      await b.within(access);
      seq++;
      await b.writeReg(_Bridge.registerMboxCons, seq);
    }

    await check(
      b.ecamPort.read(_ecam(31, 7, 0xff8)),
      MboxRecord.expected(
        seq: 0,
        kind: 0,
        be: 0xff,
        cfgDevice: 31,
        cfgFunction: 7,
        offset: 0xff8,
      ),
      1,
      2,
    );
    await check(
      b.ecamPort.write(
        _ecam(0, 1, 0x00a),
        [BigInt.from(0xabcd) << 16],
        strb: [0x0c],
        size: 1,
      ),
      MboxRecord.expected(
        seq: 1,
        kind: 1,
        be: 0x0c,
        cfgDevice: 0,
        cfgFunction: 1,
        offset: 0x8,
        data: 0xabcd0000,
      ),
      0,
      0,
    );
    await check(
      b.memPort.read(0x21ff4, size: 2),
      MboxRecord.expected(seq: 2, kind: 2, sub: 2, be: 0xf0, offset: 0x1ff0),
      3,
      4,
    );
    await check(
      b.memPort.write(0x20018, [BigInt.parse('0123456789abcdef', radix: 16)]),
      MboxRecord.expected(
        seq: 3,
        kind: 3,
        sub: 2,
        be: 0xff,
        offset: 0x18,
        data: 0x0123456789abcdef,
      ),
      0,
      0,
    );
    // Lanes without a byte enable are 0 in the record.
    await check(
      b.memPort.write(
        0x10040,
        [BigInt.parse('1122334455667788', radix: 16)],
        strb: [0x90],
      ),
      MboxRecord.expected(
        seq: 4,
        kind: 3,
        be: 0x90,
        offset: 0x40,
        data: 0x1100004400000000,
      ),
      0,
      0,
    );
    await check(
      b.memPort.write(0x30018, [BigInt.from(0x5a5a)]),
      MboxRecord.expected(
        seq: 5,
        kind: 3,
        sub: 1,
        be: 0xff,
        offset: 0x18,
        data: 0x5a5a,
      ),
      0,
      0,
    );
    await check(
      b.memPort.read(0x40ff0),
      MboxRecord.expected(seq: 6, kind: 2, sub: 6, be: 0xff, offset: 0xff0),
      5,
      6,
    );
    await b.finish();
  });

  test('a wrong sequence number is ignored and sets stale', () async {
    final b = await _open();
    final read = b.ecamPort.read(_ecam(1, 0, 0), size: 2);
    final watch = _watch(read);
    await b.waitRecord(1);
    await b.mboxAnswer(5, 0xdead, 0xbeef);
    expect(await b.mboxStatus(), _Bridge.mboxStatusStale | 4);
    await b.cycles(100);
    expect(watch.done(), isFalse);
    await b.writeReg(_Bridge.registerMboxStatus, 3);
    await b.mboxAnswer(0, 0x1234, 0x5678);
    final r = await b.within(read);
    expect(r.errs, [false]);
    expect(r.data.single & BigInt.from(0xffffffff), BigInt.from(0x1234));
    // An answer with nothing stalled is stale too.
    await b.mboxAnswer(1, 0, 0);
    expect(await b.mboxStatus(), _Bridge.mboxStatusStale);
    await b.finish();
  });

  test('a timeout ends each stalled kind and clears enable', () async {
    final b = await _open(timeoutUs: 5);
    Future<void> rearm() async {
      expect(await _ctrl(b) & 1, 0);
      expect(await b.mboxStatus(), _Bridge.mboxStatusTimeout);
      await b.writeReg(_Bridge.registerMboxStatus, 3);
      await b.writeReg(_Bridge.registerMboxCtrl, 3 << 8 | 1);
    }

    final cfgRead = await b.within(b.ecamPort.read(_ecam(2, 0, 0x10), size: 2));
    expect(cfgRead.errs, [false]);
    expect(cfgRead.data.single, _ones);
    await rearm();

    final cfgWrite = await b.within(
      b.ecamPort.write(_ecam(2, 0, 0x10), [BigInt.one], size: 2),
    );
    expect(cfgWrite.err, isFalse);
    await rearm();

    await b.writeReg(_Bridge.registerMboxCons, 2);
    final mmioRead = await b.within(b.memPort.read(0x10008));
    expect(mmioRead.errs, [true]);
    expect(mmioRead.data.single, _ones);
    await rearm();
    expect(await _prod(b), 3);

    // A posted write waits on a full ring and times out.
    await b.writeReg(_Bridge.registerMboxCons, 3);
    await b.writeReg(_Bridge.registerMboxRingSize, 2);
    expect((await b.within(b.memPort.write(0x10008, [BigInt.one]))).err, false);
    expect((await b.within(b.memPort.write(0x10010, [BigInt.two]))).err, false);
    final late = await b.within(b.memPort.write(0x10018, [BigInt.from(3)]));
    expect(late.err, isTrue);
    await rearm();
    expect(await _prod(b), 5);
    expect(b.writes.length, 5);
    await b.finish();
  });

  test('disabled gives all ones at once and drops writes', () async {
    final b = await _open(enable: false);
    final start = b.cycle;
    final read = await b.within(b.ecamPort.read(_ecam(0, 0, 0), size: 2));
    expect(read.errs, [false]);
    expect(read.data.single, _ones);
    expect(read.cycles.single - start, lessThan(60));
    final write = await b.within(
      b.ecamPort.write(_ecam(0, 0, 4), [BigInt.one], size: 2),
    );
    expect(write.err, isFalse);
    final mmio = await b.within(b.memPort.read(0x10008));
    expect(mmio.errs, [true]);
    final mmioWrite = await b.within(b.memPort.write(0x10008, [BigInt.one]));
    expect(mmioWrite.err, isTrue);
    expect(await _prod(b), 0);
    expect(b.writes, isEmpty);
    expect(b.irqPulses, isEmpty);
    expect(await _outStatus(b), 0);
    expect(await b.readReg(_Bridge.registerOutErrCount), 2);
    expect(await b.mboxStatus(), 0);
    await b.finish();
  });

  test('clearing enable completes a stalled access', () async {
    final b = await _open();
    final read = b.ecamPort.read(_ecam(3, 0, 0x20), size: 2);
    final watch = _watch(read);
    await b.waitRecord(1);
    await b.cycles(50);
    expect(watch.done(), isFalse);
    await b.writeReg(_Bridge.registerMboxCtrl, 0);
    final r = await b.within(read);
    expect(r.errs, [false]);
    expect(r.data.single, _ones);
    expect(await b.mboxStatus(), 0);
    expect(await _prod(b), 1);
    final mmio = b.memPort.read(0x10008);
    await b.within(mmio);
    expect(await _prod(b), 1);
    await b.finish();
  });

  test('a mailbox reset drops the posted records that wait', () async {
    final b = await _open(ringSize: 2);
    for (final a in [0x10008, 0x10010]) {
      expect((await b.within(b.memPort.write(a, [BigInt.one]))).err, false);
    }
    final blocked = b.memPort.write(0x10018, [BigInt.two]);
    final watch = _watch(blocked);
    await b.cycles(200);
    expect(watch.done(), isFalse);
    expect(await _prod(b), 2);
    await b.writeReg(_Bridge.registerMboxCtrl, 3 << 8 | 3);
    expect((await b.within(blocked)).err, isTrue);
    expect(b.writes.length, 2);
    expect(await _prod(b), 0);
    expect(await b.readReg(_Bridge.registerMboxCons), 0);
    expect(await _ctrl(b), 3 << 8 | 1);
    final next = b.memPort.write(0x10020, [BigInt.from(9)]);
    await b.within(next);
    expect(b.record(0).seq, 0);
    expect(b.record(0).data, 9);
    expect(await _prod(b), 1);
    await b.finish();
  });

  test('a full ring stalls a posted write until CONS moves', () async {
    final b = await _open(ringSize: 2);
    for (var i = 0; i < 2; i++) {
      await b.within(b.memPort.write(0x10008 + 8 * i, [BigInt.from(i + 1)]));
    }
    final third = b.memPort.write(0x10018, [BigInt.from(3)]);
    final watch = _watch(third);
    await b.cycles(300);
    expect(watch.done(), isFalse);
    expect(await _prod(b), 2);
    await b.writeReg(_Bridge.registerMboxCons, 1);
    final w = await b.within(third);
    expect(w.err, isFalse);
    expect(await _prod(b), 3);
    final r = b.record(2);
    expect([r.seq, r.kind, r.data], [2, 3, 3]);
    await b.finish();
  });

  test('a trapped read waits for the host to consume a posted write', () async {
    final b = await _open();
    await b.within(b.memPort.write(0x10010, [BigInt.from(0x77)]));
    final read = b.memPort.read(0x10018);
    final watch = _watch(read);
    await b.cycles(300);
    expect(watch.done(), isFalse);
    expect(await _prod(b), 1);
    expect(b.irqPulses.length, 1);
    await b.writeReg(_Bridge.registerMboxCons, 1);
    await b.waitRecord(2);
    expect(
      b.record(1).dw,
      MboxRecord.expected(seq: 1, kind: 2, be: 0xff, offset: 0x18),
    );
    await b.mboxAnswer(1, 0xaaaa5555, 0x12345678);
    final r = await b.within(read);
    expect(r.errs, [false]);
    expect(r.data.single, BigInt.parse('12345678aaaa5555', radix: 16));
    await b.finish();
  });

  test('the posted write response waits for the record to leave', () async {
    final b = await _open();
    b.sink.stop();
    await b.cycles(4);
    final wrespBefore = b.waistWrespCycles.length;
    final write = b.memPort.write(0x10010, [BigInt.from(0x55)]);
    await b.cycles(300);
    expect(b.waistWrespCycles.length, wrespBefore);
    expect(b.writes, isEmpty);
    expect(b.irqPulses, isEmpty);
    b.sink.start();
    final w = await b.within(write);
    expect(w.err, isFalse);
    expect(b.writes.length, 1);
    final leave = b.txLastCycles.last;
    expect(w.responseCycle, greaterThan(leave));
    expect(b.irqPulses.single.$1, greaterThan(leave));
    await b.finish();
  });

  test('the host MSI goes out once per record with the vector', () async {
    final b = await _open(vector: 5);
    for (var i = 0; i < 3; i++) {
      await b.within(b.memPort.write(0x10008 + 8 * i, [BigInt.from(i)]));
    }
    expect(b.irqPulses.map((p) => p.$2), [5, 5, 5]);
    await b.writeReg(_Bridge.registerMboxCtrl, 9 << 8 | 1);
    expect(await _ctrl(b), 1 << 8 | 1);
    await b.within(b.memPort.write(0x10008, [BigInt.one]));
    expect(b.irqPulses.last.$2, 1);
    expect(b.irqPulses.length, 4);
    await b.finish();
  });

  test('a trapped access that is not one beat of 8 bytes is refused', () async {
    final b = await _open();
    final burst = await b.within(b.memPort.read(0x10008, len: 1));
    expect(burst.errs, everyElement(isTrue));
    expect(await _outStatus(b), _Bridge.statusBadShape);
    await b.writeReg(_Bridge.registerOutStatus, 0x7f);
    final ecam = await b.within(b.ecamPort.read(_ecam(0, 0, 0), len: 3));
    expect(ecam.errs, everyElement(isTrue));
    expect(await _outStatus(b), _Bridge.statusBadShape);
    await b.writeReg(_Bridge.registerOutStatus, 0x7f);
    final write = await b.within(
      b.memPort.write(0x10008, [BigInt.one, BigInt.two]),
    );
    expect(write.err, isTrue);
    expect(await _outStatus(b), _Bridge.statusBadShape);
    expect(await _prod(b), 0);
    // No window still sets bit 5.
    await b.within(b.memPort.read(0x50000));
    expect(
      await _outStatus(b),
      _Bridge.statusBadShape | _Bridge.statusNoWindow,
    );
    await b.finish();
  });

  test('bus master off gives a timeout result with no record', () async {
    final b = await _open();
    b.busMaster.inject(0);
    final read = await b.within(b.ecamPort.read(_ecam(0, 0, 0), size: 2));
    expect(read.errs, [false]);
    expect(read.data.single, _ones);
    final mmio = await b.within(b.memPort.read(0x10008));
    expect(mmio.errs, [true]);
    expect(await _outStatus(b), _Bridge.statusBusMasterOff);
    expect(await b.readReg(_Bridge.registerOutErrCount), 2);
    b.busMaster.inject(1);
    expect(await _prod(b), 0);
    expect(await b.mboxStatus(), 0);
    expect(await _ctrl(b) & 1, 1);
    expect(b.writes, isEmpty);
    await b.finish();
  });

  test('a held direct read keeps the order on each port', () async {
    final b = await _open();
    b.seedHost(0x44000000, 0x1000);
    b.holdCompletions = true;
    final direct = b.memPort.read(0x60040, id: 1);
    final trapped = b.memPort.read(0x10008, id: 2);
    final trappedWatch = _watch(trapped);
    await b.waitRecord(1);
    expect(b.record(0).kind, _Bridge.kindMmioRead);
    await b.mboxAnswer(0, 0xaaaa5555, 0x12345678);
    final ecam = b.ecamPort.read(_ecam(4, 0, 0x30), size: 2);
    final ecamWatch = _watch(ecam);
    await b.cycles(300);
    expect(trappedWatch.done(), isFalse);
    expect(ecamWatch.done(), isFalse);
    expect(b.irqPulses.length, 1);
    b.holdCompletions = false;
    final d = await b.within(direct);
    expect(d.errs, [false]);
    expect(d.data.single, b.hostWord(0x44000040));
    final t = await b.within(trapped);
    expect(t.errs, [false]);
    expect(t.data.single, BigInt.parse('12345678aaaa5555', radix: 16));
    await b.waitRecord(2);
    expect(b.record(1).kind, _Bridge.kindConfigRead);
    await b.mboxAnswer(1, 0, 0x0badf00d);
    final e = await b.within(ecam);
    expect(e.data.single >> 32, BigInt.from(0x0badf00d));
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test('a trapped sub-window in PREF and a ring above 4 GiB', () async {
    final b = await _open(prefBytes: 1 << 34, ring: 0x150000000);
    await b.setWindow(
      4,
      offset: 0x100000,
      size: 1 << 34,
      host: 0x45000000,
      trapped: true,
    );
    final read = b.prefPort!.read((1 << 32) + 0x18);
    await b.waitRecord(1);
    expect(
      b.record(0).dw,
      MboxRecord.expected(
        seq: 0,
        kind: _Bridge.kindMmioRead,
        sub: 4,
        be: 0xff,
        offset: (1 << 32) + 0x18,
      ),
    );
    expect(b.writes.single.kind, PcieTlpKind.memWrite64);
    await b.mboxAnswer(0, 7, 8);
    expect(
      (await b.within(read)).data.single,
      (BigInt.from(8) << 32) | BigInt.from(7),
    );
    await b.writeReg(_Bridge.registerMboxCons, 1);
    final write = await b.within(
      b.prefPort!.write((1 << 32) + 0x20, [BigInt.from(0x4242)]),
    );
    expect(write.err, isFalse);
    expect(
      b.record(1).dw,
      MboxRecord.expected(
        seq: 1,
        kind: _Bridge.kindMmioWrite,
        sub: 4,
        be: 0xff,
        offset: (1 << 32) + 0x20,
        data: 0x4242,
      ),
    );
    await b.finish();
  });

  test('the ring index wraps and a 4096 entry ring is accepted', () async {
    final b = await _open(ringSize: 8);
    for (var i = 0; i < 60; i++) {
      if (i % 4 == 3) await b.writeReg(_Bridge.registerMboxCons, i - 3);
      await b.within(b.memPort.write(0x10008 + 8 * i, [BigInt.from(i)]));
    }
    expect(await _prod(b), 60);
    for (var i = 52; i < 60; i++) {
      expect([b.record(i).seq, b.record(i).data], [i, i]);
    }
    await b.writeReg(_Bridge.registerMboxRingSize, 4096);
    expect(await b.readReg(_Bridge.registerMboxRingSize), 4096);
    await b.writeReg(_Bridge.registerMboxRingSize, 4097);
    expect(await b.readReg(_Bridge.registerMboxRingSize), 4096);
    await b.writeReg(_Bridge.registerMboxRingSize, 1);
    expect(await b.readReg(_Bridge.registerMboxRingSize), 4096);
    await b.finish();
  });

  test('an answer next to the timeout gives one result', () async {
    final b = await _open(ringSize: 64, timeoutUs: 8);
    var answered = 0;
    var timedOut = 0;
    for (var n = 0; n < 100; n += 6) {
      final before = b.irqPulses.length;
      final read = b.ecamPort.read(_ecam(1, 0, 0), size: 2);
      await b.waitRecord(before + 1);
      await b.cycles(n);
      await b.mboxAnswer(before, 0x600d, 0);
      final r = await b.within(read);
      expect(r.errs, [false]);
      final status = await b.mboxStatus();
      final gotData = r.data.single == BigInt.from(0x600d);
      expect(gotData != (status & 1 == 1), isTrue, reason: 'delay $n');
      if (gotData) {
        answered++;
      } else {
        timedOut++;
      }
      await b.writeReg(_Bridge.registerMboxStatus, 3);
      await b.writeReg(_Bridge.registerMboxCtrl, 3 << 8 | 1);
    }
    expect(answered, greaterThan(0));
    expect(timedOut, greaterThan(0));
    await b.finish();
  });

  test('clearing enable ends a posted write that waits for a slot', () async {
    final b = await _open(ringSize: 2);
    for (final a in [0x10008, 0x10010]) {
      await b.within(b.memPort.write(a, [BigInt.one]));
    }
    final blocked = b.memPort.write(0x10018, [BigInt.two]);
    final watch = _watch(blocked);
    await b.cycles(200);
    expect(watch.done(), isFalse);
    await b.writeReg(_Bridge.registerMboxCtrl, 0);
    expect((await b.within(blocked)).err, isTrue);
    expect(await b.mboxStatus(), 0);
    expect(await _prod(b), 2);
    expect(b.writes.length, 2);
    await b.finish();
  });

  test(
    'a mailbox reset while the record leaves sends no PROD or MSI',
    () async {
      final b = await _open();
      b.sink.stop();
      await b.cycles(4);
      final write = b.memPort.write(0x10010, [BigInt.one]);
      await b.cycles(200);
      await b.writeReg(_Bridge.registerMboxCtrl, 1 << 8 | 3);
      b.sink.start();
      expect((await b.within(write)).err, isTrue);
      expect(b.writes.length, 1);
      expect(b.irqPulses, isEmpty);
      expect(await _prod(b), 0);
      await b.within(b.memPort.write(0x10018, [BigInt.from(9)]));
      expect([b.record(0).seq, b.record(0).data], [0, 9]);
      expect(await _prod(b), 1);
      await b.finish();
    },
  );

  test('enable with a ring size of 0 acts as disabled at once', () async {
    final c = await BridgeBench.create(const BridgeConfig(), seed: 6);
    await c.start();
    await c.writeReg(_Bridge.registerMboxCtrl, 1);
    final start = c.cycle;
    final read = await c.within(c.ecamPort.read(_ecam(0, 0, 0), size: 2));
    expect(read.data.single, _ones);
    expect(read.cycles.single - start, lessThan(60));
    expect(c.irqPulses, isEmpty);
    await c.finish();
  });

  test('a Wishbone bridge with a 128 bit bus does not build', () {
    expect(
      () => HarborPcieHostBridge(
        clk: Logic(),
        reset: Logic(),
        completerId: Logic(width: 16),
        maxPayload: Logic(width: 3),
        maxReadRequest: Logic(width: 3),
        busMasterEnable: Logic(),
        cplUnclaimed: Logic(width: 16),
        rx: HarborPcieStream(width: 128, name: 'a'),
        tx: HarborPcieStream(width: 128, name: 'b'),
        clockHz: hbClockHz,
        fabricKind: HarborFabricKind.wishbone,
        dataWidth: 128,
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.toString(),
          'message',
          contains('dataWidth'),
        ),
      ),
    );
  });

  for (final kind in HarborFabricKind.values.where(
    (k) =>
        k == HarborFabricKind.axi4 ||
        k == HarborFabricKind.wishbone ||
        k == HarborFabricKind.tilelink,
  )) {
    test('${kind.name}: the ECAM window and a trapped read', () async {
      final b = await _open(kind: kind);
      final read = b.ecamPort.read(_ecam(7, 2, 0x44), size: 2);
      await b.waitRecord(1);
      expect(
        b.record(0).dw,
        MboxRecord.expected(
          seq: 0,
          kind: 0,
          be: kind == HarborFabricKind.wishbone ? 0xff : 0xf0,
          cfgDevice: 7,
          cfgFunction: 2,
          offset: 0x40,
        ),
      );
      await b.mboxAnswer(0, 0, 0x01020304);
      final r = await b.within(read);
      expect(r.errs, [false]);
      expect(r.data.single >> 32, BigInt.from(0x01020304));

      final write = b.ecamPort.write(
        _ecam(7, 2, 0x48),
        [BigInt.from(0xa5a5a5a5)],
        strb: [0x0f],
        size: 2,
      );
      await b.waitRecord(2);
      expect(b.record(1).data, 0xa5a5a5a5);
      expect(b.record(1).kind, 1);
      await b.mboxAnswer(1, 0, 0);
      expect((await b.within(write)).err, isFalse);

      await b.writeReg(_Bridge.registerMboxCons, 2);
      final mmio = b.memPort.read(0x20010);
      await b.waitRecord(3);
      expect(b.record(2).kind, 2);
      expect(b.record(2).sub, 2);
      await b.mboxAnswer(2, 0xfeedf00d, 0x0badcafe);
      final m = await b.within(mmio);
      expect(m.errs, [false]);
      expect(m.data.single, BigInt.parse('0badcafefeedf00d', radix: 16));
      await b.finish();
    });
  }

  for (final width in [32, 128]) {
    test('D$width: the slot lanes follow the address', () async {
      final b = await _open(dataWidth: width);
      final read = b.ecamPort.read(_ecam(1, 1, 0x1c), size: 2);
      await b.waitRecord(1);
      expect(b.record(0).dw[1], 0xf0);
      expect(b.record(0).offset, 0x18);
      await b.mboxAnswer(0, 0, 0x600dcafe);
      final r = await b.within(read);
      final lane = width == 32 ? 0 : 96;
      expect(
        (r.data.single >> lane) & BigInt.from(0xffffffff),
        BigInt.from(0x600dcafe),
      );
      final write = b.ecamPort.write(
        _ecam(1, 1, 0x14),
        [BigInt.from(0x31415926) << (width == 32 ? 0 : 32)],
        strb: [width == 32 ? 0xf : 0xf0],
        size: 2,
      );
      await b.waitRecord(2);
      expect(b.record(1).dw[1], 0xf0);
      expect(b.record(1).data >>> 32, 0x31415926);
      expect(b.record(1).offset, 0x10);
      await b.mboxAnswer(1, 0, 0);
      await b.within(write);
      await b.finish();
    });
  }
}
