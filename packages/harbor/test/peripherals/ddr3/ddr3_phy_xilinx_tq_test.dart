/// The DQ and DQS OSERDESE2 of [Ddr3PhyXilinx] pass T1 to TQ
/// (DATA_RATE_TQ BUF), and each T1 comes straight from a flop.
library;

import 'package:harbor/src/blackbox/xilinx/xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_phy_xilinx_top.dart';

/// The module whose output drives [l], through wires only, or null when a
/// gate or no driver comes first.
Module? _driver(Logic l) {
  Logic? x = l.srcConnection;
  final seen = <Logic>{};
  while (x != null && seen.add(x)) {
    if (x.isOutput && x.parentModule != null) return x.parentModule;
    x = x.srcConnection;
  }
  return null;
}

void main() {
  tearDown(Simulator.reset);

  for (final (name, cfg, p) in [
    ('KC705', const HarborDdrConfig.kc705(), kc705Phy),
    ('AX7203', const HarborDdrConfig.ax7203(), ax7203Phy),
  ]) {
    test('$name: DQ and DQS tristate is BUF, T1 from a flop', () async {
      final top = Ddr3PhyXilinxTop(cfg, p, treeClocks: false);
      await top.build();
      final sv = top.dumpSystemVerilog();

      final inst = {
        for (final m in RegExp(
          r'^\s*OSERDESE2\s+#\((.*?)\)\s*(\w+)\s*\(',
          multiLine: true,
          dotAll: true,
        ).allMatches(sv))
          m.group(2)!: m.group(1)!,
      };
      final dqOrDqs = inst.keys.where(
        (n) => n.startsWith('dq_oserdes_') || n.startsWith('dqs_oserdes_'),
      );
      expect(dqOrDqs.length, cfg.dataWidth + cfg.dataWidth ~/ 8);
      for (final n in dqOrDqs) {
        expect(inst[n], contains('.DATA_RATE_TQ("BUF")'), reason: n);
      }

      // In the SV each T1 is a flop output: the net is set only in an
      // always_ff, never by an assign that could hold an inverter.
      final t1 = {
        for (final m in RegExp(
          r'\)\s*(dqs?_oserdes_\d+)\s*\(.*?\.T1\((\w+)\)',
          dotAll: true,
        ).allMatches(sv))
          m.group(1)!: m.group(2)!,
      };
      expect(t1.keys.toSet(), dqOrDqs.toSet());
      for (final MapEntry(key: n, value: net) in t1.entries) {
        expect(net, matches(RegExp(r'^dqs?_t_\d+_io$')), reason: n);
        expect(sv, matches(RegExp('\\b$net\\s*<=')), reason: n);
        expect(sv, isNot(matches(RegExp('assign\\s+$net\\s*='))), reason: n);
      }

      final sers = top.phy.subModules.whereType<XilinxOserdese2>().where(
        (m) =>
            m.name.startsWith('dq_oserdes_') ||
            m.name.startsWith('dqs_oserdes_'),
      );
      expect(sers.length, dqOrDqs.length);
      // In the netlist T1 goes back through wires only to a flop output, so
      // no gate, and no inverter, is between the flop and the OSERDESE2.
      for (final s in sers) {
        final d = _driver(s.input('T1'));
        expect(d, isA<Sequential>(), reason: '${s.name} T1');
      }
    });
  }
}
