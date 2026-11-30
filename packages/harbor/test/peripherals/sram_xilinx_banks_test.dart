import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../bus/port/memory_harness.dart';
import '../bus/port/port_harness.dart';
import 'memory_port_bench.dart';

const _spartan7 = HarborFpgaTarget.spartan7(device: 's50', package: 'csga324');

const _config = HarborMemoryWaistConfig(
  addressWidth: 14,
  dataWidth: 32,
  idWidth: 2,
  outstanding: 2,
);

/// A requester linked to a Spartan-7 [HarborSram] of [size] bytes.
class _Bench extends BridgeModule {
  late final HarborSram sram;

  _Bench(int size) : super('SramXilinxBench_$size', name: 'top') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    sram = addSubModule(
      HarborSram(
        baseAddress: 0,
        size: size,
        protocol: HarborFabricKind.axi4,
        idWidth: _config.idWidth,
        busAddressWidth: _config.addressWidth,
        target: _spartan7,
      ),
    );
    sram.input('clk').srcConnection! <= input('clk');
    sram.input('reset').srcConnection! <= input('reset');
    linkRequester(this, sram, _config, HarborFabricKind.axi4);
  }
}

Iterable<Module> _all(Module m) sync* {
  for (final s in m.subModules) {
    yield s;
    yield* _all(s);
  }
}

void main() {
  tearDown(endAndReset);

  for (final banks in [3, 4]) {
    test('$banks banks: every bank reads back its own words', () async {
      final size = banks * 4096;
      final bench = _Bench(size);
      final s = Sim(bench);
      final check = MemoryPortCheck(
        s,
        Random(banks),
        busBytes: 4,
        idWidth: _config.idWidth,
        span: size,
      );
      await s.start();
      final brams = {
        for (final m in _all(bench.sram))
          if (m is XilinxRamb36e1) m.name: m,
      };
      expect(brams.keys.toSet(), {
        for (var d = 0; d < banks; d++) 'bram_${d}_0',
      });
      Simulator.setMaxSimTime(40000000);
      await check.fill();
      final bad = await check.run(8);
      await s.stop();
      expect(bad, isEmpty);
      // Each word is in the bank that its address selects.
      for (var d = 0; d < banks; d++) {
        final bram = brams['bram_${d}_0']!;
        for (var i = 0; i < 1024; i++) {
          expect(
            bram.simRead(i, 32).toInt(),
            check.want.read((d * 1024 + i) * 4),
            reason: 'bank $d word $i',
          );
        }
      }
    });
  }
}
