import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_completer_bench.dart';
import '../../util/pcie_completer_waist_bench.dart';
import '../../util/pcie_host_model.dart';

const _base = SlowCompleterBench.barBase;

PcieTlp _write(int address, List<int> data) =>
    PcieTlp.memWrite(address: address, data: data, requesterId: kRequesterId);

PcieTlp _read(int address, int dw, int tag) => PcieTlp.memRead(
  address: address,
  lengthDw: dw,
  requesterId: kRequesterId,
  tag: tag,
);

Future<void> _untilResponses(SlowCompleterBench bench, int count) async {
  for (var i = 0; i < 20000; i++) {
    if (bench.memory.responseCycles.length >= count) return;
    await bench.idle(5);
  }
  fail('only ${bench.memory.responseCycles.length} of $count responses');
}

/// Cycles to send [count] writes of 64 bytes and get every response.
Future<int> _writeTime(SlowCompleterBench bench, int count) async {
  final r = Random(5);
  final begin = bench.memory.cycle;
  for (var i = 0; i < count; i++) {
    await bench.send(_write(_base + i * 0x100, randomBytes(r, 64)));
  }
  await _untilResponses(bench, count);
  return bench.memory.responseCycles.last - begin;
}

/// Cycles to send [count] reads of 64 bytes and get every completion.
Future<int> _readTime(SlowCompleterBench bench, int count) async {
  final begin = bench.memory.cycle;
  for (var i = 0; i < count; i++) {
    await bench.send(_read(_base + i * 0x100, 16, i));
  }
  await bench.sink.waitFor(count);
  final taken = bench.memory.cycle - begin;
  for (var i = 0; i < count; i++) {
    final c = bench.sink.received[i];
    expect(c.status, PcieCplStatus.success);
    expect(c.tag, i, reason: 'completions in request order');
    expect(c.data, [
      for (var b = 0; b < 64; b++)
        bench.memory.byte(bench.fabric(_base + i * 0x100 + b)),
    ]);
  }
  return taken;
}

void main() {
  tearDown(() async => Simulator.reset());

  final times = <String, int>{};
  for (final depth in [1, null]) {
    final label = depth == null ? 'default' : 'depth1';
    test('writes and reads in flight, $label', () async {
      final bench = await SlowCompleterBench.create(
        latency: 150,
        outstandingWrites: depth,
        outstandingReads: depth,
      );
      await bench.start();
      times['w$label'] = await _writeTime(bench, 12);
      times['r$label'] = await _readTime(bench, 8);
      expect(bench.memory.maxWrites, depth ?? 8);
      expect(bench.memory.maxReads, depth ?? 4);
      expect(bench.writeErrors, 0);
      expect(bench.timeoutErrors, 0);
      await bench.finish();
    });
  }

  test('the pipelined build takes less time than depth 1', () {
    // ignore: avoid_print
    print('cycles $times');
    expect(times['wdefault']!, lessThan(times['wdepth1']! ~/ 3));
    expect(times['rdefault']!, lessThan(times['rdepth1']! ~/ 2));
  });

  test('a full write counter holds the next burst', () async {
    final bench = await SlowCompleterBench.create(
      latency: 300,
      outstandingWrites: 4,
    );
    await bench.start();
    final r = Random(6);
    final sending = () async {
      for (var i = 0; i < 10; i++) {
        await bench.send(_write(_base + i * 0x100, randomBytes(r, 32)));
      }
    }();
    await bench.idle(250);
    final writes = bench.memory.requests.where((q) => q.$1).length;
    expect(writes, 4);
    expect(bench.memory.maxWrites, 4);
    await sending;
    await _untilResponses(bench, 10);
    expect(bench.memory.requests.where((q) => q.$1).length, 10);
    expect(bench.memory.maxWrites, 4);
    expect(bench.writeErrors, 0);
    await bench.finish();
  });

  test('a read after a write to the same address sees the write', () async {
    final bench = await SlowCompleterBench.create(latency: 60);
    await bench.start();
    final data = [for (var i = 0; i < 64; i++) 0x80 + i];
    await bench.send(_write(_base + 0x40, data));
    await bench.send(_read(_base + 0x40, 16, 3));
    await bench.sink.waitFor(1);
    expect(bench.sink.received.single.data, data);
    // The read request goes out after the write response.
    final order = bench.memory.requests;
    expect(order.map((q) => q.$1), [true, false]);
    expect(
      bench.memory.requestCycles.last,
      greaterThan(bench.memory.responseCycles.first),
    );
    await bench.finish();
  });

  test(
    'one read that gets no data does not hold the reads behind it',
    () async {
      final bench = await SlowCompleterBench.create(
        latency: 20,
        timeoutCycles: 200,
      );
      bench.memory.silentReads.add(1);
      await bench.start();
      for (var i = 0; i < 4; i++) {
        await bench.send(_read(_base + i * 0x100, 16, 10 + i));
      }
      await bench.sink.waitFor(4);
      final got = bench.sink.received;
      expect([for (final c in got) c.tag], [10, 11, 12, 13]);
      expect(
        [for (final c in got) c.status],
        [
          PcieCplStatus.success,
          PcieCplStatus.abort,
          PcieCplStatus.success,
          PcieCplStatus.success,
        ],
      );
      expect(got[2].data, [
        for (var b = 0; b < 64; b++)
          completerFill(bench.fabric(_base + 0x200 + b)),
      ]);
      expect(bench.timeoutErrors, 1);
      expect(bench.wedged, 1);
      await bench.finish();
    },
  );

  for (final kind in HarborFabricKind.values) {
    test('writes then reads on ${kind.name}', () async {
      final bench = await SlowCompleterBench.create(
        kind: kind,
        dataWidth: 32,
        latency: 10,
      );
      await bench.start();
      final r = Random(7);
      final all = <List<int>>[];
      for (var i = 0; i < 6; i++) {
        all.add(randomBytes(r, 48));
        await bench.send(_write(_base + i * 0x80, all[i]));
      }
      for (var i = 0; i < 6; i++) {
        await bench.send(_read(_base + i * 0x80, 12, i));
      }
      await bench.sink.waitFor(6);
      for (var i = 0; i < 6; i++) {
        expect(bench.sink.received[i].tag, i);
        expect(bench.sink.received[i].data, all[i]);
      }
      expect(bench.writeErrors, 0);
      expect(bench.timeoutErrors, 0);
      await bench.finish();
    });
  }

  test('depth 1 on both sides has the old waist', () {
    final dut = HarborPcieMemoryCompleter(
      clk: Logic(),
      reset: Logic(),
      maxPayload: Logic(width: 3),
      rcb128: Logic(),
      completerId: Logic(width: 16),
      rx: HarborPcieStream(width: 64),
      tx: HarborPcieStream(width: 64),
      outstandingWrites: 1,
      outstandingReads: 1,
    );
    expect(dut.memoryConfig.outstanding, 1);
    expect(dut.memoryConfig.idWidth, 1);
    expect(
      () => HarborPcieMemoryCompleter(
        clk: Logic(),
        reset: Logic(),
        maxPayload: Logic(width: 3),
        rcb128: Logic(),
        completerId: Logic(width: 16),
        rx: HarborPcieStream(width: 64),
        tx: HarborPcieStream(width: 64),
        outstandingReads: 3,
      ),
      throwsArgumentError,
    );
  });

  test('a timeout in a read with many chunks ends the request', () async {
    final bench = await SlowCompleterBench.create(
      latency: 20,
      timeoutCycles: 200,
    );
    bench.memory.silentReads.add(1);
    await bench.start();
    await bench.send(_read(_base, 512, 5), timeoutCycles: 3000);
    await bench.idle(1500);
    final got = bench.sink.received;
    expect(got, hasLength(2));
    expect(got[0].status, PcieCplStatus.success);
    expect(got[0].lengthDw, 16);
    expect(got[0].byteCount, 2048);
    expect(got[1].status, PcieCplStatus.abort);
    expect(got[1].byteCount, 1984);
    expect(got[1].lowerAddress, 0x40);
    expect(bench.timeoutErrors, 1);
    // The memory still owes data, so new requests are answered at once.
    await bench.send(_read(_base + 0x800, 4, 6), timeoutCycles: 3000);
    await bench.idle(100);
    expect(got, hasLength(3));
    expect(got[2].status, PcieCplStatus.abort);
    expect(got[2].tag, 6);
    await bench.send(
      _write(_base + 0x900, List.filled(16, 1)),
      timeoutCycles: 3000,
    );
    await bench.idle(100);
    expect(bench.writeErrors, 1);
    await bench.finish();
  });

  test('a lost read is timed out while writes keep moving', () async {
    final bench = await SlowCompleterBench.create(
      latency: 10,
      timeoutCycles: 300,
    );
    bench.memory.silentReads.add(0);
    await bench.start();
    await bench.send(_read(_base, 16, 1));
    final readSent = bench.memory.cycle;
    final r = Random(9);
    var writing = true;
    final writes = () async {
      for (var i = 0; i < 60; i++) {
        await bench.send(_write(_base + 0x1000 + i * 0x40, randomBytes(r, 64)));
      }
      writing = false;
    }();
    var seen = 0;
    for (var i = 0; i < 2500 && bench.sink.received.isEmpty; i++) {
      await bench.idle(1);
      seen = bench.memory.cycle - readSent;
    }
    expect(bench.sink.received, hasLength(1));
    expect(bench.sink.received.single.status, PcieCplStatus.abort);
    expect(seen, lessThan(300 + 150));
    expect(writing, isTrue, reason: 'the writes were still moving');
    await writes;
    await bench.finish();
  });

  test(
    'reads on a memory that interleaves IDs stay in request order',
    () async {
      final bench = await SlowCompleterBench.create(latency: 60);
      bench.memory.reorder = true;
      await bench.start();
      await _readTime(bench, 8);
      final base = bench.sink.received.length;
      await bench.send(_read(_base + 0x2000, 512, 7));
      final want = [
        for (var b = 0; b < 2048; b++)
          completerFill(bench.fabric(_base + 0x2000 + b)),
      ];
      final got = <int>[];
      var index = base;
      while (got.length < 2048) {
        await bench.sink.waitFor(index + 1);
        final c = bench.sink.received[index++];
        expect(c.tag, 7);
        expect(c.status, PcieCplStatus.success);
        got.addAll(c.data);
      }
      expect(got, want);
      expect(bench.memory.maxReads, 4);
      await bench.finish();
    },
  );

  test('error responses count once each, also behind newer writes', () async {
    final bench = await SlowCompleterBench.create(latency: 100);
    bench.memory.errorWrites.addAll([1, 3]);
    await bench.start();
    final r = Random(12);
    for (var i = 0; i < 6; i++) {
      await bench.send(_write(_base + i * 0x100, randomBytes(r, 32)));
    }
    await _untilResponses(bench, 6);
    await bench.idle(20);
    expect(bench.writeErrors, 2);
    expect(bench.memory.maxWrites, greaterThan(2));
    await bench.finish();
  });

  test('a read error ends its request and not the next one', () async {
    final bench = await SlowCompleterBench.create(latency: 30);
    bench.memory.reorder = true;
    // Request 1 is the second chunk of the first read.
    bench.memory.errorReads.add(1);
    await bench.start();
    await bench.send(_read(_base, 512, 5));
    await bench.send(_read(_base + 0x1000, 16, 6));
    await bench.sink.waitFor(3);
    await bench.idle(500);
    final got = bench.sink.received;
    expect([for (final c in got) c.tag], [5, 5, 6]);
    expect(got[0].status, PcieCplStatus.success);
    expect(got[1].status, PcieCplStatus.abort);
    expect(got[1].byteCount, 1984);
    expect(got[2].status, PcieCplStatus.success);
    expect(got[2].data, [
      for (var b = 0; b < 64; b++)
        completerFill(bench.fabric(_base + 0x1000 + b)),
    ]);
    await bench.finish();
  });

  test('lost write responses and a lost read are timed out together', () async {
    final bench = await SlowCompleterBench.create(
      latency: 20,
      timeoutCycles: 200,
    );
    bench.memory.silentWrites.addAll([0, 1, 2]);
    await bench.start();
    final r = Random(13);
    for (var i = 0; i < 3; i++) {
      await bench.send(_write(_base + i * 0x100, randomBytes(r, 32)));
    }
    await bench.send(_read(_base + 0x800, 16, 1), timeoutCycles: 3000);
    await bench.idle(900);
    expect(bench.writeErrors, 1);
    expect(bench.timeoutErrors, 1);
    expect(bench.wedged, 1);
    expect(bench.sink.received.single.status, PcieCplStatus.abort);
    // The late responses of the three writes are drained, then it is idle.
    bench.memory.silentWrites.clear();
    await bench.idle(300);
    expect(bench.wedged, 0);
    final data = randomBytes(r, 32);
    await bench.send(_write(_base + 0x400, data));
    await bench.send(_read(_base + 0x400, 8, 2));
    await bench.sink.waitFor(2);
    expect(bench.sink.received.last.status, PcieCplStatus.success);
    expect(bench.sink.received.last.data, data);
    expect(bench.writeErrors, 1);
    await bench.finish();
  });

  test('the full counter counts stall cycles', () async {
    final bench = await SlowCompleterBench.create(
      latency: 200,
      outstandingWrites: 2,
    );
    await bench.start();
    final r = Random(14);
    for (var i = 0; i < 5; i++) {
      await bench.send(_write(_base + i * 0x100, randomBytes(r, 32)));
    }
    await _untilResponses(bench, 5);
    expect(bench.top.output('write_full_stalls').value.toInt(), greaterThan(0));
    await bench.finish();
  });

  test('a Wishbone completer defaults to one access in flight', () {
    final dut = HarborPcieMemoryCompleter(
      clk: Logic(),
      reset: Logic(),
      maxPayload: Logic(width: 3),
      rcb128: Logic(),
      completerId: Logic(width: 16),
      rx: HarborPcieStream(width: 64),
      tx: HarborPcieStream(width: 64),
      fabricKind: HarborFabricKind.wishbone,
    );
    expect(dut.outstandingWrites, 1);
    expect(dut.outstandingReads, 1);
    expect(dut.memoryConfig.outstanding, 1);
  });
}
