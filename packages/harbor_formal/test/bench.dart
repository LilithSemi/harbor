import 'package:harbor_formal/harbor_formal.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// A top module with a clock, a reset and the inputs [widths], and a
/// checker that [make] builds from them.
class Bench extends Module {
  final Map<String, Logic> drive = {};
  late final FormalChecker checker;

  Bench(
    Map<String, int> widths,
    FormalChecker Function(Logic clk, Logic reset, Map<String, Logic> ins) make,
  ) : super(name: 'bench', definitionName: 'Bench') {
    final clk = addInput('clk', SimpleClockGenerator(10).clk);
    final reset = addInput('reset', drive['reset'] = Logic());
    final ins = {
      for (final MapEntry(:key, :value) in widths.entries)
        key: addInput(key, drive[key] = Logic(width: value), width: value),
    };
    checker = make(clk, reset, ins);
  }
}

/// Runs [steps] on [b], one map of input values per cycle. Reset is high
/// in the first [resetCycles] cycles. The rising edge of cycle i reads the
/// values of step i.
Future<void> runSteps(
  Bench b,
  List<Map<String, int>> steps, {
  int resetCycles = 2,
}) async {
  await b.build();
  for (var i = 0; i < steps.length; i++) {
    Simulator.registerAction(10 * i, () {
      b.drive['reset']!.put(i < resetCycles ? 1 : 0);
      for (final MapEntry(:key, :value) in steps[i].entries) {
        b.drive[key]!.put(value);
      }
    });
  }
  Simulator.setMaxSimTime(10 * steps.length);
  await Simulator.run();
}

/// Matches a [FormalViolation] of [name] at [cycle].
Matcher violation(String name, int cycle) => throwsA(
  isA<FormalViolation>()
      .having((v) => v.name, 'name', name)
      .having((v) => v.cycle, 'cycle', cycle),
);

/// [base] for [n] cycles, with [changes] at the cycle of each key.
List<Map<String, int>> stream(
  int n,
  Map<String, int> base, [
  Map<int, Map<String, int>> changes = const {},
]) => [
  for (var i = 0; i < n; i++) {...base, ...?changes[i]},
];

/// The SystemVerilog of [m] with no generation header.
String svOf(Module m) => SystemVerilogService(m, register: false).allContents;
