import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../peripherals/ddr3/harbor_ddr3_bench.dart' show MemtestMaster;

const _base = 0x80000000;

/// A [MemtestMaster] and a fast sim [HarborDdr3] on a SoC of [kind].
HarborSoC _soc(
  HarborFabricKind kind, {
  HarborAxi4Exclusive? exclusive,
  HarborDdr3Scheduler? scheduler,
}) {
  final soc = HarborSoC(
    name:
        'ddr_soc_${kind.name}${scheduler == null ? '' : '_${scheduler.name}'}',
    compatible: 'test,ddr-soc',
    fabricKind: kind,
    target: const HarborSimTarget(frequency: 50000000),
  );
  final master = MemtestMaster(
    kind,
    bursts: 6,
    base: _base,
    stride: 0x2430,
    outstanding: kind == HarborFabricKind.wishbone ? 1 : 4,
  );
  soc.addMaster(
    master,
    busInterfaceName: 'bus',
    memory: true,
    outstanding: kind == HarborFabricKind.wishbone ? 1 : 4,
  );
  final shape = soc.memoryBusShape();
  final ddr = soc.addPeripheral(
    HarborDdr3(
      config: const HarborDdrConfig.artyS7(),
      baseAddress: _base,
      clockHz: 100000000,
      busAddressWidth: 32,
      ckPeriodPs: 2500,
      protocol: kind,
      idWidth: exclusive != null ? 3 : shape.idWidth,
      exclusive: exclusive ?? shape.exclusive,
      outstanding: kind == HarborFabricKind.wishbone ? 1 : 8,
      fastSim: true,
      scheduler: scheduler,
    ),
  );
  soc
    ..pullUpPort(master.port('start'), newPortName: 'start')
    ..pullUpPort(ddr.port('ddr_clk'), newPortName: 'ddr_clk')
    ..pullUpPort(ddr.port('ddr_reset'), newPortName: 'ddr_reset');
  for (final p in ['done', 'mismatches', 'bus_errors']) {
    soc.pullUpPort(master.port(p), newPortName: 'memtest_$p');
  }
  return soc;
}

void main() {
  tearDown(Simulator.reset);

  for (final (kind, k) in [
    for (final kind in HarborFabricKind.values)
      for (final k in HarborDdr3Scheduler.values) (kind, k),
  ]) {
    test('${kind.name}, ${k.name}: a master writes and reads the DDR3 '
        'through the SoC fabric', () async {
      final soc = _soc(kind, scheduler: k);
      soc.buildFabric();
      final clk = SimpleClockGenerator(20).clk;
      final ddrClk = SimpleClockGenerator(14).clk;
      final reset = Logic(name: 'reset')..inject(1);
      final ddrReset = Logic(name: 'ddr_reset')..inject(1);
      soc.input('clk').srcConnection! <= clk;
      soc.input('reset').srcConnection! <= reset;
      soc.input('ddr_clk').srcConnection! <= ddrClk;
      soc.input('ddr_reset').srcConnection! <= ddrReset;
      soc.input('start').srcConnection! <= Const(1);
      await soc.build();
      Simulator.setMaxSimTime(1 << 40);
      unawaited(Simulator.run());
      for (var i = 0; i < 8; i++) {
        await clk.nextPosedge;
      }
      reset.inject(0);
      ddrReset.inject(0);
      var done = false;
      for (var i = 0; i < 60000 && !done; i++) {
        await clk.nextNegedge;
        done = soc.output('memtest_done').value == LogicValue.one;
      }
      expect(done, isTrue);
      expect(soc.output('memtest_mismatches').value.toInt(), 0);
      expect(soc.output('memtest_bus_errors').value.toInt(), 0);
      await Simulator.endSimulation();
    });
  }

  test('an exclusive monitor with another granule than the SoC throws', () {
    final soc = _soc(
      HarborFabricKind.axi4,
      exclusive: const HarborAxi4Exclusive([(0, 4)], granuleBytes: 64),
    );
    expect(soc.buildFabric, throwsArgumentError);
  });

  test('the memory shape of the SoC builds a DDR3 monitor', () {
    final soc = _soc(HarborFabricKind.axi4);
    expect(soc.buildFabric, returnsNormally);
  });
}
