import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_host_bridge_bench.dart';
import '../../util/pcie_host_bridge_cases.dart';
import '../../util/pcie_host_model.dart';

typedef _Bridge = HarborPcieHostBridge;

void main() {
  tearDown(() async => Simulator.reset());

  test('BAR4 ID, VERSION, CAPS and size registers', () async {
    final b = await BridgeBench.create(const BridgeConfig());
    await b.start();
    expect(await b.readReg(_Bridge.registerId), _Bridge.identifier);
    expect(await b.readReg(_Bridge.registerVersion), 2);
    expect(
      await b.readReg(_Bridge.registerCaps),
      4 | 8 << 16 | 1 << 20 | 1 << 21 | 1 << 22,
    );
    expect(b.dut.caps, 4 | 8 << 16 | 1 << 20 | 1 << 21 | 1 << 22);
    expect(await b.readReg(_Bridge.registerInbBaseLow), 0x80000000);
    expect(await b.readReg(_Bridge.registerInbBaseHigh), 0);
    expect(await b.readReg(_Bridge.registerInbSizeLow), 1 << 30);
    expect(await b.readReg(_Bridge.registerInbSizeHigh), 0);
    expect(await b.readReg(_Bridge.registerMemSize), 1 << 20);
    expect(await b.readReg(_Bridge.registerPrefSizeLow), 1 << 20);
    expect(await b.readReg(_Bridge.registerPrefSizeHigh), 0);
    expect(await b.readReg(_Bridge.registerCplDropped), 0);
    expect(await b.readReg(_Bridge.registerOutStatus), 0);
    expect(await b.readReg(_Bridge.registerOutErrCount), 0);
    expect(await b.readReg(_Bridge.registerOutTimeout), 50000);
    expect(await b.readReg(_Bridge.registerCplUnclaimed), 0x1234);
    for (var o = 0x040; o <= 0x068; o += 4) {
      expect(
        await b.readReg(o),
        o == _Bridge.registerMboxTimeout ? _Bridge.mboxTimeoutReset : 0,
        reason: 'mailbox 0x${o.toRadixString(16)}',
      );
    }
    expect(await b.readReg(0x800), 0);
    expect(await b.readReg(0xffc), 0);
    expect(b.dut.completionTags, (first: 28, count: 4));
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test('BAR4 sub-window registers keep their bits', () async {
    final b = await BridgeBench.create(const BridgeConfig());
    await b.start();
    const base = _Bridge.registerSubWindow + 3 * _Bridge.subWindowStride;
    for (final o in [
      _Bridge.subOffsetLow,
      _Bridge.subOffsetHigh,
      _Bridge.subSizeLow,
      _Bridge.subSizeHigh,
      _Bridge.subHostLow,
      _Bridge.subHostHigh,
      _Bridge.subMode,
    ]) {
      await b.writeReg(base + o, 0xffffffff);
    }
    // The offset space of 2 MiB has 21 bits, and a size can be 2^21.
    expect(await b.readReg(base + _Bridge.subOffsetLow), 0x001ff000);
    expect(await b.readReg(base + _Bridge.subOffsetHigh), 0);
    expect(await b.readReg(base + _Bridge.subSizeLow), 0x003ff000);
    expect(await b.readReg(base + _Bridge.subSizeHigh), 0);
    expect(await b.readReg(base + _Bridge.subHostLow), 0xfffff000);
    expect(await b.readReg(base + _Bridge.subHostHigh), 0xffffffff);
    expect(await b.readReg(base + _Bridge.subMode), 0x80000001);
    // Byte enables select the bytes that change.
    await b.writeReg(base + _Bridge.subHostHigh, 0x12345678, firstBe: 0x2);
    expect(await b.readReg(base + _Bridge.subHostHigh), 0xffff56ff);
    await b.writeReg(_Bridge.registerOutTimeout, 0xabcdef12, firstBe: 0x1);
    expect(await b.readReg(_Bridge.registerOutTimeout), 50000 & ~0xff | 0x12);
    // A 2 DW read gets both DWs, and a longer read gets CA.
    final c = await b.readRaw(base + _Bridge.subHostLow, 2);
    expect(c.status, PcieCplStatus.success);
    expect(c.lengthDw, 2);
    expect(c.byteCount, 8);
    expect(c.lowerAddress, (hbBar4 + base + _Bridge.subHostLow) & 0x7f);
    expect(c.data.sublist(0, 4), [0x00, 0xf0, 0xff, 0xff]);
    expect(c.data.sublist(4, 8), [0xff, 0x56, 0xff, 0xff]);
    final ca = await b.readRaw(base, 3);
    expect(ca.status, PcieCplStatus.abort);
    expect(ca.kind, PcieTlpKind.cpl);
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  defineConfigTests(const BridgeConfig());

  defineSplitTests(HarborFabricKind.axi4);

  test(
    'four tags in flight, completions out of order, data in order',
    () async {
      final b = await openBridge(const BridgeConfig());
      b.holdCompletions = true;
      final reads = [
        for (var k = 0; k < 5; k++)
          b.memPort.read(0x10100 + 0x40 * k, len: 3, id: k),
      ];
      await b.waitUntil(() => b.reads.length == 4, what: 'four reads');
      await b.cycles(100);
      // The fifth read waits for a free tag.
      expect(b.reads.length, 4);
      expect(b.reads.map((t) => t.tag), [28, 29, 30, 31]);
      final requests = [...b.reads];
      for (final t in requests.reversed) {
        await b.send(b.fullCompletion(t), user: 0);
      }
      await b.waitUntil(() => b.reads.length == 5, what: 'the fifth read');
      expect(b.reads.last.tag, 28);
      await b.send(b.fullCompletion(b.reads.last), user: 0);
      final done = <FabricRead>[];
      for (final r in reads) {
        done.add(await b.within(r));
      }
      for (var k = 0; k < 5; k++) {
        checkBridgeRead(b, done[k], hbLow + 0x100 + 0x40 * k);
      }
      for (var k = 1; k < 5; k++) {
        expect(done[k].cycles.first, greaterThan(done[k - 1].cycles.last));
      }
      expect(b.host.violations, isEmpty);
      await b.finish();
    },
  );

  test('byte enables of narrow and partial beats', () async {
    final b = await openBridge(const BridgeConfig());
    // One beat with bytes 2 to 5: a 2 DW write on a QW.
    final before = b.writes.length;
    final old = b.hostWord(hbLow + 0x500);
    final d = BigInt.parse('a1a2a3a4a5a6a7a8', radix: 16);
    final w = await b.within(b.memPort.write(0x10500, [d], strb: [0x3c]));
    expect(w.err, isFalse);
    final t = b.writes.sublist(before).single;
    expect(
      (t.address, t.lengthDw, t.firstBe, t.lastBe),
      (hbLow + 0x500, 2, 0xc, 0x3),
    );
    final mask = BigInt.parse('0000ffffffff0000', radix: 16);
    expect(b.hostWord(hbLow + 0x500), (old & ~mask) | (d & mask));

    // A hole in a burst: each DW with enables gets its own write.
    final from = b.writes.length;
    final old2 = b.hostWord(hbLow + 0x608);
    final d2 = bridgePattern(9, 4, 8);
    final w2 = await b.within(
      b.memPort.write(0x10600, d2, strb: [0xff, 0x0f, 0xff, 0xff]),
    );
    expect(w2.err, isFalse);
    final parts = b.writes.sublist(from);
    expect(parts.length, 7);
    expect(parts.every((p) => p.lengthDw == 1 && p.firstBe == 0xf), isTrue);
    expect(b.hostWord(hbLow + 0x600), d2[0]);
    final lowDw = BigInt.from(0xffffffff);
    expect(b.hostWord(hbLow + 0x608), (old2 & ~lowDw) | (d2[1] & lowDw));
    expect(b.hostWord(hbLow + 0x610), d2[2]);
    expect(b.hostWord(hbLow + 0x618), d2[3]);

    // A 4 byte beat at byte 4 and a 1 byte read at byte 3.
    final from3 = b.writes.length;
    final w3 = await b.within(
      b.memPort.write(0x10704, [d], strb: [0xf0], size: 2),
    );
    expect(w3.err, isFalse);
    final t3 = b.writes.sublist(from3).single;
    expect((t3.address, t3.lengthDw, t3.firstBe), (hbLow + 0x704, 1, 0xf));
    final fromR = b.reads.length;
    final r = await b.within(b.memPort.read(0x10803, size: 0));
    expect(r.anyErr, isFalse);
    final tr = b.reads.sublist(fromR).single;
    expect((tr.address, tr.lengthDw, tr.firstBe), (hbLow + 0x800, 1, 0x8));
    expect(
      (r.data.single >> 24) & BigInt.from(0xff),
      BigInt.from(b.host.memory.read(hbLow + 0x803, 1).single),
    );
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test('a WRAP read and write follow the wrap order', () async {
    final b = await openBridge(const BridgeConfig());
    final from = b.reads.length;
    final r = await b.within(b.memPort.read(0x10910, len: 3, burst: 2));
    expect(r.anyErr, isFalse);
    for (var k = 0; k < 4; k++) {
      expect(r.data[k], b.hostWord(hbLow + 0x900 + ((0x10 + 8 * k) & 0x1f)));
    }
    expect(b.reads.sublist(from).map((t) => (t.address, t.lengthDw)), [
      (hbLow + 0x910, 4),
      (hbLow + 0x900, 4),
    ]);
    final d = bridgePattern(12, 4, 8);
    final w = await b.within(b.memPort.write(0x10a18, d, burst: 2));
    expect(w.err, isFalse);
    for (var k = 0; k < 4; k++) {
      expect(b.hostWord(hbLow + 0xa00 + ((0x18 + 8 * k) & 0x1f)), d[k]);
    }
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test('latency from a fabric read to the memory read and back', () async {
    final b = await BridgeBench.create(
      const BridgeConfig(),
      gapChance: 0,
      readyChance: 1,
    );
    await b.start();
    await b.setWindow(0, offset: 0x10000, size: 0x10000, host: hbLow);
    b.seedHost(hbLow, 0x10000);
    b.holdCompletions = true;
    final read = b.memPort.read(0x10040);
    await b.waitUntil(() => b.reads.isNotEmpty, what: 'the memory read');
    final firstBeat = b.txFirstCycles.last;
    await b.cycles(5);
    await b.send(b.fullCompletion(b.reads.single), user: 0);
    final cplLast = b.rxLastCycles.last;
    final r = await b.within(read);
    checkBridgeRead(b, r, hbLow + 0x40);
    // Cycles between handshakes on the bridge ports: the MEM waist request,
    // the first TX beat, the last RX beat and the first waist read beat.
    final out = firstBeat - b.waistReqCycles.last;
    final back = b.waistRdataCycles.last - cplLast;
    expect(out, 7);
    expect(back, 4);
    // With the AXI4 master and slave adapters in the path.
    expect(firstBeat - r.requestCycle, 9);
    expect(r.cycles.first - cplLast, 6);
    await b.finish();
  });
}
