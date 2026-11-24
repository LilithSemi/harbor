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
/// logic, the number of signals the walk visits, and the number of flop
/// inputs it stops at. An input of a [Sequential] ends a path.
(Set<Logic>, int, int) _combReach(Logic from, Module root) {
  final seen = <Logic>{};
  final out = <Logic>{};
  var stops = 0;
  final todo = [from];
  while (todo.isNotEmpty) {
    final s = todo.removeLast();
    if (!seen.add(s)) continue;
    if (!_inside(s.parentModule, root)) out.add(s);
    todo.addAll(s.dstConnections);
    final m = s.parentModule;
    if (s.isInput && m != null && m.subModules.isEmpty) {
      if (m is Sequential || m is FlipFlop) {
        stops++;
        continue;
      }
      todo.addAll(m.outputs.values);
    }
  }
  return (out, seen.length, stops);
}

void main() {
  for (final kind in HarborFabricKind.values) {
    test(
      '${kind.name}: the request FIFO read data stops at bridge flops',
      () async {
        final file = CdcRegFile(kind, cross: true);
        await file.build();
        final cdc = file.subModules.singleWhere((m) => m.name == 'bus_cdc');
        final fifo = cdc.subModules.singleWhere((m) => m.name == 'req_fifo');
        final (reach, visited, stops) = _combReach(fifo.output('rd_data'), cdc);
        expect(visited, greaterThan(10), reason: 'the walk stopped early');
        expect(stops, greaterThan(0), reason: 'the walk found no flop');
        expect(reach.map((s) => s.name), isEmpty);
      },
    );
  }
}
