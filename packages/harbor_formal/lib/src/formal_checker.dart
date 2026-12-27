import 'package:meta/meta.dart';
import 'package:rohd/rohd.dart';

/// The global switch for formal checkers.
abstract final class HarborFormal {
  /// When true, Harbor modules build their checkers. When false, they build
  /// none and their RTL does not change. A module reads it when it is
  /// constructed, so set it before the constructor runs. The checkers add
  /// RTL with no outputs, so use the switch for simulation and formal runs
  /// only, not for a bitstream or a chip.
  static bool enabled = false;
}

/// The kind of a formal property.
enum FormalKind {
  assertion('assert'),
  assumption('assume'),
  coverage('cover');

  /// The SystemVerilog keyword.
  final String keyword;

  const FormalKind(this.keyword);
}

/// A property that is false at a rising clock edge with reset low.
class FormalViolation implements Exception {
  /// The property name.
  final String name;

  /// The index of the rising clock edge, 0 for the first one the checker
  /// sees.
  final int cycle;

  /// An assertion or an assumption.
  final FormalKind kind;

  const FormalViolation(this.name, this.cycle, {required this.kind});

  @override
  String toString() =>
      'FormalViolation: ${kind.keyword} $name is false at cycle $cycle';
}

/// A checker has no more room to track the traffic. This is a limit of the
/// checker, not a fault of the design. Make the checker deeper.
class FormalCapacityExceeded implements Exception {
  /// The limit name.
  final String name;

  /// The index of the rising clock edge.
  final int cycle;

  const FormalCapacityExceeded(this.name, this.cycle);

  @override
  String toString() =>
      'FormalCapacityExceeded: $name is full at cycle $cycle, make the '
      'checker deeper';
}

// The value of a signal at the start of the current tick. A clock edge reads
// the value from before the edge, also when a stimulus changed the signal
// earlier in the same tick.
class _Sample {
  final Logic signal;
  LogicValue? _pre;
  int _preTime = -1;

  _Sample(this.signal) {
    signal.glitch.listen((e) {
      if (Simulator.phase != SimulatorPhase.mainTick) return;
      if (_preTime != Simulator.time) {
        _preTime = Simulator.time;
        _pre = e.previousValue;
      }
    });
  }

  LogicValue get value =>
      _preTime == Simulator.time ? _pre ?? signal.value : signal.value;
}

class _Property {
  final String name;
  final FormalKind kind;
  final _Sample sample;
  final bool capacity;

  _Property(this.name, this.kind, this.sample, {this.capacity = false});
}

// Starts a formal run in reset.
class _FormalReset extends Module with SystemVerilog {
  _FormalReset(Logic reset)
    : super(name: 'formal_reset', definitionName: 'HarborFormalReset') {
    addInput('reset', reset);
  }

  @override
  String instantiationVerilog(
    String instanceType,
    String instanceName,
    Map<String, String> ports,
  ) =>
      '`ifdef FORMAL\n'
      'initial assume (${ports['reset']});\n'
      '`endif';
}

class _FormalProperty extends Module with SystemVerilog {
  final FormalKind kind;
  final String label;

  _FormalProperty(Logic clk, Logic reset, Logic cond, this.kind, this.label)
    : super(name: 'formal_$label', definitionName: 'HarborFormalProperty') {
    addInput('clk', clk);
    addInput('reset', reset);
    addInput('cond', cond);
  }

  Logic get cond => input('cond');

  @override
  String instantiationVerilog(
    String instanceType,
    String instanceName,
    Map<String, String> ports,
  ) =>
      '`ifdef FORMAL\n'
      '// $label\n'
      'always @(posedge ${ports['clk']}) if (!${ports['reset']}) '
      '${kind.keyword} (${ports['cond']});\n'
      '`endif';
}

/// A module that holds formal properties on a clock and an active high
/// reset.
///
/// Each property becomes an `ifdef FORMAL` block with an immediate assert,
/// assume or cover in an `always @(posedge clk) if (!reset)` process, so
/// yosys and SymbiYosys read it. In ROHD simulation, a false assertion or
/// assumption at a rising edge with reset low ends the simulation, and
/// [Simulator.run] throws a [FormalViolation]. Values are from before the
/// edge. An X or Z value is false.
///
/// A formal run starts in reset: each checker adds `initial assume (reset)`.
/// Simulation checks nothing until the checker sees reset high at an edge.
/// [pastValid] is low until one edge after reset. A property that reads
/// [past] or [stable] must hold when [pastValid] is low.
///
/// Signals from outside the checker come in through [probe]. The helpers
/// and the properties take signals in the checker only.
class FormalChecker extends Module {
  /// The clock input.
  late final Logic clk;

  /// The reset input, active high.
  late final Logic reset;

  /// High from the second rising edge with reset low, so [past] holds a
  /// value from out of reset.
  late final Logic pastValid;

  /// Hits of each cover property in simulation.
  final Map<String, int> coverHits = {};

  final List<_Property> _props = [];
  late final _Sample _reset;
  int _cycle = -1;
  int _time = -1;
  bool _armed = false;
  int _pasts = 0;

  FormalChecker(
    Logic clk,
    Logic reset, {
    super.name = 'formal',
    String? definitionName,
  }) : super(definitionName: definitionName ?? 'HarborFormalChecker') {
    this.clk = addInput('clk', clk);
    this.reset = addInput('reset', reset);
    _reset = _Sample(this.reset);
    _FormalReset(this.reset);
    pastValid = flop(
      this.clk,
      Logic.from(Const(1)),
      reset: this.reset,
    ).named('past_valid');
    this.clk.glitch.listen((e) {
      if (e.previousValue == LogicValue.zero && e.newValue == LogicValue.one) {
        _edge();
      }
    });
  }

  /// Adds [signal] from outside the checker as the input [name].
  Logic probe(Logic signal, String name) =>
      addInput(name, signal, width: signal.width);

  /// [cond] must be high at each rising edge with reset low.
  void assertAlways(Logic cond, String name) =>
      _add(cond, name, FormalKind.assertion);

  /// The formal tool takes [cond] as high at each rising edge with reset
  /// low. Simulation checks it like an assertion.
  void assume(Logic cond, String name) =>
      _add(cond, name, FormalKind.assumption);

  /// The formal tool must find a trace where [cond] is high at a rising
  /// edge with reset low. Simulation counts the hits in [coverHits].
  void cover(Logic cond, String name) {
    _add(cond, name, FormalKind.coverage);
    coverHits[name] = 0;
  }

  /// [cond] is high while the checker has room for the traffic. The formal
  /// tool takes it as an assumption. Simulation throws a
  /// [FormalCapacityExceeded] when it is low.
  void limit(Logic cond, String name) =>
      _add(cond, name, FormalKind.assumption, capacity: true);

  /// [sig] as it was [n] rising edges ago.
  Logic past(Logic sig, [int n = 1]) {
    if (n < 1) throw ArgumentError.value(n, 'n', 'must be >= 1');
    var out = sig;
    final id = _pasts++;
    for (var i = 1; i <= n; i++) {
      out = flop(clk, out).named('past${id}_$i');
    }
    return out;
  }

  /// High when [sig] is the same as at the last rising edge.
  Logic stable(Logic sig) => sig.eq(past(sig));

  /// High when exactly one bit of [sig] is high.
  Logic oneHot(Logic sig) =>
      sig.width == 1 ? sig : sig.neq(0) & (sig & (sig - 1)).eq(0);

  /// Adds the rules of a valid and ready handshake: after a cycle with
  /// [valid] high and [ready] low, [valid] stays high and [payload] does not
  /// change. [prefix] starts each property name.
  @protected
  void handshake(Logic valid, Logic ready, List<Logic> payload, String prefix) {
    final waited = pastValid & past(valid & ~ready);
    assertAlways(~waited | valid, '${prefix}valid_held');
    if (payload.isNotEmpty) {
      assertAlways(
        ~waited | stable(payload.rconcat()),
        '${prefix}payload_stable',
      );
    }
  }

  void _add(Logic cond, String name, FormalKind kind, {bool capacity = false}) {
    if (cond.width != 1) {
      throw ArgumentError('formal property $name must be 1 bit wide');
    }
    if (_props.any((p) => p.name == name)) {
      throw ArgumentError('formal property $name is already in $this');
    }
    final p = _FormalProperty(clk, reset, cond, kind, name);
    _props.add(_Property(name, kind, _Sample(p.cond), capacity: capacity));
  }

  void _edge() {
    if (Simulator.time < _time) {
      _cycle = -1;
      _armed = false;
    }
    _time = Simulator.time;
    _cycle++;
    final r = _reset.value;
    if (r == LogicValue.one) _armed = true;
    if (!_armed || r != LogicValue.zero) return;
    for (final p in _props) {
      final v = p.sample.value;
      final high = v == LogicValue.one;
      if (p.kind == FormalKind.coverage) {
        if (high) coverHits[p.name] = coverHits[p.name]! + 1;
      } else if (!high) {
        Simulator.throwException(
          p.capacity
              ? FormalCapacityExceeded(p.name, _cycle)
              : FormalViolation(p.name, _cycle, kind: p.kind),
          StackTrace.current,
        );
      }
    }
  }
}
