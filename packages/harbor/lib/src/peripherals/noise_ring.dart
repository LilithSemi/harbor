import 'package:rohd/rohd.dart';

import '../pdk/gf180mcu.dart';
import '../pdk/sky130.dart';
import '../soc/target.dart';

/// A ring oscillator from the cells of the target. Its jitter is the noise
/// of the TRNG.
///
/// The first cell is a NAND with `enable`, and the others are inverters. The
/// output is high while the ring is stopped. A simulation has no jitter, so
/// there the output never changes and the health tests fail.
class HarborNoiseRing extends Module with SystemVerilog {
  final int cells;
  final _RingCells _library;

  Logic get out => output('out');

  /// Throws [ArgumentError] when [cells] is even or [target] has no ring.
  HarborNoiseRing(
    Logic enable, {
    required this.cells,
    required HarborDeviceTarget? target,
    super.name = 'ring',
  }) : _library =
           _cellsOf(target) ??
           (throw ArgumentError.value(target, 'target', 'has no ring')),
       super(definitionName: 'HarborNoiseRing$cells') {
    if (cells < 3 || cells.isEven) {
      throw ArgumentError.value(cells, 'cells', 'must be odd and 3 or more');
    }
    addInput('enable', enable);
    addOutput('out') <= Const(1);
  }

  /// Whether [target] has ring cells: Xilinx 7-series, ECP5, iCE40, GF180MCU
  /// or Sky130.
  static bool supports(HarborDeviceTarget? target) => _cellsOf(target) != null;

  /// The ring lengths of [target]. They are different, so that the rings do
  /// not follow each other. An iCE40 LUT is about six times slower than the
  /// others, so its rings are shorter.
  static List<int> lengths(HarborDeviceTarget? target) =>
      (_cellsOf(target) ??
              (throw ArgumentError.value(target, 'target', 'has no ring')))
          .lengths;

  /// The nextpnr flags that a design with rings on [target] needs. nextpnr
  /// stops on a combinational loop unless it has `--ignore-loops`.
  static List<String> nextpnrFlags(HarborDeviceTarget? target) =>
      switch (target) {
        HarborFpgaTarget(
          vendor: HarborFpgaVendor.ecp5 || HarborFpgaVendor.ice40,
        ) =>
          const ['--ignore-loops'],
        _ => const [],
      };

  static _RingCells? _cellsOf(HarborDeviceTarget? target) => switch (target) {
    HarborFpgaTarget(
      vendor: HarborFpgaVendor.openXc7 || HarborFpgaVendor.vivado,
    ) =>
      const (
        attributes: '(* keep, DONT_TOUCH = "TRUE" *) ',
        wires: '(* keep, ALLOW_COMBINATORIAL_LOOPS = "TRUE" *) ',
        nand: "LUT2 #(.INIT(4'h7))",
        inverter: "LUT1 #(.INIT(2'h1))",
        nandPins: ['I0', 'I1', 'O'],
        inverterPins: ['I0', 'O'],
        lengths: [5, 7, 9, 11],
      ),
    // The loop goes through A, the fastest LUT4 input (141 ps in the yosys
    // ECP5 cell model). The other inputs are tied low.
    HarborFpgaTarget(vendor: HarborFpgaVendor.ecp5) => const (
      attributes: '(* keep *) ',
      wires: '(* keep *) ',
      nand: "LUT4 #(.INIT(16'h7777))",
      inverter: "LUT4 #(.INIT(16'h5555))",
      nandPins: ['A', 'B', 'C', 'D', 'Z'],
      inverterPins: ['A', 'B', 'C', 'D', 'Z'],
      lengths: [5, 7, 9, 11],
    ),
    // The loop goes through I3, the fastest SB_LUT4 input (861 ps on the
    // UP5K in the icestorm timing data). The other inputs are tied low.
    HarborFpgaTarget(vendor: HarborFpgaVendor.ice40) => const (
      attributes: '(* keep *) ',
      wires: '(* keep *) ',
      nand: "SB_LUT4 #(.LUT_INIT(16'h0FFF))",
      inverter: "SB_LUT4 #(.LUT_INIT(16'h00FF))",
      nandPins: ['I3', 'I2', 'I0', 'I1', 'O'],
      inverterPins: ['I3', 'I0', 'I1', 'I2', 'O'],
      lengths: [3, 5, 7, 9],
    ),
    HarborAsicTarget(provider: final Gf180mcuProvider pdk) => (
      attributes: '(* keep *) ',
      wires: '(* keep *) ',
      nand: '${pdk.standardCellLibrary.cellPrefix}nand2_1',
      inverter: '${pdk.standardCellLibrary.cellPrefix}inv_1',
      nandPins: const ['A1', 'A2', 'ZN'],
      inverterPins: const ['I', 'ZN'],
      lengths: const [5, 7, 9, 11],
    ),
    HarborAsicTarget(provider: final Sky130Provider pdk) => (
      attributes: '(* keep *) ',
      wires: '(* keep *) ',
      nand: '${pdk.standardCellLibrary.cellPrefix}nand2_1',
      inverter: '${pdk.standardCellLibrary.cellPrefix}inv_1',
      nandPins: const ['A', 'B', 'Y'],
      inverterPins: const ['A', 'Y'],
      lengths: const [5, 7, 9, 11],
    ),
    _ => null,
  };

  @override
  String? definitionVerilog(String definitionType) {
    final (
      :attributes,
      :wires,
      :nand,
      :inverter,
      :nandPins,
      :inverterPins,
      lengths: _,
    ) = _library;
    // Pins with no net in [nets] are unused inputs and are tied low.
    String cell(String type, int i, List<String> pins, List<String> nets) {
      final all = [
        ...nets.take(nets.length - 1),
        for (var n = nets.length; n < pins.length; n++) "1'b0",
        nets.last,
      ];
      return '$attributes$type cell_$i ('
          '${[for (final (n, pin) in pins.indexed) '.$pin(${all[n]})'].join(', ')});';
    }

    final body = [
      '${wires}logic [${cells - 1}:0] node;',
      cell(nand, 0, nandPins, ['node[${cells - 1}]', 'enable', 'node[0]']),
      for (var i = 1; i < cells; i++)
        cell(inverter, i, inverterPins, ['node[${i - 1}]', 'node[$i]']),
      'assign out = node[${cells - 1}];',
    ];
    return '''
module $definitionType (
  input logic enable,
  output logic out
);
${body.map((line) => '  $line').join('\n')}
endmodule''';
  }
}

typedef _RingCells = ({
  String attributes,
  String wires,
  String nand,
  String inverter,
  List<String> nandPins,
  List<String> inverterPins,
  List<int> lengths,
});
