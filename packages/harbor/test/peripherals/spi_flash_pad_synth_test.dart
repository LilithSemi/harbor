import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

HarborSpiFlashController _controller() => HarborSpiFlashController(
  config: const HarborSpiFlashConfig.w25q128(),
  baseAddress: 0x20000000,
  busAddressWidth: 32,
  clockHz: 100000000,
  ownPads: true,
);

/// The SystemVerilog of [m], with the two-port `net_connect` helper changed
/// the same way the SoC export does it.
String _sv(Module m) =>
    SynthBuilder(m, SystemVerilogSynthesizer()).getSynthFileContents().map((f) {
      if (f.name != 'net_connect') return '${f.contents}\n';
      return 'module net_connect #(parameter int WIDTH=1) (w0, w1);\n'
          'inout wire [WIDTH-1:0] w0;\n'
          'inout wire [WIDTH-1:0] w1;\n'
          'assign w0 = w1;\n'
          'assign w1 = w0;\n'
          'endmodule\n';
    }).join();

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('owned quad pads emit no parenthesised pad assign', () async {
    final f = _controller();
    await f.build();
    final sv = _sv(f);
    expect(sv, isNot(contains('assign (')));
    expect(sv, contains('inout wire [3:0] pad'));
    expect(f.inOut('spi_io').width, 4);
  });

  test('the quad pads drive two tristate groups on two enables', () async {
    final f = _controller();
    await f.build();
    final sv = _sv(f);
    expect(sv, contains("assign pad[1:0] = oe_lo ? d[1:0] : 2'bzz;"));
    expect(sv, contains("assign pad[3:2] = oe_hi ? d[3:2] : 2'bzz;"));
  });

  test('IO2 and IO3 are driven high when the read FSM is idle', () async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset');
    final f = _controller();
    f.input('clk').srcConnection! <= clk;
    f.input('reset').srcConnection! <= reset;
    f.input('wr_req').srcConnection! <= Const(0);
    f.input('wr_op').srcConnection! <= Const(0);
    f.input('wr_addr').srcConnection! <= Const(0, width: 24);
    f.input('wr_len').srcConnection! <= Const(0, width: 9);
    f.input('wr_data').srcConnection! <= Const(0, width: 8);
    f.input('bus_CYC').srcConnection! <= Const(0);
    f.input('bus_STB').srcConnection! <= Const(0);
    f.input('bus_WE').srcConnection! <= Const(0);
    f.input('bus_ADR').srcConnection! <=
        Const(0, width: f.input('bus_ADR').width);
    f.input('bus_DAT_MOSI').srcConnection! <= Const(0, width: 32);
    f.input('bus_SEL').srcConnection! <=
        Const(0xF, width: f.input('bus_SEL').width);
    await f.build();
    reset.inject(1);
    Simulator.setMaxSimTime(100000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    await clk.nextPosedge;
    reset.inject(0);
    await clk.nextPosedge;
    await clk.nextPosedge;
    final pad = f.inOut('spi_io').value;
    expect(pad[3], LogicValue.one);
    expect(pad[2], LogicValue.one);
    await Simulator.endSimulation();
  });
}
