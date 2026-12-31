import 'package:rohd/rohd.dart';

import '../soc/target.dart';

/// A module that drives one clock from another clock with no phase shift,
/// such as a global clock buffer or a global clock gate.
///
/// A phase aligned clock domain comes from its source domain through one
/// such buffer at most. Make a module that wraps a buffer cell implement
/// this, so that the SoC can follow the clock through it.
abstract interface class HarborClockBuffer {
  /// The clock input port.
  Logic get clockBufferInput;

  /// The clock enable input port, or null when the buffer has none. While
  /// the enable is low, the output stays low.
  Logic? get clockBufferEnable;

  /// The buffered clock output port.
  Logic get clockBufferOutput;
}

/// A global clock buffer for a build target, with an optional clock enable.
///
/// Xilinx targets get a BUFGCE, or a BUFG when there is no enable. ECP5 gets
/// a DCCA. iCE40 gets an `SB_GB`, and refuses an enable because the cell has
/// none. Cyclone IV gets a `cycloneive_clkctrl`, and refuses an enable
/// because nextpnr ignores the enable pin of that cell. A simulation or ASIC
/// target, and a null target, get a latch gate: the enable passes while the
/// clock is low, and the output is the clock AND the held enable. A wire takes
/// the place of the gate when there is no enable.
///
/// The simulation model is the latch gate on all targets. A change of the
/// enable thus starts or stops the output at a rising edge of the clock, and
/// never cuts a high phase short.
class HarborTargetClockBuffer extends Module
    with SystemVerilog
    implements HarborClockBuffer {
  /// The cell this buffer emits: `BUFG`, `BUFGCE`, `DCCA`, `SB_GB`, `CLKCTRL`,
  /// `LATCH` or `WIRE`.
  final String primitive;

  HarborTargetClockBuffer(
    Logic clk, {
    required HarborDeviceTarget? target,
    Logic? enable,
    super.name = 'clock_buffer',
  }) : primitive = _primitive(target, enable != null),
       super(
         definitionName:
             'HarborClockBuffer_${_primitive(target, enable != null)}'
             '${enable == null ? '' : '_ce'}',
         reserveDefinitionName: true,
       ) {
    clk = addInput('clk', clk);
    final out = addOutput('clk_out');
    if (enable == null) {
      out <= clk;
      return;
    }
    enable = addInput('enable', enable);
    final held = Logic(name: 'enable_held');
    void sample() {
      final c = clk.value;
      if (c.isValid && !c.toBool()) held.put(enable!.value);
    }

    sample();
    clk.glitch.listen((_) => sample());
    enable.glitch.listen((_) => sample());
    out <= clk & held;
  }

  static String _primitive(HarborDeviceTarget? target, bool enable) =>
      switch (target) {
        HarborFpgaTarget(vendor: HarborFpgaVendor.openXc7) ||
        HarborFpgaTarget(
          vendor: HarborFpgaVendor.vivado,
        ) => enable ? 'BUFGCE' : 'BUFG',
        HarborFpgaTarget(vendor: HarborFpgaVendor.ecp5) => 'DCCA',
        HarborFpgaTarget(vendor: HarborFpgaVendor.ice40) =>
          enable
              ? throw UnsupportedError(
                  'A clock buffer with an enable is not supported on iCE40, '
                  'because SB_GB has no enable pin.',
                )
              : 'SB_GB',
        HarborFpgaTarget(vendor: HarborFpgaVendor.cyclone4) =>
          enable
              ? throw UnsupportedError(
                  'A clock buffer with an enable is not supported on Cyclone '
                  'IV, because nextpnr ignores the enable pin of '
                  'cycloneive_clkctrl.',
                )
              : 'CLKCTRL',
        _ => enable ? 'LATCH' : 'WIRE',
      };

  @override
  Logic get clockBufferInput => input('clk');

  @override
  Logic? get clockBufferEnable => tryInput('enable');

  @override
  Logic get clockBufferOutput => output('clk_out');

  @override
  String? definitionVerilog(String definitionType) {
    final body = switch (primitive) {
      'BUFG' => '(* keep = 1 *) BUFG buffer (.I(clk), .O(clk_out));',
      'BUFGCE' =>
        '(* keep = 1 *) BUFGCE buffer (.I(clk), .CE(enable), .O(clk_out));',
      'DCCA' =>
        '(* keep = 1 *) DCCA buffer (.CLKI(clk), '
            '.CE(${clockBufferEnable == null ? "1'b1" : 'enable'}), '
            '.CLKO(clk_out));',
      'SB_GB' =>
        '(* keep = 1 *) SB_GB buffer (.USER_SIGNAL_TO_GLOBAL_BUFFER(clk), '
            '.GLOBAL_BUFFER_OUTPUT(clk_out));',
      'CLKCTRL' =>
        '(* keep = 1 *) cycloneive_clkctrl #(.clock_type("global clock"), '
            '.ena_register_mode("none")) buffer (.inclk({3\'b0, clk}), '
            ".clkselect(2'b0), .ena(1'b1), .devclrn(1'b1), .devpor(1'b1), "
            '.outclk(clk_out));',
      'LATCH' =>
        '''
logic enable_held;
always_latch if (!clk) enable_held <= enable;
assign clk_out = clk & enable_held;''',
      _ => 'assign clk_out = clk;',
    };
    final enablePort = clockBufferEnable == null
        ? ''
        : '  input logic enable,\n';
    return '''
module $definitionType (
  input logic clk,
$enablePort  output logic clk_out
);
$body
endmodule
''';
  }
}
