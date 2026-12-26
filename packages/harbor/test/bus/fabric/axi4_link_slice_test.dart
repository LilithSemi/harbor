// HarborAxi4LinkSlice: each channel group through flops at full rate, alone
// and on the legs between channel fabrics and a converge fabric.

import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../port/memory_harness.dart';
import '../port/port_harness.dart';
import 'axi4_fabric_harness.dart';

class _SliceShell extends BridgeModule {
  _SliceShell([HarborLinkSliceChannels channels = HarborLinkSliceChannels.all])
    : super('SliceShell', name: 'shell') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final up = Axi4Interface(addressWidth: addrW, dataWidth: dataW, idWidth: 4);
    final down = up.clone();
    exposeInterface(this, up, 'm', PairDirection.fromProvider);
    exposeInterface(this, down, 's', PairDirection.fromConsumer);
    HarborAxi4LinkSlice(
      clk: input('clk'),
      reset: input('reset'),
      manager: up,
      subordinate: down,
      channels: channels,
    );
  }
}

// Channel primary has m0 and m1, channel dma has m2. Both reach s0 through
// a converge fabric. Only primary reaches s1.
const _masters = [
  MasterCfg('m0', 2, 4),
  MasterCfg('m1', 3, 8),
  MasterCfg('m2', 2, 4),
];
const _slaves = [
  SlaveCfg('s0', 5, 8, 0x00000, 0x10000),
  SlaveCfg('s1', 3, 4, 0x10000, 0x10000),
];

class _ConvergeShell extends BridgeModule {
  _ConvergeShell({
    required HarborLinkSliceChannels? slice,
    required HarborFabricPipeline pipeline,
    required bool registered,
  }) : super('ConvergeShell', name: 'shell') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final clk = input('clk');
    final reset = input('reset');
    PairInterface intf(int idWidth) =>
        Axi4Interface(addressWidth: addrW, dataWidth: dataW, idWidth: idWidth);
    HarborFabricModule build(
      List<HarborFabricMaster> ms,
      List<HarborFabricSlave> ss,
    ) => HarborFabric.build(
      kind: HarborFabricKind.axi4,
      topology: HarborFabricTopology.shared,
      clk: clk,
      reset: reset,
      masters: ms,
      slaves: ss,
      pipeline: pipeline,
      registerResponses: registered,
    );
    HarborFabricMaster master(MasterCfg m) {
      final i = intf(m.idWidth);
      exposeInterface(this, i, m.name, PairDirection.fromProvider);
      return HarborFabricMaster(
        name: m.name,
        interface: i,
        outstanding: m.outstanding,
        memory: true,
      );
    }

    HarborFabricSlave slave(SlaveCfg s, PairInterface i) => HarborFabricSlave(
      name: s.name,
      range: BusAddressRange(s.base, s.size),
      interface: i,
      outstanding: s.outstanding,
      memory: true,
    );
    final s0 = intf(_slaves[0].idWidth);
    exposeInterface(this, s0, 's0', PairDirection.fromConsumer);
    final s1 = intf(_slaves[1].idWidth);
    exposeInterface(this, s1, 's1', PairDirection.fromConsumer);

    // The leg of a channel to the converge fabric, and the port the
    // converge fabric sees.
    (PairInterface, PairInterface) leg(String c) {
      final up = s0.clone();
      if (slice == null) return (up, up);
      final down = up.clone();
      HarborAxi4LinkSlice(
        clk: clk,
        reset: reset,
        manager: up,
        subordinate: down,
        name: '${c}_slice',
        channels: slice,
      );
      return (up, down);
    }

    final (pUp, pDown) = leg('primary');
    final (dUp, dDown) = leg('dma');
    final fs = [
      build(
        [master(_masters[0]), master(_masters[1])],
        [slave(_slaves[0], pUp), slave(_slaves[1], s1)],
      ),
      build([master(_masters[2])], [slave(_slaves[0], dUp)]),
      build(
        [
          for (final (c, i) in [('primary', pDown), ('dma', dDown)])
            HarborFabricMaster(
              name: c,
              interface: i,
              outstanding: _slaves[0].outstanding,
              memory: true,
            ),
        ],
        [slave(_slaves[0], s0)],
      ),
    ];
    createPort('bus_error', PortDirection.output);
    output('bus_error') <= fs.map((f) => f.busError).reduce((a, b) => a | b);
    createPort('timeout_count', PortDirection.output, width: 8);
    output('timeout_count') <= Const(0, width: 8);
  }
}

// Sends [n] beats into channel [ch] of a slice with [channels] and checks
// that the other side gets every field of them all, in order, once each.
// With no stall, a beat must come out on every cycle after the first, one
// cycle after it went in, or in the same cycle when [channels] leaves [ch]
// as wires.
Future<void> _alone(
  String ch, {
  required double stall,
  HarborLinkSliceChannels channels = HarborLinkSliceChannels.all,
  int n = 200,
}) async {
  final sim = Sim(_SliceShell(channels));
  final rng = Random(ch.codeUnitAt(0) * 7 + ch.length + (stall * 100).round());
  final fwd = HarborAxi4LinkSlice.forward.contains(ch);
  final sliced = fwd ? channels.slicesRequests : channels.slicesResponses;
  final (from, to) = fwd ? ('m', 's') : ('s', 'm');
  final ports = Axi4Interface(
    addressWidth: addrW,
    dataWidth: dataW,
    idWidth: 4,
  ).getPorts([fwd ? PairDirection.fromProvider : PairDirection.fromConsumer]);
  final fields = {
    for (final e in ports.entries)
      if ((ch.length == 2 ? e.key.startsWith(ch) : e.key[0] == ch) &&
          e.key != '${ch}VALID')
        e.key: e.value.width,
  };
  int pick(int w) => w > 30
      ? (rng.nextInt(1 << 30) << (w - 30)) | rng.nextInt(1 << (w - 30))
      : rng.nextInt(1 << w);
  final want = [
    for (var i = 0; i < n; i++)
      {for (final e in fields.entries) e.key: pick(e.value)},
  ];
  var cycle = 0;
  sim.onRise(() => cycle++);
  final src = Source(
    sim,
    '${from}_${ch}VALID',
    '${from}_${ch}READY',
    rng,
    idle: stall,
  );
  final sent = <int>[];
  src.onFire = (_) => sent.add(cycle);
  for (final w in want) {
    src.queue.add({for (final e in w.entries) '${from}_${e.key}': e.value});
  }
  final got = <Map<String, int>>[];
  final at = <int>[];
  final outs = [for (final f in fields.keys) '${to}_$f'];
  Sink(
    sim,
    '${to}_${ch}VALID',
    '${to}_${ch}READY',
    outs,
    rng,
    (f) {
      got.add({for (final k in fields.keys) k: f['${to}_$k']!});
      at.add(cycle);
    },
    stall: stall,
    latchOnFall: sliced,
  );
  final errors = <String>[];
  StableCheck(sim, '${to}_${ch}VALID', '${to}_${ch}READY', outs, errors);
  await sim.start();
  await waitUntil(sim, () => got.length >= n, limit: 20 * n);
  await sim.cycles(8);
  await sim.stop();
  must(errors, isEmpty);
  must(got, want);
  if (stall == 0) {
    for (var i = 1; i < n; i++) {
      must(at[i], at[i - 1] + 1, reason: 'a bubble before beat $i');
    }
    for (var i = 0; i < n; i++) {
      must(at[i] - sent[i], sliced ? 1 : 0, reason: 'the latency of beat $i');
    }
  }
}

// True when [s] comes from a flop through wires and inverters only, inside
// [m].
bool _fromFlop(Logic s, Module m) {
  for (;;) {
    final p = s.parentModule;
    if (p is Sequential && s.isOutput) return true;
    if (p == m && s.isInput) return false;
    if ((p is BusSubset || p is Concat || p is NotGate) && s.isOutput) {
      return p!.inputs.values.every((i) => _fromFlop(i, m));
    }
    final src = s.srcConnection;
    if (src == null) return s is Const;
    s = src;
  }
}

// Random traffic from every master with R and B backpressure, several IDs
// in flight. Phase one writes each master's own pages, phase two reads
// them back.
Future<void> _converge({
  required HarborLinkSliceChannels? slice,
  bool registered = false,
  required HarborFabricPipeline pipeline,
  required int seed,
}) async {
  final b = await Bench.start(
    HarborFabricTopology.shared,
    masters: _masters,
    slaves: _slaves,
    seed: seed,
    shell: _ConvergeShell(
      slice: slice,
      pipeline: pipeline,
      registered: registered,
    ),
  );
  final rng = Random(seed * 31 + 7);
  List<SlaveCfg> reach(int mi) => mi == 2 ? [_slaves[0]] : _slaves;
  Burst next(MasterCfg cfg, {required bool write}) => BurstGen(
    rng,
    busBytes: busBytes,
    idWidth: cfg.idWidth,
    span: 0x1000,
    long: 0.02,
  ).next(write: write);
  for (var k = 0; k < 40; k++) {
    for (var mi = 0; mi < _masters.length; mi++) {
      final cfg = _masters[mi];
      final s = reach(mi)[rng.nextInt(reach(mi).length)];
      b.managers[cfg.name]!.write(
        moved(next(cfg, write: true), s.base + mi * 0x1000),
      );
      b.managers[cfg.name]!.read(
        moved(next(cfg, write: false), s.base + 4 * 0x1000),
      );
    }
  }
  await b.drain();
  for (var k = 0; k < 40; k++) {
    for (var mi = 0; mi < _masters.length; mi++) {
      final s = reach(mi)[rng.nextInt(reach(mi).length)];
      b.managers[_masters[mi].name]!.read(
        moved(
          next(_masters[mi], write: false),
          s.base + rng.nextInt(_masters.length) * 0x1000,
        ),
      );
    }
  }
  await b.drain();
  await b.sim.stop();

  final golden = b.golden();
  final errors = [...b.errors];
  for (final cfg in _masters) {
    final m = b.managers[cfg.name]!;
    errors
      ..addAll(checkWrites(cfg.name, m.awOrder, m.bResp, (_) => 0))
      ..addAll(
        checkReads(
          cfg.name,
          m.arOrder,
          m.rBeats,
          (x) => (
            0,
            [
              for (final a in beatAddrs(x.addr, x.len, x.size, x.burst))
                golden[b.slaveOf(x.addr)!].read(a),
            ],
          ),
        ),
      );
  }
  for (var i = 0; i < _slaves.length; i++) {
    errors.addAll(diffMemory(golden[i], b.memories[_slaves[i].name]!.mem));
  }
  must(errors.take(20).toList(), isEmpty);
  must(b.busError(), 0);
}

void main() {
  tearDown(Simulator.reset);

  for (final channels in HarborLinkSliceChannels.values) {
    for (final ch in [
      ...HarborAxi4LinkSlice.forward,
      ...HarborAxi4LinkSlice.back,
    ]) {
      for (final stall in [0.0, 0.4]) {
        test(
          '${channels.name} slice: $ch alone, stall $stall',
          () => isolated(() => _alone(ch, stall: stall, channels: channels)),
          timeout: const Timeout(Duration(minutes: 3)),
        );
      }
    }
  }

  for (final channels in HarborLinkSliceChannels.values) {
    test('${channels.name} slice: the outputs of its channels come from '
        'flops', () async {
      final shell = _SliceShell(channels);
      await shell.build();
      final slice = shell.subModules.whereType<HarborAxi4LinkSlice>().single;
      bool sliced(String port) {
        final p = port.substring(2);
        return p.startsWith('B') || p.startsWith('R')
            ? channels.slicesResponses
            : channels.slicesRequests;
      }

      final wrong = [
        for (final o in slice.outputs.values)
          if (_fromFlop(o, slice) != sliced(o.name)) o.name,
      ];
      expect(slice.outputs, hasLength(37));
      expect(wrong, isEmpty);
      expect(
        slice.definitionName,
        channels == HarborLinkSliceChannels.all
            ? 'HarborAxi4LinkSlice_a20_d32_i4'
            : 'HarborAxi4LinkSlice_${channels.name}_a20_d32_i4',
      );
    });
  }

  test('pathCyclesOf counts one cycle per channel group of a slice', () {
    const groups = {
      HarborLinkSliceChannels.responses: 1,
      HarborLinkSliceChannels.requests: 1,
      HarborLinkSliceChannels.all: 2,
    };
    for (final p in HarborFabricPipeline.values) {
      for (final MapEntry(key: channels, value: cycles) in groups.entries) {
        expect(
          HarborFabric.pathCyclesOf(
            kind: HarborFabricKind.axi4,
            pipeline: p,
            fabrics: 2,
            linkSlices: 1,
            linkSliceChannels: channels,
          ),
          HarborFabric.pathCyclesOf(
                kind: HarborFabricKind.axi4,
                pipeline: p,
                fabrics: 2,
              ) +
              cycles,
        );
      }
    }
  });

  test('the slice takes only AXI4 ports of one shape', () {
    final a = Axi4Interface(addressWidth: 20, dataWidth: 32, idWidth: 4);
    final clk = Logic();
    final reset = Logic();
    expect(
      () => HarborAxi4LinkSlice(
        clk: clk,
        reset: reset,
        manager: a,
        subordinate: Axi4Interface(addressWidth: 20, dataWidth: 32, idWidth: 5),
      ),
      throwsArgumentError,
    );
    expect(
      () => HarborAxi4LinkSlice(
        clk: clk,
        reset: reset,
        manager: WishboneInterface(
          const WishboneConfig(addressWidth: 20, dataWidth: 32),
        ),
        subordinate: a,
      ),
      throwsArgumentError,
    );
  });

  for (final pipeline in HarborFabricPipeline.values) {
    for (final slice in [null, HarborLinkSliceChannels.all]) {
      test(
        '${pipeline.name} converge traffic, slice ${slice?.name ?? 'off'}',
        () => isolated(
          () => _converge(slice: slice, pipeline: pipeline, seed: 3),
        ),
        timeout: const Timeout(Duration(minutes: 5)),
      );
    }
  }
  for (final (slice, registered) in [
    (HarborLinkSliceChannels.responses, false),
    (HarborLinkSliceChannels.requests, false),
    (null, true),
    (HarborLinkSliceChannels.requests, true),
  ]) {
    test(
      'balanced converge traffic, slice ${slice?.name ?? 'off'}'
      '${registered ? ', registered responses' : ''}',
      () => isolated(
        () => _converge(
          slice: slice,
          pipeline: HarborFabricPipeline.balanced,
          registered: registered,
          seed: 3,
        ),
      ),
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
}
