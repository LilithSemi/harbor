/// A [Ddr3PhyEcp5] with its primitives on the clock tree, the DFI on ports,
/// for structural checks and synthesis.
library;

import 'package:harbor/src/clock/clock_domain.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

/// The PHY with the clock tree from the 48 MHz OrangeCrab oscillator.
class Ddr3PhyEcp5Top extends BridgeModule {
  late final Ddr3PhyEcp5 phy;

  /// With [treeClocks] off the PHY clocks are input ports, for synthesis
  /// of the PHY alone.
  Ddr3PhyEcp5Top(
    HarborDdrConfig ddr,
    Ddr3PhyEcp5Config p, {
    bool treeClocks = true,
    String name = 'top',
  }) : super('Ddr3PhyEcp5Top', name: name) {
    final c = Ddr3PhyEcp5.dfiFor(ddr, p);
    final dfi = Ddr3Dfi(c);
    final Logic ctrl;
    final Ddr3PhyEcp5Clocks clocks;
    createPort('reset', PortDirection.input);
    if (treeClocks) {
      createPort('osc', PortDirection.input);
      final t = buildEcp5Ddr3ClockTree(
        this,
        source: input('osc'),
        sourceHz: 48000000,
        ddrCkHz: 1000000000000 ~/ p.tCkPs,
      );
      ctrl = t.controllerClk;
      clocks = Ddr3PhyEcp5Clocks.fromTree(t);
    } else {
      createPort('clk', PortDirection.input);
      createPort('ck', PortDirection.input);
      createPort('pll_locked', PortDirection.input);
      ctrl = input('clk');
      clocks = Ddr3PhyEcp5Clocks(
        ck: input('ck'),
        locked: input('pll_locked'),
        ckMhz: 1e6 / p.tCkPs,
        ctrlMhz: 1e6 / p.tCkPs / 4,
      );
    }
    final inner = dfi.clone()
      ..connectIO(
        this,
        dfi,
        inputTags: {PairDirection.fromConsumer},
        outputTags: {PairDirection.fromProvider},
      );
    createPort('ddr3_dq', PortDirection.inOut, width: c.dataWidth);
    createPort('ddr3_dqs', PortDirection.inOut, width: c.lanes);
    phy = Ddr3PhyEcp5(
      ctrl,
      input('reset'),
      dfi: inner,
      config: p,
      clocks: clocks,
      pads: Ddr3Ecp5Pads(
        dq: inOut('ddr3_dq') as LogicNet,
        dqs: inOut('ddr3_dqs') as LogicNet,
      ),
    );
    for (final o in phy.outputs.values) {
      if (!o.name.startsWith('ddr3_') && !o.name.startsWith('phy_')) continue;
      addOutput(o.name, width: o.width) <= o;
    }
  }
}
