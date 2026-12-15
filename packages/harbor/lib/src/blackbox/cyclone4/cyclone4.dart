import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

/// One output of a [Cyclone4Pll]: the clock is `fin * mul / div`.
typedef Cyclone4PllOutput = ({int mul, int div});

/// Cyclone IV E `cycloneive_pll`. Output `clk[n]` runs at `fin * mul / div` of
/// its entry in [outputs], and a null entry leaves the output unused.
///
/// The ratios use the parameter names that nextpnr reads. It picks the
/// multiplier, divider and counters from them.
class Cyclone4Pll extends BridgeModule {
  /// The number of outputs of one PLL.
  static const int outputsMax = 5;

  Cyclone4Pll({
    required int inputPeriodPs,
    required List<Cyclone4PllOutput?> outputs,
    super.name = 'pll',
  }) : super('cycloneive_pll', isSystemVerilogLeaf: true) {
    if (outputs.length > outputsMax) {
      throw ArgumentError.value(outputs.length, 'outputs', 'at most 5');
    }
    createPort('inclk', PortDirection.input, width: 2);
    createPort('fbin', PortDirection.input);
    createPort('clkswitch', PortDirection.input);
    createPort('areset', PortDirection.input);
    createPort('pfdena', PortDirection.input);
    createPort('scanclk', PortDirection.input);
    createPort('scandata', PortDirection.input);
    createPort('scanclkena', PortDirection.input);
    createPort('configupdate', PortDirection.input);
    createPort('phasecounterselect', PortDirection.input, width: 3);
    createPort('phaseupdown', PortDirection.input);
    createPort('phasestep', PortDirection.input);
    addOutput('clk', width: outputsMax);
    addOutput('locked');

    createParameter('inclk0_input_frequency', '$inputPeriodPs');
    createParameter('compensate_clock', '"clock0"');
    for (var i = 0; i < outputs.length; i++) {
      final o = outputs[i];
      if (o == null) continue;
      createParameter('clk${i}_multiply_by', '${o.mul}');
      createParameter('clk${i}_divide_by', '${o.div}');
    }
  }
}

/// Cyclone IV E `cycloneive_clkctrl`: a global clock buffer with `inclk[0]`
/// as the only input. nextpnr routes the clock through a global network and
/// ignores the select and enable pins, so this cell has no enable.
class Cyclone4Clkctrl extends BridgeModule {
  Cyclone4Clkctrl({super.name = 'clkctrl'})
    : super('cycloneive_clkctrl', isSystemVerilogLeaf: true) {
    createPort('inclk', PortDirection.input, width: 4);
    createPort('clkselect', PortDirection.input, width: 2);
    createPort('ena', PortDirection.input);
    createPort('devclrn', PortDirection.input);
    createPort('devpor', PortDirection.input);
    addOutput('outclk');
    createParameter('clock_type', '"global clock"');
    createParameter('ena_register_mode', '"none"');
    // Sim only: the buffer is a wire. Synthesis gets the ports only.
    output('outclk') <= input('inclk')[0];
  }

  /// Wires `inclk[0]` to [clk] and ties the other pins.
  void connectClock(Logic clk) {
    input('inclk').srcConnection! <= [Const(0, width: 3), clk].concat();
    input('clkselect').srcConnection! <= Const(0, width: 2);
    input('ena').srcConnection! <= Const(1);
    input('devclrn').srcConnection! <= Const(1);
    input('devpor').srcConnection! <= Const(1);
  }
}
