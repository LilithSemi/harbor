import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_front.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_init.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_scheduler.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

bool _inside<T>(Module cell) {
  for (Module? m = cell; m != null; m = m.parent) {
    if (m is T) return true;
  }
  return false;
}

List<Module> _cells(Module m) =>
    m.subModules.isEmpty ? [m] : [for (final s in m.subModules) ..._cells(s)];

bool _isFlop(Module? m) => m is Sequential || m is FlipFlop;

// The receivers of each driver of [seq], with the conditions above each
// assign.
Map<Logic, Set<Logic>> _receiversOf(Sequential seq) {
  final out = <Logic, Set<Logic>>{};
  void visit(Conditional c, List<Logic> conds) {
    switch (c) {
      case ConditionalAssign():
        for (final d in [c.driver, ...conds]) {
          (out[d] ??= {}).add(c.receiver);
        }
      case If():
        final seen = [...conds];
        for (final i in c.iffs) {
          seen.add(i.condition);
          for (final t in i.then) {
            visit(t, seen.toList());
          }
        }
      case Case():
        final seen = [...conds, c.expression];
        for (final i in c.items) {
          seen.add(i.value);
          for (final t in i.then) {
            visit(t, seen.toList());
          }
        }
        for (final t in c.defaultItem ?? const <Conditional>[]) {
          visit(t, seen);
        }
      case ConditionalGroup():
        for (final t in c.conditionals) {
          visit(t, conds);
        }
      default:
        throw UnsupportedError('${c.runtimeType}');
    }
  }

  for (final c in seq.conditionals) {
    visit(c, const []);
  }
  return out;
}

// The flop outputs and the inputs of [root] in the combinational fan-in
// of [s].
Set<Logic> _fanIn(Module root, Logic s) {
  final out = <Logic>{};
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
    if (x.isInput && m == root) {
      out.add(x);
    } else if (x.isOutput && m != null && m.subModules.isEmpty) {
      if (_isFlop(m)) {
        out.add(x);
      } else {
        todo.addAll(m.inputs.values);
      }
    }
  }
  return out;
}

// The flop outputs whose D the flop output [q] reaches through logic. An
// output of [root] gives [root].
Set<Object> _fanOut(
  Module root,
  Logic q,
  Map<Sequential, Map<Logic, Set<Logic>>> rx,
) {
  final out = <Object>{};
  final seen = <Logic>{};
  final todo = [q];
  while (todo.isNotEmpty) {
    final x = todo.removeLast();
    if (!seen.add(x)) continue;
    if (x.isOutput && x.parentModule == root) out.add(root);
    for (final d in x.dstConnections) {
      final m = d.parentModule;
      if (d.isInput && m != null && m.subModules.isEmpty) {
        if (m is Sequential) {
          final r = (rx[m] ??= _receiversOf(m))[d.srcConnection] ?? const {};
          for (final v in r) {
            out.add(v.srcConnection!);
          }
        } else if (m is FlipFlop) {
          out.add(m.q);
        } else {
          todo.addAll(m.outputs.values);
        }
      } else {
        todo.add(d);
      }
    }
  }
  return out;
}

// The logic cells in the combinational fan-in of [s].
Set<Module> _coneCells(Logic s) {
  final out = <Module>{};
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
    if (x.isOutput && m != null && m.subModules.isEmpty && !_isFlop(m)) {
      if (out.add(m)) todo.addAll(m.inputs.values);
    }
  }
  return out;
}

String _where(Logic s) => [
  for (final m in s.parentModule?.hierarchy() ?? const <Module>[])
    m.uniqueInstanceName,
  s.name,
].join('.');

void main() {
  // The KC705 has the widest controller: two ranks, sixteen bank machines
  // and two read waists. Ddr3Train has Combinational blocks, which the depth
  // walk does not cost, so it has no depth check here.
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

  // The base had 13 levels, and the CAS pick went on into the rank timers.
  test('scheduler paths are at most 8 LUT levels', () {
    final p = harborWorstDepth(ddr, endIn: _inside<Ddr3Scheduler>);
    print(p);
    expect(p.levels, lessThanOrEqualTo(8), reason: '$p');
  });

  // A KC705 route had a 15.2 ns path from a bank queue valid flop through
  // the read and write trees and `mode_next` into a kept CAS flag.
  test('the CAS flags do not see the bank queue trees', () {
    final cut = <Logic>{};
    HarborDepthPath? first;
    for (var k = 0; k < 400; k++) {
      final p = harborWorstDepth(
        ddr,
        cut: cut,
        endIn: (c) {
          final n = c.parent?.name ?? '';
          return n.startsWith('keep_rd_ok') || n.startsWith('keep_wr_ok');
        },
      );
      first ??= p;
      if (p.levels <= 1) break;
      final names = {for (final s in p.signals) s.name};
      expect(names.intersection({'has_read', 'has_write'}), isEmpty);
      cut.add(p.signals[1]);
    }
    print(first);
    expect(first!.levels, greaterThan(0));
  });

  // KC705 routes put LUTs of the rank flags near the DFI, read from flops
  // that the DFI side also loads. The flops in front of the flags must
  // sit in the scheduler and load only the flags and each other.
  test('the rank flags read flops that only the flags load', () {
    final oks = [
      for (final c in _cells(ddr))
        if (c is Sequential &&
            c.parent is Ddr3KeepFlop &&
            _inside<Ddr3Scheduler>(c) &&
            (c.parent!.name.startsWith('keep_act_ok') ||
                c.parent!.name.startsWith('keep_cas_ok')))
          c,
    ];
    expect(oks, isNotEmpty);
    final okQ = {for (final k in oks) ...k.outputs.values};
    final front = <Logic>{};
    for (final k in oks) {
      front.addAll(_fanIn(ddr, k.parent!.input('d')));
    }
    for (final f in front) {
      expect(_isFlop(f.parentModule), isTrue, reason: _where(f));
      expect(
        _inside<Ddr3Scheduler>(f.parentModule!),
        isTrue,
        reason: _where(f),
      );
    }
    // The flops whose loads stay inside the set, from the flops the front
    // reaches.
    final rx = <Sequential, Map<Logic, Set<Logic>>>{};
    final loads = <Logic, Set<Object>>{};
    final todo = [...front];
    while (todo.isNotEmpty) {
      final f = todo.removeLast();
      if (loads.containsKey(f) || okQ.contains(f)) continue;
      final l = loads[f] = _fanOut(ddr, f, rx);
      todo.addAll(l.whereType<Logic>());
    }
    final keep = loads.keys.toSet();
    for (var changed = true; changed;) {
      changed = false;
      for (final f in keep.toList()) {
        if (loads[f]!.any((l) => !okQ.contains(l) && !keep.contains(l))) {
          keep.remove(f);
          changed = true;
        }
      }
    }
    bool outside(Object l) => !okQ.contains(l) && !keep.contains(l);
    final bad = [
      for (final f in front)
        if (!keep.contains(f))
          '${_where(f)} -> ${[for (final l in loads[f]!.where(outside).take(8)) l is Logic ? _where(l) : 'output'].join(', ')}',
    ];
    print('${front.length} flops in front of ${oks.length} flags');
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  // A KC705 route put the gap counters far from the rank flags, and a
  // flag path went to the counter logic and back. The flags must read
  // the counters only through flops, with no logic in common.
  test('the rank flags and the gap counters share no logic', () {
    final rx = <Sequential, Map<Logic, Set<Logic>>>{};
    final gapCells = <Module>{};
    final gapQ = <Logic>{};
    for (final c in _cells(ddr)) {
      if (c is! Sequential || !_inside<Ddr3Scheduler>(c)) continue;
      final r = rx[c] ??= _receiversOf(c);
      for (final MapEntry(key: d, value: v) in r.entries) {
        final gaps = v.where((l) => RegExp(r'^gap_\w+\d$').hasMatch(l.name));
        if (gaps.isEmpty) continue;
        gapQ.addAll(gaps.map((g) => g.srcConnection!));
        gapCells.addAll(_coneCells(d));
      }
    }
    expect(gapQ, isNotEmpty);
    final oks = [
      for (final c in _cells(ddr))
        if (c is Sequential &&
            c.parent is Ddr3KeepFlop &&
            _inside<Ddr3Scheduler>(c) &&
            (c.parent!.name.startsWith('keep_act_ok') ||
                c.parent!.name.startsWith('keep_cas_ok')))
          c.parent!,
    ];
    expect(oks, isNotEmpty);
    final bad = <String>[];
    for (final k in oks) {
      final d = k.input('d');
      for (final f in _fanIn(ddr, d)) {
        if (gapQ.contains(f)) bad.add('${k.name} reads ${_where(f)}');
      }
      for (final m in _coneCells(d).intersection(gapCells)) {
        bad.add(
          '${k.name} shares ${m.hierarchy().map((h) => h.uniqueInstanceName).join('.')}',
        );
      }
    }
    print('${gapQ.length} gap counters, ${gapCells.length} gap cells');
    expect(bad, isEmpty, reason: bad.take(20).join('\n'));
  });

  // The base had 14 levels, from the timers through the MR0 bits.
  test('init paths are at most 8 LUT levels', () {
    final p = harborWorstDepth(ddr, endIn: _inside<Ddr3Init>);
    print(p);
    expect(p.levels, lessThanOrEqualTo(8), reason: '$p');
  });

  // The front stage pops on the bank ready of the scheduler. That loop
  // from the stage flops through `enq_ready` and back went across the chip
  // when the ready took the bank decode that the bank machines also take.
  test('the stage ready loop is at most 5 LUT levels, not by enq_bank', () {
    final cut = <Logic>{};
    var worst = 0;
    HarborDepthPath? at;
    for (var k = 0; k < 400; k++) {
      final p = harborWorstDepth(ddr, cut: cut, endIn: _inside<Ddr3Front>);
      if (p.levels <= 2) break;
      final names = {for (final s in p.signals) s.name};
      if (names.contains('enq_ready')) {
        expect(names.intersection({'enq_bank', 'enq_idx'}), isEmpty);
        if (p.levels > worst) {
          worst = p.levels;
          at = p;
        }
      }
      cut.add(p.signals.last);
    }
    print(at);
    expect(at, isNotNull);
    expect(worst, lessThanOrEqualTo(5), reason: '$at');
  });

  test('the reorder RAM writes come from kept flops, 64 bits each', () {
    final rams = [
      for (final c in _cells(ddr))
        if (c is Ddr3TrainRam &&
            _inside<Ddr3Front>(c) &&
            c.name.contains('_rob_ram'))
          c,
    ];
    expect(rams, isNotEmpty);
    final keeps = {
      for (final c in _cells(ddr))
        if (c.parent is Ddr3KeepFlop && _inside<Ddr3Front>(c)) c.parent!.name,
    };
    for (final r in rams) {
      expect(r.width, lessThanOrEqualTo(64));
      // One write enable and one copy of each address bit for each RAM.
      final g = r.name.split('rob_ram').last;
      final w = r.name.split('_rob_ram').first;
      expect(keeps, contains('${w}_rob_we_g$g'));
      for (var b = 0; b < r.addrWidth; b++) {
        expect(keeps, contains('${w}_rob_wa${b}_g$g'));
      }
    }
    final p = harborWorstDepth(
      ddr,
      endIn: (c) => _inside<Ddr3KeepFlop>(c) && _inside<Ddr3Front>(c),
    );
    print(p);
    expect(p.levels, lessThanOrEqualTo(6), reason: '$p');
  });
}
