import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// Counters on both sides of a [Ddr3Ecp5Gearbox].
class _GearTop extends Module {
  late final Ddr3Ecp5Gearbox gear;

  _GearTop(Logic clk, Logic sclk, Logic reset) : super(name: 'gear_top') {
    clk = addInput('clk', clk);
    sclk = addInput('sclk', sclk);
    reset = addInput('reset', reset);
    final n = Logic(name: 'n', width: 7);
    Sequential(clk, reset: reset, [n < n + 1]);
    final m = Logic(name: 'm', width: 8);
    Sequential(sclk, reset: reset, [m < m + 1]);
    gear = Ddr3Ecp5Gearbox(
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
    addOutput('out', width: 8) <= gear.outNarrow;
    addOutput('in_wide', width: 16) <= gear.inWide;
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

/// One tCK is 10 time units: the controller clock rises at 20 + 40 n and
/// SCLK at [sclkRise] + 20 n. Each net that crosses into a clock domain
/// must hold for [setup] before the edge that takes it.
Future<void> _run(int sclkRise, {int setup = 5}) async {
  final clk = _clock('clk', 40, 20);
  final sclk = _clock('sclk', 20, sclkRise);
  final reset = Logic(name: 'reset');
  final top = _GearTop(clk, sclk, reset);
  await top.build();
  final cs = top.gear.output('cross_s');
  final cc = top.gear.output('cross_c');
  var lastS = 0;
  var lastC = 0;
  cs.changed.listen((_) => lastS = Simulator.time);
  cc.changed.listen((_) => lastC = Simulator.time);
  final errors = <String>[];
  final outs = <int>[];
  final ins = <(int, int)>[];
  final live = () => reset.value == LogicValue.zero && Simulator.time > 400;
  sclk.posedge.listen((_) {
    final t = Simulator.time;
    if (live() && t - lastS < setup && t != lastS) {
      errors.add('SCLK edge at $t takes a net that changed at $lastS');
    }
  });
  clk.posedge.listen((_) {
    final t = Simulator.time;
    if (live() && t - lastC < setup && t != lastC) {
      errors.add('controller edge at $t takes a net that changed at $lastC');
    }
  });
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
  Simulator.setMaxSimTime(3000);
  await Simulator.run();
  expect(errors, isEmpty);
  // Past the start, the SCLK words are the halves in order.
  final tail = outs.sublist(20);
  for (var i = 1; i < tail.length; i++) {
    expect(tail[i], (tail[i - 1] + 1) & 0xFF, reason: 'out $i: $tail');
  }
  final it = ins.sublist(10);
  for (var i = 0; i < it.length; i++) {
    expect(it[i].$2, (it[i].$1 + 1) & 0xFF, reason: 'pair $i: $it');
    if (i > 0) expect(it[i].$1, (it[i - 1].$2 + 1) & 0xFF);
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  // SCLK comes from ECLKSYNCB and CLKDIVF, the controller clock from the
  // PLL: their edges are apart by an unknown insertion offset d.
  for (final (phase, d) in [
    (0, 0),
    (0, 3),
    (0, 8),
    (10, 0),
    (10, 3),
    (10, 8),
  ]) {
    test(
      'SCLK ${phase ~/ 10} tCK plus ${d / 10} tCK after the controller '
      'edge',
      () => _run(20 + phase + d),
    );
  }
}
