import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_phy_xilinx_update.dart';

/// `readDqBeat` sets the count and the capture beat of a pin. A fixed beat
/// holds the code of count 0, or one more, while later `readDqs` and gate
/// requests move the count, and beat 0 goes back to the rule of the count.
PhyCase _withBeat(PhyCase t) => PhyCase(
  t.name,
  t.cfg,
  Ddr3PhyXilinxConfig(
    bank: t.p.bank,
    tCkPs: t.p.tCkPs,
    maxRoundTripPs: t.p.maxRoundTripPs,
    fixedWriteShift: t.p.fixedWriteShift,
    readBeat: true,
  ),
);

void main() {
  tearDown(Simulator.reset);

  for (final t0 in [phyCases.first, phyCases.last]) {
    final t = oneLane(_withBeat(t0));
    test('${t0.name}: readDqBeat gives the codes of the reference', () async {
      final b = UnitBench(t);
      await b.start();
      final c = b.c;
      expect(c.readBeat, isTrue);
      final rng = Random(5);
      for (var n = 0; n < 60; n++) {
        final rank = c.ranks > 1 ? rng.nextInt(2) : 0;
        switch (rng.nextInt(4)) {
          case 0:
            await b.request(
              Ddr3DlySel.readGate,
              Ddr3DlyOp.load,
              rng.nextInt(c.gateTaps),
              rank: rank,
            );
          case 1:
            await b.request(
              Ddr3DlySel.readDqs,
              Ddr3DlyOp.load,
              rng.nextInt(32),
              rank: rank,
            );
          default:
            final n = await b.request(
              Ddr3DlySel.readDqBeat,
              Ddr3DlyOp.load,
              rng.nextInt(128),
              rank: rank,
              bit: rng.nextInt(8),
            );
            expect(n, lessThanOrEqualTo(7));
        }
        b.check(rank, 0, 'request $n');
      }
      // A plain readDq keeps the beat of the pin.
      await b.request(
        Ddr3DlySel.readDqBeat,
        Ddr3DlyOp.load,
        2 << 5 | 9,
        bit: 3,
      );
      await b.request(Ddr3DlySel.readDq, Ddr3DlyOp.load, 4, bit: 3);
      expect(b.model.rdBeat[0][3], 2);
      b.check(0, 0, 'readDq after readDqBeat');
      await b.end();
    });
  }

  test('Arty hw with readBeat off: readDqBeat is acked and changes '
      'nothing', () async {
    final b = UnitBench(oneLane(phyCases.first));
    await b.start();
    expect(b.c.readBeat, isFalse);
    await b.request(Ddr3DlySel.readDqs, Ddr3DlyOp.load, 20);
    await b.request(Ddr3DlySel.readDq, Ddr3DlyOp.load, 3, bit: 2);
    b.check(0, 0, 'before');
    await b.request(Ddr3DlySel.readDqBeat, Ddr3DlyOp.load, 2 << 5 | 9, bit: 2);
    expect(b.model.rdDq[0][2], 3);
    expect(b.model.rdBeat[0][2], 0);
    b.check(0, 0, 'readDqBeat on a PHY with no readBeat');
    await b.end();
  });
}
