// The real-time read timing bench of the AXI4 fabric tests.

import 'dart:collection';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../port/memory_harness.dart';
import '../port/port_harness.dart';
import 'axi4_fabric_harness.dart';

const rtCap = 8;

const rtMasters = [
  MasterCfg('rt', 2, 4, realtime: true),
  MasterCfg('a', 3, 4),
  MasterCfg('b', 3, 4),
];

const rtMasters2 = [
  MasterCfg('rt2', 3, 4, realtime: true),
  MasterCfg('rt', 3, 4, realtime: true),
  MasterCfg('a', 3, 4),
  MasterCfg('b', 3, 4),
];

// One slave takes the fabric without a request stage per master, and two
// slaves with an ID remap take the full one.
const rtOneSlave = [SlaveCfg('s0', 5, 4, 0x00000, 0x10000)];
const rtN1Slave = [SlaveCfg('s0', 5, 1, 0x00000, 0x10000)];
const rtTwoSlaves = [
  SlaveCfg('s0', 5, 4, 0x00000, 0x10000),
  SlaveCfg('s1', 1, 2, 0x10000, 0x10000),
];

// s1 is an AXI4-Lite slave that only the real-time master reads.
const rtLiteSlaves = [
  SlaveCfg('s0', 5, 4, 0x00000, 0x10000),
  SlaveCfg('s1', 0, 1, 0x10000, 0x10000, lite: true),
];

// s1 has 1 slave ID bit for 4 requests, so its ID remap has fewer slots than
// requests.
const rtFewIdSlaves = [
  SlaveCfg('s0', 5, 4, 0x00000, 0x10000),
  SlaveCfg('s1', 1, 4, 0x10000, 0x10000),
];

// s1 has 4 slave IDs for 8 requests: one kept for each of two real-time
// masters, and two for the other masters.
const rtFewIdSlaves2 = [
  SlaveCfg('s0', 5, 4, 0x00000, 0x10000),
  SlaveCfg('s1', 2, 8, 0x10000, 0x10000),
];

Burst rtRead(int id, int addr, int len, {int burst = 1}) =>
    Burst(id: id, write: false, addr: addr, len: len, size: 2, burst: burst);

Burst rtWrite(int id, int addr, int len, {int burst = 1}) => Burst(
  id: id,
  write: true,
  addr: addr,
  len: len,
  size: 2,
  burst: burst,
  data: [for (var i = 0; i <= len; i++) (addr << 8) + i + id * 0x1000000],
  strb: List.filled(len + 1, 0xf),
);

// An in order subordinate: one read beat per cycle, and one B for each write
// after its last W beat. [bResp] gives the B code by the address of the
// request.
class DetMem {
  final String p;
  final WordMemory mem = WordMemory(busBytes);
  final List<(Burst, int)> reads = [];
  final List<Burst> writes = [];
  final int Function(int addr) bResp;
  late final Source r;
  late final Source b;
  final Queue<Map<String, int>> _beats = Queue();
  final Queue<Burst> _aw = Queue();
  final Queue<Map<String, int>> _b = Queue();

  DetMem(Sim s, this.p, Random rng, {this.bResp = _okay}) {
    Burst req(String ch, Map<String, int> f, bool write) => Burst(
      id: f['${p}_${ch}ID']!,
      write: write,
      addr: f['${p}_${ch}ADDR']!,
      len: f['${p}_${ch}LEN']!,
      size: f['${p}_${ch}SIZE']!,
      burst: f['${p}_${ch}BURST']!,
    );
    List<String> fields(String ch) => [
      for (final f in ['ID', 'ADDR', 'LEN', 'SIZE', 'BURST', 'LOCK'])
        '${p}_$ch$f',
    ];
    Sink(s, '${p}_ARVALID', '${p}_ARREADY', fields('AR'), rng, (f) {
      final x = req('AR', f, false);
      reads.add((x, f['${p}_ARLOCK']!));
      final addrs = beatAddrs(x.addr, x.len, x.size, x.burst);
      for (var i = 0; i <= x.len; i++) {
        _beats.add({
          '${p}_RID': x.id,
          '${p}_RDATA': mem.read(addrs[i]),
          '${p}_RRESP': 0,
          '${p}_RLAST': i == x.len ? 1 : 0,
        });
      }
    });
    Sink(s, '${p}_AWVALID', '${p}_AWREADY', fields('AW'), rng, (f) {
      final x = req('AW', f, true);
      writes.add(x);
      _aw.add(x);
    });
    Sink(s, '${p}_WVALID', '${p}_WREADY', ['${p}_WLAST'], rng, (f) {
      if (f['${p}_WLAST'] == 1) {
        final x = _aw.removeFirst();
        _b.add({'${p}_BID': x.id, '${p}_BRESP': bResp(x.addr)});
      }
    });
    r = Source(s, '${p}_RVALID', '${p}_RREADY', rng);
    b = Source(s, '${p}_BVALID', '${p}_BREADY', rng);
    s.onFall(() {
      if (r.queue.isEmpty && _beats.isNotEmpty) {
        r.queue.add(_beats.removeFirst());
      }
      if (b.queue.isEmpty && _b.isNotEmpty) b.queue.add(_b.removeFirst());
    });
  }
}

int _okay(int addr) => 0;

// Waits of the reads of one master, from ARVALID to the first R beat.
class RtWait {
  int now = 0;
  int? start;
  final List<int> waits = [];

  RtWait(Sim s, String p) {
    s.onRise(() {
      now++;
      if (start == null && s.pre('${p}_ARVALID') == 1) start = now;
      if (start != null &&
          s.pre('${p}_RVALID') == 1 &&
          s.pre('${p}_RREADY') == 1) {
        waits.add(now - start!);
        start = null;
      }
    });
  }
}

// Waits of the reads of one master that has more than one read in flight,
// from the first ARVALID of each read to its first R beat, by ID.
class RtWaitById {
  int now = 0;
  final Map<int, int> start = {};
  final List<int> waits = [];

  RtWaitById(Sim s, String p) {
    s.onRise(() {
      now++;
      if (s.pre('${p}_ARVALID') == 1) {
        start.putIfAbsent(s.pre('${p}_ARID'), () => now);
      }
      if (s.pre('${p}_RVALID') == 1 && s.pre('${p}_RREADY') == 1) {
        final t0 = start.remove(s.pre('${p}_RID'));
        if (t0 != null) waits.add(now - t0);
      }
    });
  }
}

HarborFabricMaster rtFabricMaster(MasterCfg m) => HarborFabricMaster(
  name: m.name,
  interface: Axi4Interface(
    addressWidth: addrW,
    dataWidth: dataW,
    idWidth: m.idWidth,
  ),
  realtime: m.realtime,
  writeStallFree: true,
);

Future<void> rtTiming(
  HarborFabricTopology t,
  List<MasterCfg> masters,
  List<SlaveCfg> slaves,
  int cap, {
  int shift = 0,
  int rtIds = 1,
}) async {
  final shell = FabricShell(
    t,
    masters: masters,
    slaves: slaves,
    realtimeBurstCap: cap,
  );
  final sim = Sim(shell);
  final rng = Random(3);
  final mgr = {
    for (final m in masters)
      m.name: AxiManager(
        sim,
        m.name,
        rng,
        awIdle: 0,
        wIdle: 0,
        arIdle: 0,
        stall: 0,
      ),
  };
  final mems = {
    for (final s in slaves)
      if (!s.lite) s.name: DetMem(sim, s.name, rng),
  };
  final liteErrors = <String>[];
  for (final s in slaves.where((s) => s.lite)) {
    AxiMemory(
      sim,
      s.name,
      rng,
      busBytes: busBytes,
      outstanding: 1,
      errors: liteErrors,
      stall: 0,
      lite: true,
    );
  }
  final rtNames = [
    for (final m in masters)
      if (m.realtime) m.name,
  ];
  final others = [
    for (final m in masters)
      if (!m.realtime) m.name,
  ];
  // [rtIds] reads of each real-time master go out at once, each with its
  // own ID.
  final waits = {
    for (final n in rtNames)
      n: rtIds == 1 ? RtWait(sim, n).waits : RtWaitById(sim, n).waits,
  };
  await sim.start();
  Simulator.setMaxSimTime(8000000);

  // The other masters hammer every full slave with 256 beat reads.
  for (var i = 0; i < 12; i++) {
    for (final n in others) {
      for (var si = 0; si < slaves.length; si++) {
        if (slaves[si].lite) continue;
        final base = slaves[si].base + (n == others.first ? 0 : 0x4000);
        mgr[n]!.read(rtRead(i % 8, base + (i % 3) * 0x800, 255));
      }
    }
  }
  const reads = 24;
  for (var i = 0; i < reads; i++) {
    await sim.cycles(37 + (i * 11) % 29 + shift);
    final s = slaves[i % slaves.length];
    for (final (k, n) in rtNames.indexed) {
      for (var j = 0; j < rtIds; j++) {
        final x = i * rtIds + j;
        mgr[n]!.read(
          rtRead(x % 4, s.base + 0x8000 + k * 0x1000 + x * 0x40, 15),
        );
      }
    }
    await waitUntil(
      sim,
      () => rtNames.every((n) => mgr[n]!.rBeats.length == (i + 1) * 16 * rtIds),
      limit: 20000,
    );
  }
  await waitUntil(
    sim,
    () => mgr.values.every((m) => m.rBeats.length == m.readBeatsExpected),
    limit: 200000,
  );
  await sim.stop();

  final lite = slaves.any((s) => s.lite);
  final bound = HarborFabric.realtimeWaitBound(
    kind: HarborFabricKind.axi4,
    masters: [for (final m in masters) rtFabricMaster(m)],
    cap: cap,
    slaveOutstanding: slaves.map((s) => s.outstanding).reduce(max),
    sharedSlaves: t == HarborFabricTopology.shared ? slaves.length : 1,
    realtimeBeats: 16,
    pathCycles: HarborFabric.pathCyclesOf(
      kind: HarborFabricKind.axi4,
      pipeline: harnessPipeline,
      liteSlave: lite,
      memoryPorts: 0,
    ),
    pipeline: harnessPipeline,
    liteSlave: lite,
    // The ID width of a slave with fewer slave IDs than requests, if any.
    slaveIdWidth: [
      for (final s in slaves)
        if (!s.lite && 1 << s.idWidth < s.outstanding) s.idWidth,
    ].fold<int>(slaves.map((s) => s.idWidth).reduce(max), min),
    fullIdWidth: HarborAxi4Fabric.fullIdWidthOf([
      for (final m in masters) rtFabricMaster(m),
    ]),
  );
  final worst = waits.values.map((w) => w.reduce(max)).reduce(max);
  // ignore: avoid_print
  print(
    'axi4 ${harnessPipeline.name} ${t.name} ${slaves.length} slaves '
    '${rtNames.length} rt${rtIds > 1 ? ' $rtIds ids' : ''} shift $shift: '
    'worst wait $worst, bound $bound',
  );
  for (final w in waits.values) {
    must(w.length, reads * rtIds);
  }
  must(liteErrors, isEmpty);
  expect(worst, lessThanOrEqualTo(bound));
  for (final m in mems.values) {
    for (final (x, _) in m.reads) {
      // A burst of a master that is not real-time is at most the cap.
      final fromRt = x.id >> 3 < rtNames.length;
      if (!fromRt) expect(x.beats, lessThanOrEqualTo(cap), reason: '$x');
    }
  }
}

/// Real-time master `ra` streams back-to-back reads on ID 0, and master `a`
/// on IDs 0 to 2, at s0, which has 4 slave IDs for 8 requests. They hold
/// their slave IDs for as long as they stream. Real-time master `rb` sends
/// reads with new IDs, one at a time, and each must reach its first beat
/// within the bound.
Future<void> rtStreamTiming(HarborFabricTopology t) async {
  const masters = [
    MasterCfg('ra', 3, 2, realtime: true),
    MasterCfg('rb', 3, 4, realtime: true),
    MasterCfg('a', 3, 8),
  ];
  const slaves = [SlaveCfg('s0', 2, 8, 0x00000, 0x10000)];
  final shell = FabricShell(
    t,
    masters: masters,
    slaves: slaves,
    realtimeBurstCap: rtCap,
  );
  final sim = Sim(shell);
  final rng = Random(5);
  final mgr = {
    for (final m in masters)
      m.name: AxiManager(
        sim,
        m.name,
        rng,
        awIdle: 0,
        wIdle: 0,
        arIdle: 0,
        stall: 0,
      ),
  };
  DetMem(sim, 's0', rng);
  final wait = RtWait(sim, 'rb');
  await sim.start();
  Simulator.setMaxSimTime(8000000);
  for (var i = 0; i < 400; i++) {
    mgr['ra']!.read(rtRead(0, 0x1000 + (i % 32) * 0x40, 15));
    mgr['a']!.read(rtRead(i % 3, 0x4000 + (i % 32) * 0x40, 7));
  }
  const reads = 12;
  for (var i = 0; i < reads; i++) {
    await sim.cycles(29 + (i * 7) % 17);
    mgr['rb']!.read(rtRead(1 + i % 3, 0x8000 + i * 0x40, 15));
    await waitUntil(
      sim,
      () => mgr['rb']!.rBeats.length == (i + 1) * 16,
      limit: 20000,
    );
  }
  must(mgr['ra']!.rBeats.length, lessThan(400 * 16));
  must(mgr['a']!.rBeats.length, lessThan(400 * 8));
  await sim.stop();
  final bound = HarborFabric.realtimeWaitBound(
    kind: HarborFabricKind.axi4,
    masters: [for (final m in masters) rtFabricMaster(m)],
    cap: rtCap,
    slaveOutstanding: 8,
    realtimeBeats: 16,
    pathCycles: HarborFabric.pathCyclesOf(
      kind: HarborFabricKind.axi4,
      pipeline: harnessPipeline,
      memoryPorts: 0,
    ),
    pipeline: harnessPipeline,
    slaveIdWidth: 2,
    fullIdWidth: HarborAxi4Fabric.fullIdWidthOf([
      for (final m in masters) rtFabricMaster(m),
    ]),
  );
  final worst = wait.waits.reduce(max);
  // ignore: avoid_print
  print(
    'axi4 ${harnessPipeline.name} ${t.name} rt stream: worst wait $worst, '
    'bound $bound',
  );
  must(wait.waits.length, reads);
  expect(worst, lessThanOrEqualTo(bound));
}

/// Registers the real-time timing cases of level [p]: the real-time read
/// wait under the bound with an AXI4-Lite slave, with a slave that keeps a
/// slave ID, and with the real-time reads moved against the long bursts of
/// the other masters. The wait depends on how many pieces the slave holds
/// ahead of the read, so each start phase is a case of its own. One test
/// file per level keeps each file under the test timeout.
void rtTimingSuite(HarborFabricPipeline p) {
  tearDown(() async => Simulator.reset());

  group(p.name, () {
    setUp(() => harnessPipeline = p);
    tearDown(() => harnessPipeline = HarborFabricPipeline.balanced);

    for (final t in HarborFabricTopology.values) {
      test(
        'axi4 ${t.name}, a real-time master reads an AXI4-Lite slave',
        () async {
          await rtTiming(t, rtMasters, rtLiteSlaves, rtCap);
        },
      );
    }
    for (final t in HarborFabricTopology.values) {
      // The slave keeps one slave ID for the real-time masters.
      test('axi4 ${t.name}, a slave with fewer IDs than requests', () async {
        await rtTiming(t, rtMasters, rtFewIdSlaves, rtCap);
      });
      test('axi4 ${t.name}, two real-time masters each keep a slave '
          'ID', () async {
        await rtTiming(t, rtMasters2, rtFewIdSlaves2, rtCap);
      });
      test('axi4 ${t.name}, a real-time master with new IDs while another '
          'streams on one ID', () async {
        await rtStreamTiming(t);
      });
      // The bound assumes one ID in flight per real-time master at a slave
      // with a kept slave ID. This case sends two and checks the bound
      // anyway.
      test('axi4 ${t.name}, a real-time master with two IDs in flight at '
          'a kept slave ID', () async {
        await rtTiming(t, rtMasters, rtFewIdSlaves, rtCap, rtIds: 2);
      });
    }
    for (var shift = 1; shift <= 6; shift++) {
      test('axi4 shared, 2 slaves, reads moved by $shift cycles', () async {
        await rtTiming(
          HarborFabricTopology.shared,
          rtMasters,
          rtTwoSlaves,
          rtCap,
          shift: shift,
        );
      });
    }
  });
}
