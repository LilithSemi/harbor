import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_msi_order_bench.dart';

const _limit = Timeout(Duration(minutes: 3));
const _target = 0x24000000;

Future<void> _enableMailbox(MsiOrderBench b) async {
  await b.bar4Write(HarborPcieHostBridge.registerMboxRingLow, 0x50000000);
  await b.bar4Write(HarborPcieHostBridge.registerMboxRingSize, 8);
  await b.cycles(20);
}

void _expectForward(MsiOrderBench b, int index, int address, int data) {
  final w = b.forward.writes[index];
  expect(w.write, isTrue);
  expect(w.address, address);
  expect(w.data, data);
  expect(w.sel, 0xf);
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final kind in [HarborFabricKind.axi4, HarborFabricKind.wishbone]) {
    group(kind.name, () {
      test('a forward waits for the BAR2 write response', () async {
        final b = await MsiOrderBench.create(kind: kind);
        await b.start();
        expect(b.accepted, b.retired);
        b.memory.holdResponses = true;
        await b.bar2Write(0x100, 0x11223344);
        unawaited(b.bar4Forward(_target + 0x10, 5));
        for (var i = 0; i < 200; i++) {
          await b.clk.nextPosedge;
          expect(b.forward.writes, isEmpty, reason: 'cycle $i');
        }
        expect(b.accepted - b.retired, 1);
        expect(await b.status.read(HarborPcieHostBridge.statusHost), 0);
        b.memory.holdResponses = false;
        await b.cycles(30);
        expect(b.forward.writes, hasLength(1));
        _expectForward(b, 0, _target + 0x10, 5);
        expect(b.responseCycles, hasLength(1));
        expect(b.forward.writes.single.cycle, greaterThan(b.responseCycles[0]));
        expect(b.accepted, b.retired);
        await b.finish();
      }, timeout: _limit);

      test('a mailbox write after a held BAR2 write takes effect', () async {
        final b = await MsiOrderBench.create(kind: kind);
        await b.start();
        await _enableMailbox(b);
        expect(b.mboxEnabled, isFalse);
        b.memory.holdResponses = true;
        await b.bar2Write(0x100, 0x55667788);
        await b.bar4Write(HarborPcieHostBridge.registerMboxCtrl, 1);
        await b.cycles(8);
        expect(b.mboxEnabled, isTrue);
        expect(b.responseCycles, isEmpty);
        b.memory.holdResponses = false;
        await b.cycles(30);
        expect(b.responseCycles, hasLength(1));
        await b.finish();
      }, timeout: _limit);

      test('the response waits for a later BAR4 write', () async {
        final b = await MsiOrderBench.create(kind: kind);
        await b.start();
        await _enableMailbox(b);
        final seen = b.bridgeLastCycles.length;
        b.memory.holdResponses = true;
        unawaited(() async {
          await b.bar2Write(0x100, 0x01020304);
          await b.bar4Forward(_target, 6);
          await b.bar4Write(HarborPcieHostBridge.registerMboxCtrl, 1);
        }());
        var cycle = 0;
        while (b.bridgeLastCycles.length < seen + 4) {
          await b.clk.nextPosedge;
          expect(++cycle, lessThan(400), reason: 'the bridge stalled');
        }
        await b.cycles(8);
        expect(b.forward.writes, isEmpty);
        expect(b.mboxEnabled, isTrue);
        b.memory.holdResponses = false;
        await b.cycles(40);
        expect(b.forward.writes, hasLength(1));
        _expectForward(b, 0, _target, 6);
        expect(b.responseCycles, hasLength(1));
        expect(b.forward.writes.single.cycle, greaterThan(b.responseCycles[0]));
        await b.finish();
      }, timeout: _limit);

      test('two forwards around a held BAR2 write go out in order', () async {
        final b = await MsiOrderBench.create(kind: kind);
        await b.start();
        await b.bar4Forward(_target + 0xc, 3);
        await b.cycles(20);
        expect(b.forward.writes, hasLength(1));
        b.memory.holdResponses = true;
        await b.bar2Write(0x100, 0x0a0b0c0d);
        await b.bar4Forward(_target + 0x20, 6);
        await b.cycles(100);
        expect(b.forward.writes, hasLength(1));
        expect(await b.status.read(HarborPcieHostBridge.statusDroppedFull), 0);
        b.memory.holdResponses = false;
        await b.cycles(30);
        expect(b.forward.writes, hasLength(2));
        _expectForward(b, 0, _target + 0xc, 3);
        _expectForward(b, 1, _target + 0x20, 6);
        expect(b.forward.writes[1].cycle, greaterThan(b.responseCycles.single));
        expect(b.forward.writes[0].cycle, lessThan(b.responseCycles.single));
        await b.finish();
      }, timeout: _limit);

      test('continuous BAR2 writes do not starve a forward', () async {
        final b = await MsiOrderBench.create(kind: kind);
        await b.start();
        const count = 8;
        final base = b.bridgeLastCycles.length;
        for (var i = 0; i < count; i++) {
          await b.bar2Write(0x100 + 4 * i, 0x01010101 * (i + 1));
          await b.bar2Write(0x200 + 4 * i, 0x02020202 * (i + 1));
          await b.bar4Forward(_target + 4 * i, i);
        }
        await b.cycles(150);
        expect(b.forward.writes, hasLength(count));
        final lastBeats = b.bridgeLastCycles.sublist(base);
        for (var i = 0; i < count; i++) {
          _expectForward(b, i, _target + 4 * i, i);
          expect(
            b.forward.writes[i].cycle - lastBeats[3 * i + 2],
            lessThan(40),
            reason: 'forward $i',
          );
        }
        expect(b.responseCycles, hasLength(2 * count));
        expect(b.accepted, b.retired);
        await b.finish();
      }, timeout: _limit);
    });
  }

  test('a forward waits for the last burst of a write over 4 KiB', () async {
    final b = await MsiOrderBench.create();
    await b.start();
    b.memory.holdAfter = 1;
    await b.bar2WriteBytes(0xfe0, 64);
    unawaited(b.bar4Forward(_target + 0x40, 4));
    for (var i = 0; i < 200; i++) {
      await b.clk.nextPosedge;
      expect(b.forward.writes, isEmpty, reason: 'cycle $i');
    }
    expect(b.responseCycles, hasLength(1));
    expect(b.accepted - b.retired, 1);
    b.memory.holdAfter = null;
    await b.cycles(30);
    expect(b.forward.writes, hasLength(1));
    expect(b.responseCycles, hasLength(2));
    expect(b.forward.writes.single.cycle, greaterThan(b.responseCycles.last));
    await b.finish();
  }, timeout: _limit);

  test('an idle completer adds no wait to a forward', () async {
    final b = await MsiOrderBench.create();
    await b.start();
    await b.bar4Forward(_target + 8, 2);
    await b.cycles(30);
    expect(b.forward.writes, hasLength(1));
    // Cycles from the last RX beat of the MSI_DATA write to the fabric write.
    // The head decision flop adds 1 cycle.
    expect(b.forward.writes.single.cycle - b.bridgeLastCycles.last, 5);
    await b.finish();
  }, timeout: _limit);

  test('a Wishbone completer holds the forward behind three writes', () async {
    final b = await MsiOrderBench.create(kind: HarborFabricKind.wishbone);
    await b.start();
    b.memory.holdResponses = true;
    unawaited(() async {
      for (var i = 0; i < 3; i++) {
        await b.bar2Write(0x100 + 4 * i, 0x11111111 * (i + 1));
      }
      await b.bar4Forward(_target, 7);
    }());
    for (var i = 0; i < 200; i++) {
      await b.clk.nextPosedge;
      expect(b.forward.writes, isEmpty, reason: 'cycle $i');
    }
    expect(b.accepted - b.retired, 2);
    b.memory.holdResponses = false;
    await b.cycles(200);
    expect(b.forward.writes, hasLength(1));
    expect(b.responseCycles, hasLength(3));
    expect(b.forward.writes.single.cycle, greaterThan(b.responseCycles.last));
    await b.finish();
  }, timeout: _limit);
}
