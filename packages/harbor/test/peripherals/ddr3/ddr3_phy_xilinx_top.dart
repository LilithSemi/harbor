/// A [Ddr3PhyXilinx] with its primitives on the clock tree, the DFI on
/// ports, for structural checks and synthesis.
library;

import 'package:harbor/src/blackbox/xilinx/xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

/// AX7203: HR bank, 32-bit, one rank.
const ax7203Phy = Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hr, tCkPs: 2500);

/// KC705: HP bank, 64-bit, two ranks, on three banks (UG810).
const kc705Phy = Ddr3PhyXilinxConfig(
  bank: Ddr3XilinxBank.hp,
  tCkPs: 2500,
  idelayBanks: 3,
);

/// The PHY with the clock tree from a 200 MHz oscillator.
class Ddr3PhyXilinxTop extends BridgeModule {
  late final Ddr3PhyXilinx phy;

  /// With [treeClocks] off the PHY clocks are input ports, for synthesis
  /// of the PHY alone. With [idelayCtrl] off the IDELAYCTRL RDY is an input
  /// port.
  Ddr3PhyXilinxTop(
    HarborDdrConfig ddr,
    Ddr3PhyXilinxConfig p, {
    bool treeClocks = true,
    bool idelayCtrl = true,
    String name = 'top',
  }) : super('Ddr3PhyXilinxTop_${p.bank.name}', name: name) {
    final c = Ddr3PhyXilinx.dfiFor(ddr, p);
    final dfi = Ddr3Dfi(c);
    final Logic ctrl;
    final Ddr3PhyXilinxClocks clocks;
    createPort('reset', PortDirection.input);
    if (treeClocks) {
      createPort('osc', PortDirection.input);
      final t = buildXilinxDdr3ClockTree(
        this,
        source: input('osc'),
        sourceHz: 200000000,
        ddrCkHz: 1000000000000 ~/ p.tCkPs,
      );
      ctrl = t.controller;
      clocks = Ddr3PhyXilinxClocks.fromTree(t);
    } else {
      for (final n in ['clk', 'ck', 'ck90', 'ref_clk']) {
        createPort(n, PortDirection.input);
      }
      ctrl = input('clk');
      clocks = Ddr3PhyXilinxClocks(
        ck: input('ck'),
        ck90: input('ck90'),
        ref: input('ref_clk'),
        refMhz: 200,
        ckMhz: 1e6 / p.tCkPs,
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
    createPort('ddr3_dqs_p', PortDirection.inOut, width: c.lanes);
    createPort('ddr3_dqs_n', PortDirection.inOut, width: c.lanes);
    phy = Ddr3PhyXilinx(
      ctrl,
      input('reset'),
      dfi: inner,
      config: p,
      clocks: clocks,
      pads: Ddr3XilinxPads(
        dq: inOut('ddr3_dq') as LogicNet,
        dqsP: inOut('ddr3_dqs_p') as LogicNet,
        dqsN: inOut('ddr3_dqs_n') as LogicNet,
      ),
      idelayCtrl: idelayCtrl,
    );
    if (!idelayCtrl) {
      final rdy = createPort('idelayctrl_rdy', PortDirection.input).port;
      phy.input('idelayctrl_rdy').srcConnection! <= rdy;
      addOutput('idelayctrl_rst') <= phy.output('idelayctrl_rst');
    }
    for (final o in phy.outputs.values) {
      if (!o.name.startsWith('ddr3_') && !o.name.startsWith('phy_')) continue;
      addOutput(o.name, width: o.width) <= o;
    }
  }
}
