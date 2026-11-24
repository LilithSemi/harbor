/// The seam inputs of [Ddr3PhyXilinx] reach no output flop in the same
/// cycle: the tristate flops of DQ and DQS and the flops that feed the
/// OSERDESE2 data inputs.
library;

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

bool _isOutputFlop(String n) =>
    RegExp(r'^(dq_t|dqs_t|dq_d|dm_d|dqs_d)_\d+(_p|_io)?$').hasMatch(n) ||
    RegExp(r'^cmd_\w+_d$').hasMatch(n);

/// The flops that [from] reaches through logic only, and the count of
/// signals the walk visits.
({Map<Module, Set<String>> flops, int visited}) _combPath(Logic from) {
  final seen = <Logic>{from};
  final flops = <Module, Set<String>>{};
  final work = [from];
  while (work.isNotEmpty) {
    final n = work.removeLast();
    for (final dst in n.dstConnections) {
      final m = dst.parentModule;
      if (dst.isInput && m != null && m != from.parentModule) {
        if (m is Sequential || m is FlipFlop) {
          flops[m] = {
            for (final o in m.outputs.values)
              for (final q in o.dstConnections) q.name,
          };
          continue;
        }
        for (final o in m.outputs.values) {
          if (seen.add(o)) work.add(o);
        }
        continue;
      }
      if (seen.add(dst)) work.add(dst);
    }
  }
  return (flops: flops, visited: seen.length);
}

void main() {
  tearDown(Simulator.reset);

  for (final (name, cfg, p) in [
    (
      'KC705, two ranks, HP',
      const HarborDdrConfig.kc705(),
      const Ddr3PhyXilinxConfig(
        bank: Ddr3XilinxBank.hp,
        tCkPs: 3000,
        maxRoundTripPs: 3500,
      ),
    ),
    (
      'AX7203, HR',
      const HarborDdrConfig.ax7203(),
      const Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hr, tCkPs: 2500),
    ),
  ]) {
    test('$name: no seam input reaches an output flop in one cycle', () async {
      final c = Ddr3PhyXilinx.dfiFor(cfg, p);
      final phy = Ddr3PhyXilinx(
        Logic(),
        Logic(),
        dfi: Ddr3Dfi(c),
        config: p,
        standIn: true,
      );
      await phy.build();

      final targets = {
        for (final s in phy.signals)
          if (_isOutputFlop(s.name)) s.name,
      };
      expect(
        targets.where((t) => t.startsWith('dqs_t_')).length,
        3 * c.lanes,
        reason: 'the walk must have the flops to look for',
      );

      final seam = Ddr3Dfi(c).getPorts({PairDirection.fromConsumer}).keys;
      var visited = 0;
      var flopCount = 0;
      final bad = <String>[];
      for (final n in seam) {
        final r = _combPath(phy.input(n));
        visited += r.visited;
        flopCount += r.flops.length;
        for (final q in r.flops.values.expand((s) => s)) {
          if (targets.contains(q)) bad.add('$n -> $q');
        }
      }
      expect(visited, greaterThan(10));
      expect(flopCount, greaterThanOrEqualTo(1));
      expect(bad, isEmpty);
    });
  }
}
