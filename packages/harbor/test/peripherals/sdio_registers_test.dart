import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../bus/port/memory_harness.dart';
import '../bus/port/port_harness.dart';
import '../util/reg_bus.dart';
import '../util/register_walk.dart';
import 'sdio_adma_bench.dart' show admaFourBitBlock, admaResp48;
import 'sdio_reference.dart';

const _power = HarborSdioConfig(
  maxBusWidth: HarborSdioBusWidth.eight,
  maxSpeed: HarborSdioSpeed.defaultSpeed,
  sampleReadOnFall: true,
  cardPowerSwitch: true,
  cardPowerActiveLow: true,
);

final _cases = <(String, HarborSdioConfig, int, HarborFabricKind)>[
  ('sd', const HarborSdioConfig.sd(), 32, HarborFabricKind.wishbone),
  ('sd', const HarborSdioConfig.sd(), 64, HarborFabricKind.wishbone),
  ('power switch, fixed fall, 8-bit', _power, 32, HarborFabricKind.wishbone),
  ('sd', const HarborSdioConfig.sd(), 32, HarborFabricKind.axi4),
  ('sd', const HarborSdioConfig.sd(), 64, HarborFabricKind.tilelink),
];

// The walk starts each access in the clock after the last one ends. A direct
// Wishbone port waits for STB to drop, so the walk runs on AXI4 and
// TileLink.
final _walkCases = <(String, HarborSdioConfig, int, HarborFabricKind)>[
  ('sd', const HarborSdioConfig.sd(), 32, HarborFabricKind.axi4),
  ('sd', const HarborSdioConfig.sd(), 64, HarborFabricKind.tilelink),
  ('power switch, fixed fall, 8-bit', _power, 32, HarborFabricKind.axi4),
];

// The live fields with a known value after reset. The pad levels and the
// card detect come from the bench.
Map<String, int> _liveReset(HarborRegisterMap map) => {
  for (final r in map.registers)
    if (r.name != 'DIAG')
      for (final f in r.fields)
        if (f.source == HarborFieldSource.live &&
            f.access.readable &&
            f.name != 'CARD_PRESENT')
          '${r.name}.${f.name}': f.reset,
};

/// One controller with its register port on `bus_*`, its ADMA inputs low and
/// fixed SD pad levels.
class _Top extends BridgeModule {
  _Top(BridgeModule dut) : super('SdioWalkTop_${dut.definitionName}') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    addSubModule(dut);
    dut.input('clk').srcConnection! <= input('clk');
    dut.input('reset').srcConnection! <= input('reset');
    pullUpInterface(dut.interface('bus'), newIntfName: 'bus');
    for (final e in dut.inputs.entries) {
      final w = e.value.width;
      final v = switch (e.key) {
        'sd_cmd_in' => 1,
        'sd_dat_in' => (1 << w) - 1,
        _ => 0,
      };
      if (e.key.startsWith('dma_') || e.key.startsWith('sd_')) {
        e.value.srcConnection! <= Const(v, width: w);
      }
    }
  }
}

/// Walks one controller, old or new, and returns its latencies and errors.
Future<RegisterWalk> _walk(
  BridgeModule sdio,
  HarborRegisterMap map,
  int dataWidth,
) async {
  final dut = _Top(sdio);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  dut.input('clk').srcConnection! <= clk;
  dut.input('reset').srcConnection! <= reset;
  final bus = RegBus.attach(dut, clk);
  await dut.build();
  // CMD starts a command and the ADMA, so the walk leaves it out.
  final walk = RegisterWalk(
    map,
    bus,
    clk: clk,
    liveReset: _liveReset(map),
    skip: {'CMD'},
    // On a 32-bit bus the second word of each slot gives its register.
    holeLimit: dataWidth == 32 ? 0 : 64,
  );
  await walk.start(reset);
  await walk.run();
  await Simulator.endSimulation();
  await Simulator.reset();
  return walk;
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final (label, config, dw, kind) in _walkCases) {
    test(
      'the controller matches its map, $label, $dw-bit ${kind.name}',
      () async {
        final map = harborSdioRegisters(config: config);
        final old = await _walk(
          SdioReference(
            baseAddress: 0,
            config: config,
            fabricKind: kind,
            busDataWidth: dw,
          ),
          map,
          dw,
        );
        final now = await _walk(
          HarborSdioController(
            baseAddress: 0,
            config: config,
            fabricKind: kind,
            busDataWidth: dw,
          ),
          map,
          dw,
        );
        final keys = {
          for (final r in map.registers)
            if (r.name != 'CMD') r.name,
          if (dw == 64) 'hole',
        };
        for (final (what, a, b) in [
          ('read', old.readLatencies, now.readLatencies),
          ('write', old.writeLatencies, now.writeLatencies),
        ]) {
          expect(b.keys.toSet(), keys, reason: '$what keys');
          expect(b, a, reason: '$what latency');
          final clocks = kind == HarborFabricKind.axi4 ? 6 : 5;
          b.forEach(
            (k, v) => expect(v, {clocks}, reason: '$what latency of $k'),
          );
        }
        for (final (what, m) in [
          ('read', now.readErrors),
          ('write', now.writeErrors),
        ]) {
          m.forEach((k, v) => expect(v, {false}, reason: '$what err of $k'));
        }
      },
    );
  }

  for (final (label, config, dw, kind) in _cases) {
    test('the new decode equals the old one on each edge, $label, '
        '$dw-bit ${kind.name}', () async {
      final b = await _PairBench.start(config, dw, dw + 3, kind);
      await b.run(500);

      expect(b.mismatches.take(20), isEmpty);
      expect(b.commands, greaterThan(10), reason: 'commands sent');
      expect(b.pops, greaterThan(0), reason: 'DATA reads that pop a word');
      await b.sim.stop();
    });
  }

  test('a 32-bit bus gives each register at its slot offset plus 4', () async {
    final b = await _PairBench.start(
      const HarborSdioConfig.sd(),
      32,
      5,
      HarborFabricKind.wishbone,
    );
    b.stir = false;
    await b.bus.write(0x54, 0x123);
    await b.sim.cycles(1);
    expect(await b.bus.read(0x50), 0x123);
    await b.sim.cycles(1);
    expect(await b.bus.read(0x54), 0x123);
    expect(b.mismatches, isEmpty);
    await b.sim.stop();
  });
}

/// The controller before its decode came from the map and the one after
/// it, on one register bus, one memory and one set of SD pad inputs. The
/// memory answers the old ADMA, and the new ADMA sees the same answers.
/// Output `o_<name>` is the old one, `n_<name>` the new one.
class _Pair extends BridgeModule {
  final List<String> compared = [];
  late final HarborSdioController now;

  _Pair(HarborSdioConfig config, int dw, HarborFabricKind kind)
    : super('SdioPair_${config.maxBusWidth.width}_${dw}_${kind.name}') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final lanes = config.maxBusWidth.width;
    createPort('sd_cmd_in', PortDirection.input);
    createPort('sd_dat_in', PortDirection.input, width: lanes);
    createPort('sd_cd', PortDirection.input);
    final old = addSubModule(
      SdioReference(
        baseAddress: 0,
        config: config,
        fabricKind: kind,
        busDataWidth: dw,
        dmaDataWidth: dw,
        name: 'old',
      ),
    );
    now = addSubModule(
      HarborSdioController(
        baseAddress: 0,
        config: config,
        fabricKind: kind,
        busDataWidth: dw,
        dmaDataWidth: dw,
        name: 'now',
      ),
    );
    final shell = addSubModule(
      MemSlaveShell(
        HarborMemoryWaistConfig(
          addressWidth: 32,
          dataWidth: dw,
          outstanding: 4,
        ),
        kind: kind,
      ),
    );
    for (final m in <BridgeModule>[old, now, shell]) {
      m.input('clk').srcConnection! <= input('clk');
      m.input('reset').srcConnection! <= input('reset');
    }
    for (final m in <BridgeModule>[old, now]) {
      for (final p in ['sd_cmd_in', 'sd_dat_in', 'sd_cd']) {
        m.input(p).srcConnection! <= input(p);
      }
    }
    connectInterfaces(old.interface('dma'), shell.interface('bus'));
    pullUpInterface(shell.interface('mem'), newIntfName: 'mem');
    pullUpInterface(now.interface('bus'), newIntfName: 'bus');
    for (final p in old.inputs.keys) {
      if (p.startsWith('bus_')) {
        old.input(p).srcConnection! <= now.input(p).srcConnection!;
      } else if (p.startsWith('dma_')) {
        now.input(p).srcConnection! <= old.input(p).srcConnection!;
      }
    }
    for (final MapEntry(key: n, value: o) in old.outputs.entries) {
      addOutput('o_$n', width: o.width) <= o;
      addOutput('n_$n', width: o.width) <= now.output(n);
      compared.add(n);
    }
  }
}

class _PairBench {
  final _Pair dut;
  final Sim sim;
  final RegBus bus;
  final Random rng;
  final int dw;
  final int lanes;
  final List<String> mismatches = [];
  bool stir = true;
  int cycle = 0;
  int commands = 0;
  int pops = 0;
  List<int>? _block;
  List<int>? _resp;
  final List<int> _cmdFeed = [];
  late final Logic _cmdState;
  final List<int> _feed = [];
  int _sdClk = 0;
  late final Logic _rwait;

  _PairBench(this.dut, this.sim, this.bus, this.rng, this.dw, this.lanes);

  int _out(String n) {
    final v = dut.output(n).value;
    return v.isValid ? v.toInt() : -1;
  }

  void _compare() {
    for (final n in dut.compared) {
      final a = _out('o_$n');
      final b = _out('n_$n');
      if (a != b) mismatches.add('cycle $cycle $n old $a new $b');
    }
  }

  // The card side: CMD and DAT change now and then, so commands get
  // answers, data blocks start and the checks find errors.
  void _stir() {
    if (rng.nextInt(6) == 0) sim.set('sd_cmd_in', rng.nextInt(4) == 0 ? 0 : 1);
    if (rng.nextInt(4) == 0) sim.set('sd_dat_in', rng.nextInt(1 << lanes));
    if (rng.nextInt(400) == 0) sim.set('sd_cd', rng.nextInt(2));
  }

  // The card side of a PIO read: the block starts once the engine hunts for
  // the start bit, one DAT group on each SD clock fall.
  void _card() {
    final c = _out('n_sd_clk');
    if (_block != null && _rwait.value == LogicValue.one) {
      _feed.addAll([..._block!, 0xF]);
      _block = null;
    }
    if (_sdClk == 1 && c == 0 && _feed.isNotEmpty) {
      sim.set('sd_dat_in', _feed.removeAt(0) | ((1 << lanes) - 1) & ~0xF);
    }
    if (_resp != null && _cmdState.value.toInt() == 2) {
      _cmdFeed.addAll([..._resp!, 1]);
      _resp = null;
    }
    if (_sdClk == 1 && c == 0 && _cmdFeed.isNotEmpty) {
      sim.set('sd_cmd_in', _cmdFeed.removeAt(0));
    }
    _sdClk = c;
  }

  Future<void> _wr(int addr, int data, {int? sel}) async {
    await bus.write(addr, data, sel: sel);
    await sim.cycles(1);
  }

  Future<int> _rd(int addr) async {
    final v = await bus.read(addr);
    await sim.cycles(1);
    return v;
  }

  // A PIO card read of one 16-byte block on a 4-bit bus, with DATA reads
  // while the words come in. Some responses have a bad end bit, CRC or
  // index, so the error bits set. Then INT_STATUS gets writes to single
  // byte lanes.
  Future<void> _pioRead() async {
    stir = false;
    sim.set('sd_cmd_in', 1);
    sim.set('sd_dat_in', (1 << lanes) - 1);
    await _wr(0x00, 0x211);
    await _wr(0x00, 0x11);
    for (var i = 0; i < 200 && (await _rd(0x08)) & 0x100 != 0; i++) {}
    for (final (a, v) in [(0x10, 0), (0x50, 16), (0x58, 1), (0x60, 0xFFF)]) {
      await _wr(a, v);
    }
    _resp = [...admaResp48()];
    if (rng.nextInt(4) == 0) _resp![_resp!.length - 1] = 0;
    _block = admaFourBitBlock([
      for (var i = 0; i < 4; i++) rng.nextInt(1 << 32),
    ]);
    final checks = rng.nextInt(3) == 0 ? 0 : 3 << 12;
    await _wr(0x18, 17 | (1 << 6) | (1 << 8) | (1 << 9) | checks);
    final end = cycle + 3000;
    while (cycle < end && (_block != null || _feed.isNotEmpty)) {
      // A response with an error ends the command with no data phase.
      final status = rng.nextBool();
      final v = await _rd(status ? 0x08 : 0x48);
      final idle = status && v & 0x100 == 0;
      if (_resp == null && _cmdFeed.isEmpty && _block != null && idle) break;
      await sim.cycles(rng.nextInt(8));
    }
    for (var i = 0; i < 6; i++) {
      await _rd(0x48);
    }
    for (var i = 0; i < 4; i++) {
      await _wr(0x60, rng.nextInt(1 << 12), sel: 1 << rng.nextInt(4));
      await _rd(0x60);
    }
    _block = null;
    _resp = null;
    _feed.clear();
    _cmdFeed.clear();
    stir = true;
  }

  static Future<_PairBench> start(
    HarborSdioConfig config,
    int dw,
    int seed,
    HarborFabricKind kind,
  ) async {
    final dut = _Pair(config, dw, kind);
    final sim = Sim(dut);
    final bus = RegBus.attach(dut, sim.clk);
    final errors = <String>[];
    WaistMemory(
      sim,
      'mem',
      Random(seed + 100),
      outstanding: 4,
      busBytes: dw ~/ 8,
      errors: errors,
      errBase: 0x3000,
    );
    await sim.start();
    Simulator.setMaxSimTime(1 << 40);
    bus.idle();
    final b = _PairBench(
      dut,
      sim,
      bus,
      Random(seed),
      dw,
      config.maxBusWidth.width,
    );
    sim.set('sd_cmd_in', 1);
    sim.set('sd_dat_in', (1 << b.lanes) - 1);
    Logic sig(String n) => dut.now.signals.firstWhere((s) => s.name == n);
    final accept = sig('cmd_accept');
    final pop = sig('rx_pop_cpu');
    b._rwait = sig('dat_is_rwait');
    b._cmdState = sig('cmd_state');
    sim.onFall(() {
      b.cycle++;
      if (accept.value == LogicValue.one) b.commands++;
      if (pop.value == LogicValue.one) b.pops++;
      b._compare();
      if (b.stir) b._stir();
      b._card();
    });
    return b;
  }

  // A value for a write to [offset], with more weight on values that make
  // the engine run.
  int _value(int offset) {
    final r = rng.nextInt(1 << 32);
    return switch (offset & ~7) {
      0x00 =>
        (rng.nextInt(20) == 0 ? 0 : 1) |
            (rng.nextInt(3) << 4) |
            (rng.nextInt(2) << 8) |
            (rng.nextInt(10) == 0 ? 1 << 9 : 0) |
            (rng.nextInt(2) << 10),
      0x10 => rng.nextInt(4) == 0 ? rng.nextInt(4) : 0,
      0x18 =>
        rng.nextInt(1 << 6) |
            (rng.nextInt(10) < 6 ? 0 : rng.nextInt(4) << 6) |
            (rng.nextInt(10) < 7 ? 3 << 8 : rng.nextInt(4) << 8) |
            (rng.nextInt(4) == 0 ? 1 << 10 : 0) |
            (rng.nextInt(2) << 11) |
            (rng.nextInt(4) == 0 ? rng.nextInt(4) << 12 : 3 << 12),
      0x50 => 4 * (1 + rng.nextInt(8)) | (rng.nextInt(8) == 0 ? 1 : 0),
      0x58 => 1 + rng.nextInt(3),
      0x70 =>
        rng.nextInt(0x1000) & (rng.nextInt(8) == 0 ? ~0 : ~3) |
            (rng.nextInt(8) == 0 ? 0x3000 : 0),
      0x78 => rng.nextInt(4) == 0 ? 0 : rng.nextInt(400),
      _ => r,
    };
  }

  Future<void> run(int accesses) async {
    final bytes = dw ~/ 8;
    final all = (1 << bytes) - 1;
    for (final (a, v) in [(0x10, 0), (0x00, 0x11), (0x68, 0xFFF)]) {
      await bus.write(a, v);
      await sim.cycles(1);
    }
    for (var i = 0; i < accesses; i++) {
      if (i % 75 == 30) await _pioRead();
      // CMD, DATA, CTRL and INT_STATUS come more often, as they act on the
      // engine.
      final pick = rng.nextInt(20);
      final offset =
          switch (pick) {
            0 => rng.nextInt(0x1000) & ~3,
            < 4 => 0x18,
            < 7 => 0x48,
            < 9 => 0x00,
            < 11 => 0x60,
            _ => rng.nextInt(0x98 ~/ 4 + 1) * 4,
          } +
          (pick > 0 && pick < 11 && rng.nextInt(8) == 0 ? 4 : 0);
      final word = offset & ~(bytes - 1);
      final lane = offset % bytes;
      final write = offset == 0x18 ? rng.nextInt(10) < 7 : rng.nextInt(5) < 2;
      final sel = rng.nextInt(3) == 0 ? rng.nextInt(all + 1) : 0xF << lane;
      var data = BigInt.from(_value(offset)) << (8 * lane);
      if (dw == 64) {
        data |= BigInt.from(rng.nextInt(1 << 32)) << (32 - 8 * lane);
      }
      await bus.accessWide(word, data: data, sel: sel, write: write);
      // The direct Wishbone port waits for STB to drop between accesses.
      await sim.cycles(1 + (rng.nextInt(3) == 0 ? rng.nextInt(40) : 0));
    }
  }
}
