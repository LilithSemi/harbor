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
        endIn: (c) => c.parent?.name.startsWith('keep_cas_ok') ?? false,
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
