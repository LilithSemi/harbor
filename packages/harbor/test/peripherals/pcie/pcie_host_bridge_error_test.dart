import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_host_bridge_bench.dart';
import '../../util/pcie_host_model.dart';

typedef _Bridge = HarborPcieHostBridge;

const _low = 0x40000000;

Future<BridgeBench> _open(BridgeConfig config, {int seed = 3}) async {
  final b = await BridgeBench.create(config, seed: seed);
  await b.start();
  await b.setWindow(0, offset: 0x10000, size: 0x10000, host: _low);
  await b.setWindow(
    1,
    offset: 0x20000,
    size: 0x1000,
    host: _low,
    trapped: true,
  );
  b.seedHost(_low, 0x10000);
  return b;
}

Future<int> _status(BridgeBench b) => b.readReg(_Bridge.registerOutStatus);

/// Waits for one more memory read and returns it.
Future<PcieTlp> _nextRead(BridgeBench b, int before) async {
  await b.waitUntil(() => b.reads.length > before, what: 'a memory read');
  return b.reads[before];
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final kind in [HarborFabricKind.axi4, HarborFabricKind.wishbone]) {
    test('${kind.name}: each error kind gives a fabric error', () async {
      final b = await _open(BridgeConfig(kind: kind));
      b.holdCompletions = true;
      final bits = <int>[];

      for (final (status, bit) in [
        (PcieCplStatus.unsupported, _Bridge.statusUnsupported),
        (PcieCplStatus.abort, _Bridge.statusAbort),
        (null, _Bridge.statusPoisoned),
      ]) {
        final before = b.reads.length;
        final read = b.memPort.read(0x10100 + 0x40 * bits.length, len: 3);
        final t = await _nextRead(b, before);
        await b.send(
          status == null
              ? b.fullCompletion(t, poisoned: true)
              : b.errorCompletion(t, status),
          user: 0,
        );
        final r = await b.within(read);
        expect(r.errs, everyElement(isTrue), reason: 'status bit $bit');
        expect(await _status(b), bit);
        await b.writeReg(_Bridge.registerOutStatus, 0x7f);
        expect(await _status(b), 0);
        bits.add(bit);
      }

      // These send no packet at all.
      final sent = b.reads.length + b.writes.length;
      b.busMaster.inject(0);
      final rb = await b.within(b.memPort.read(0x10000, len: 1));
      expect(rb.errs, everyElement(isTrue));
      final wb = await b.within(b.memPort.write(0x10000, [BigInt.one]));
      expect(wb.err, isTrue);
      b.busMaster.inject(1);
      expect(await _status(b), _Bridge.statusBusMasterOff);
      await b.writeReg(_Bridge.registerOutStatus, 0x7f);
      for (final (offset, len, bit) in [
        (0x30000, 2, _Bridge.statusNoWindow),
        (0x20000, 0, 0),
      ]) {
        final r = await b.within(b.memPort.read(offset, len: len));
        expect(r.errs, everyElement(isTrue));
        final w = await b.within(b.memPort.write(offset, [BigInt.one]));
        expect(w.err, isTrue);
        expect(await _status(b), bit);
        await b.writeReg(_Bridge.registerOutStatus, 0x7f);
      }
      expect(b.reads.length + b.writes.length, sent);

      // A completion timeout of 3 us.
      await b.writeReg(_Bridge.registerOutTimeout, 3);
      final before = b.reads.length;
      final read = b.memPort.read(0x10400, len: 1);
      await _nextRead(b, before);
      final r = await b.within(read, timeout: 2000);
      expect(r.errs, everyElement(isTrue));
      expect(await _status(b), _Bridge.statusTimeout);
      expect(await b.readReg(_Bridge.registerOutErrCount), 10);
      expect(b.dut.outErrCount.value.toInt(), 10);
      expect(b.host.violations, isEmpty);
      await b.finish();
    });

    test('${kind.name}: a write response waits for its last packet', () async {
      final b = await _open(BridgeConfig(kind: kind));
      for (final beats in [1, 48]) {
        b.sink.stop();
        await b.cycles(4);
        final txBefore = b.txLastCycles.length;
        final wrespBefore = b.waistWrespCycles.length;
        final write = b.memPort.write(0x11000, [
          for (var k = 0; k < beats; k++) BigInt.from(k * 0x01010101 + beats),
        ]);
        await b.cycles(300);
        expect(b.waistWrespCycles.length, wrespBefore);
        expect(b.txLastCycles.length, txBefore);
        b.sink.start();
        final w = await b.within(write);
        expect(w.err, isFalse);
        final lastTlp = b.txLastCycles.last;
        expect(b.waistWrespCycles.length, greaterThan(wrespBefore));
        expect(b.waistWrespCycles.last, greaterThan(lastTlp));
        expect(w.responseCycle, greaterThan(lastTlp));
        for (var k = 0; k < beats; k++) {
          expect(
            b.hostWord(_low + 0x1000 + 8 * k),
            BigInt.from(k * 0x01010101 + beats),
          );
        }
      }
      expect(b.host.violations, isEmpty);
      await b.finish();
    });
  }

  test('a late completion does not reach a later read', () async {
    final b = await _open(const BridgeConfig());
    b.holdCompletions = true;
    // A 20 us timeout, so the hold ends 160 us (1600 cycles) later.
    await b.writeReg(_Bridge.registerOutTimeout, 20);

    Future<FabricRead> answered(int offset, int len) async {
      final before = b.reads.length;
      final read = b.memPort.read(offset, len: len);
      await b.send(b.fullCompletion(await _nextRead(b, before)), user: 0);
      return b.within(read);
    }

    var before = b.reads.length;
    final a = b.memPort.read(0x10100, len: 3);
    final ta = await _nextRead(b, before);
    expect(ta.tag, 28);
    expect((await b.within(a, timeout: 2000)).errs, everyElement(isTrue));
    // Other reads use the other tags while tag 28 is held.
    for (var k = 0; k < 3; k++) {
      before = b.reads.length;
      expect((await answered(0x10180 + 0x40 * k, 3)).anyErr, isFalse);
      expect(b.reads[before].tag, 29);
    }
    // The late completion ends the hold, and the tag is used again.
    await b.send(b.fullCompletion(ta), user: 0);
    await b.cycles(20);
    before = b.reads.length;
    final e = b.memPort.read(0x10200, len: 3);
    final te = await _nextRead(b, before);
    expect(te.tag, 28);
    await b.send(b.fullCompletion(te), user: 0);
    final re = await b.within(e);
    expect(re.anyErr, isFalse);
    for (var k = 0; k < 4; k++) {
      expect(re.data[k], b.hostWord(_low + 0x200 + 8 * k));
    }

    // With no late completion, the tag comes back after the hold.
    before = b.reads.length;
    final f = b.memPort.read(0x10300, len: 3);
    final tf = await _nextRead(b, before);
    expect(tf.tag, 28);
    expect((await b.within(f, timeout: 2000)).errs, everyElement(isTrue));
    final timedOut = b.cycle;
    before = b.reads.length;
    expect((await answered(0x10500, 3)).anyErr, isFalse);
    expect(b.reads[before].tag, 29);
    await b.waitUntil(() => b.cycle - timedOut >= 1700, timeout: 3000);
    before = b.reads.length;
    final g = b.memPort.read(0x10600, len: 1);
    final tg = await _nextRead(b, before);
    expect(tg.tag, 28);
    // The old completion does not fit the new read, so it is dropped.
    await b.send(b.fullCompletion(tf), user: 0);
    await b.cycles(40);
    await b.send(b.fullCompletion(tg), user: 0);
    final rg = await b.within(g);
    expect(rg.anyErr, isFalse);
    for (var k = 0; k < 2; k++) {
      expect(rg.data[k], b.hostWord(_low + 0x600 + 8 * k));
    }
    expect(await _status(b), _Bridge.statusTimeout);
    expect(await b.readReg(_Bridge.registerOutErrCount), 2);
    expect(await b.readReg(_Bridge.registerCplDropped), 1);
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test('bursts the bridge does not do get an error and send nothing', () async {
    final b = await _open(const BridgeConfig());
    final sent = b.reads.length + b.writes.length;
    // FIXED of 4 beats, INCR across 4 KiB, and a write burst of 2 byte
    // beats.
    final fixed = await b.within(b.memPort.read(0x10100, len: 3, burst: 0));
    expect(fixed.errs, everyElement(isTrue));
    final fw = await b.within(
      b.memPort.write(0x10100, List.filled(4, BigInt.one), burst: 0),
    );
    expect(fw.err, isTrue);
    final cross = await b.within(b.memPort.read(0x10fe0, len: 7));
    expect(cross.errs, everyElement(isTrue));
    final narrow = await b.within(
      b.memPort.write(
        0x10200,
        [BigInt.one, BigInt.two],
        strb: [3, 0xc],
        size: 1,
      ),
    );
    expect(narrow.err, isTrue);
    expect(b.reads.length + b.writes.length, sent);
    expect(await _status(b), _Bridge.statusBadShape);
    // A FIXED burst of one beat is a plain access.
    final one = await b.within(b.memPort.read(0x10100, burst: 0));
    expect(one.anyErr, isFalse);
    expect(one.data.single, b.hostWord(_low + 0x100));
    expect(b.host.violations, isEmpty);
    await b.finish();
  });
}
