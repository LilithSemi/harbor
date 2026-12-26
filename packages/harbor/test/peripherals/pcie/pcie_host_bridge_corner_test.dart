import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_host_bridge_bench.dart';
import '../../util/pcie_host_model.dart';

typedef _Bridge = HarborPcieHostBridge;

const _low = 0x40000000;

Future<BridgeBench> _open(
  BridgeConfig config, {
  int seed = 5,
  double gapChance = 0.2,
  double readyChance = 0.7,
}) async {
  final b = await BridgeBench.create(
    config,
    seed: seed,
    gapChance: gapChance,
    readyChance: readyChance,
  );
  await b.start();
  await b.setWindow(0, offset: 0x10000, size: 0x10000, host: _low);
  b.seedHost(_low, 0x10000);
  return b;
}

Future<int> _status(BridgeBench b) => b.readReg(_Bridge.registerOutStatus);

Future<PcieTlp> _nextRead(BridgeBench b, int before) async {
  await b.waitUntil(() => b.reads.length > before, what: 'a memory read');
  return b.reads[before];
}

List<BigInt> _pattern(int seed, int beats, int bytes) {
  final rng = Random(seed);
  return [
    for (var i = 0; i < beats; i++)
      () {
        var v = BigInt.zero;
        for (var k = 0; k < bytes; k++) {
          v |= BigInt.from(rng.nextInt(256)) << (8 * k);
        }
        return v;
      }(),
  ];
}

HarborPcieHostBridge _build({int firstTag = 28, int readTags = 4}) =>
    HarborPcieHostBridge(
      clk: Logic(),
      reset: Logic(),
      completerId: Logic(width: 16),
      maxPayload: Logic(width: 3),
      maxReadRequest: Logic(width: 3),
      busMasterEnable: Logic(),
      cplUnclaimed: Logic(width: 16),
      rx: HarborPcieStream(width: 64, name: 'rx'),
      tx: HarborPcieStream(width: 64, name: 'tx'),
      clockHz: hbClockHz,
      readTags: readTags,
      firstTag: firstTag,
      forwardRanges: anyForwardAddress,
    );

void main() {
  tearDown(() async => Simulator.reset());

  test('a read tag range past 31 fails the build', () {
    expect(_build().completionTags, (first: 28, count: 4));
    expect(_build(firstTag: 16, readTags: 16).completionTags, (
      first: 16,
      count: 16,
    ));
    expect(() => _build(firstTag: 29), throwsRangeError);
    expect(() => _build(readTags: 5), throwsRangeError);
    expect(() => _build(firstTag: 32, readTags: 1), throwsRangeError);
    expect(() => _build(firstTag: -1), throwsRangeError);
  });

  test(
    'wishbone: the MEM window reads only the bytes the master names',
    () async {
      final b = await _open(
        const BridgeConfig(kind: HarborFabricKind.wishbone),
      );
      for (final (offset, beats) in [
        (0x10040, 2),
        (0x10100, 1),
        (0x10208, 3),
      ]) {
        final before = b.reads.length;
        final r = await b.within(b.memPort.read(offset, len: beats - 1));
        expect(r.anyErr, isFalse);
        final sent = b.reads.sublist(before);
        final want = _low + offset - 0x10000;
        final bytes = beats * 8;
        expect(sent.map((t) => t.lengthDw * 4).reduce((a, c) => a + c), bytes);
        expect(sent.map((t) => t.address).reduce(min), want);
        expect(
          sent.map((t) => t.address + t.lengthDw * 4).reduce(max),
          want + bytes,
        );
      }
      expect(b.host.violations, isEmpty);
      await b.finish();
    },
  );

  for (final config in [
    const BridgeConfig(readTags: 1),
    const BridgeConfig(readTags: 3),
    const BridgeConfig(readTags: 3, firstTag: 16),
  ]) {
    test('${config.readTags} read tags from ${config.firstTag}', () async {
      final b = await _open(config);
      b.maxReadRequest.inject(0);
      final f = config.firstTag;
      final before = b.reads.length;
      final r = await b.within(b.memPort.read(0x13000, len: 63));
      expect(r.anyErr, isFalse);
      for (var i = 0; i < 64; i++) {
        expect(r.data[i], b.hostWord(_low + 0x3000 + 8 * i));
      }
      final tags = b.reads.sublist(before).map((t) => t.tag).toList();
      expect(tags, [for (var k = 0; k < 4; k++) f + k % config.readTags]);
      final d = _pattern(2, 48, 8);
      final w = await b.within(b.memPort.write(0x12000, d));
      expect(w.err, isFalse);
      for (var k = 0; k < 48; k++) {
        expect(b.hostWord(_low + 0x2000 + 8 * k), d[k]);
      }
      expect(b.host.violations, isEmpty);
      await b.finish();
    });
  }

  test('write bytes in the upper half of a 256 byte payload', () async {
    for (final kind in [HarborFabricKind.axi4, HarborFabricKind.wishbone]) {
      for (final code in [1, 2]) {
        final b = await _open(BridgeConfig(kind: kind));
        b.maxPayload.inject(code);
        final old = [
          for (var k = 0; k < 16; k++) b.hostWord(_low + 0x2080 + 8 * k),
        ];
        final d = _pattern(3 + code, 16, 8);
        final strb = [
          for (var k = 0; k < 16; k++)
            k % 3 == 1 ? 0x0f : (k % 5 == 2 ? 0 : 0xff),
        ];
        final w = await b.within(b.memPort.write(0x12080, d, strb: strb));
        expect(w.err, isFalse, reason: '${kind.name} MPS code $code');
        for (var k = 0; k < 16; k++) {
          var mask = BigInt.zero;
          for (var i = 0; i < 8; i++) {
            if (strb[k] >> i & 1 == 1) mask |= BigInt.from(0xff) << (8 * i);
          }
          expect(
            b.hostWord(_low + 0x2080 + 8 * k),
            (old[k] & ~mask) | (d[k] & mask),
            reason: '${kind.name} MPS code $code beat $k',
          );
        }
        expect(b.host.violations, isEmpty);
        await b.finish();
        await Simulator.reset();
      }
    }
  });

  test('tilelink: errors give denied', () async {
    final b = await _open(const BridgeConfig(kind: HarborFabricKind.tilelink));
    b.holdCompletions = true;
    final before = b.reads.length;
    final read = b.memPort.read(0x10100, len: 3);
    final t = await _nextRead(b, before);
    await b.send(b.errorCompletion(t, PcieCplStatus.unsupported), user: 0);
    final r = await b.within(read);
    expect(r.errs, everyElement(isTrue));
    expect(await _status(b), _Bridge.statusUnsupported);
    final w = await b.within(b.memPort.write(0x30000, [BigInt.one]));
    expect(w.err, isTrue);
    expect(
      await _status(b),
      _Bridge.statusUnsupported | _Bridge.statusNoWindow,
    );
    b.busMaster.inject(0);
    final rb = await b.within(b.memPort.read(0x10000));
    expect(rb.errs, everyElement(isTrue));
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test('bus master off cuts a write burst', () async {
    final b = await _open(const BridgeConfig());
    b.maxPayload.inject(0);
    final d = _pattern(1, 48, 8);
    final write = b.memPort.write(0x12000, d);
    await b.waitUntil(() => b.writes.isNotEmpty, what: 'the first write');
    b.busMaster.inject(0);
    final w = await b.within(write);
    expect(w.err, isTrue);
    b.busMaster.inject(1);
    expect(b.writes.length, lessThan(3));
    expect(await _status(b), _Bridge.statusBusMasterOff);
    expect(await b.readReg(_Bridge.registerOutErrCount), greaterThan(0));
    final ok = await b.within(b.memPort.write(0x12400, d.sublist(0, 4)));
    expect(ok.err, isFalse);
    expect(b.hostWord(_low + 0x2418), d[3]);
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test('bus master off cuts a read burst', () async {
    final b = await _open(const BridgeConfig());
    b.maxReadRequest.inject(0);
    b.sink.stop();
    await b.cycles(4);
    final read = b.memPort.read(0x12000, len: 63);
    await b.cycles(60);
    b.busMaster.inject(0);
    await b.cycles(20);
    b.busMaster.inject(1);
    b.sink.start();
    final r = await b.within(read);
    final sent = b.reads.length;
    expect(sent, inInclusiveRange(1, 3));
    expect(r.errs.take(sent * 16), everyElement(isFalse));
    expect(r.errs.skip(sent * 16), everyElement(isTrue));
    for (var i = 0; i < sent * 16; i++) {
      expect(r.data[i], b.hostWord(_low + 0x2000 + 8 * i));
    }
    expect(await _status(b), _Bridge.statusBusMasterOff);
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test(
    'an error completion after a partial completion ends the read',
    () async {
      final b = await _open(const BridgeConfig());
      var expected = 0;
      for (final (status, bit) in [
        (PcieCplStatus.unsupported, _Bridge.statusUnsupported),
        (PcieCplStatus.abort, _Bridge.statusAbort),
      ]) {
        b.holdCompletions = true;
        final before = b.reads.length;
        final read = b.memPort.read(0x10100, len: 3);
        final t = await _nextRead(b, before);
        expect(t.tag, 28);
        await b.send(
          b.partialCompletion(t, _low + 0x100, _low + 0x110),
          user: 0,
        );
        await b.send(b.errorCompletion(t, status), user: 0);
        final r = await b.within(read);
        expect(r.errs, everyElement(isTrue));
        expect(await _status(b), bit);
        await b.writeReg(_Bridge.registerOutStatus, 0x7f);
        expected++;
        expect(await b.readReg(_Bridge.registerOutErrCount), expected);
        expect(await b.readReg(_Bridge.registerCplDropped), 0);
        b.holdCompletions = false;
      }
      expect(b.host.violations, isEmpty);
      await b.finish();
    },
  );

  test('a timeout between two completions of one read', () async {
    final b = await _open(const BridgeConfig());
    b.holdCompletions = true;
    await b.writeReg(_Bridge.registerOutTimeout, 20);
    var before = b.reads.length;
    final read = b.memPort.read(0x10100, len: 3);
    final t = await _nextRead(b, before);
    await b.send(b.partialCompletion(t, _low + 0x100, _low + 0x110), user: 0);
    final r = await b.within(read, timeout: 3000);
    expect(r.errs, everyElement(isTrue));
    expect(await _status(b), _Bridge.statusTimeout);
    // The tag stays out of use while the rest of the read can still come.
    before = b.reads.length;
    final other = b.memPort.read(0x10200, len: 1);
    final to = await _nextRead(b, before);
    expect(to.tag, 29);
    await b.send(b.fullCompletion(to), user: 0);
    expect((await b.within(other)).anyErr, isFalse);
    await b.send(b.partialCompletion(t, _low + 0x110, _low + 0x120), user: 0);
    await b.cycles(20);
    before = b.reads.length;
    final next = b.memPort.read(0x10300, len: 1);
    final tn = await _nextRead(b, before);
    expect(tn.tag, 28);
    await b.send(b.fullCompletion(tn), user: 0);
    expect((await b.within(next)).anyErr, isFalse);
    expect(await b.readReg(_Bridge.registerCplDropped), 0);
    expect(await b.readReg(_Bridge.registerOutErrCount), 1);
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test('CPL_DROPPED and CPL_UNCLAIMED', () async {
    final b = await _open(const BridgeConfig());
    b.holdCompletions = true;
    expect(await b.readReg(_Bridge.registerCplDropped), 0);
    expect(b.dut.cplDropped.value.toInt(), 0);
    PcieTlp stray(int tag, {int byteCount = 4, int lowerAddress = 0}) =>
        PcieTlp.completion(
          completerId: 0,
          requesterId: hbCompleterId,
          tag: tag,
          byteCount: byteCount,
          lowerAddress: lowerAddress,
          data: List.filled(byteCount, 0x55),
        );
    // No read waits for tag 29.
    await b.send(stray(29), user: 0);
    await b.cycles(10);
    expect(await b.readReg(_Bridge.registerCplDropped), 1);
    // A tag outside the range of the bridge is not counted.
    await b.send(stray(5), user: 0);
    await b.cycles(10);
    expect(await b.readReg(_Bridge.registerCplDropped), 1);
    // A completion that does not fit the waiting read is dropped, and the
    // right one still ends the read.
    final before = b.reads.length;
    final read = b.memPort.read(0x10100, len: 1);
    final t = await _nextRead(b, before);
    await b.send(stray(t.tag, byteCount: 8, lowerAddress: 0), user: 0);
    await b.cycles(10);
    expect(await b.readReg(_Bridge.registerCplDropped), 2);
    expect(b.dut.cplDropped.value.toInt(), 2);
    await b.send(b.fullCompletion(t), user: 0);
    expect((await b.within(read)).anyErr, isFalse);
    expect(await b.readReg(_Bridge.registerCplDropped), 2);
    expect(await b.readReg(_Bridge.registerOutErrCount), 0);
    b.cplUnclaimed.inject(0xbeef);
    expect(await b.readReg(_Bridge.registerCplUnclaimed), 0xbeef);
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test(
    'a write response waits for the last beat to leave the TX port',
    () async {
      final b = await _open(const BridgeConfig(), gapChance: 0, readyChance: 1);
      b.sink.beatBudget = 0;
      await b.cycles(4);
      final lastBefore = b.txLastCycles.length;
      final respBefore = b.waistWrespCycles.length;
      final write = b.memPort.write(0x11000, [BigInt.from(0x1122334455667788)]);
      bool high(String n) {
        final v = b.top.output(n).value;
        return v.isValid && v.toBool();
      }

      await b.waitUntil(() => high('tx_valid'), what: 'the first TX beat');
      await b.cycles(10);
      // The TLP has 3 beats. Two leave, and the last one waits in the TX
      // register.
      b.sink.beatBudget = 2;
      await b.cycles(15);
      expect(high('tx_valid') && high('tx_last'), isTrue);
      expect(b.txLastCycles.length, lastBefore);
      await b.cycles(100);
      expect(b.waistWrespCycles.length, respBefore);
      b.sink.beatBudget = null;
      final w = await b.within(write);
      expect(w.err, isFalse);
      expect(b.txLastCycles.length, lastBefore + 1);
      expect(w.responseCycle, greaterThan(b.txLastCycles.last));
      expect(b.hostWord(_low + 0x1000), BigInt.from(0x1122334455667788));
      expect(b.host.violations, isEmpty);
      await b.finish();
    },
  );
}
