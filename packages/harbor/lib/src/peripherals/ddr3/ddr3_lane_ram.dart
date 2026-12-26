/// A LUT RAM with a write enable for each lane.
library;

import 'dart:async';

import 'package:rohd/rohd.dart';

int _bits(int n) => n <= 2 ? 1 : (n - 1).bitLength;

/// A RAM of [depth] words of [lanes] lanes, [laneWidth] bits each. One write
/// port with an enable for each lane, one asynchronous read port.
///
/// An enable that is X turns every lane of every word it could write into
/// X, as in [Ddr3TrainRam].
class Ddr3LaneRam extends Module with SystemVerilog {
  final int laneWidth;
  final int lanes;
  final int depth;
  final int addrWidth;

  Logic get rdData => output('rd_data');

  Ddr3LaneRam(
    Logic clk, {
    required this.laneWidth,
    required this.lanes,
    required this.depth,
    required Logic wrEn,
    required Logic wrAddr,
    required Logic wrData,
    required Logic rdAddr,
    super.name = 'ddr3_lane_ram',
  }) : addrWidth = _bits(depth),
       super(
         definitionName: 'Ddr3LaneRam_${laneWidth}x${lanes}x$depth',
         reserveDefinitionName: true,
       ) {
    final width = laneWidth * lanes;
    clk = addInput('clk', clk);
    wrEn = addInput('wr_en', wrEn, width: lanes);
    wrAddr = addInput('wr_addr', wrAddr, width: addrWidth);
    wrData = addInput('wr_data', wrData, width: width);
    rdAddr = addInput('rd_addr', rdAddr, width: addrWidth);
    final out = Logic(name: 'rd_out', width: width);
    addOutput('rd_data', width: width) <= out;

    final unknown = LogicValue.filled(width, LogicValue.x);
    final cells = List<LogicValue>.filled(depth, unknown);
    void read() {
      final a = rdAddr.value;
      out.put(a.isValid && a.toInt() < depth ? cells[a.toInt()] : unknown);
    }

    read();
    rdAddr.glitch.listen((_) => read());
    clk.glitch.listen((event) {
      if (event.previousValue != LogicValue.zero ||
          event.newValue != LogicValue.one) {
        return;
      }
      final we = wrEn.value;
      if (we.isValid && we.toInt() == 0) return;
      final wa = wrAddr.value;
      if (!we.isValid || !wa.isValid) {
        if (wa.isValid) {
          cells[wa.toInt()] = unknown;
        } else {
          cells.fillRange(0, depth, unknown);
        }
      } else if (wa.toInt() < depth) {
        final old = cells[wa.toInt()];
        final d = wrData.value;
        cells[wa.toInt()] = [
          for (var l = lanes - 1; l >= 0; l--)
            we[l].toBool()
                ? d.getRange(l * laneWidth, (l + 1) * laneWidth)
                : old.getRange(l * laneWidth, (l + 1) * laneWidth),
        ].concat();
      }
      unawaited(Simulator.clkStable.first.then((_) => read()));
    });
  }

  @override
  String? definitionVerilog(String definitionType) =>
      '''
module $definitionType (
  input logic clk,
  input logic [${lanes - 1}:0] wr_en,
  input logic [${addrWidth - 1}:0] wr_addr,
  input logic [${laneWidth * lanes - 1}:0] wr_data,
  input logic [${addrWidth - 1}:0] rd_addr,
  output logic [${laneWidth * lanes - 1}:0] rd_data
);
  logic [${laneWidth * lanes - 1}:0] mem [0:${depth - 1}];
  always_ff @(posedge clk) begin
${[for (var l = 0; l < lanes; l++) '    if (wr_en[$l]) mem[wr_addr][${(l + 1) * laneWidth - 1}:${l * laneWidth}] <= wr_data[${(l + 1) * laneWidth - 1}:${l * laneWidth}];'].join('\n')}
  end
  assign rd_data = mem[rd_addr];
endmodule''';
}
