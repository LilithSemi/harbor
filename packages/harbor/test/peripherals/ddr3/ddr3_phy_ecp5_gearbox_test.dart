import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// Counters on both sides of a [Ddr3Ecp5Gearbox].
class _GearTop extends Module {
  _GearTop(Logic clk, Logic sclk, Logic reset) : super(name: 'gear_top') {
    clk = addInput('clk', clk);
    sclk = addInput('sclk', sclk);
    reset = addInput('reset', reset);
    final n = Logic(name: 'n', width: 7);
    Sequential(clk, reset: reset, [n < n + 1]);
    final m = Logic(name: 'm', width: 8);
    Sequential(sclk, reset: reset, [m < m + 1]);
    final g = Ddr3Ecp5Gearbox(
      clk,
      sclk,
      reset,
      reset,
      outWide: [
        [Const(0), n].rconcat(),
        [Const(1), n].rconcat(),
      ].rconcat(),
      inNarrow: m,
    );
    addOutput('out', width: 8) <= g.outNarrow;
    addOutput('in_wide', width: 16) <= g.inWide;
  }
}

/// A clock of [period] that first rises at [rise].
Logic _clock(String name, int period, int rise) {
  final c = Logic(name: name);
  void edge(int t, int v) => Simulator.registerAction(t, () {
    c.put(v);
    edge(t + period ~/ 2, 1 - v);
  });
  Simulator.registerAction(0, () => c.put(0));
  edge(rise, 1);
  return c;
}

Future<void> _run(int sclkRise) async {
  // CK is 10 time units: the controller clock rises at 20 + 40 n, SCLK at
  // sclkRise + 20 n.
  final clk = _clock('clk', 40, 20);
  final sclk = _clock('sclk', 20, sclkRise);
  final reset = Logic(name: 'reset');
  final top = _GearTop(clk, sclk, reset);
  await top.build();
  final outs = <int>[];
  final ins = <(int, int)>[];
  sclk.negedge.listen((_) {
    final v = top.output('out').value;
    if (v.isValid && reset.value == LogicValue.zero) outs.add(v.toInt());
  });
  clk.negedge.listen((_) {
    final v = top.output('in_wide').value;
    if (v.isValid && reset.value == LogicValue.zero) {
      ins.add((v.getRange(0, 8).toInt(), v.getRange(8, 16).toInt()));
    }
  });
  reset.put(1);
  Simulator.registerAction(135, () => reset.put(0));
  Simulator.setMaxSimTime(2000);
  await Simulator.run();
  // Past the reset, the SCLK words are the halves in order.
  final tail = outs.sublist(8);
  for (var i = 1; i < tail.length; i++) {
    expect(tail[i], (tail[i - 1] + 1) & 0xFF, reason: 'out $i: $tail');
  }
  final it = ins.sublist(4);
  for (var i = 0; i < it.length; i++) {
    expect(it[i].$2, (it[i].$1 + 1) & 0xFF, reason: 'pair $i: $it');
    if (i > 0) expect(it[i].$1, (it[i - 1].$2 + 1) & 0xFF);
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  test('SCLK edges on the controller edges', () => _run(20));
  test('SCLK edges one tCK after the controller edges', () => _run(30));
}
