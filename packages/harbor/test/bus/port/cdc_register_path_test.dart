import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'cdc_harness.dart';

bool _inside(Module? m, Module root) {
  for (var p = m; p != null; p = p.parent) {
    if (identical(p, root)) return true;
  }
  return false;
}

/// The signals outside [root] that [from] reaches through combinational
/// logic, the number of signals the walk visits, and the flops it stops at.
/// An input of a [Sequential] ends a path.
(Set<Logic>, int, Set<Module>) _combReach(Logic from, Module root) {
  final seen = <Logic>{};
  final out = <Logic>{};
  final stops = <Module>{};
  final todo = [from];
  while (todo.isNotEmpty) {
    final s = todo.removeLast();
    if (!seen.add(s)) continue;
    if (!_inside(s.parentModule, root)) out.add(s);
    todo.addAll(s.dstConnections);
    final m = s.parentModule;
    if (s.isInput && m != null && m.subModules.isEmpty) {
      if (m is Sequential || m is FlipFlop) {
        stops.add(m);
        continue;
      }
      todo.addAll(m.outputs.values);
    }
  }
  return (out, seen.length, stops);
}

/// Walks from the request FIFO read data of the bridge `bus_cdc` in [top].
Future<(Set<Logic>, Set<Module>, Module)> _walk(Module top) async {
  await top.build();
  final cdc = top.subModules.singleWhere((m) => m.name == 'bus_cdc');
  final fifo = cdc.subModules.singleWhere((m) => m.name == 'req_fifo');
  final (reach, visited, stops) = _combReach(fifo.output('rd_data'), cdc);
  expect(visited, greaterThan(10), reason: 'the walk stopped early');
  expect(stops, isNotEmpty, reason: 'the walk found no flop');
  return (reach, stops, cdc);
}

void main() {
  for (final kind in HarborFabricKind.values) {
    test(
      '${kind.name}: the slave request FIFO read data stops at bridge flops',
      () async {
        final (reach, _, _) = await _walk(CdcRegFile(kind, cross: true));
        expect(reach.map((s) => s.name), isEmpty);
      },
    );

    test('${kind.name}: the master request FIFO read data stops before the '
        'fabric', () async {
      final master = CdcRegMaster(kind, cross: true);
      final (reach, stops, cdc) = await _walk(master);
      if (kind == HarborFabricKind.wishbone) {
        expect(reach.map((s) => s.name), isEmpty);
        return;
      }
      // The hold stage of AXI4 and TileLink catches the request.
      expect(
        reach.where((s) => s.parentModule == master).map((s) => s.name),
        isEmpty,
      );
      expect(
        stops.where((m) => !_inside(m, cdc) && m.parent == master),
        isNotEmpty,
        reason: 'the walk did not reach the hold flops',
      );
    });
  }
}
