import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../port/memory_harness.dart';
import '../port/port_harness.dart';

const _okay = 0;
const _exOkay = 1;

const _cfg = HarborMemoryWaistConfig(
  addressWidth: 16,
  dataWidth: 32,
  idWidth: 4,
  outstanding: 4,
);

// The checker alone, with every input from the top. Slots for IDs 0 and 1,
// 64 byte granules.
class _CheckerTop extends Module {
  final Map<String, Logic> drive = {};
  late final HarborAxi4ExclusiveChecker checker;

  _CheckerTop({int deviceBits = 16, int depth = 4})
    : super(name: 'top', definitionName: 'ExclCheckerTop') {
    Logic inp(String n, [int w = 1]) =>
        addInput(n, drive[n] = Logic(width: w), width: w);
    final clk = addInput('clk', SimpleClockGenerator(10).clk);
    checker = HarborAxi4ExclusiveChecker(
      clk,
      inp('reset'),
      config: const HarborAxi4Exclusive([(0, 2)]),
      deviceBits: deviceBits,
      depth: depth,
      take: inp('take'),
      write: inp('write'),
      id: inp('id', 2),
      addr: inp('addr', 16),
      len: inp('len', 8),
      size: inp('size', 3),
      burst: inp('burst', 2),
      lock: inp('lock'),
      illegal: inp('illegal'),
      drop: inp('drop'),
      wExOkay: inp('w_exokay'),
      rExOkay: inp('r_exokay'),
      done: inp('done'),
    );
  }

  // Runs [steps], one map per cycle on top of an idle cycle. Reset is high
  // in the first 2 cycles.
  Future<void> run(Map<int, Map<String, int>> steps, int cycles) async {
    await build();
    for (var i = 0; i < cycles; i++) {
      Simulator.registerAction(10 * i, () {
        final v = {
          'reset': i < 2 ? 1 : 0,
          for (final n in drive.keys)
            if (n != 'reset') n: 0,
          ...?steps[i],
        };
        v.forEach((n, x) => drive[n]!.put(x));
      });
    }
    Simulator.setMaxSimTime(10 * cycles);
    await Simulator.run();
  }
}

Iterable<HarborAxi4ExclusiveChecker> _checkers(Module m) sync* {
  for (final s in m.subModules) {
    if (s is HarborAxi4ExclusiveChecker) yield s;
    yield* _checkers(s);
  }
}

String _sv(Module m) => SystemVerilogService(m, register: false).allContents;

Matcher _fails(String name, int cycle) => throwsA(
  isA<FormalViolation>()
      .having((v) => v.name, 'name', name)
      .having((v) => v.cycle, 'cycle', cycle),
);

void main() {
  tearDown(endAndReset);

  group('HarborAxi4ExclusiveChecker', () {
    const word = {'addr': 0x140, 'size': 2, 'burst': 1};
    final read = {...word, 'take': 1, 'lock': 1, 'id': 1, 'r_exokay': 1};
    final write = {...word, 'take': 1, 'write': 1, 'id': 2};
    final scWrite = {...write, 'lock': 1, 'id': 1, 'w_exokay': 1};

    test('EXOKAY on a held reservation passes', () async {
      final t = _CheckerTop();
      await t.run({
        3: read,
        5: scWrite,
        6: {'done': 1},
        7: read,
        9: scWrite,
      }, 12);
      expect(t.checker.coverHits, {'exokay': 2});
    });

    test('EXOKAY with no reservation throws', () async {
      final t = _CheckerTop();
      await expectLater(t.run({4: scWrite}, 8), _fails('exokay_reserved', 4));
    });

    test('EXOKAY after a write to the granule throws', () async {
      final t = _CheckerTop();
      await expectLater(
        t.run({3: read, 4: write, 6: scWrite}, 9),
        _fails('exokay_reserved', 6),
      );
    });

    test('a dropped write does not clear', () async {
      final t = _CheckerTop();
      await t.run({
        3: read,
        4: {...write, 'drop': 1},
        5: {...write, 'illegal': 1},
        6: scWrite,
      }, 9);
    });

    test('EXOKAY for another ID or granule throws', () async {
      for (final bad in [
        {...scWrite, 'id': 0},
        {...scWrite, 'addr': 0x180},
      ]) {
        final t = _CheckerTop();
        await expectLater(
          t.run({3: read, 5: bad}, 8),
          throwsA(isA<FormalViolation>().having((v) => v.cycle, 'c', 5)),
        );
        await endAndReset();
      }
    });

    test('a burst that ends in the granule clears it', () async {
      // Two words from 0x13c end in the granule at 0x140. Two words from
      // 0x138 end before it.
      final t = _CheckerTop();
      await t.run({
        3: read,
        4: {...write, 'addr': 0x138, 'len': 1},
        6: scWrite,
      }, 9);
      await endAndReset();
      final t2 = _CheckerTop();
      await expectLater(
        t2.run({
          3: read,
          4: {...write, 'addr': 0x13c, 'len': 1},
          6: scWrite,
        }, 9),
        _fails('exokay_reserved', 6),
      );
    });

    test('a wrap burst clears only its wrap block', () async {
      // Sixteen words from 0x17c wrap in 0x140 to 0x17f.
      final wrap = {...write, 'addr': 0x17c, 'len': 15, 'burst': 2};
      final t = _CheckerTop();
      await t.run({
        3: {...read, 'addr': 0x180},
        4: wrap,
        6: {...scWrite, 'addr': 0x180},
      }, 9);
      await endAndReset();
      final t2 = _CheckerTop();
      await expectLater(
        t2.run({3: read, 4: wrap, 6: scWrite}, 9),
        _fails('exokay_reserved', 6),
      );
    });

    test('a write to an alias of the granule clears it', () async {
      // With 10 device bits, 0x540 is an alias of 0x140.
      final t = _CheckerTop(deviceBits: 10);
      await expectLater(
        t.run({
          3: read,
          4: {...write, 'addr': 0x540},
          6: scWrite,
        }, 9),
        _fails('exokay_reserved', 6),
      );
    });

    test('a write in flight keeps a new reservation clear', () async {
      final t = _CheckerTop();
      await expectLater(
        t.run({
          3: write,
          4: read,
          5: {'done': 1},
          7: scWrite,
        }, 10),
        _fails('exokay_reserved', 7),
      );
      await endAndReset();
      final t2 = _CheckerTop();
      await t2.run({
        3: write,
        4: {'done': 1},
        5: read,
        7: scWrite,
      }, 10);
    });

    test('EXOKAY on a broken exclusive access throws', () async {
      final t = _CheckerTop();
      await expectLater(
        t.run({
          3: {...read, 'addr': 0x142},
        }, 6),
        _fails('rexokay_legal', 3),
      );
      await endAndReset();
      final t2 = _CheckerTop();
      await expectLater(
        t2.run({
          3: read,
          5: {...scWrite, 'len': 2},
        }, 8),
        _fails('exokay_legal', 5),
      );
      await endAndReset();
      final t3 = _CheckerTop();
      await expectLater(
        t3.run({
          3: read,
          5: {...scWrite, 'drop': 1},
        }, 8),
        _fails('exokay_written', 5),
      );
    });

    test('a read with no EXOKAY sets no reservation', () async {
      final t = _CheckerTop();
      await expectLater(
        t.run({
          3: {...read, 'r_exokay': 0},
          5: scWrite,
        }, 8),
        _fails('exokay_reserved', 5),
      );
    });

    test(
      'a device smaller than a granule builds and every write clears',
      () async {
        final t = _CheckerTop(deviceBits: 5);
        await expectLater(
          t.run({
            3: read,
            4: {...write, 'addr': 0x1000},
            6: scWrite,
          }, 9),
          _fails('exokay_reserved', 6),
        );
      },
    );

    test('more writes in flight than depth is a capacity error', () async {
      final t = _CheckerTop(depth: 2);
      await expectLater(
        t.run({3: write, 4: write, 5: write}, 8),
        throwsA(isA<FormalCapacityExceeded>()),
      );
    });
  });

  group('exclusive monitor with checkers', () {
    setUp(() => HarborFormal.enabled = true);
    tearDown(() => HarborFormal.enabled = false);

    const q = 0x80;
    Burst word(int id, {int addr = q, int len = 0, int? data}) => Burst(
      id: id,
      write: data != null,
      addr: addr,
      len: len,
      size: 2,
      burst: 1,
      data: data == null ? const [] : List.filled(len + 1, data),
      strb: data == null ? const [] : List.filled(len + 1, 0xf),
    );

    Future<(Sim, AxiManager, WaistMemory, HarborAxi4ExclusiveChecker)>
    shell() async {
      final shell = MemSlaveShell(
        _cfg,
        exclusive: const HarborAxi4Exclusive([(0, 4)]),
      );
      final s = Sim(shell);
      await s.start();
      final rng = Random(5);
      final mem = WaistMemory(
        s,
        'mem',
        rng,
        outstanding: 4,
        busBytes: 4,
        errors: [],
        stall: 0,
      );
      final a = AxiManager(
        s,
        'bus',
        rng,
        awIdle: 0,
        wIdle: 0,
        arIdle: 0,
        stall: 0,
        lockPorts: true,
      );
      return (s, a, mem, _checkers(shell).single);
    }

    test('a store-conditional after a conflicting write gets OKAY', () async {
      final (s, a, mem, checker) = await shell();
      mem.mem.write(q, 0x10, 0xf);

      // ID 1 reserves, ID 2 writes the granule, so the store of ID 1
      // fails. Then ID 1 reserves again and its store passes.
      a.read(word(1), lock: true);
      await waitUntil(s, () => a.rBeats.length == 1);
      a.write(word(2, data: 0x20));
      await waitUntil(s, () => a.bResp.length == 1);
      a.write(word(1, data: 0x11), lock: true);
      await waitUntil(s, () => a.bResp.length == 2);
      a.read(word(1), lock: true);
      await waitUntil(s, () => a.rBeats.length == 2);
      a.write(word(1, data: 0x21), lock: true);
      await waitUntil(s, () => a.bResp.length == 3);
      await s.stop();
      expect(mem.errors, isEmpty);
      expect(a.rBeats.first.$3, _exOkay);
      expect(a.bResp, [(2, _okay), (1, _okay), (1, _exOkay)]);
      expect(mem.mem.read(q), 0x21);
      expect(checker.coverHits['exokay'], 1);
    });

    test('a burst that ends in the granule fails the store', () async {
      // ID 1 reserves the granule at q + 64. ID 2 writes two words from
      // q + 60, so its second word is in that granule.
      final (s, a, mem, _) = await shell();
      a.read(word(1, addr: q + 64), lock: true);
      await waitUntil(s, () => a.rBeats.length == 1);
      a.write(word(2, addr: q + 60, len: 1, data: 0x20));
      await waitUntil(s, () => a.bResp.length == 1);
      await s.cycles(8);
      a.write(word(1, addr: q + 64, data: 0x11), lock: true);
      await waitUntil(s, () => a.bResp.length == 2);
      await s.stop();
      expect(mem.errors, isEmpty);
      expect(a.bResp, [(2, _okay), (1, _okay)]);
      expect(mem.mem.read(q + 64), 0x20);
    });

    test('a reservation behind a write in flight fails the store', () async {
      // The write of ID 2 is taken and its response waits while ID 1
      // reserves the same granule.
      final (s, a, mem, _) = await shell();
      mem.wresp.idle = 1;
      a.write(word(2, data: 0x20));
      await waitUntil(s, () => mem.writes.length == 1);
      a.read(word(1), lock: true);
      await waitUntil(s, () => a.rBeats.length == 1);
      mem.wresp.idle = 0;
      await waitUntil(s, () => a.bResp.length == 1);
      await s.cycles(8);
      a.write(word(1, data: 0x11), lock: true);
      await waitUntil(s, () => a.bResp.length == 2);
      await s.stop();
      expect(mem.errors, isEmpty);
      expect(a.rBeats.single.$3, _exOkay);
      expect(a.bResp, [(2, _okay), (1, _okay)]);
    });

    test('the checker is in the RTL only while enabled', () async {
      Future<String> sv() async {
        final m = HarborSram(
          baseAddress: 0,
          size: 1024,
          protocol: HarborFabricKind.axi4,
          idWidth: 4,
          exclusive: const HarborAxi4Exclusive([(0, 4)]),
        );
        await m.build();
        return _sv(m);
      }

      final on = await sv();
      expect(on, contains('module HarborAxi4ExclusiveChecker ('));
      expect(
        on,
        contains(
          '`ifdef FORMAL\n'
          '// exokay_reserved\n'
          'always @(posedge clk) if (!reset) assert (',
        ),
      );
      HarborFormal.enabled = false;
      final off = await sv();
      expect(off, isNot(contains('FORMAL')));
      expect(off, isNot(contains('HarborAxi4ExclusiveChecker')));
    });
  });
}
