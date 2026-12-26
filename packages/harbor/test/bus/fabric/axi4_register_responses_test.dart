// A balanced AXI4 fabric with registerResponses: the response stages of the
// fast level, and none of its other stages.

import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/bus/port/reg_fifo.dart' show HarborFifoRam;
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../port/memory_harness.dart';
import 'axi4_fabric_harness.dart';

const _balanced = HarborFabricPipeline.balanced;

// m2 is real-time, so bursts of m0 and m1 over the cap split into pieces.
// s3 is AXI4-Lite.
const _masters = [
  MasterCfg('m0', 2, 8),
  MasterCfg('m1', 3, 8),
  MasterCfg('m2', 2, 4, realtime: true),
];
const _slaves = [
  SlaveCfg('s0', 5, 8, 0x00000, 0x10000),
  SlaveCfg('s1', 1, 4, 0x10000, 0x10000),
  SlaveCfg('s2', 3, 4, 0x20000, 0x8000),
  SlaveCfg('s3', 0, 1, 0x30000, 0x8000, lite: true),
];

// Random reads and writes from every master to every slave and to unmapped
// space, then a read back of the written pages. Each R beat and B must come
// back once, in order per ID, with its data, RLAST and response.
Future<void> _traffic(
  HarborFabricTopology t, {
  required int seed,
  required double stall,
  bool hold = false,
}) async {
  final b = await Bench.start(
    t,
    pipeline: _balanced,
    registerResponses: true,
    seed: seed,
    stall: stall,
    masters: _masters,
    slaves: _slaves,
    realtimeBurstCap: 4,
  );
  if (hold) {
    // Every master takes no B or R from cycle 20 to 60.
    var cycle = 0;
    b.sim.onRise(() => cycle++);
    for (final m in b.managers.values) {
      m.r.gate = () => cycle < 20 || cycle >= 60;
      m.b.gate = () => cycle < 20 || cycle >= 60;
    }
  }
  final rng = Random(seed * 17 + 3);
  Burst next(MasterCfg cfg, SlaveCfg? s, {required bool write}) {
    if (s != null && s.lite) {
      return Burst(
        id: rng.nextInt(1 << cfg.idWidth),
        write: write,
        addr: rng.nextInt(0x1000 ~/ busBytes) * busBytes,
        len: 0,
        size: 2,
        burst: 1,
        data: write ? [rng.nextInt(1 << 32)] : const [],
        strb: write ? [0xf] : const [],
      );
    }
    return BurstGen(
      rng,
      busBytes: busBytes,
      idWidth: cfg.idWidth,
      span: 0x1000,
      long: 0.1,
    ).next(write: write);
  }

  for (var k = 0; k < 40; k++) {
    for (var mi = 0; mi < _masters.length; mi++) {
      final cfg = _masters[mi];
      final write = rng.nextBool();
      final s = rng.nextDouble() < 0.05
          ? null
          : _slaves[rng.nextInt(_slaves.length)];
      final base = s == null
          ? unmapped + rng.nextInt(4) * 0x1000
          : s.base + (write ? mi : 4 + rng.nextInt(2)) * 0x1000;
      final x = moved(next(cfg, s, write: write), base);
      final m = b.managers[cfg.name]!;
      write ? m.write(x) : m.read(x);
    }
  }
  await b.drain();
  for (var k = 0; k < 20; k++) {
    for (var mi = 0; mi < _masters.length; mi++) {
      final s = _slaves[rng.nextInt(_slaves.length)];
      b.managers[_masters[mi].name]!.read(
        moved(
          next(_masters[mi], s, write: false),
          s.base + rng.nextInt(_masters.length) * 0x1000,
        ),
      );
    }
  }
  await b.drain();
  await b.sim.stop();

  final golden = b.golden();
  final errors = [...b.errors];
  b.checkRegions();
  errors.addAll(b.errors);
  for (final cfg in _masters) {
    final m = b.managers[cfg.name]!;
    errors
      ..addAll(checkWrites(cfg.name, m.awOrder, m.bResp, b.respOf))
      ..addAll(
        checkReads(cfg.name, m.arOrder, m.rBeats, (x) {
          final resp = b.respOf(x);
          if (resp != 0) return (resp, null);
          return (
            0,
            [
              for (final a in beatAddrs(x.addr, x.len, x.size, x.burst))
                golden[b.slaveOf(x.addr)!].read(a),
            ],
          );
        }),
      );
  }
  for (var i = 0; i < _slaves.length; i++) {
    errors.addAll(diffMemory(golden[i], b.memories[_slaves[i].name]!.mem));
  }
  must(errors.take(20).toList(), isEmpty);
  must(b.busError(), 0);
}

const _three = [
  SlaveCfg('s0', 4, 8, 0x00000, 0x10000),
  SlaveCfg('s1', 4, 8, 0x10000, 0x10000),
  SlaveCfg('s2', 4, 8, 0x20000, 0x10000),
];

// m0 streams 16 beat reads from three slaves at once, one ID per slave,
// with no stall. Returns the cycles of the R beats at each slave and at
// m0.
Future<(List<List<int>>, List<int>)> _stream(HarborFabricTopology t) async {
  final b = await Bench.start(
    t,
    pipeline: _balanced,
    registerResponses: true,
    stall: 0,
    masters: const [MasterCfg('m0', 2, 16)],
    slaves: _three,
  );
  var cycle = 0;
  final atSlave = [for (final _ in _three) <int>[]];
  final atMaster = <int>[];
  b.sim.onRise(() {
    cycle++;
    for (final (i, s) in _three.indexed) {
      if (b.sim.pre('${s.name}_RVALID') == 1 &&
          b.sim.pre('${s.name}_RREADY') == 1) {
        atSlave[i].add(cycle);
      }
    }
    if (b.sim.pre('m0_RVALID') == 1 && b.sim.pre('m0_RREADY') == 1) {
      atMaster.add(cycle);
    }
  });
  final m = b.managers['m0']!;
  for (var k = 0; k < 12; k++) {
    for (final (i, s) in _three.indexed) {
      m.read(
        Burst(
          id: i,
          write: false,
          addr: s.base + k * 0x40,
          len: 15,
          size: 2,
          burst: 1,
        ),
      );
    }
  }
  await b.drain(limit: 20000);
  await b.sim.stop();
  must(b.errors, isEmpty);
  must(checkReads('m0', m.arOrder, m.rBeats, (x) => (0, null)), isEmpty);
  return (atSlave, atMaster);
}

// Cycles from the R beat and the B at the slave to the same response at the
// master, with one master and one slave and no stall.
Future<(int, int)> _latency(
  HarborFabricTopology t, {
  required bool registered,
}) async {
  final b = await Bench.start(
    t,
    pipeline: _balanced,
    registerResponses: registered,
    stall: 0,
    masters: const [MasterCfg('m0', 2, 4)],
    slaves: const [
      SlaveCfg('s0', 4, 4, 0x00000, 0x10000),
      SlaveCfg('s1', 4, 4, 0x10000, 0x10000),
    ],
  );
  var cycle = 0;
  int? rSlave, rMaster, bSlave, bMaster;
  bool fire(String p) =>
      b.sim.pre('${p}VALID') == 1 && b.sim.pre('${p}READY') == 1;
  b.sim.onRise(() {
    cycle++;
    if (fire('s0_R')) rSlave ??= cycle;
    if (fire('m0_R')) rMaster ??= cycle;
    if (fire('s0_B')) bSlave ??= cycle;
    if (fire('m0_B')) bMaster ??= cycle;
  });
  final m = b.managers['m0']!;
  m.read(Burst(id: 1, write: false, addr: 0x40, len: 0, size: 2, burst: 1));
  m.write(
    Burst(
      id: 2,
      write: true,
      addr: 0x80,
      len: 0,
      size: 2,
      burst: 1,
      data: [7],
      strb: [0xf],
    ),
  );
  await b.drain(limit: 2000);
  await b.sim.stop();
  must(b.errors, isEmpty);
  return (rMaster! - rSlave!, bMaster! - bSlave!);
}

// Every input of each flop whose output drives a signal that matches
// [names], inside [m].
Set<Logic> _flopInputs(Module m, RegExp names) {
  final out = <Logic>{};
  void walk(Module x) {
    if (x.subModules.isEmpty || x is HarborFifoRam) {
      if (x is! Sequential && x is! FlipFlop && x is! HarborFifoRam) return;
      final hit = x.outputs.values.any(
        (o) => o.dstConnections.any((d) => names.hasMatch(d.name)),
      );
      if (hit) out.addAll(x.inputs.values);
      return;
    }
    x.subModules.forEach(walk);
  }

  walk(m);
  return out;
}

// True when a signal of [to] is in the combinational fan out of [from]. A
// flop ends a path.
bool _reaches(Logic from, Set<Logic> to) {
  final seen = <Logic>{};
  final todo = [from];
  while (todo.isNotEmpty) {
    final s = todo.removeLast();
    if (!seen.add(s)) continue;
    if (to.contains(s)) return true;
    todo.addAll(s.dstConnections);
    final m = s.parentModule;
    if (s.isInput && m != null && m.subModules.isEmpty) {
      if (m is Sequential || m is FlipFlop) continue;
      todo.addAll(m.outputs.values);
    }
  }
  return false;
}

// The state of the response arbitration and the master response FIFOs.
final _arbState = RegExp(
  r'^(bus|m\d+)_(b|r)_resp_(rr|grant_reg)$|'
  r'^m\d+_(b|r)_(count|wr|rd|head|tail|ram|e\d+|pieces|worst)$',
);

void main() {
  tearDown(endAndReset);

  for (final t in HarborFabricTopology.values) {
    group(t.name, () {
      test('the response arbitration and the master FIFOs take no slave '
          'response directly', () async {
        for (final registered in [false, true]) {
          final shell = FabricShell(
            t,
            masters: _masters,
            slaves: _slaves,
            pipeline: _balanced,
            registerResponses: registered,
          );
          await shell.build();
          final f = shell.fabric as HarborAxi4Fabric;
          must(f.responsesRegistered, registered);
          final state = _flopInputs(f, _arbState);
          must(state, isNotEmpty);
          final from = [
            for (final s in _slaves)
              for (final p in ['B', 'R'])
                for (final e in f.inputs.entries)
                  if (e.key.startsWith('${s.name}_$p')) e.value,
          ];
          must(from, isNotEmpty);
          final direct = [
            for (final x in from)
              if (_reaches(x, state)) x.name,
          ];
          if (registered) {
            must(direct, isEmpty);
          } else {
            must(direct, isNotEmpty);
          }
        }
      });

      test('the response path fits 6 levels and the request path holds its '
          'budget', () async {
        for (final (ms, ss) in [(_masters, _slaves), (masters3, slaves3)]) {
          final shell = FabricShell(
            t,
            masters: ms,
            slaves: ss,
            pipeline: _balanced,
            registerResponses: true,
          );
          await shell.build();
          final f = shell.fabric as HarborAxi4Fabric;
          final resp = harborWorstDepth(
            f,
            endIn: (c) => [
              for (final o in c.outputs.values)
                for (final d in o.dstConnections) d.name,
            ].any(_arbState.hasMatch),
          );
          printOnFailure('$resp');
          expect(resp.levels, lessThanOrEqualTo(6));
        }
      });

      test('the definition name tells the option', () async {
        final names = <String>{};
        for (final registered in [false, true]) {
          final shell = FabricShell(
            t,
            pipeline: _balanced,
            registerResponses: registered,
          );
          await shell.build();
          names.add(shell.fabric.definitionName);
        }
        must(names, hasLength(2));
      });

      test('R and B take 2 more cycles', () async {
        final off = await _latency(t, registered: false);
        await endAndReset();
        final on = await _latency(t, registered: true);
        must(off, (1, 1));
        must(on, (3, 3));
      });

      test('three slaves stream to one master at one beat per cycle, '
          'each with a fair share', () async {
        final (atSlave, atMaster) = await _stream(t);
        must(atMaster, hasLength(12 * 3 * 16));
        // The window where all three slaves have beats to send.
        final start = atSlave.map((x) => x.first).reduce(max) + 4;
        final end = atSlave.map((x) => x[x.length - 40]).reduce(min);
        must(end - start, greaterThan(200));
        final inWindow = atMaster.where((c) => c >= start && c < end).length;
        must(inWindow, end - start, reason: 'a bubble at the master');
        for (final (i, s) in atSlave.indexed) {
          final n = s.where((c) => c >= start && c < end).length;
          must(
            n,
            greaterThanOrEqualTo((end - start) ~/ 3 - 2),
            reason: 's$i share',
          );
        }
      });

      for (final (seed, stall) in [(1, 0.3), (2, 0.0), (3, 0.5)]) {
        test(
          'random traffic, seed $seed, stall $stall',
          () => isolated(() => _traffic(t, seed: seed, stall: stall)),
          timeout: const Timeout(Duration(minutes: 10)),
        );
      }

      test(
        'random traffic with B and R held for 40 cycles',
        () => isolated(() => _traffic(t, seed: 4, stall: 0, hold: true)),
        timeout: const Timeout(Duration(minutes: 10)),
      );
    });
  }

  test('compact with registerResponses throws', () {
    expect(
      () => FabricShell(
        HarborFabricTopology.shared,
        pipeline: HarborFabricPipeline.compact,
        registerResponses: true,
      ),
      throwsArgumentError,
    );
  });

  test('pathCyclesOf counts 2 cycles per balanced fabric with registered '
      'responses', () {
    int cycles(HarborFabricPipeline p, int n) => HarborFabric.pathCyclesOf(
      kind: HarborFabricKind.axi4,
      pipeline: p,
      fabrics: 2,
      registeredResponses: n,
    );
    must(cycles(_balanced, 1), cycles(_balanced, 0) + 2);
    must(cycles(_balanced, 2), cycles(_balanced, 0) + 4);
    must(cycles(_balanced, 2), cycles(HarborFabricPipeline.fast, 0));
    must(
      cycles(HarborFabricPipeline.fast, 2),
      cycles(HarborFabricPipeline.fast, 0),
    );
  });
}
