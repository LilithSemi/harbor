import 'dart:async';

import 'package:harbor/src/blackbox/xilinx/iserdese2_sim.dart';
import 'package:harbor/src/blackbox/xilinx/oserdese2_sim.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// The OSERDESE2 and ISERDESE2 flop models joined pin to pin, fed and read
/// through the PHY bit order helpers. The models shift one beat per [clk]
/// edge: [clk] is the beat clock here and CLKDIV one eighth of it.
class _Loop extends Module {
  _Loop(Logic clk, Logic clkdiv, Logic word, Logic rst) : super(name: 'loop') {
    clk = addInput('clk', clk);
    rst = addInput('rst', rst);
    clkdiv = addInput('clkdiv', clkdiv);
    word = addInput('word', word, width: 8);
    final ser = Oserdese2SimModel(
      clk,
      d: Ddr3PhyXilinx.oserdesD(word),
      clkdiv: clkdiv,
    );
    final des = IserdesE2SimModel(
      clk,
      ddly: ser.oq,
      bitslip: Const(0),
      reset: rst,
      dataWidth: 8,
    );
    addOutput('pin') <= ser.oq;
    addOutput('beats', width: 8) <= Ddr3PhyXilinx.iserdesBeats(des.q).rconcat();
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  test('D1 goes out first and Q8 comes back as the first beat', () async {
    final clk = SimpleClockGenerator(2).clk;
    final clkdiv = SimpleClockGenerator(16).clk;
    final word = Logic(width: 8);
    final rst = Logic()..put(1);
    final m = _Loop(clk, clkdiv, word, rst);
    await m.build();
    const words = [0x96, 0x3C, 0xA5, 0x0F];
    final pins = <int>[];
    final seen = <int>[];
    var beat = 0;
    var loadAt = -1;
    word.put(words[0]);
    clkdiv.posedge.listen((_) {
      final n = beat ~/ 8;
      if (loadAt < 0) loadAt = beat;
      word.put(words[(n + 1) % words.length]);
    });
    clk.posedge.listen((_) {
      pins.add(
        m.output('pin').value.isValid ? m.output('pin').value.toInt() : -1,
      );
      seen.add(
        m.output('beats').value.isValid ? m.output('beats').value.toInt() : -1,
      );
      beat++;
      if (beat == 2) rst.put(0);
    });
    Simulator.setMaxSimTime(2 * 8 * 12);
    unawaited(Simulator.run());
    await Simulator.simulationEnded;
    // The serial stream holds each word with its beat 0 first.
    String bits(int w) => [for (var j = 0; j < 8; j++) w >> j & 1].join();
    final stream = pins.map((e) => e < 0 ? 'x' : '$e').join();
    final at = stream.indexOf(bits(words[1]) + bits(words[2]));
    expect(at, greaterThanOrEqualTo(0), reason: stream);
    // Beat j of the word read back is beat j on the pin.
    final back = [
      for (var i = at; i + 8 <= seen.length; i++)
        if (seen[i] == words[2]) i,
    ];
    expect(back, isNotEmpty);
    // Write: the model puts a word on the pin from the CLKDIV edge that
    // loads it. Read: the word comes back one beat after its last beat.
    expect(at % 8, loadAt % 8);
    expect(back.first, at + 16);
  });
}
