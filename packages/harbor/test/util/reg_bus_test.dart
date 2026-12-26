import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../bus/port/port_harness.dart' show RegFile;
import 'reg_bus.dart';

/// Accesses that begin at a falling edge.
void main() {
  tearDown(Simulator.reset);

  for (final kind in [HarborFabricKind.axi4, HarborFabricKind.tilelink]) {
    test('${kind.name}: reads 0, 4, 8 in order and a write lands once, from a '
        'falling edge', () async {
      final dut = RegFile(kind);
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset');
      dut.input('clk').srcConnection! <= clk;
      dut.input('reset').srcConnection! <= reset;
      final bus = RegBus.attach(dut, clk);
      await dut.build();
      reset.inject(1);
      bus.idle();
      Simulator.setMaxSimTime(2000000);
      unawaited(Simulator.run());
      await clk.nextPosedge;
      await clk.nextPosedge;
      reset.inject(0);
      await clk.nextNegedge;
      await bus.write(0, 0x11);
      await clk.nextNegedge;
      await bus.write(4, 0x22);
      await clk.nextNegedge;
      await bus.write(8, 0x33);
      await clk.nextNegedge;
      expect(await bus.read(0), 0x11);
      await clk.nextNegedge;
      expect(await bus.read(4), 0x22);
      await clk.nextNegedge;
      expect(await bus.read(8), 0x33);
      await clk.nextNegedge;
      final bad = await bus.access(12, write: false);
      expect(bad.err, isTrue);
      await clk.nextNegedge;
      expect(await bus.read(0), 0x11);
      await Simulator.endSimulation();
    });
  }
}
