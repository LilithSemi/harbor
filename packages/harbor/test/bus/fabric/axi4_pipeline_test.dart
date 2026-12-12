// Throughput and latency of each pipeline level of the AXI4 fabric.

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../port/memory_harness.dart';
import 'axi4_fabric_harness.dart';

// The cycle of the first AR at the slave, counted from the first rise after
// the master issues. With one slave the master has no input FIFO.
const _firstArOneSlave = {
  HarborFabricPipeline.compact: 3,
  HarborFabricPipeline.balanced: 6,
  HarborFabricPipeline.fast: 6,
};
const _firstArTwoSlaves = {
  HarborFabricPipeline.compact: 4,
  HarborFabricPipeline.balanced: 7,
  HarborFabricPipeline.fast: 7,
};

Burst _rd(int id, int addr) =>
    Burst(id: id, write: false, addr: addr, len: 0, size: 2, burst: 1);

// Issues [reads] from m0 and returns the cycles in which a slave took an
// AR, in order.
Future<List<int>> _arCycles(
  HarborFabricTopology t,
  HarborFabricPipeline p,
  List<SlaveCfg> slaves,
  List<Burst> reads,
) async {
  final b = await Bench.start(
    t,
    pipeline: p,
    stall: 0,
    masters: const [MasterCfg('m0', 2, 16)],
    slaves: slaves,
  );
  final m = b.managers['m0']!;
  var cycle = 0;
  final seen = <int>[];
  b.sim.onRise(() {
    cycle++;
    for (final s in slaves) {
      if (b.sim.pre('${s.name}_ARVALID') == 1 &&
          b.sim.pre('${s.name}_ARREADY') == 1) {
        seen.add(cycle);
      }
    }
  });
  for (final x in reads) {
    m.read(x);
  }
  await b.drain(limit: 20000);
  await b.sim.stop();
  must(b.errors, isEmpty);
  return seen;
}

Burst _wr(int id, int addr) => Burst(
  id: id,
  write: true,
  addr: addr,
  len: 0,
  size: 2,
  burst: 1,
  data: [addr * 3 + 1],
  strb: [0xf],
);

// Cycles from the R beat that frees a slot of outstanding 2 at the master
// to the next AR at the slave, with reads always waiting. The balanced
// level adds the grant register and the bubble of the eligibility flop.
// The slot frees at the slave, and at the fast level the R beat reaches
// the master 2 cycles after that.
const _slotReuse = {
  HarborFabricPipeline.compact: 1,
  HarborFabricPipeline.balanced: 4,
  HarborFabricPipeline.fast: 2,
};

// Cycles from an R beat at the slave to the same beat at the master. The
// fast level adds the response stage and the response grant register.
const _rLatency = {
  HarborFabricPipeline.compact: 1,
  HarborFabricPipeline.balanced: 1,
  HarborFabricPipeline.fast: 3,
};

Burst _rdLen(int id, int addr, int len) =>
    Burst(id: id, write: false, addr: addr, len: len, size: 2, burst: 1);

Burst _wrLen(int id, int addr, int len) => Burst(
  id: id,
  write: true,
  addr: addr,
  len: len,
  size: 2,
  burst: 1,
  data: [for (var i = 0; i <= len; i++) addr * 7 + i],
  strb: List.filled(len + 1, 0xf),
);

// Reads and writes of two masters to two slaves, with the same IDs on both
// slaves and bursts of 1 to 8 beats. Every response must come back in
// order per ID.
Future<void> _mixed(
  HarborFabricTopology t,
  HarborFabricPipeline p, {
  double stall = 0.3,
  void Function(Bench b)? setUp,
}) async {
  final b = await Bench.start(
    t,
    pipeline: p,
    stall: stall,
    seed: 5,
    masters: const [MasterCfg('m0', 2, 8), MasterCfg('m1', 2, 8)],
    slaves: const [
      SlaveCfg('s0', 4, 8, 0x00000, 0x10000),
      SlaveCfg('s1', 2, 4, 0x10000, 0x10000),
    ],
  );
  setUp?.call(b);
  for (final (k, name) in ['m0', 'm1'].indexed) {
    final m = b.managers[name]!;
    for (var i = 0; i < 24; i++) {
      final slave = (i >> 1) & 1;
      final addr = slave * 0x10000 + k * 0x4000 + i * 0x40;
      m.write(_wrLen(i & 3, addr, i % 8));
      m.read(_rdLen(i & 3, addr, (i * 3) % 8));
    }
  }
  await b.drain(limit: 40000);
  await b.sim.stop();
  must(b.errors, isEmpty);
  for (final name in ['m0', 'm1']) {
    final m = b.managers[name]!;
    must(checkWrites(name, m.awOrder, m.bResp, (_) => 0), isEmpty);
    must(checkReads(name, m.arOrder, m.rBeats, (x) => (0, null)), isEmpty);
  }
}

const _twoSlaves = [
  SlaveCfg('s0', 4, 8, 0x00000, 0x10000),
  SlaveCfg('s1', 4, 8, 0x10000, 0x10000),
];

// Writes of two masters to [slaves], each master in its own address range,
// with bursts of 1 to 8 beats. The memories must equal the writes in AW
// order. [setUp] can gate the test side.
Future<Bench> _writes(
  HarborFabricTopology t,
  HarborFabricPipeline p, {
  double stall = 0.3,
  List<SlaveCfg> slaves = _twoSlaves,
  void Function(Bench b)? setUp,
}) async {
  final b = await Bench.start(
    t,
    pipeline: p,
    stall: stall,
    seed: 9,
    masters: const [MasterCfg('m0', 2, 8), MasterCfg('m1', 2, 8)],
    slaves: slaves,
  );
  setUp?.call(b);
  for (final (k, name) in ['m0', 'm1'].indexed) {
    for (var i = 0; i < 16; i++) {
      final slave = (i >> 2) % slaves.length;
      b.managers[name]!.write(
        _wrLen(i & 3, slave * 0x10000 + k * 0x4000 + i * 0x40, i % 8),
      );
    }
  }
  await b.drain(limit: 40000);
  await b.sim.stop();
  must(b.errors, isEmpty);
  final golden = b.golden();
  for (final (i, s) in [for (final x in slaves) x.name].indexed) {
    final mem = b.memories[s]!.mem;
    for (final e in golden[i].words.entries) {
      must(mem.words[e.key], e.value, reason: '$s word ${e.key}');
    }
  }
  for (final name in ['m0', 'm1']) {
    final m = b.managers[name]!;
    must(checkWrites(name, m.awOrder, m.bResp, (_) => 0), isEmpty);
  }
  return b;
}

void _consecutive(List<int> seen, int n) {
  must(seen.length, n);
  for (var i = 1; i < seen.length; i++) {
    must(seen[i], seen[i - 1] + 1, reason: 'AR $i');
  }
}

// Cycles from a W beat at the master to the same beat at the slave, by
// level and slave count. The W FIFO at the slave gives 1. With two or more
// slaves each level has a W stage at the master head. The fast level has it
// also with one slave.
const _wLatency = {
  (HarborFabricPipeline.compact, 1): 1,
  (HarborFabricPipeline.balanced, 1): 1,
  (HarborFabricPipeline.fast, 1): 2,
  (HarborFabricPipeline.compact, 2): 2,
  (HarborFabricPipeline.balanced, 2): 2,
  (HarborFabricPipeline.fast, 2): 2,
};

// True when [to] is in the combinational fan out of [from]. A flop ends a
// path.
bool _combPath(Logic from, Logic to) {
  final seen = <Logic>{};
  final todo = [from];
  while (todo.isNotEmpty) {
    final s = todo.removeLast();
    if (!seen.add(s)) continue;
    if (s == to) return true;
    todo.addAll(s.dstConnections);
    final m = s.parentModule;
    if (s.isInput && m != null && m.subModules.isEmpty) {
      if (m is Sequential || m is FlipFlop) continue;
      todo.addAll(m.outputs.values);
    }
  }
  return false;
}

void main() {
  tearDown(endAndReset);

  for (final p in HarborFabricPipeline.values) {
    for (final t in HarborFabricTopology.values) {
      group('${p.name} ${t.name}', () {
        test('16 back to back ARs reach one slave on 16 cycles', () async {
          final seen = await _arCycles(
            t,
            p,
            const [SlaveCfg('s0', 4, 8, 0x00000, 0x10000)],
            [for (var i = 0; i < 16; i++) _rd(0, i * 4)],
          );
          _consecutive(seen, 16);
          must(seen.first, _firstArOneSlave[p]);
        });

        test('two IDs to two slaves issue every cycle', () async {
          final seen = await _arCycles(
            t,
            p,
            const [
              SlaveCfg('s0', 4, 8, 0x00000, 0x10000),
              SlaveCfg('s1', 4, 8, 0x10000, 0x10000),
            ],
            [
              for (var i = 0; i < 16; i++)
                _rd(i & 1, (i & 1) * 0x10000 + (i >> 1) * 4),
            ],
          );
          _consecutive(seen, 16);
          must(seen.first, _firstArTwoSlaves[p]);
        });

        // Slave ID 1 bit, outstanding 8: two slave IDs for eight requests.
        Future<List<int>> fewIds(List<Burst> reads) async {
          final b = await Bench.start(
            t,
            pipeline: p,
            stall: 0,
            masters: const [MasterCfg('m0', 2, 16)],
            slaves: const [SlaveCfg('s0', 1, 8, 0x00000, 0x10000)],
          );
          var cycle = 0;
          final seen = <int>[];
          // The master IDs in flight on each slave ID. One slave ID carries
          // one master ID at a time, and at most k = 2 slave IDs are live.
          final live = <int, List<int>>{};
          final wrong = <String>[];
          b.sim.onRise(() {
            cycle++;
            if (b.sim.pre('s0_RVALID') == 1 &&
                b.sim.pre('s0_RREADY') == 1 &&
                b.sim.pre('s0_RLAST') == 1) {
              live[b.sim.pre('s0_RID')]!.removeAt(0);
            }
            if (b.sim.pre('s0_ARVALID') == 1 && b.sim.pre('s0_ARREADY') == 1) {
              final sid = b.sim.pre('s0_ARID');
              (live[sid] ??= []).add(reads[seen.length].id);
              seen.add(cycle);
            }
            final ids = [
              for (final q in live.values)
                if (q.isNotEmpty) q,
            ];
            if (ids.length > 2 || ids.any((q) => q.toSet().length > 1)) {
              wrong.add('cycle $cycle: $live');
            }
          });
          final m = b.managers['m0']!;
          for (final x in reads) {
            m.read(x);
          }
          await b.drain(limit: 20000);
          await b.sim.stop();
          must(b.errors, isEmpty);
          must(wrong.take(5).toList(), isEmpty);
          must(
            checkReads('m0', m.arOrder, m.rBeats, (_) => (0, null)),
            isEmpty,
          );
          return seen;
        }

        test('one ID streams to a slave with few IDs', () async {
          final seen = await fewIds([
            for (var i = 0; i < 16; i++) _rd(1, i * 4),
          ]);
          must(seen.length, 16);
          _consecutive(seen.sublist(4), 12);
        });

        test(
          'two live IDs stream and a third waits for a free slave ID',
          () async {
            final seen = await fewIds([
              for (var i = 0; i < 16; i++) _rd(i & 1, i * 4),
              _rd(2, 0x400),
              for (var i = 0; i < 8; i++) _rd(i & 1, 0x800 + i * 4),
            ]);
            must(seen.length, 25);
            _consecutive(seen.sublist(4, 16), 12);
          },
        );

        test('outstanding 1 with reads and writes from two masters', () async {
          final b = await Bench.start(
            t,
            pipeline: p,
            stall: 0,
            masters: const [MasterCfg('m0', 2, 4), MasterCfg('m1', 2, 4)],
            slaves: const [SlaveCfg('s0', 4, 1, 0x00000, 0x10000)],
          );
          for (var i = 0; i < 12; i++) {
            b.managers['m0']!.read(_rd(i & 3, i * 4));
            b.managers['m1']!.write(_wr(i & 3, 0x100 + i * 4));
            b.managers['m0']!.write(_wr(i & 3, 0x200 + i * 4));
            b.managers['m1']!.read(_rd(i & 3, 0x300 + i * 4));
          }
          await b.drain(limit: 20000);
          await b.sim.stop();
          must(b.errors, isEmpty);
          final mem = b.memories['s0']!;
          must(mem.maxInflight, 1);
          must(mem.arOrder.length, 24);
          must(mem.awOrder.length, 24);
        });

        test(
          'a slave that takes nothing for 20 cycles loses nothing',
          () async {
            final b = await Bench.start(
              t,
              pipeline: p,
              stall: 0,
              masters: const [MasterCfg('m0', 2, 16)],
              slaves: const [SlaveCfg('s0', 4, 8, 0x00000, 0x10000)],
            );
            var cycle = 0;
            b.sim.onRise(() => cycle++);
            final mem = b.memories['s0']!;
            mem.ar.gate = () => cycle >= 20;
            final reads = [for (var i = 0; i < 12; i++) _rd(i & 3, i * 4)];
            for (final x in reads) {
              b.managers['m0']!.read(x);
            }
            await b.drain(limit: 20000);
            await b.sim.stop();
            must(b.errors, isEmpty);
            must(
              [for (final x in mem.arOrder) x.addr],
              [for (final x in reads) x.addr],
            );
          },
        );

        test('16 R beats of one burst reach the master on 16 cycles', () async {
          final b = await Bench.start(
            t,
            pipeline: p,
            stall: 0,
            masters: const [MasterCfg('m0', 2, 16)],
            slaves: const [SlaveCfg('s0', 4, 8, 0x00000, 0x10000)],
          );
          var cycle = 0;
          final atSlave = <int>[];
          final atMaster = <int>[];
          b.sim.onRise(() {
            cycle++;
            if (b.sim.pre('s0_RVALID') == 1 && b.sim.pre('s0_RREADY') == 1) {
              atSlave.add(cycle);
            }
            if (b.sim.pre('m0_RVALID') == 1 && b.sim.pre('m0_RREADY') == 1) {
              atMaster.add(cycle);
            }
          });
          b.managers['m0']!.read(_rdLen(1, 0x100, 15));
          await b.drain(limit: 20000);
          await b.sim.stop();
          must(b.errors, isEmpty);
          _consecutive(atSlave, 16);
          _consecutive(atMaster, 16);
          must(atMaster.first - atSlave.first, _rLatency[p]);
        });

        test('responses keep their order per ID across two slaves', () async {
          await _mixed(t, p);
        });

        test('a master that takes no response for 20 cycles loses '
            'nothing', () async {
          await _mixed(
            t,
            p,
            stall: 0,
            setUp: (b) {
              var cycle = 0;
              b.sim.onRise(() => cycle++);
              for (final m in b.managers.values) {
                m.r.gate = () => cycle >= 20 && (cycle < 60 || cycle >= 80);
                m.b.gate = () => cycle >= 20 && (cycle < 60 || cycle >= 80);
              }
            },
          );
        });

        // s0 has 2 slave IDs for 4 requests and a real-time master reaches
        // it, so one slave ID is kept and m0 and m1 share the other. m0
        // streams on one ID; m1 must still get the slave ID.
        test('a master that streams on one ID does not shut out another at '
            'a kept slave ID', () async {
          final b = await Bench.start(
            t,
            pipeline: p,
            stall: 0,
            masters: const [
              MasterCfg('rt', 2, 4, realtime: true),
              MasterCfg('m0', 2, 8),
              MasterCfg('m1', 2, 8),
            ],
            slaves: const [SlaveCfg('s0', 1, 4, 0x00000, 0x10000)],
          );
          var cycle = 0;
          b.sim.onRise(() => cycle++);
          final m0 = b.managers['m0']!;
          final m1 = b.managers['m1']!;
          for (var i = 0; i < 400; i++) {
            m0.read(_rdLen(0, (i % 64) * 0x40, 3));
          }
          await b.sim.cycles(20);
          for (var i = 0; i < 4; i++) {
            m1.read(_rdLen(i, 0x8000 + i * 0x40, 3));
          }
          final start = cycle;
          await waitUntil(b.sim, () => m1.rBeats.length == 16, limit: 400);
          final m1Done = cycle - start;
          must(m0.rBeats.length, lessThan(400 * 4));
          await b.drain(limit: 20000);
          await b.sim.stop();
          must(b.errors, isEmpty);
          must(m1Done, lessThan(400));
          for (final (n, m) in [('m0', m0), ('m1', m1)]) {
            must(checkReads(n, m.arOrder, m.rBeats, (_) => (0, null)), isEmpty);
          }
        });

        // The real-time master holds one of the 2 slave IDs of s0 while it
        // streams on ID 0. The kept ID is the one it holds, so m0 and m1
        // share the other one and still make progress.
        test('masters make progress while a real-time master streams at a '
            'kept slave ID', () async {
          final b = await Bench.start(
            t,
            pipeline: p,
            stall: 0,
            masters: const [
              MasterCfg('rt', 2, 2, realtime: true),
              MasterCfg('m0', 2, 8),
              MasterCfg('m1', 2, 8),
            ],
            slaves: const [SlaveCfg('s0', 1, 4, 0x00000, 0x10000)],
          );
          final rtm = b.managers['rt']!;
          for (var i = 0; i < 400; i++) {
            rtm.read(_rdLen(0, (i % 64) * 0x40, 3));
          }
          await b.sim.cycles(20);
          for (final (k, n) in ['m0', 'm1'].indexed) {
            for (var i = 0; i < 4; i++) {
              b.managers[n]!.read(_rdLen(i, 0x4000 * (k + 1) + i * 0x40, 3));
            }
          }
          await waitUntil(
            b.sim,
            () =>
                b.managers['m0']!.rBeats.length == 16 &&
                b.managers['m1']!.rBeats.length == 16,
            limit: 600,
          );
          must(rtm.rBeats.length, lessThan(400 * 4));
          await b.drain(limit: 20000);
          await b.sim.stop();
          must(b.errors, isEmpty);
          for (final n in ['rt', 'm0', 'm1']) {
            final m = b.managers[n]!;
            must(checkReads(n, m.arOrder, m.rBeats, (_) => (0, null)), isEmpty);
          }
        });

        test('16 W beats of one burst reach the slave on 16 cycles', () async {
          final b = await Bench.start(
            t,
            pipeline: p,
            stall: 0,
            masters: const [MasterCfg('m0', 2, 16)],
            slaves: const [SlaveCfg('s0', 4, 8, 0x00000, 0x10000)],
          );
          var cycle = 0;
          final seen = <int>[];
          b.sim.onRise(() {
            cycle++;
            if (b.sim.pre('s0_WVALID') == 1 && b.sim.pre('s0_WREADY') == 1) {
              seen.add(cycle);
            }
          });
          b.managers['m0']!.write(_wrLen(1, 0x100, 15));
          await b.drain(limit: 20000);
          await b.sim.stop();
          must(b.errors, isEmpty);
          _consecutive(seen, 16);
        });

        // The W of a burst waits until its AW is in the slave side queue
        // (axi4_grant_register_test checks that queue). At the port, each
        // cycle with WVALID has AWVALID up or more AWs taken than W bursts
        // ended.
        test('no W beat reaches a slave before its AW', () async {
          final b = await Bench.start(
            t,
            pipeline: p,
            stall: 0,
            masters: const [MasterCfg('m0', 2, 8), MasterCfg('m1', 2, 8)],
            slaves: const [SlaveCfg('s0', 4, 8, 0x00000, 0x10000)],
          );
          var cycle = 0;
          var aws = 0;
          var bursts = 0;
          final early = <int>[];
          b.sim.onRise(() {
            cycle++;
            final awValid = b.sim.pre('s0_AWVALID') == 1;
            if (b.sim.pre('s0_WVALID') == 1 && !awValid && aws <= bursts) {
              early.add(cycle);
            }
            if (awValid && b.sim.pre('s0_AWREADY') == 1) aws++;
            if (b.sim.pre('s0_WVALID') == 1 &&
                b.sim.pre('s0_WREADY') == 1 &&
                b.sim.pre('s0_WLAST') == 1) {
              bursts++;
            }
          });
          // The slave takes no AW for 30 cycles, and the W of each burst is
          // ready at the master first.
          b.memories['s0']!.aw.gate = () => cycle >= 30;
          for (var i = 0; i < 4; i++) {
            b.managers['m0']!.write(_wrLen(i, 0x100 + i * 0x40, 3));
            b.managers['m1']!.write(_wrLen(i, 0x800 + i * 0x40, 3));
          }
          await b.drain(limit: 20000);
          await b.sim.stop();
          must(b.errors, isEmpty);
          must(early, isEmpty);
        });

        for (final two in [false, true]) {
          test(
            'two 8-beat write bursts from ${two ? 'two masters' : 'one '
                      'master'} reach one slave on 16 cycles',
            () async {
              final b = await Bench.start(
                t,
                pipeline: p,
                stall: 0,
                masters: const [MasterCfg('m0', 2, 8), MasterCfg('m1', 2, 8)],
                slaves: const [SlaveCfg('s0', 4, 8, 0x00000, 0x10000)],
              );
              final seen = <int>[];
              var cycle = 0;
              b.sim.onRise(() {
                cycle++;
                if (b.sim.pre('s0_WVALID') == 1 &&
                    b.sim.pre('s0_WREADY') == 1) {
                  seen.add(cycle);
                }
              });
              b.managers['m0']!.write(_wrLen(1, 0x100, 7));
              b.managers[two ? 'm1' : 'm0']!.write(_wrLen(2, 0x400, 7));
              await b.drain(limit: 20000);
              await b.sim.stop();
              must(b.errors, isEmpty);
              _consecutive(seen, 16);
            },
          );
        }

        test('two masters writing one slave keep the AW order for W', () async {
          await _writes(t, p);
        });

        test('a slave with WREADY low for 10 cycles loses no beat', () async {
          await _writes(
            t,
            p,
            stall: 0,
            setUp: (b) {
              var cycle = 0;
              b.sim.onRise(() => cycle++);
              for (final m in b.memories.values) {
                m.w.gate = () => cycle < 20 || cycle >= 30;
              }
            },
          );
        });

        // s0 has 4 slave IDs for 8 requests and keeps one for each of the
        // real-time masters ra and rb. ra breaks the one-ID rule with 3 IDs
        // in flight. Every response must still reach the master and ID that
        // sent the request, and rb and m0 must still finish.
        test('a real-time master with several IDs keeps the responses right '
            'at two kept slave IDs', () async {
          final b = await Bench.start(
            t,
            pipeline: p,
            stall: 0,
            masters: const [
              MasterCfg('ra', 2, 8, realtime: true),
              MasterCfg('rb', 2, 4, realtime: true),
              MasterCfg('m0', 2, 8),
            ],
            slaves: const [SlaveCfg('s0', 2, 8, 0x00000, 0x10000)],
          );
          for (var i = 0; i < 120; i++) {
            b.managers['ra']!.read(_rdLen(i % 3, (i % 32) * 0x40, 3));
          }
          for (var i = 0; i < 24; i++) {
            b.managers['m0']!.read(_rdLen(i % 4, 0x4000 + i * 0x40, 3));
          }
          for (var i = 0; i < 12; i++) {
            b.managers['rb']!.read(_rdLen(i % 2, 0x8000 + i * 0x40, 3));
          }
          await b.drain(limit: 20000);
          await b.sim.stop();
          must(b.errors, isEmpty);
          final mem = b.memories['s0']!.mem;
          for (final n in ['ra', 'rb', 'm0']) {
            final m = b.managers[n]!;
            must(
              checkReads(
                n,
                m.arOrder,
                m.rBeats,
                (x) => (
                  0,
                  [
                    for (final a in beatAddrs(x.addr, x.len, x.size, x.burst))
                      mem.read(a),
                  ],
                ),
              ),
              isEmpty,
            );
          }
        });

        test('a freed slot of outstanding 2 is used again', () async {
          final b = await Bench.start(
            t,
            pipeline: p,
            stall: 0,
            masters: const [MasterCfg('m0', 2, 16)],
            slaves: const [SlaveCfg('s0', 4, 2, 0x00000, 0x10000)],
          );
          var cycle = 0;
          int? freed;
          final waits = <int>[];
          b.sim.onRise(() {
            cycle++;
            if (b.sim.pre('s0_ARVALID') == 1 && b.sim.pre('s0_ARREADY') == 1) {
              if (freed != null) waits.add(cycle - freed!);
              freed = null;
            }
            if (b.sim.pre('m0_RVALID') == 1 && b.sim.pre('m0_RREADY') == 1) {
              freed ??= cycle;
            }
          });
          for (var i = 0; i < 16; i++) {
            b.managers['m0']!.read(_rd(0, i * 4));
          }
          await b.drain(limit: 20000);
          await b.sim.stop();
          must(b.errors, isEmpty);
          must(b.memories['s0']!.maxInflight, 2);
          must(waits.length, greaterThanOrEqualTo(7));
          must(waits.toSet(), {_slotReuse[p]});
        });
      });
    }
  }

  group('W stage at the master head', () {
    for (final p in HarborFabricPipeline.values) {
      for (final t in HarborFabricTopology.values) {
        for (final n in [1, 2]) {
          final slaves = _twoSlaves.sublist(0, n);
          final cut = p == HarborFabricPipeline.fast || n > 1;
          test('${p.name} ${t.name} $n slave: WREADY '
              '${cut ? 'comes from flops' : 'follows WVALID'}', () async {
            final shell = FabricShell(
              t,
              masters: const [MasterCfg('m0', 2, 8), MasterCfg('m1', 2, 8)],
              slaves: slaves,
              pipeline: p,
            );
            await shell.build();
            final ready = shell.output('m0_WREADY');
            final from = [
              for (final x in shell.inputs.values)
                if (_combPath(x, ready)) x.name,
            ];
            if (cut) {
              must(from, isEmpty);
            } else {
              must(from, contains('m0_WVALID'));
            }
          });

          test('${p.name} ${t.name} $n slave: 16 W beats pass with no '
              'bubble and ${_wLatency[(p, n)]} cycles of latency', () async {
            final b = await Bench.start(
              t,
              pipeline: p,
              stall: 0,
              masters: const [MasterCfg('m0', 2, 16)],
              slaves: slaves,
            );
            var cycle = 0;
            final atMaster = <int>[];
            final atSlave = <int>[];
            b.sim.onRise(() {
              cycle++;
              if (b.sim.pre('m0_WVALID') == 1 && b.sim.pre('m0_WREADY') == 1) {
                atMaster.add(cycle);
              }
              if (b.sim.pre('s0_WVALID') == 1 && b.sim.pre('s0_WREADY') == 1) {
                atSlave.add(cycle);
              }
            });
            b.managers['m0']!.write(_wrLen(1, 0x100, 15));
            await b.drain(limit: 20000);
            await b.sim.stop();
            must(b.errors, isEmpty);
            _consecutive(atSlave, 16);
            must(atMaster.length, 16);
            // Once the slave takes beats, the master sends one each cycle.
            final streaming = atMaster.where((x) => x >= atSlave.first);
            must(streaming, isNotEmpty);
            _consecutive(streaming.toList(), streaming.length);
            must(atSlave.last - atMaster.last, _wLatency[(p, n)]);
          });
        }

        test('${p.name} ${t.name}: two masters interleave bursts to one '
            'slave in AW order', () async {
          await _writes(t, p, slaves: _twoSlaves.sublist(0, 1));
        });
      }
    }
  });

  group('one-entry master FIFOs at compact', () {
    const p = HarborFabricPipeline.compact;
    const one = [SlaveCfg('s0', 4, 8, 0x00000, 0x10000)];
    for (final t in HarborFabricTopology.values) {
      test('${t.name}: a full AXI4 master at outstanding 1 sends 8 W beats '
          'in 8 cycles', () async {
        final b = await Bench.start(
          t,
          pipeline: p,
          stall: 0,
          masters: const [MasterCfg('m0', 2, 1)],
          slaves: one,
        );
        var cycle = 0;
        final atMaster = <int>[];
        b.sim.onRise(() {
          cycle++;
          if (b.sim.pre('m0_WVALID') == 1 && b.sim.pre('m0_WREADY') == 1) {
            atMaster.add(cycle);
          }
        });
        b.managers['m0']!.write(_wrLen(1, 0x100, 7));
        await b.drain(limit: 20000);
        await b.sim.stop();
        must(b.errors, isEmpty);
        _consecutive(atMaster, 8);
      });

      // Cycles from each AR at the master to its R beat, for 8 reads.
      Future<List<int>> liteLatency(int outstanding) async {
        final b = await Bench.start(
          t,
          pipeline: p,
          stall: 0,
          masters: [MasterCfg('m0', 2, outstanding, lite: true)],
          slaves: one,
        );
        var cycle = 0;
        final ar = <int>[];
        final r = <int>[];
        b.sim.onRise(() {
          cycle++;
          if (b.sim.pre('m0_ARVALID') == 1 && b.sim.pre('m0_ARREADY') == 1) {
            ar.add(cycle);
          }
          if (b.sim.pre('m0_RVALID') == 1 && b.sim.pre('m0_RREADY') == 1) {
            r.add(cycle);
          }
        });
        for (var i = 0; i < 8; i++) {
          b.managers['m0']!.read(_rd(0, i * 4));
        }
        await b.drain(limit: 20000);
        await b.sim.stop();
        must(b.errors, isEmpty);
        must(r.length, 8);
        return [for (var i = 0; i < 8; i++) r[i] - ar[i]];
      }

      test('${t.name}: an AXI4-Lite master at outstanding 1 has the read '
          'latency of one at outstanding 2', () async {
        final o1 = await liteLatency(1);
        await endAndReset();
        final o2 = await liteLatency(2);
        must(o1.first, o2.first);
        must(o1.toSet().length, 1);
      });
    }
  });
}
