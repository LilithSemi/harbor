import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_init.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_scheduler.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

Iterable<Module> _all(Module m) sync* {
  yield m;
  for (final s in m.subModules) {
    yield* _all(s);
  }
}

bool _isFlop(Module? m) => m is Sequential || m is FlipFlop;

// The logic cells and the flop outputs in the combinational fan-in of [s].
(Set<Module>, Set<Logic>) _cone(Logic s) {
  final cells = <Module>{};
  final flops = <Logic>{};
  final seen = <Logic>{};
  final todo = [s];
  while (todo.isNotEmpty) {
    final x = todo.removeLast();
    if (x is Const || !seen.add(x)) continue;
    if (x is LogicStructure && x.elements.isNotEmpty) {
      todo.addAll(x.elements);
      continue;
    }
    final src = x.srcConnection;
    if (src != null) {
      todo.add(src);
      continue;
    }
    final m = x.parentModule;
    if (x.isOutput && m != null && m.subModules.isEmpty) {
      if (_isFlop(m)) {
        flops.add(x);
      } else if (cells.add(m)) {
        todo.addAll(m.inputs.values);
      }
    }
  }
  return (cells, flops);
}

void main() {
  late HarborDdr3 ddr;

  setUpAll(() async {
    ddr = HarborDdr3(
      board: HarborDdr3Board.kc705(),
      baseAddress: 0x80000000,
      clockHz: 100000000,
      protocol: HarborFabricKind.axi4,
    );
    await ddr.build();
  });

  tearDownAll(Simulator.reset);

  // KC705 routes put the one gate in front of the ACT flags of a rank far
  // from its inputs and far from some flags. Each bank flag must have its
  // own gates and read a kept flop that the flags of no other bank read, so
  // synthesis cannot merge the gates again.
  test('each bank flag has its own gates and its own kept copy', () {
    final sched = _all(ddr).whereType<Ddr3Scheduler>().single;
    final flags = [
      for (final m in _all(sched))
        if (m is Ddr3KeepFlop &&
            RegExp(r'^keep_(act|rd|wr)_ok\d+$').hasMatch(m.name))
          m,
    ];
    // Two ranks of eight banks, three flags each.
    expect(flags, hasLength(48));
    int bank(Module f) => int.parse(RegExp(r'\d+$').firstMatch(f.name)![0]!);
    final cones = {for (final f in flags) f: _cone(f.input('d'))};
    final readers = <Logic, Set<int>>{};
    for (final MapEntry(key: f, value: (_, flops)) in cones.entries) {
      for (final q in flops) {
        (readers[q] ??= {}).add(bank(f));
      }
    }
    final bad = <String>[];
    for (final f in flags) {
      final (cells, flops) = cones[f]!;
      expect(cells, isNotEmpty, reason: f.name);
      for (final g in flags) {
        if (identical(f, g)) continue;
        final shared = cells.intersection(cones[g]!.$1);
        if (shared.isNotEmpty) {
          bad.add('${f.name} and ${g.name} share ${shared.first.name}');
        }
      }
      final own = flops.where(
        (q) =>
            readers[q]!.length == 1 &&
            q.parentModule?.parent is Ddr3KeepFlop &&
            q.parentModule!.parent!.name.startsWith('keep_okc_'),
      );
      if (own.isEmpty) bad.add('${f.name} reads no kept copy of its own');
    }
    expect(bad, isEmpty, reason: bad.take(20).join('\n'));
    final copies = [
      for (final m in _all(sched))
        if (m is Ddr3KeepFlop &&
            RegExp(r'^keep_okc_\w+_b\d+$').hasMatch(m.name))
          m,
    ];
    // ACT, CAS sent, CAS here and CAS write for each of the 16 banks.
    expect(copies, hasLength(64));
  });

  // A KC705 route took the CL check through an adder of CL in the
  // scheduler. The check reads kept copies of the timers only.
  test('the init checks read their own kept timer copies', () {
    final init = _all(ddr).whereType<Ddr3Init>().single;
    final checks = init.internalSignals
        .singleWhere((s) => s.name == 'checks_ok')
        .srcConnection!
        .parentModule!;
    final flops = {for (final i in checks.inputs.values) ..._cone(i).$2};
    final names = {
      for (final q in flops)
        q.parentModule?.parent is Ddr3KeepFlop
            ? q.parentModule!.parent!.name
            : q.name,
    };
    expect(names, isNotEmpty);
    for (final n in names) {
      expect(n, startsWith('keep_chk_'));
    }
  });
}
