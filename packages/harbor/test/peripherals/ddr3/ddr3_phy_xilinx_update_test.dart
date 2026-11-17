import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_phy_xilinx_update.dart';

/// Every class of request, as (name, sel, bit) for a lane.
List<(String, Ddr3DlySel, int, int)> _classes(UnitBench b) => [
  ('readDq', Ddr3DlySel.readDq, 3, 31),
  ('readDqs', Ddr3DlySel.readDqs, ddr3DlyBitDqs, 31),
  ('readGate', Ddr3DlySel.readGate, ddr3DlyBitDqs, b.c.gateTaps - 1),
  if (b.t.p.hasOdelay) ...[
    ('writeDq', Ddr3DlySel.writeDq, 5, 63),
    ('writeDqs', Ddr3DlySel.writeDqs, ddr3DlyBitDqs, 63),
  ],
  if (!b.t.p.fixedWriteShift) ('writeLat', Ddr3DlySel.writeLat, 0, 3),
];

void main() {
  tearDown(Simulator.reset);

  for (final t in phyCases) {
    test('after reset every delay is 0 and every entry is cleared '
        'on ${t.name}', () async {
      final b = UnitBench(t);
      await b.start();
      b.checkAll('after reset');
      // One step up on every entry reads 1 from the RAM, so each entry
      // has been cleared.
      final c = b.c;
      for (var r = 0; r < c.ranks; r++) {
        for (var l = 0; l < c.lanes; l++) {
          for (var bit = 0; bit < 8; bit++) {
            await b.request(
              Ddr3DlySel.readDq,
              Ddr3DlyOp.stepUp,
              0,
              rank: r,
              lane: l,
              bit: bit,
            );
          }
          if (t.p.hasOdelay) {
            for (var bit = 0; bit <= 8; bit++) {
              await b.request(
                Ddr3DlySel.writeDq,
                Ddr3DlyOp.stepUp,
                0,
                rank: r,
                lane: l,
                bit: bit,
              );
            }
          }
          for (final (_, sel, bit, _) in _classes(b)) {
            if (sel == Ddr3DlySel.readDq || sel == Ddr3DlySel.writeDq) continue;
            await b.request(
              sel,
              Ddr3DlyOp.stepUp,
              0,
              rank: r,
              lane: l,
              bit: bit,
            );
          }
          b.check(r, l, 'first step up');
        }
      }
      b.checkAll('first step up');
      // A reset clears them again.
      await b.reset();
      b.checkAll('second reset');
      await b.request(Ddr3DlySel.readDqs, Ddr3DlyOp.stepUp, 0);
      b.checkAll('after the second clear');
      await b.end();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('step up and step down saturate and keep the other entries '
        'on ${t.name}', () async {
      final b = UnitBench(t);
      await b.start();
      final c = b.c;
      final rng = Random(7);
      for (final (name, sel, bit, max) in _classes(b)) {
        for (var round = 0; round < (max > 64 ? 1 : 2); round++) {
          final r = rng.nextInt(c.ranks);
          final l = rng.nextInt(c.lanes);
          // Down at 0, up to the top and past it, then down to 0 and past.
          final steps = sel == Ddr3DlySel.writeLat ? 10 : max + 3;
          await b.request(
            sel,
            Ddr3DlyOp.stepDown,
            0,
            rank: r,
            lane: l,
            bit: bit,
          );
          b.check(r, l, '$name down at 0');
          for (var i = 0; i < steps; i++) {
            await b.request(
              sel,
              Ddr3DlyOp.stepUp,
              0,
              rank: r,
              lane: l,
              bit: bit,
            );
            if (i % 5 == 0 || i < 3 || i > max - 3)
              b.check(r, l, '$name up $i');
          }
          for (var i = 0; i < steps; i++) {
            await b.request(
              sel,
              Ddr3DlyOp.stepDown,
              0,
              rank: r,
              lane: l,
              bit: bit,
            );
            if (i % 5 == 0 || i > steps - 6) b.check(r, l, '$name down $i');
          }
          // Loads above the top saturate.
          for (final v in [max, max + 1, (1 << c.delayWidth) - 1, 0, 1]) {
            await b.request(sel, Ddr3DlyOp.load, v, rank: r, lane: l, bit: bit);
            b.check(r, l, '$name load $v');
          }
        }
        b.checkAll('$name sequences');
      }
      await b.end();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test(
      'a request that changes nothing is acked on ${t.name}',
      () async {
        final b = UnitBench(t);
        await b.start();
        // Bits past the pins, and write requests that this bank does not have.
        await b.request(Ddr3DlySel.readDq, Ddr3DlyOp.load, 9, bit: 9);
        await b.request(Ddr3DlySel.readDq, Ddr3DlyOp.load, 9, bit: 8);
        await b.request(Ddr3DlySel.writeDq, Ddr3DlyOp.load, 9, bit: 9);
        await b.request(Ddr3DlySel.writeDq, Ddr3DlyOp.load, 9, bit: 12);
        if (!t.p.hasOdelay) {
          await b.request(Ddr3DlySel.writeDq, Ddr3DlyOp.load, 9, bit: 3);
          await b.request(Ddr3DlySel.writeDqs, Ddr3DlyOp.load, 9);
        }
        if (t.p.fixedWriteShift) {
          await b.request(Ddr3DlySel.writeLat, Ddr3DlyOp.load, 1);
        }
        b.checkAll('no change');
        await b.end();
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );

    test(
      'the ack of every class is inside dlyAckMax on ${t.name}',
      () async {
        final b = UnitBench(t);
        await b.start();
        final c = b.c;
        expect(c.dlyAckMax, Ddr3PhyXilinx.dlyAckMax(t.p, c.gateTaps));
        for (var i = 0; i < 3; i++) {
          for (final (_, sel, bit, max) in _classes(b)) {
            await b.request(
              sel,
              Ddr3DlyOp.load,
              max ~/ (i + 1),
              lane: i % c.lanes,
              bit: bit,
            );
          }
        }
        final worst = b.ackCycles.values.reduce(max);
        print(
          '${t.name}: ack cycles '
          '${b.ackCycles.map((k, v) => MapEntry(k.name, v))}, dlyAckMax '
          '${c.dlyAckMax}',
        );
        expect(worst + 1, lessThanOrEqualTo(Ddr3PhyXilinx.dlyUnitCycles));
        expect(
          worst + 1,
          Ddr3PhyXilinx.dlyUnitCycles,
          reason:
              'the gate request is the slowest, and dlyUnitCycles is its '
              'ack',
        );
        expect(c.dlyAckMax, greaterThanOrEqualTo(worst + 1));
        await b.end();
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
}
