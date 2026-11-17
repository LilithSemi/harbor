import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_phy_xilinx_update.dart';

/// Every (writeDqs, writeDq) through the update unit: 8 sets of 9 pin
/// values cover the 64 values of a pin, each at all 64 DQS values. Every
/// write latency is then loaded at each DQS value.
void main() {
  tearDown(Simulator.reset);

  for (final t0 in phyCases.where(
    (t) => t.p.hasOdelay || !t.p.fixedWriteShift,
  )) {
    final t = oneLane(t0);
    test('every write DQS, DQ and latency of ${t0.name} gives the counts and '
        'the shift of the reference', () async {
      final b = UnitBench(t);
      await b.start();
      final c = b.c;
      final hp = t.p.hasOdelay;
      var rank = 0;
      var samples = 0;
      for (var set = 0; set < (hp ? 8 : 1); set++) {
        if (c.ranks > 1) rank = set & 1;
        if (hp) {
          for (var bit = 0; bit <= 8; bit++) {
            await b.request(
              Ddr3DlySel.writeDq,
              Ddr3DlyOp.load,
              (set * 9 + bit) & 63,
              rank: rank,
              bit: bit,
            );
          }
        }
        for (var dqs = 0; dqs < (hp ? 64 : 1); dqs++) {
          if (hp) {
            await b.request(
              Ddr3DlySel.writeDqs,
              Ddr3DlyOp.load,
              dqs,
              rank: rank,
            );
            b.check(rank, 0, 'set $set dqs $dqs');
            samples += 9;
          }
          if (set > 0 && dqs % 4 != 0) continue;
          for (var lat = -4; lat < 4; lat++) {
            await b.request(
              Ddr3DlySel.writeLat,
              Ddr3DlyOp.load,
              lat & ((1 << c.delayWidth) - 1),
              rank: rank,
            );
            b.check(rank, 0, 'set $set dqs $dqs lat $lat');
            samples++;
          }
        }
      }
      b.checkAll('end');
      print('${t0.name}: $samples write samples, ${b.requests} requests');
      await b.end();
    }, timeout: const Timeout(Duration(minutes: 25)));
  }
}
