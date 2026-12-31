import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';

const _limits = HarborNoiseLimits(repetition: 20, window: 64, proportion: 58);

class _Dut {
  final HarborTrng trng;
  final Logic clk;
  final Logic reset;
  final RegBus bus;
  _Dut(this.trng, this.clk, this.reset, this.bus);

  Future<void> wait(int cycles) async {
    for (var i = 0; i < cycles; i++) {
      await clk.nextPosedge;
    }
  }
}

Future<_Dut> _build({
  HarborFabricKind kind = HarborFabricKind.wishbone,
  int interval = 8,
  HarborNoiseLimits? limits = _limits,
  Logic? noise,
  bool formal = false,
}) async {
  HarborFormal.enabled = formal;
  final HarborTrng trng;
  try {
    trng = HarborTrng(
      target: null,
      testNoise: true,
      interval: interval,
      limits: limits,
      fabricKind: kind,
    );
  } finally {
    HarborFormal.enabled = false;
  }
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  trng.input('clk').srcConnection! <= clk;
  trng.input('reset').srcConnection! <= reset;
  trng.input('noise').srcConnection! <= (noise ?? Const(0, width: 4));
  final bus = RegBus.attach(trng, clk);
  await trng.build();
  return _Dut(trng, clk, reset, bus);
}

/// Starts the block. [noise] gives the samples of the rings.
Future<_Dut> _start(
  int Function() noise, {
  HarborFabricKind kind = HarborFabricKind.wishbone,
  bool formal = false,
}) async {
  final drive = Logic(name: 'drive_noise', width: 4)..put(0);
  final d = await _build(kind: kind, noise: drive, formal: formal);
  d.reset.inject(1);
  d.bus.idle();
  Simulator.setMaxSimTime(1000000);
  unawaited(Simulator.run());
  await d.wait(4);
  d.reset.inject(0);
  await d.clk.nextPosedge;
  d.clk.negedge.listen((_) => drive.inject(noise()));
  return d;
}

void main() {
  tearDown(() async => Simulator.reset());

  test('the limits of SP 800-90B', () {
    final limits = HarborNoiseLimits.of();
    expect(limits.repetition, 161);
    expect(limits.window, 1024);
    expect(limits.proportion, 979);
    expect(HarborNoiseLimits.of(entropy: 1).repetition, 21);
    expect(HarborNoiseLimits.of(entropy: 1).proportion, 589);
    // The jitter driver of Linux uses the same limit.
    expect(
      HarborNoiseLimits.of(entropy: 1, window: 512, alarm: 30).proportion,
      325,
    );
  });

  for (final kind in HarborFabricKind.values) {
    test('a word waits after the first window and is read once on '
        '${kind.name}', () async {
      final random = Random(1);
      final d = await _start(
        () => random.nextInt(16),
        kind: kind,
        formal: kind == HarborFabricKind.wishbone,
      );
      final bus = d.bus;
      await d.wait(1000);
      expect(await bus.read(0), 0);
      await bus.write(8, 0xF);
      await bus.write(8, HarborTrng.startCode, sel: 1);
      await d.wait(1000);
      expect(await bus.read(0), 0);
      await bus.write(8, HarborTrng.startCode);
      await d.wait(400);
      expect(await bus.read(0), 0);
      expect(await bus.read(4), 0);
      await d.wait(240);
      expect(await bus.read(0), 5);
      final first = await bus.read(4);
      expect(first, isNot(0));
      expect(await bus.read(0), 4);
      expect(await bus.read(4), 0);
      await d.wait(140);
      expect(await bus.read(4), isNot(anyOf(0, first)));

      await d.wait(140);
      await bus.write(8, HarborTrng.stopCode);
      expect(await bus.read(0), 0);
      expect(await bus.read(4), 0);
      await Simulator.endSimulation();
    });
  }

  test('a read of DATA with no byte lane does not take the word', () async {
    final random = Random(5);
    final d = await _start(() => random.nextInt(16), formal: true);
    await d.bus.write(8, HarborTrng.startCode);
    await d.wait(640);
    expect(await d.bus.read(0), 5);
    final word = await d.bus.read(4, sel: 0);
    expect(word, isNot(0));
    expect(await d.bus.read(0), 5);
    expect(await d.bus.read(4), word);
    expect(await d.bus.read(0), 4);
    final checker = d.trng.subModules.whereType<HarborTrngChecker>().single;
    expect(checker.coverHits['a_word'], greaterThan(0));
    await Simulator.endSimulation();
  });

  test('ring n is in bits 4k + n', () async {
    // Ring 0 toggles in each sample, and ring 3 in each second one.
    var cycle = 0;
    final random = Random(2);
    final d = await _start(() {
      final sample = cycle++ ~/ 8;
      return sample & 1 | (sample >> 1 & 1) << 3 | random.nextInt(4) << 1;
    });
    await d.bus.write(8, HarborTrng.startCode);
    await d.wait(640);
    final word = await d.bus.read(4);
    int ring(int n) => [
      for (var k = 0; k < 8; k++) word >> (4 * k + n) & 1,
    ].fold(0, (all, bit) => all << 1 | bit);
    expect(ring(0), anyOf(0x55, 0xAA));
    expect(ring(3), anyOf(0x33, 0x66, 0xCC, 0x99));
    await Simulator.endSimulation();
  });

  test('a ring that stops ends the data until a reset', () async {
    for (final ring in [0, 1, 2, 3]) {
      var stuck = false;
      final random = Random(3);
      final d = await _start(
        () => stuck ? random.nextInt(16) | 1 << ring : random.nextInt(16),
      );
      await d.bus.write(8, HarborTrng.startCode);
      await d.wait(700);
      expect(await d.bus.read(0), 5);
      stuck = true;
      await d.wait(200);
      expect(await d.bus.read(0), 1 << (4 + ring) | 2);
      expect(await d.bus.read(4), 0);
      stuck = false;
      await d.bus.write(8, HarborTrng.stopCode);
      await d.bus.write(8, HarborTrng.startCode);
      await d.wait(1000);
      expect(await d.bus.read(0) & 3, 2);
      await Simulator.endSimulation();
      await Simulator.reset();
    }
  });

  test('a ring that is mostly one fails', () async {
    var cycle = 0;
    final random = Random(4);
    final d = await _start(() {
      final sample = cycle++ ~/ 8;
      return random.nextInt(16) & ~2 | (sample % 15 == 0 ? 0 : 2);
    }, formal: true);
    await d.bus.write(8, HarborTrng.startCode);
    await d.wait(1200);
    expect(await d.bus.read(0), 0x22);
    await Simulator.endSimulation();
  });

  test('the block matches its map', () async {
    final d = await _build();
    final walk = RegisterWalk(
      harborTrngRegisters,
      d.bus,
      clk: d.clk,
      liveReset: {
        'STATUS.WAITS': 0,
        'STATUS.FAILED': 0,
        'STATUS.PASSED': 0,
        'STATUS.RING_FAILED': 0,
        'DATA.VALUE': 0,
      },
    );
    await walk.start(d.reset);
    await walk.run();
    final keys = {'STATUS', 'DATA', 'CONTROL', 'hole'};
    for (final (what, m) in [
      ('read', walk.readLatencies),
      ('write', walk.writeLatencies),
    ]) {
      expect(m.keys.toSet(), keys, reason: '$what keys');
      m.forEach((k, v) => expect(v, {2}, reason: '$what latency of $k'));
    }
    for (final m in [walk.readErrors, walk.writeErrors]) {
      m.forEach((k, v) => expect(v, {false}, reason: 'err of $k'));
    }
    await Simulator.endSimulation();
  });

  test('a target with no ring cells is refused', () {
    expect(
      () => HarborTrng(target: const HarborSimTarget()),
      throwsArgumentError,
    );
    expect(
      () => HarborTrng(target: const HarborFpgaTarget.cyclone4e()),
      throwsArgumentError,
    );
    expect(
      () => HarborTrng(target: null, testNoise: true, interval: 0),
      throwsArgumentError,
    );
  });

  test('the device tree names the noise source', () {
    final trng = HarborTrng(target: null, testNoise: true, baseAddress: 0x10);
    final node = trng.dtNode;
    expect(node.compatible, ['harbor,trng-noise']);
    expect((node.reg.start, node.reg.size), (0x10, 0x10));
    expect(trng.svdPeripheral.size, 0x10);
  });

  test('a real build has rings and marked sync flops', () async {
    final trng = HarborTrng(
      target: HarborDeviceTarget.parse('kintex7:xc7k325t:ffg900'),
    );
    await trng.build();
    expect(trng.inputs.keys, isNot(contains('noise')));
    final rings = trng.subModules.whereType<HarborNoiseRing>();
    expect(rings.map((r) => r.cells), [5, 7, 9, 11]);
    final marked = {
      for (final s in trng.signals)
        if (harborIsSyncFlop(s)) s.name,
    };
    expect(marked, {'noise_sync', 'samples'});
  });

  test('an ice40 build has shorter SB_LUT4 rings', () async {
    final trng = HarborTrng(
      target: HarborDeviceTarget.parse('ice40:up5k:sg48'),
    );
    await trng.build();
    final rings = trng.subModules.whereType<HarborNoiseRing>();
    expect(rings.map((r) => r.cells), [3, 5, 7, 9]);
    final verilog = SynthBuilder(
      trng,
      SystemVerilogSynthesizer(),
    ).getSynthFileContents().map((f) => f.contents).join();
    expect(
      "(* keep *) SB_LUT4 #(.LUT_INIT(16'h00FF))".allMatches(verilog),
      hasLength(2 + 4 + 6 + 8),
    );
    expect(
      "(* keep *) SB_LUT4 #(.LUT_INIT(16'h0FFF))".allMatches(verilog),
      hasLength(4),
    );
  });

  test('an iCE40 or ECP5 Makefile has the loop flag', () {
    for (final target in [
      HarborDeviceTarget.parse('ice40:up5k:sg48') as HarborFpgaTarget,
      HarborBoard.get('ulx3s-85f').fpgaTarget(),
    ]) {
      final flags = HarborNoiseRing.nextpnrFlags(target);
      final plain = target.generateMakefile('Top');
      final mk = target.generateMakefile('Top', designPnrFlags: flags);
      expect(plain, isNot(contains('--ignore-loops')));
      expect(
        mk,
        contains(
          r'$(if $(THREADS), --threads $(THREADS)) --ignore-loops '
          r'$(PNRFLAGS)',
        ),
      );
      expect(mk.replaceFirst(' --ignore-loops', ''), plain);
    }
  });

  test('an ECP5 SoC with a TRNG gives nextpnr the loop flag', () async {
    final dir = Directory.systemTemp.createTempSync('harbor_trng_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final target = HarborBoard.get('ulx3s-85f').fpgaTarget();
    final soc = HarborSoC(
      name: 'TrngSoc',
      compatible: 'test,trng',
      target: target,
      fabricKind: HarborFabricKind.axi4,
      cpus: const [HarborCpu(hartId: 0, isa: 'rv32imac')],
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: target.frequency,
          sourceFrequency: target.frequency,
        ),
      ],
    );
    soc.addMaster(_StubMaster());
    soc.addPeripheral(
      HarborTrng(
        target: target,
        baseAddress: 0x10006000,
        fabricKind: HarborFabricKind.axi4,
        busAddressWidth: 32,
      ),
    );
    soc.buildFabric();
    await soc.generateAll(dir, docs: false);
    final mk = File('${dir.path}/Makefile').readAsStringSync();
    expect(mk, contains('nextpnr-ecp5'));
    expect(mk, contains(' --ignore-loops '));
    final sv = [
      for (final f in Directory('${dir.path}/rtl').listSync().whereType<File>())
        f.readAsStringSync(),
    ].join();
    expect(sv, contains("(* keep *) LUT4 #(.INIT(16'h7777)) cell_0"));
  });
}

/// A master with idle outputs, so that the fabric has a master to build.
class _StubMaster extends BridgeModule {
  _StubMaster() : super('TrngStubMaster', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final i = addInterface(
      Axi4LiteInterface(addressWidth: 32, dataWidth: 32),
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final p in i.getPorts([PairDirection.fromProvider]).values) {
      p <= Const(0, width: p.width);
    }
  }
}
