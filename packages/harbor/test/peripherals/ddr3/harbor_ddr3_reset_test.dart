import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// `ddr_reset` sets the device side at once and releases it on the second
/// `ddr_clk` rising edge after it falls.
void main() {
  tearDown(Simulator.reset);

  test('ddr_reset asserts at once and releases on ddr_clk', () async {
    final ddr = HarborDdr3(
      board: HarborDdr3Board.artyS7(),
      baseAddress: 0,
      clockHz: 83333333,
      protocol: HarborFabricKind.axi4,
      target: const HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
      ),
      fastSim: true,
    );
    for (final i in ddr.inputs.values) {
      if (i.name == 'clk' || i.name == 'ddr_clk') continue;
      if (i.name == 'reset' || i.name == 'ddr_reset') continue;
      i.srcConnection!.inject(0);
    }
    final clk = SimpleClockGenerator(10).clk;
    final ddrClk = Logic(name: 'ddr_clk_drv')..inject(0);
    final reset = Logic(name: 'reset_drv')..inject(1);
    final ddrReset = Logic(name: 'ddr_reset_drv')..inject(1);
    ddr.input('clk').srcConnection! <= clk;
    ddr.input('ddr_clk').srcConnection! <= ddrClk;
    ddr.input('reset').srcConnection! <= reset;
    ddr.input('ddr_reset').srcConnection! <= ddrReset;
    await ddr.build();

    // Rising edges at 100, 110 and up to 200, then the clock stops low.
    for (var t = 100; t <= 200; t += 10) {
      Simulator.registerAction(t, () => ddrClk.put(1));
      Simulator.registerAction(t + 5, () => ddrClk.put(0));
    }
    Simulator.registerAction(20, () => reset.put(0));
    Simulator.registerAction(103, () => ddrReset.put(0));
    Simulator.registerAction(300, () => ddrReset.put(1));
    Simulator.registerAction(305, () => ddrReset.put(0));

    final device = ddr.controller.input('reset');
    final samples = <int, LogicValue>{};
    for (final t in [109, 111, 119, 121, 299, 301, 310, 400]) {
      Simulator.registerAction(t, () => samples[t] = device.value);
    }
    Simulator.setMaxSimTime(500);
    await Simulator.run();

    expect(samples[109], LogicValue.one, reason: 'before the first edge');
    expect(samples[111], LogicValue.one, reason: 'after the first edge');
    expect(samples[119], LogicValue.one, reason: 'before the second edge');
    expect(samples[121], LogicValue.zero, reason: 'after the second edge');
    expect(samples[299], LogicValue.zero, reason: 'before the pulse');
    expect(samples[301], LogicValue.one, reason: 'at once, clock stopped');
    expect(samples[310], LogicValue.one, reason: 'no edge, no release');
    expect(samples[400], LogicValue.one, reason: 'no edge, no release');
  });
}
