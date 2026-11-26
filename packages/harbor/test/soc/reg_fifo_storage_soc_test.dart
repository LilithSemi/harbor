// Counts the HarborRegFifo storage that an Arty-shaped and a KC705-shaped
// AXI4 SoC build. A two-entry FIFO keeps its entries in flops, and a deeper
// FIFO of 8 or more bits keeps them in a LUT RAM.

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

/// A memory waist master with its request pins tied low.
class _Mem extends BridgeModule {
  _Mem(String name) : super('StorageMem', name: name) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final port = HarborMemoryMasterPort.create(
      module: this,
      name: 'bus',
      kind: HarborFabricKind.axi4,
      config: const HarborMemoryWaistConfig(addressWidth: 32, dataWidth: 32),
      clk: input('clk'),
      reset: input('reset'),
    );
    final w = port.waist;
    w.reqValid <= Const(0);
    w.reqWrite <= Const(0);
    w.reqAddr <= Const(0, width: 32);
    w.reqId <= Const(0, width: w.reqId.width);
    w.reqLen <= Const(0, width: 8);
    w.reqSize <= Const(2, width: 3);
    w.reqBurst <= Const(HarborMemoryBurst.incr.value, width: 2);
    w.reqExclusive <= Const(0);
    w.wdataValid <= Const(0);
    w.wdataData <= Const(0, width: 32);
    w.wdataStrb <= Const(0xf, width: 4);
    w.wdataLast <= Const(1);
    w.rdataReady <= Const(1);
    w.wrespReady <= Const(1);
  }
}

HarborGpio _gpio(int base, String name) => HarborGpio(
  baseAddress: base,
  pinCount: 8,
  busAddressWidth: 32,
  fabricKind: HarborFabricKind.axi4,
  name: name,
);

Future<String> _sv(HarborFpgaTarget target, [HarborFabricPipeline? p]) async {
  final soc = HarborSoC(
    name: 'StorageSoc',
    compatible: 'test,storage',
    fabricKind: HarborFabricKind.axi4,
    target: target,
    clocks: [
      HarborClockConfig.fixed(
        name: 'sys',
        frequency: 50000000,
        sourceFrequency: 50000000,
        isPrimary: true,
      ),
    ],
  );
  soc.addMaster(_Mem('cpu'), busInterfaceName: 'bus', memory: true);
  soc.addMaster(_Mem('dma'), busInterfaceName: 'bus', memory: true);
  soc.addPeripheral(
    HarborSram(
      baseAddress: 0x80000000,
      size: 4096,
      busAddressWidth: 32,
      protocol: HarborFabricKind.axi4,
    ),
  );
  soc.addPeripheral(_gpio(0x10001000, 'gpio_a'));
  soc.addPeripheral(_gpio(0x10002000, 'gpio_b'));
  soc.buildFabric(axi4Pipeline: p);
  await soc.build();
  return [
    for (final f in SynthBuilder(
      soc,
      SystemVerilogSynthesizer(),
    ).getSynthFileContents())
      f.contents,
  ].join('\n');
}

/// Instance count of each FIFO RAM depth.
Map<int, int> _ramDepths(String sv) {
  final out = <int, int>{};
  final inst = RegExp(
    r'^\s*HarborRegFifoRam_\d+x(\d+)(?:_z)?\s+\w+\s*\(',
    multiLine: true,
  );
  for (final m in inst.allMatches(sv)) {
    final d = int.parse(m.group(1)!);
    out[d] = (out[d] ?? 0) + 1;
  }
  return out;
}

int _heads(String sv) => RegExp(
  r'^\s*logic \[\d+:0\] \w+_head;',
  multiLine: true,
).allMatches(sv).length;

void main() {
  tearDown(Simulator.reset);

  // The FIFO RAM instances by depth, and the two-entry FIFOs with a head
  // register.
  final shapes = {
    'arty': (
      const HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
        useHimbaechel: true,
      ),
      HarborFabricPipeline.balanced,
      {5: 8, 8: 1},
      26,
    ),
    'kc705': (
      const HarborFpgaTarget.kintex7(
        device: 'xc7k325t',
        package: 'ffg900',
        useHimbaechel: true,
      ),
      HarborFabricPipeline.fast,
      {4: 6, 5: 8},
      24,
    ),
  };
  for (final MapEntry(key: name, value: (target, p, rams, heads))
      in shapes.entries) {
    test(
      '$name: two-entry FIFOs are flops, deeper FIFOs are LUT RAM',
      () async {
        final sv = await _sv(target, p);
        expect(_ramDepths(sv), rams);
        expect(_heads(sv), heads);
      },
    );
  }

  test(
    'the default pipeline follows the target and an explicit level wins',
    () async {
      final arty = shapes['arty']!.$1;
      final kc705 = shapes['kc705']!.$1;
      final artyDefault = await _sv(arty);
      Simulator.reset();
      final artyCompact = await _sv(arty, HarborFabricPipeline.compact);
      Simulator.reset();
      final artyBalanced = await _sv(arty, HarborFabricPipeline.balanced);
      Simulator.reset();
      final kcDefault = await _sv(kc705);
      Simulator.reset();
      final kcBalanced = await _sv(kc705, HarborFabricPipeline.balanced);
      expect(artyDefault, artyCompact);
      expect(artyDefault, isNot(artyBalanced));
      expect(kcDefault, kcBalanced);
    },
  );
}
