import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import 'pcie_host_bridge_bench.dart';
import 'pcie_host_model.dart';

const hbLow = 0x40000000;
const hbHigh = 0x123400000;

Future<BridgeBench> openBridge(BridgeConfig config, {int seed = 1}) async {
  final b = await BridgeBench.create(config, seed: seed);
  await b.start();
  await b.setWindow(0, offset: 0x10000, size: 0x10000, host: hbLow);
  await b.setWindow(1, offset: 0x40000, size: 0x40000, host: hbHigh);
  b.seedHost(hbLow, 0x10000);
  b.seedHost(hbHigh, 0x40000);
  return b;
}

/// Checks full-width read beats against host memory.
void checkBridgeRead(BridgeBench b, FabricRead r, int host) {
  final bytes = b.dut.dataWidth ~/ 8;
  expect(r.anyErr, isFalse, reason: 'read at 0x${host.toRadixString(16)}');
  for (var i = 0; i < r.data.length; i++) {
    expect(
      r.data[i],
      b.hostWord(host + i * bytes),
      reason: 'beat $i of the read at 0x${host.toRadixString(16)}',
    );
  }
}

List<BigInt> bridgePattern(int seed, int beats, int bytes) {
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

/// Direct access tests for one bridge configuration.
void defineConfigTests(BridgeConfig config) {
  group('$config', () {
    test('direct read and write at 32-bit and 64-bit hosts', () async {
      final b = await openBridge(config);
      final bytes = config.dataWidth ~/ 8;
      final r32 = await b.within(b.memPort.read(0x10040, id: 1));
      checkBridgeRead(b, r32, hbLow + 0x40);
      expect(b.reads.last.kind, PcieTlpKind.memRead32);
      expect(b.reads.last.address, hbLow + 0x40);
      expect(b.reads.last.tag, 28);
      final r64 = await b.within(b.memPort.read(0x40080, id: 2));
      checkBridgeRead(b, r64, hbHigh + 0x80);
      expect(b.reads.last.kind, PcieTlpKind.memRead64);
      expect(b.reads.last.address, hbHigh + 0x80);

      final d = bridgePattern(3, 1, bytes);
      final w32 = await b.within(b.memPort.write(0x10200, d, id: 1));
      expect(w32.err, isFalse);
      expect(b.writes.last.kind, PcieTlpKind.memWrite32);
      expect(b.hostWord(hbLow + 0x200), d.first);
      final w64 = await b.within(b.memPort.write(0x40300, d, id: 3));
      expect(w64.err, isFalse);
      expect(b.writes.last.kind, PcieTlpKind.memWrite64);
      expect(b.writes.last.address, hbHigh + 0x300);
      expect(b.hostWord(hbHigh + 0x300), d.first);
      expect(b.host.violations, isEmpty);
      await b.finish();
    });

    test('random bursts on both windows', () async {
      final b = await openBridge(config, seed: 7);
      await b.setWindow(
        2,
        offset: (1 << 20) + 0x8000,
        size: 0x8000,
        host: hbHigh + 0x100000,
      );
      b.seedHost(hbHigh + 0x100000, 0x8000);
      final rng = Random(11);
      final bytes = config.dataWidth ~/ 8;
      for (var i = 0; i < 24; i++) {
        b.maxReadRequest.inject(rng.nextInt(3));
        b.maxPayload.inject(rng.nextInt(3));
        final pref = b.prefPort != null && rng.nextBool();
        final base = pref ? 0x8000 : (rng.nextBool() ? 0x10000 : 0x40000);
        final host = pref
            ? hbHigh + 0x100000
            : (base == 0x10000 ? hbLow : hbHigh);
        final beats = 1 + rng.nextInt(16);
        final start = (rng.nextInt(0x1000 ~/ bytes - beats)) * bytes;
        final off = base + (rng.nextInt(4) * 0x1000) + start;
        final port = b.port(pref);
        if (rng.nextBool()) {
          final r = await b.within(port.read(off, len: beats - 1, id: i & 3));
          checkBridgeRead(b, r, host + off - base);
        } else {
          final d = bridgePattern(i, beats, bytes);
          final w = await b.within(port.write(off, d, id: i & 3));
          expect(w.err, isFalse);
          for (var k = 0; k < beats; k++) {
            expect(b.hostWord(host + off - base + k * bytes), d[k]);
          }
        }
      }
      expect(b.host.violations, isEmpty);
      await b.finish();
    });
  });
}

/// Burst split tests for one fabric kind.
void defineSplitTests(HarborFabricKind kind) {
  test('${kind.name}: read bursts split at the max read request', () async {
    final b = await openBridge(BridgeConfig(kind: kind));
    b.maxReadRequest.inject(0);
    final before = b.reads.length;
    // 512 bytes from a 4 KiB page start: 4 reads of 128 bytes on AXI4.
    final r = await b.within(b.memPort.read(0x13000, len: 63));
    checkBridgeRead(b, r, hbLow + 0x3000);
    final split = b.reads.sublist(before);
    for (final t in split) {
      expect(t.lengthDw, lessThanOrEqualTo(32));
      expect(t.address ~/ 128, (t.address + t.lengthDw * 4 - 1) ~/ 128);
    }
    if (kind == HarborFabricKind.axi4) {
      expect(split.map((t) => t.address), [
        for (var k = 0; k < 4; k++) hbLow + 0x3000 + 128 * k,
      ]);
      expect(split.map((t) => t.tag), [28, 29, 30, 31]);
    }
    // 256 bytes that start 16 bytes before a 128 byte block and end at a
    // 4 KiB boundary on the host.
    final from = b.reads.length;
    final r2 = await b.within(b.memPort.read(0x13f00, len: 31));
    checkBridgeRead(b, r2, hbLow + 0x3f00);
    if (kind == HarborFabricKind.axi4) {
      expect(b.reads.sublist(from).map((t) => (t.address, t.lengthDw)), [
        (hbLow + 0x3f00, 32),
        (hbLow + 0x3f80, 32),
      ]);
      final from3 = b.reads.length;
      final r3 = await b.within(b.memPort.read(0x130f0, len: 33));
      checkBridgeRead(b, r3, hbLow + 0x30f0);
      expect(b.reads.sublist(from3).map((t) => (t.address, t.lengthDw)), [
        (hbLow + 0x30f0, 4),
        (hbLow + 0x3100, 32),
        (hbLow + 0x3180, 32),
      ]);
    }
    // The build limit of 512 caps a 4096 byte max read request.
    b.maxReadRequest.inject(5);
    final from4 = b.reads.length;
    final r4 = await b.within(b.memPort.read(0x14000, len: 127));
    checkBridgeRead(b, r4, hbLow + 0x4000);
    for (final t in b.reads.sublist(from4)) {
      expect(t.lengthDw, lessThanOrEqualTo(128));
    }
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test('${kind.name}: write bursts split at the max payload', () async {
    final b = await openBridge(BridgeConfig(kind: kind));
    // Code 0 is 128 bytes. Code 1 is 256 bytes, and code 2 is capped at
    // the 256 bytes of the build.
    for (final code in [0, 1, 2]) {
      b.maxPayload.inject(code);
      final block = code == 0 ? 128 : 256;
      final before = b.writes.length;
      final d = bridgePattern(5 + code, 64, 8);
      final w = await b.within(b.memPort.write(0x12000, d));
      expect(w.err, isFalse, reason: 'code $code');
      final split = b.writes.sublist(before);
      for (final t in split) {
        expect(t.lengthDw, lessThanOrEqualTo(block ~/ 4));
        expect(t.address ~/ block, (t.address + t.lengthDw * 4 - 1) ~/ block);
      }
      if (kind == HarborFabricKind.axi4) {
        expect(split.map((t) => t.address), [
          for (var k = 0; k < 512 ~/ block; k++) hbLow + 0x2000 + block * k,
        ]);
      }
      for (var k = 0; k < 64; k++) {
        expect(b.hostWord(hbLow + 0x2000 + 8 * k), d[k]);
      }
      // A burst that ends at a 4 KiB boundary, from inside a block.
      final from = b.writes.length;
      final d2 = bridgePattern(6, 20, 8);
      final w2 = await b.within(b.memPort.write(0x12f60, d2));
      expect(w2.err, isFalse, reason: 'code $code');
      if (kind == HarborFabricKind.axi4) {
        expect(
          b.writes.sublist(from).map((t) => (t.address, t.lengthDw)),
          code == 0
              ? [(hbLow + 0x2f60, 8), (hbLow + 0x2f80, 32)]
              : [(hbLow + 0x2f60, 40)],
        );
      }
      for (var k = 0; k < 20; k++) {
        expect(b.hostWord(hbLow + 0x2f60 + 8 * k), d2[k]);
      }
    }
    expect(b.host.violations, isEmpty);
    await b.finish();
  });
}
