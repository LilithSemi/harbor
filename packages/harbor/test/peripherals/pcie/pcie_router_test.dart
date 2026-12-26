import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_host_model.dart';

const _completerId = 0x0300;

/// A router with a driver and a sink on every port.
class _Bench {
  final Logic clk;
  final Logic reset;
  final HarborPcieStream upRx;
  final HarborPcieStream upTx;
  final HarborPcieRouter router;
  final PcieStreamDriver upDriver;
  final PcieStreamSink upSink;
  final Map<String, PcieStreamSink> clientSinks;
  final Map<String, PcieStreamDriver> clientDrivers;

  _Bench._(
    this.clk,
    this.reset,
    this.upRx,
    this.upTx,
    this.router,
    this.upDriver,
    this.upSink,
    this.clientSinks,
    this.clientDrivers,
  );

  static Future<_Bench> create({
    required int width,
    required List<(String, int, bool)> clients,
    Map<String, ({int first, int count})> completionTags = const {},
    double gapChance = 0.3,
    double readyChance = 0.6,
    int seed = 1,
  }) async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset');
    final completerId = Logic(name: 'completer_id', width: 16);
    final upRx = HarborPcieStream(width: width, name: 'up_rx');
    final upTx = HarborPcieStream(width: width, name: 'up_tx');
    final descriptors = [
      for (final (name, mask, takes) in clients)
        HarborPcieRouterClient(
          name: name,
          barMask: mask,
          takesCompletions: takes,
          completionTags: completionTags[name],
          rx: HarborPcieStream(width: width, name: '${name}_rx'),
          tx: HarborPcieStream(width: width, name: '${name}_tx'),
        ),
    ];
    final router = HarborPcieRouter(
      clk: clk,
      reset: reset,
      width: width,
      completerId: completerId,
      upstreamRx: upRx,
      upstreamTx: upTx,
      clients: descriptors,
    );
    await router.build();
    completerId.inject(_completerId);
    final upDriver = PcieStreamDriver(
      clk: clk,
      stream: upRx,
      seed: seed,
      gapChance: gapChance,
    );
    final upSink = PcieStreamSink(
      clk: clk,
      stream: upTx,
      seed: seed + 1,
      readyChance: readyChance,
    );
    final sinks = <String, PcieStreamSink>{};
    final drivers = <String, PcieStreamDriver>{};
    var next = seed + 10;
    for (final c in descriptors) {
      sinks[c.name] = PcieStreamSink(
        clk: clk,
        stream: c.rx,
        seed: next++,
        readyChance: readyChance,
      );
      drivers[c.name] = PcieStreamDriver(
        clk: clk,
        stream: c.tx,
        seed: next++,
        gapChance: gapChance,
      );
    }
    reset.inject(1);
    return _Bench._(
      clk,
      reset,
      upRx,
      upTx,
      router,
      upDriver,
      upSink,
      sinks,
      drivers,
    );
  }

  Future<void> start({bool startUpSink = true}) async {
    Simulator.setMaxSimTime(20000000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    for (var i = 0; i < 3; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    await clk.nextPosedge;
    if (startUpSink) upSink.start();
    for (final s in clientSinks.values) {
      s.start();
    }
  }

  Future<void> idle(int cycles) async {
    for (var i = 0; i < cycles; i++) {
      await clk.nextPosedge;
    }
  }

  Future<void> finish() async {
    upSink.stop();
    for (final s in clientSinks.values) {
      s.stop();
    }
    await clk.nextPosedge;
    await Simulator.endSimulation();
  }
}

/// A TLP with arbitrary wire DWs, used for types the host model lacks.
class _RawTlp extends PcieTlp {
  final List<int> raw;

  _RawTlp(this.raw, {required int payloadDw})
    : super(
        kind: PcieTlpKind.memWrite32,
        lengthDw: payloadDw,
        data: Uint8List(payloadDw * 4),
      );

  @override
  List<int> wireDwords() => raw;
}

const _bar0 = HarborPcieStream.userBar0;
const _bar2 = HarborPcieStream.userBar2;
const _rom = HarborPcieStream.userRom;

const _splitTags = {
  'dma': (first: 0, count: 32),
  'host': (first: 32, count: 4),
};

const _allClients = [
  ('dma', _bar0, true),
  ('mem', _bar2, false),
  ('rom', _rom, false),
];

Uint8List _bytes(Random random, int count) =>
    Uint8List.fromList([for (var i = 0; i < count; i++) random.nextInt(256)]);

List<List<int>> _dwords(Iterable<PcieTlp> tlps) => [
  for (final t in tlps) t.wireDwords(),
];

void main() {
  tearDown(() async => Simulator.reset());

  for (final width in [64, 128]) {
    group('W$width router', () {
      test('routes by BAR and completion type', () async {
        final bench = await _Bench.create(width: width, clients: _allClients);
        await bench.start();
        final random = Random(5);
        final toDma = <PcieTlp>[];
        final toMem = <PcieTlp>[];
        final toRom = <PcieTlp>[];

        Future<void> send(PcieTlp tlp, int user, List<PcieTlp> into) async {
          into.add(tlp);
          await bench.upDriver.send(tlp, user: user);
        }

        await send(
          PcieTlp.memWrite(address: 0x40, data: _bytes(random, 4)),
          _bar0,
          toDma,
        );
        await send(
          PcieTlp.memRead(address: 0x1000, lengthDw: 8, tag: 3),
          _bar2,
          toMem,
        );
        await send(
          PcieTlp.memWrite(address: 0x2000, data: _bytes(random, 40), tag: 4),
          _bar2,
          toMem,
        );
        await send(
          PcieTlp.memRead(address: 0x10, lengthDw: 1, tag: 5),
          _rom,
          toRom,
        );
        await send(
          PcieTlp.completion(
            completerId: 0x0100,
            requesterId: _completerId,
            tag: 6,
            byteCount: 16,
            data: _bytes(random, 16),
          ),
          0,
          toDma,
        );
        await send(
          PcieTlp.completion(
            completerId: 0x0100,
            requesterId: _completerId,
            tag: 7,
            status: PcieCplStatus.abort,
          ),
          _bar2,
          toDma,
        );
        await send(
          PcieTlp.memWrite(address: 0x80, data: _bytes(random, 64), tag: 8),
          _bar0,
          toDma,
        );
        await bench.clientSinks['dma']!.waitFor(toDma.length);
        await bench.clientSinks['mem']!.waitFor(toMem.length);
        await bench.clientSinks['rom']!.waitFor(toRom.length);
        await bench.idle(50);
        final dma = bench.clientSinks['dma']!;
        final mem = bench.clientSinks['mem']!;
        final rom = bench.clientSinks['rom']!;
        expect(_dwords(dma.received), _dwords(toDma));
        expect(_dwords(mem.received), _dwords(toMem));
        expect(_dwords(rom.received), _dwords(toRom));
        expect(mem.receivedUsers, everyElement(_bar2));
        expect(rom.receivedUsers, everyElement(_rom));
        expect(bench.upSink.received, isEmpty);
        await bench.finish();
      });

      test('routes a BAR4 hit to the BAR4 client', () async {
        expect(HarborPcieStream.userBar4, 1 << 6);
        final bench = await _Bench.create(
          width: width,
          clients: [
            _allClients[0],
            _allClients[1],
            ('regs', HarborPcieStream.userBar4, false),
          ],
        );
        await bench.start();
        final random = Random(9);
        final toRegs = <PcieTlp>[
          PcieTlp.memRead(address: 0x40, lengthDw: 2, tag: 1),
          PcieTlp.memWrite(address: 0x44, data: _bytes(random, 8), tag: 2),
        ];
        final toMem = <PcieTlp>[
          PcieTlp.memRead(address: 0x1000, lengthDw: 1, tag: 3),
        ];
        for (final t in toRegs) {
          await bench.upDriver.send(t, user: HarborPcieStream.userBar4);
        }
        for (final t in toMem) {
          await bench.upDriver.send(t, user: _bar2);
        }
        await bench.clientSinks['regs']!.waitFor(toRegs.length);
        await bench.clientSinks['mem']!.waitFor(toMem.length);
        await bench.idle(50);
        expect(_dwords(bench.clientSinks['regs']!.received), _dwords(toRegs));
        expect(_dwords(bench.clientSinks['mem']!.received), _dwords(toMem));
        expect(bench.clientSinks['dma']!.received, isEmpty);
        expect(
          bench.clientSinks['regs']!.receivedUsers,
          everyElement(HarborPcieStream.userBar4),
        );
        expect(bench.upSink.received, isEmpty);
        await bench.finish();
      });

      test('answers an unclaimed read with an Unsupported Request', () async {
        final bench = await _Bench.create(
          width: width,
          clients: [_allClients[0], _allClients[1]],
        );
        await bench.start();
        final requests = [
          PcieTlp.memRead(
            address: 0x100,
            lengthDw: 1,
            requesterId: 0x0208,
            tag: 0x2a,
          ),
          PcieTlp.memRead(
            address: 0x1_0000_0000,
            lengthDw: 64,
            requesterId: 0x1234,
            tag: 0xf1,
          ),
        ];
        for (final request in requests) {
          await bench.upDriver.send(request, user: _rom);
        }
        await bench.upSink.waitFor(requests.length);
        await bench.idle(20);
        expect(bench.upSink.received, hasLength(requests.length));
        for (var i = 0; i < requests.length; i++) {
          final cpl = bench.upSink.received[i];
          expect(cpl.kind, PcieTlpKind.cpl);
          expect(cpl.status, PcieCplStatus.unsupported);
          expect(cpl.byteCount, 4);
          expect(cpl.lowerAddress, 0);
          expect(cpl.lengthDw, 0);
          expect(cpl.completerId, _completerId);
          expect(cpl.requesterId, requests[i].requesterId);
          expect(cpl.tag, requests[i].tag);
        }
        expect(bench.clientSinks['dma']!.received, isEmpty);
        expect(bench.clientSinks['mem']!.received, isEmpty);
        await bench.finish();
      });

      test('holds the TX source while a beat waits for ready', () async {
        final bench = await _Bench.create(
          width: width,
          clients: _allClients,
          gapChance: 0,
        );
        await bench.start(startUpSink: false);
        final random = Random(11);
        final slow = PcieTlp.memWrite(address: 0x40, data: _bytes(random, 48));
        final fast = PcieTlp.memWrite(address: 0x80, data: _bytes(random, 48));
        unawaited(bench.clientDrivers['rom']!.send(slow));
        await bench.idle(5);
        final tx = bench.upTx;
        String snapshot() =>
            '${tx.valid.value} ${tx.data.value} ${tx.keep.value} '
            '${tx.last.value} ${tx.user.value}';
        await bench.clk.nextNegedge;
        expect(tx.valid.value.toBool(), isTrue);
        final before = snapshot();
        // A higher priority client starts while ready is low.
        unawaited(bench.clientDrivers['dma']!.send(fast));
        for (var i = 0; i < 12; i++) {
          await bench.clk.nextNegedge;
          expect(snapshot(), before, reason: 'cycle $i');
        }
        bench.upSink.start();
        await bench.upSink.waitFor(2);
        expect(_dwords(bench.upSink.received), _dwords([slow, fast]));
        await bench.finish();
      });

      for (final (label, header, payload) in [
        ('IO write', 0x42000001, 1),
        ('atomic with 4 DW', 0x4e000004, 4),
      ]) {
        test('drains a $label that no client claims', () async {
          final bench = await _Bench.create(
            width: width,
            clients: [_allClients[0], _allClients[1]],
          );
          await bench.start();
          final headers = <int>[];
          var running = true;
          unawaited(() async {
            var atStart = true;
            while (running) {
              await bench.clk.nextNegedge;
              final tx = bench.upTx;
              if (tx.valid.value.toBool() && tx.ready.value.toBool()) {
                if (atStart)
                  headers.add(
                    (tx.data.value.toBigInt() & BigInt.from(0xffffffff))
                        .toInt(),
                  );
                atStart = tx.last.value.toBool();
              }
            }
          }());
          const tcAttr = (5 << 20) | (3 << 12);
          final unclaimed = _RawTlp([
            header | tcAttr,
            0x0abc2a0f,
            0x00001000,
            for (var i = 0; i < payload; i++) 0xdead0000 + i,
          ], payloadDw: payload);
          final next = PcieTlp.memWrite(
            address: 0x20,
            data: [1, 2, 3, 4],
            tag: 9,
          );
          await bench.upDriver.send(unclaimed, user: _rom);
          await bench.upDriver.send(next, user: _bar0);
          await bench.upSink.waitFor(1);
          await bench.clientSinks['dma']!.waitFor(1);
          await bench.idle(30);
          expect(bench.upSink.received, hasLength(1));
          final cpl = bench.upSink.received.single;
          expect(cpl.kind, PcieTlpKind.cpl);
          expect(cpl.status, PcieCplStatus.unsupported);
          expect(cpl.byteCount, 4);
          expect(cpl.completerId, _completerId);
          expect(cpl.requesterId, 0x0abc);
          expect(cpl.tag, 0x2a);
          expect(headers, [0x0a000000 | tcAttr]);
          expect(_dwords(bench.clientSinks['dma']!.received), _dwords([next]));
          expect(bench.clientSinks['mem']!.received, isEmpty);
          running = false;
          await bench.finish();
        });
      }

      test('drops unclaimed posted packets and stray completions', () async {
        final bench = await _Bench.create(
          width: width,
          clients: [_allClients[1], _allClients[2]],
        );
        await bench.start();
        final random = Random(6);
        await bench.upDriver.send(
          PcieTlp.memWrite(address: 0x40, data: _bytes(random, 36)),
          user: _bar0,
        );
        await bench.upDriver.send(
          PcieTlp.completion(
            completerId: 1,
            requesterId: _completerId,
            tag: 1,
            byteCount: 8,
            data: _bytes(random, 8),
          ),
          user: 0,
        );
        final kept = PcieTlp.memWrite(address: 0x80, data: _bytes(random, 12));
        await bench.upDriver.send(kept, user: _bar2);
        await bench.clientSinks['mem']!.waitFor(1);
        await bench.idle(50);
        expect(_dwords(bench.clientSinks['mem']!.received), [
          kept.wireDwords(),
        ]);
        expect(bench.clientSinks['rom']!.received, isEmpty);
        expect(bench.upSink.received, isEmpty);
        expect(bench.router.cplUnclaimed.value.toInt(), 1);
        await bench.finish();
      });

      PcieTlp cpl(Random random, int tag, int bytes) => PcieTlp.completion(
        completerId: 0x0100,
        requesterId: _completerId,
        tag: tag,
        byteCount: bytes == 0 ? 4 : bytes,
        data: bytes == 0 ? const [] : _bytes(random, bytes),
        status: bytes == 0 ? PcieCplStatus.unsupported : PcieCplStatus.success,
      );

      for (final seed in [1, 2]) {
        test('routes completions by tag range, seed $seed', () async {
          final bench = await _Bench.create(
            width: width,
            clients: [
              _allClients[0],
              ('host', HarborPcieStream.userBar4, true),
              _allClients[1],
            ],
            completionTags: _splitTags,
            seed: seed * 10,
          );
          await bench.start();
          final random = Random(seed);
          final toDma = <PcieTlp>[];
          final toHost = <PcieTlp>[];
          final toMem = <PcieTlp>[];
          for (var i = 0; i < 24; i++) {
            final PcieTlp tlp;
            final int user;
            final List<PcieTlp> into;
            switch (random.nextInt(4)) {
              case 0:
                tlp = cpl(random, random.nextInt(32), 4 * random.nextInt(20));
                user = 0;
                into = toDma;
              case 1:
                tlp = cpl(
                  random,
                  32 + random.nextInt(4),
                  4 * random.nextInt(20),
                );
                user = 0;
                into = toHost;
              case 2:
                tlp = PcieTlp.memWrite(
                  address: i * 0x40,
                  data: _bytes(random, 4 * (1 + random.nextInt(12))),
                  tag: i,
                );
                user = _bar2;
                into = toMem;
              default:
                tlp = PcieTlp.memWrite(
                  address: i * 0x40,
                  data: _bytes(random, 8),
                );
                user = _bar0;
                into = toDma;
            }
            into.add(tlp);
            await bench.upDriver.send(tlp, user: user);
          }
          await bench.clientSinks['dma']!.waitFor(toDma.length);
          await bench.clientSinks['host']!.waitFor(toHost.length);
          await bench.clientSinks['mem']!.waitFor(toMem.length);
          await bench.idle(50);
          expect(_dwords(bench.clientSinks['dma']!.received), _dwords(toDma));
          expect(_dwords(bench.clientSinks['host']!.received), _dwords(toHost));
          expect(_dwords(bench.clientSinks['mem']!.received), _dwords(toMem));
          expect(bench.upSink.received, isEmpty);
          expect(bench.router.cplUnclaimed.value.toInt(), 0);
          await bench.finish();
        });
      }

      test('drops and counts a completion outside every range', () async {
        final bench = await _Bench.create(
          width: width,
          clients: [
            _allClients[0],
            ('host', HarborPcieStream.userBar4, true),
            _allClients[1],
          ],
          completionTags: _splitTags,
        );
        await bench.start();
        final random = Random(12);
        final host = cpl(random, 33, 12);
        final write = PcieTlp.memWrite(
          address: 0x80,
          data: _bytes(random, 12),
          tag: 2,
        );
        await bench.upDriver.send(cpl(random, 0x80, 40), user: 0);
        await bench.upDriver.send(host, user: 0);
        await bench.upDriver.send(cpl(random, 0xff, 0), user: 0);
        await bench.upDriver.send(cpl(random, 36, 64), user: 0);
        await bench.upDriver.send(write, user: _bar2);
        await bench.clientSinks['host']!.waitFor(1);
        await bench.clientSinks['mem']!.waitFor(1);
        await bench.idle(50);
        expect(_dwords(bench.clientSinks['host']!.received), _dwords([host]));
        expect(_dwords(bench.clientSinks['mem']!.received), _dwords([write]));
        expect(bench.clientSinks['dma']!.received, isEmpty);
        expect(bench.upSink.received, isEmpty);
        expect(bench.router.cplUnclaimed.value.toInt(), 3);
        await bench.finish();
      });

      for (final pending in [false, true]) {
        test('a completion after an unclaimed read gives no extra UR, '
            '${pending ? 'UR still pending' : 'UR sent'}', () async {
          final bench = await _Bench.create(
            width: width,
            clients: [
              _allClients[0],
              ('host', HarborPcieStream.userBar4, true),
            ],
            completionTags: _splitTags,
            gapChance: 0,
          );
          await bench.start(startUpSink: !pending);
          final random = Random(14);
          final read = PcieTlp.memRead(
            address: 0x100,
            lengthDw: 1,
            requesterId: 0x0208,
            tag: 0x2a,
          );
          final toHost = cpl(random, 33, 16);
          await bench.upDriver.send(read, user: _rom);
          await bench.upDriver.send(toHost, user: 0);
          await bench.clientSinks['host']!.waitFor(1);
          if (pending) bench.upSink.start();
          await bench.upSink.waitFor(1);
          await bench.idle(50);
          expect(bench.upSink.received, hasLength(1));
          final ur = bench.upSink.received.single;
          expect(ur.status, PcieCplStatus.unsupported);
          expect(ur.requesterId, 0x0208);
          expect(ur.tag, 0x2a);
          expect(
            _dwords(bench.clientSinks['host']!.received),
            _dwords([toHost]),
          );
          expect(bench.clientSinks['dma']!.received, isEmpty);
          await bench.finish();
        });
      }

      test(
        'mixes unclaimed reads and ranged completions with no gaps',
        () async {
          final bench = await _Bench.create(
            width: width,
            clients: [
              _allClients[0],
              ('host', HarborPcieStream.userBar4, true),
            ],
            completionTags: _splitTags,
            gapChance: 0,
            readyChance: 0.5,
            seed: 77,
          );
          await bench.start();
          final random = Random(15);
          final toDma = <PcieTlp>[];
          final toHost = <PcieTlp>[];
          final urRequests = <PcieTlp>[];
          for (var i = 0; i < 30; i++) {
            switch (random.nextInt(3)) {
              case 0:
                final t = cpl(
                  random,
                  random.nextInt(32),
                  4 * random.nextInt(9),
                );
                toDma.add(t);
                await bench.upDriver.send(t, user: 0);
              case 1:
                final t = cpl(
                  random,
                  32 + random.nextInt(4),
                  4 * random.nextInt(9),
                );
                toHost.add(t);
                await bench.upDriver.send(t, user: 0);
              default:
                final t = PcieTlp.memRead(
                  address: i * 0x40,
                  lengthDw: 1,
                  requesterId: 0x0400 + i,
                  tag: i,
                );
                urRequests.add(t);
                await bench.upDriver.send(t, user: _rom);
            }
          }
          await bench.clientSinks['dma']!.waitFor(toDma.length);
          await bench.clientSinks['host']!.waitFor(toHost.length);
          await bench.upSink.waitFor(urRequests.length);
          await bench.idle(50);
          expect(_dwords(bench.clientSinks['dma']!.received), _dwords(toDma));
          expect(_dwords(bench.clientSinks['host']!.received), _dwords(toHost));
          final up = bench.upSink.received;
          expect(up.map((t) => (t.requesterId, t.tag)).toList(), [
            for (final r in urRequests) (r.requesterId, r.tag),
          ]);
          expect(
            up.map((t) => t.status),
            everyElement(PcieCplStatus.unsupported),
          );
          await bench.finish();
        },
      );

      test('sends a tag outside every range to the default client', () async {
        final bench = await _Bench.create(
          width: width,
          clients: [_allClients[0], ('host', HarborPcieStream.userBar4, true)],
          completionTags: {'host': _splitTags['host']!},
        );
        await bench.start();
        final random = Random(13);
        final toDma = [cpl(random, 0, 8), cpl(random, 0x80, 64)];
        final toHost = [cpl(random, 32, 0), cpl(random, 35, 20)];
        for (final t in [toDma[0], toHost[0], toDma[1], toHost[1]]) {
          await bench.upDriver.send(t, user: 0);
        }
        await bench.clientSinks['dma']!.waitFor(toDma.length);
        await bench.clientSinks['host']!.waitFor(toHost.length);
        await bench.idle(50);
        expect(_dwords(bench.clientSinks['dma']!.received), _dwords(toDma));
        expect(_dwords(bench.clientSinks['host']!.received), _dwords(toHost));
        expect(bench.router.cplUnclaimed.value.toInt(), 0);
        await bench.finish();
      });

      test('keeps packets whole with three clients sending at once', () async {
        final bench = await _Bench.create(
          width: width,
          clients: _allClients,
          gapChance: 0,
          readyChance: 1,
        );
        await bench.start();
        final random = Random(7);
        final sent = {
          for (final (name, _, _) in _allClients)
            name: [
              for (var i = 0; i < 6; i++)
                PcieTlp.memWrite(
                  address: 0x1000 + i * 0x100,
                  data: _bytes(random, 64 + 16 * i),
                  tag: i,
                  requesterId: 0x1000 + _clientIndex(name),
                ),
            ],
        };
        await Future.wait([
          for (final entry in sent.entries)
            () async {
              for (final tlp in entry.value) {
                await bench.clientDrivers[entry.key]!.send(tlp);
              }
            }(),
        ]);
        final total = sent.values.fold<int>(0, (a, b) => a + b.length);
        await bench.upSink.waitFor(total);
        await bench.idle(20);
        expect(bench.upSink.received, hasLength(total));
        for (final entry in sent.entries) {
          final got = bench.upSink.received.where(
            (t) => t.requesterId == 0x1000 + _clientIndex(entry.key),
          );
          expect(_dwords(got), _dwords(entry.value), reason: entry.key);
        }
        await bench.finish();
      });

      for (final seed in [1, 2, 3]) {
        test(
          'runs mixed traffic under random backpressure, seed $seed',
          () async {
            final bench = await _Bench.create(
              width: width,
              clients: [_allClients[0], _allClients[1]],
              seed: seed * 100,
              gapChance: 0.4,
              readyChance: 0.4,
            );
            await bench.start();
            final random = Random(seed);
            final toDma = <PcieTlp>[];
            final toMem = <PcieTlp>[];
            final urRequests = <PcieTlp>[];
            final upstream = (() async {
              for (var i = 0; i < 30; i++) {
                final pick = random.nextInt(5);
                final PcieTlp tlp;
                final int user;
                switch (pick) {
                  case 0:
                    tlp = PcieTlp.memWrite(
                      address: i * 0x40,
                      data: _bytes(random, 4 * (1 + random.nextInt(20))),
                      tag: i,
                    );
                    user = _bar0;
                    toDma.add(tlp);
                  case 1:
                    tlp = PcieTlp.memRead(
                      address: i * 0x40,
                      lengthDw: 1 + random.nextInt(16),
                      tag: i,
                    );
                    user = _bar2;
                    toMem.add(tlp);
                  case 2:
                    tlp = PcieTlp.completion(
                      completerId: 5,
                      requesterId: _completerId,
                      tag: i,
                      byteCount: 8,
                      data: _bytes(random, 8),
                    );
                    user = 0;
                    toDma.add(tlp);
                  case 3:
                    tlp = PcieTlp.memRead(
                      address: i * 0x40,
                      lengthDw: 1 + random.nextInt(4),
                      requesterId: 0x0400 + i,
                      tag: i,
                    );
                    user = _rom;
                    urRequests.add(tlp);
                  default:
                    tlp = PcieTlp.memWrite(
                      address: i * 0x40,
                      data: _bytes(random, 8),
                      tag: i,
                    );
                    user = _rom;
                }
                await bench.upDriver.send(tlp, user: user);
              }
            })();
            final fromClients = <String, List<PcieTlp>>{'dma': [], 'mem': []};
            final clientsDone = Future.wait([
              for (final name in fromClients.keys)
                () async {
                  for (var i = 0; i < 12; i++) {
                    final tlp = i.isEven
                        ? PcieTlp.memWrite(
                            address: 0x8000 + i * 0x40,
                            data: _bytes(random, 4 * (1 + random.nextInt(24))),
                            tag: i,
                            requesterId: 0x1000 + _clientIndex(name),
                          )
                        : PcieTlp.completion(
                            completerId: _completerId,
                            requesterId: 0x1000 + _clientIndex(name),
                            tag: i,
                            byteCount: 4,
                            data: _bytes(random, 4),
                          );
                    fromClients[name]!.add(tlp);
                    await bench.clientDrivers[name]!.send(tlp);
                  }
                }(),
            ]);
            await Future.wait([upstream, clientsDone]);
            final expectedUp = 24 + urRequests.length;
            await bench.upSink.waitFor(expectedUp);
            await bench.clientSinks['dma']!.waitFor(toDma.length);
            await bench.clientSinks['mem']!.waitFor(toMem.length);
            await bench.idle(100);

            expect(
              _dwords(bench.clientSinks['dma']!.received),
              _dwords(toDma),
              reason: 'seed $seed',
            );
            expect(
              _dwords(bench.clientSinks['mem']!.received),
              _dwords(toMem),
              reason: 'seed $seed',
            );
            final up = bench.upSink.received;
            expect(up, hasLength(expectedUp), reason: 'seed $seed');
            final urs = up.where((t) => t.status != PcieCplStatus.success);
            expect(urs.map((t) => t.tag).toList(), [
              for (final r in urRequests) r.tag,
            ]);
            for (final name in fromClients.keys) {
              final got = up.where(
                (t) => t.requesterId == 0x1000 + _clientIndex(name),
              );
              expect(
                _dwords(got),
                _dwords(fromClients[name]!),
                reason: '$name seed $seed',
              );
            }
            await bench.finish();
          },
        );
      }
    });
  }

  group('constructor checks', () {
    HarborPcieRouter build(
      List<(String, int, bool)> clients, {
      Map<String, ({int first, int count})> tags = const {},
    }) {
      final streams = [
        for (final (name, mask, takes) in clients)
          HarborPcieRouterClient(
            name: name,
            barMask: mask,
            takesCompletions: takes,
            completionTags: tags[name],
            rx: HarborPcieStream(width: 64, name: '${name}_rx'),
            tx: HarborPcieStream(width: 64, name: '${name}_tx'),
          ),
      ];
      return HarborPcieRouter(
        clk: Logic(),
        reset: Logic(),
        width: 64,
        completerId: Logic(width: 16),
        upstreamRx: HarborPcieStream(width: 64, name: 'u_rx'),
        upstreamTx: HarborPcieStream(width: 64, name: 'u_tx'),
        clients: streams,
      );
    }

    test('rejects overlapping masks', () {
      expect(
        () => build([('a', _bar0 | _bar2, false), ('b', _bar2, false)]),
        throwsArgumentError,
      );
    });

    test('rejects two completion takers', () {
      expect(
        () => build([('a', _bar0, true), ('b', _bar2, true)]),
        throwsArgumentError,
      );
    });

    test('rejects two completion takers without a tag range', () {
      expect(
        () => build(
          [('a', _bar0, true), ('b', _bar2, true), ('c', _rom, true)],
          tags: {'a': (first: 0, count: 32)},
        ),
        throwsArgumentError,
      );
    });

    test('rejects overlapping tag ranges', () {
      expect(
        () => build(
          [('a', _bar0, true), ('b', _bar2, true)],
          tags: {'a': (first: 0, count: 32), 'b': (first: 31, count: 4)},
        ),
        throwsArgumentError,
      );
    });

    test(
      'rejects a tag range outside the tag space or without completions',
      () {
        for (final range in [
          (first: 250, count: 7),
          (first: -1, count: 2),
          (first: 0, count: 0),
        ]) {
          expect(
            () => build([('a', _bar0, true)], tags: {'a': range}),
            throwsArgumentError,
            reason: '$range',
          );
        }
        expect(
          () => build([('a', _bar0, false)], tags: {'a': (first: 0, count: 4)}),
          throwsArgumentError,
        );
      },
    );

    test('accepts split ranges and one default client', () {
      final router = build(
        _allClients.map((c) => (c.$1, c.$2, true)).toList(),
        tags: {'dma': (first: 0, count: 32), 'mem': (first: 224, count: 32)},
      );
      expect(router.definitionName, contains('dma_4ct0_32'));
      expect(router.definitionName, contains('mem_10ct224_32'));
      expect(router.definitionName, contains('rom_100c'));
    });

    test('rejects a mask outside the BAR bits', () {
      expect(() => build([('a', 1, false)]), throwsArgumentError);
    });

    test('names the definition by width and clients', () {
      final router = build(_allClients);
      expect(router.definitionName, contains('W64'));
      expect(router.definitionName, contains('dma_4c'));
      expect(router.definitionName, contains('rom_100n'));
    });
  });
}

int _clientIndex(String name) => _allClients.indexWhere((c) => c.$1 == name);
