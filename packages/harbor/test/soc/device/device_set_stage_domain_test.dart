import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

// Passes each device port through to the fabric with no logic.
class _PassStage extends BridgeModule {
  _PassStage(List<String> names, WishboneConfig config)
    : super('PassStage', name: 'stage') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    for (final n in names) {
      final up = addInterface(
        WishboneInterface(config),
        name: '${n}_up',
        role: PairRole.consumer,
      ).internalInterface!;
      final down = addInterface(
        WishboneInterface(config),
        name: '${n}_down',
        role: PairRole.provider,
      ).internalInterface!;
      final ups = up.getPorts([PairDirection.fromConsumer]);
      for (final MapEntry(:key, :value) in ups.entries) {
        value <= down.port(key);
      }
      final downs = down.getPorts([PairDirection.fromProvider]);
      for (final MapEntry(:key, :value) in downs.entries) {
        value <= up.port(key);
      }
    }
  }
}

HarborClockConfig _fixed(String name, int hz) =>
    HarborClockConfig.fixed(name: name, frequency: hz, sourceFrequency: hz);

bool _drivenBy(Logic signal, Logic source) {
  final seen = <Logic>{};
  final pending = [signal];
  while (pending.isNotEmpty) {
    final s = pending.removeLast();
    if (identical(s, source)) return true;
    if (seen.add(s)) pending.addAll(s.srcConnections);
  }
  return false;
}

Iterable<Module> _below(Module m) sync* {
  for (final s in m.subModules) {
    yield s;
    yield* _below(s);
  }
}

void main() {
  tearDown(Simulator.reset);

  final set = HarborDeviceSet.standard();
  final ctx = HarborDeviceContext.fromValues(
    target: const HarborSimTarget(frequency: 50000000),
    fabricHz: 50000000,
    busAddressWidth: 32,
    busDataWidth: 32,
    clocks: {'sd': 25000000},
  );

  HarborSoC socWithSd() {
    final soc = HarborSoC(
      name: 'stagedom',
      compatible: 'test,stagedom',
      target: const HarborSimTarget(frequency: 50000000),
      clocks: [_fixed('sys', 50000000)],
    );
    soc.addClockDomainFromNet(
      _fixed('sd', 25000000),
      soc.addInput('sd_clk_in', Logic()),
    );
    return soc;
  }

  List<HarborDeviceSpec> specs(String sdio) {
    final issues = <HarborDeviceIssue>[];
    final out = set.parseAll(['sram:0x80000000:4K', sdio], ctx, issues);
    expect(issues, isEmpty);
    return out;
  }

  // Applies [sdio] with a pass-through stage and wires it after apply.
  Future<(HarborSoC, _PassStage)> staged(String sdio) async {
    final soc = socWithSd();
    late _PassStage stage;
    late List<(HarborDeviceSpec, HarborDeviceMaster)> seen;
    set.apply(
      soc,
      specs(sdio),
      ctx,
      masterStage: (masters) {
        seen = masters;
        final port = masters.first.$2.module.interface('dma').interface;
        stage = _PassStage([
          for (final (sp, _) in masters) sp.name,
        ], (port as WishboneInterface).config);
        return [
          for (final (sp, m) in masters)
            m.withModule(stage, busInterfaceName: '${sp.name}_down'),
        ];
      },
    );
    for (final (sp, m) in seen) {
      connectInterfaces(
        m.module.interface('dma'),
        stage.interface('${sp.name}_up'),
      );
    }
    soc.buildFabric();
    await soc.build();
    return (soc, stage);
  }

  test('a stage on an sd clock sdio runs on the fabric clock', () async {
    final (soc, stage) = await staged('sdio:0x10001000:dma=true,clock=sd');
    final fabric = soc.fabricDomain!.clk;
    final sd = soc.clockDomain('sd')!.clk;
    expect(_drivenBy(stage.input('clk'), fabric), isTrue);
    expect(_drivenBy(stage.input('clk'), sd), isFalse);
    final sdio = soc.peripherals.whereType<HarborSdioController>().single;
    expect(_drivenBy(sdio.input('clk'), sd), isTrue);
    expect(_drivenBy(sdio.input(BusSlavePort.fabricClkPort), fabric), isTrue);
    expect(_below(sdio).whereType<HarborMemoryWaistCdc>(), isNotEmpty);
  });

  test('an sd clock sdio with no stage still builds', () async {
    final soc = socWithSd();
    set.apply(soc, specs('sdio:0x10001000:dma=true,clock=sd'), ctx);
    expect(soc.masters.single, isA<HarborSdioController>());
    soc.buildFabric();
    await soc.build();
  });

  test('a stage on a fabric clock sdio stays on the fabric clock', () async {
    final (soc, stage) = await staged('sdio:0x10001000:dma=true');
    expect(_drivenBy(stage.input('clk'), soc.fabricDomain!.clk), isTrue);
    final sdio = soc.peripherals.whereType<HarborSdioController>().single;
    expect(_below(sdio).whereType<HarborMemoryWaistCdc>(), isEmpty);
  });
}
