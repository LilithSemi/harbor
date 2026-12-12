import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_phy_xilinx_update.dart';

/// The capture code of a pin is a function of the gate and of the count
/// t = max(0, readDqs - readDq), so the chain gate, readDqs and readDq is
/// covered in two sweeps through the update unit: every (gate, t) with
/// readDq 0 and readDqs t, and every (readDqs, readDq) at some gates.
void main() {
  tearDown(Simulator.reset);

  for (final t0 in phyCases) {
    final t = oneLane(t0);
    test('every gate, DQS and DQ of ${t0.name} gives the codes of the '
        'reference', () async {
      final b = UnitBench(t);
      await b.start();
      final c = b.c;
      final rng = Random(3);
      final stride = c.gateTaps > 120 ? 3 : 1;
      var samples = 0;

      // Every (gate, t): readDq is 0, so readDqs is the count.
      var rank = 0;
      for (var bit = 0; bit < 8; bit++) {
        await b.request(Ddr3DlySel.readDq, Ddr3DlyOp.load, 0, bit: bit);
      }
      for (var g = 0; g < c.gateTaps; g += g >= c.gateTaps - 4 ? 1 : stride) {
        if (c.ranks > 1) rank = g & 1;
        for (var bit = 0; bit < 8; bit++) {
          await b.request(
            Ddr3DlySel.readDq,
            Ddr3DlyOp.load,
            0,
            rank: rank,
            bit: bit,
          );
        }
        await b.request(Ddr3DlySel.readGate, Ddr3DlyOp.load, g, rank: rank);
        b.check(rank, 0, 'gate $g');
        for (var dqs = 0; dqs < 32; dqs++) {
          await b.request(Ddr3DlySel.readDqs, Ddr3DlyOp.load, dqs, rank: rank);
          b.check(rank, 0, 'gate $g dqs $dqs');
          samples += 8;
        }
      }

      // Every (readDqs, readDq) at the first and last gate, a gate on each
      // coarse step edge and a random one.
      final gates = {
        0,
        c.gateTaps - 1,
        12,
        11,
        rng.nextInt(c.gateTaps),
        rng.nextInt(c.gateTaps),
      };
      for (final g in gates) {
        if (c.ranks > 1) rank = g & 1;
        await b.request(Ddr3DlySel.readGate, Ddr3DlyOp.load, g, rank: rank);
        for (var set = 0; set < 4; set++) {
          for (var bit = 0; bit < 8; bit++) {
            await b.request(
              Ddr3DlySel.readDq,
              Ddr3DlyOp.load,
              set * 8 + bit,
              rank: rank,
              bit: bit,
            );
          }
          for (var dqs = 0; dqs < 32; dqs++) {
            await b.request(
              Ddr3DlySel.readDqs,
              Ddr3DlyOp.load,
              dqs,
              rank: rank,
            );
            b.check(rank, 0, 'gate $g set $set dqs $dqs');
            samples += 8;
          }
        }
      }
      b.checkAll('end');
      print('${t0.name}: $samples pin samples, ${b.requests} requests');
      await b.end();
    }, timeout: const Timeout(Duration(minutes: 25)));
  }

  // A lane request writes the count of each pin before its code, so pin 7
  // has its new count and its old code when the ack comes early.
  for (final (fault, name) in [
    (Ddr3PhyXilinxFault.none, 'gives pin 7 its new code'),
    (Ddr3PhyXilinxFault.earlyCodeAck, 'with an early ack keeps the old code'),
  ]) {
    final t = oneLane(phyCases.firstWhere((t) => t.name == 'AX7203'));
    test('a lane request $name on ${t.name}', () async {
      final b = UnitBench(t, fault: fault);
      await b.start();
      final early = fault == Ddr3PhyXilinxFault.earlyCodeAck;
      final ref = b.model.ref;
      Future<void> step(Ddr3DlySel sel, int v, int g, int dqs) async {
        final before = b.sig['rd_code_7']!.value.toInt();
        expect(ref.ruCode(g, dqs, 0), isNot(before), reason: '$sel $v');
        await b.request(sel, Ddr3DlyOp.load, v);
        final cnt = b.sig['idly_cnt_7']!.value.toInt();
        final code = b.sig['rd_code_7']!.value.toInt();
        expect(cnt, ref.idlyDqCnt(dqs, 0), reason: '$sel $v count');
        expect(code, early ? before : ref.ruCode(g, dqs, 0), reason: '$sel $v');
        if (!early) b.check(0, 0, '$sel $v');
      }

      await step(Ddr3DlySel.readDqs, 31, 0, 31);
      await step(Ddr3DlySel.readGate, 24, 24, 31);
      await b.end();
    });
  }
}
