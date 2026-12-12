import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// A leaf cell and the inputs of it that a walk reached.
typedef _Sink = ({Module cell, Set<Logic> ports});

/// The first clocked or black box cells that [from] reaches with no flop
/// between.
List<_Sink> _sinks(Logic from) {
  final found = <Module, Set<Logic>>{};
  final seen = <Logic>{};
  final todo = [from];
  while (todo.isNotEmpty) {
    final s = todo.removeLast();
    if (!seen.add(s)) continue;
    for (final d in s.dstConnections) {
      final m = d.parentModule;
      if (d.isInput && m != null && m.subModules.isEmpty) {
        // A RAM model reads with no clock.
        if (m is InlineSystemVerilog ||
            m is Combinational ||
            m is Add ||
            m is Subtract ||
            d.name == 'rd_addr') {
          todo.addAll(m.outputs.values);
        } else {
          (found[m] ??= {}).add(d);
        }
      } else {
        todo.add(d);
      }
    }
  }
  return [for (final e in found.entries) (cell: e.key, ports: e.value)];
}

/// The name of the signal at the start of the wires to [s], a top input
/// or a cell output.
String _root(Logic s) {
  var x = s;
  while (x.srcConnection != null &&
      !(x.isInput && x.parentModule?.parent == null)) {
    x = x.srcConnection!;
  }
  return x.name;
}

/// The clock of [cell], or null for a cell with no clock.
String? _clock(Module cell) {
  if (cell is Sequential)
    return _root(cell.input(cell.triggerEdges[0].portName));
  for (final n in const ['CLKDIV', 'clk', 'wr_clk']) {
    final p = cell.tryInput(n);
    if (p != null) return _root(p);
  }
  return null;
}

/// True when [sink] is an asynchronous assert, synchronous release chain of
/// two flops or more, and the walk reached only its reset.
bool _isSync(_Sink sink) {
  final c = sink.cell;
  if (c is! Sequential || !c.asyncReset || c.triggerEdges.length < 2) {
    return false;
  }
  if (c.outputs.length < 2) return false;
  final rst = c.input(c.triggerEdges[1].portName).srcConnection;
  return sink.ports.every((p) => p.srcConnection == rst);
}

String _describe(_Sink s) =>
    '${s.cell.hierarchy().map((m) => m.uniqueInstanceName).join('.')} '
    '(${s.cell.runtimeType}) on ${_clock(s.cell)}, '
    'ports ${s.ports.map((p) => p.name).toList()}';

void main() {
  tearDown(Simulator.reset);

  final builds = {
    'arty s7 with the aligned clkdiv': () => HarborDdr3(
      board: HarborDdr3Board.artyS7(alignedDqClkDiv: true),
      baseAddress: 0,
      clockHz: 83333333,
      protocol: HarborFabricKind.axi4,
      target: const HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
      ),
    ),
    'orangecrab': () => HarborDdr3(
      board: HarborDdr3Board.orangeCrab(),
      baseAddress: 0,
      clockHz: 100000000,
      protocol: HarborFabricKind.wishbone,
    ),
  };

  for (final MapEntry(key: name, value: make) in builds.entries) {
    test('$name: ddr_reset reaches flops only through synchronizers', () async {
      final ddr = make();
      await ddr.build();
      final first = _sinks(ddr.input('ddr_reset'));
      final clocks = <String?>{};
      for (final s in first) {
        expect(_isSync(s), isTrue, reason: _describe(s));
        clocks.add(_clock(s.cell));
      }
      expect(clocks, {'clk', 'ddr_clk'});

      // Past the synchronizers on ddr_clk, the reset goes only to cells on
      // ddr_clk, to other synchronizers and to the IDELAYCTRL RST, which is
      // asynchronous.
      final syncs = [
        for (final s in first)
          if (_clock(s.cell) == 'ddr_clk') s.cell,
      ];
      expect(syncs, isNotEmpty);
      final next = <Module>{};
      for (final c in syncs) {
        for (final s in _sinks(c.outputs.values.last)) {
          next.add(s.cell);
          final ok =
              _clock(s.cell) == 'ddr_clk' ||
              _isSync(s) ||
              s.cell is XilinxIdelayctrl;
          expect(ok, isTrue, reason: _describe(s));
        }
      }
      if (ddr.board.xilinx != null) {
        expect(next.whereType<XilinxOserdese2>(), isNotEmpty);
        expect(next.whereType<XilinxIserdese2>(), isNotEmpty);
        expect(next.whereType<XilinxIdelayctrl>(), isNotEmpty);
      }
    });
  }
}
