import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_phy_xilinx_top.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'the scheduler keeps the PHY rank and turnaround gaps',
    () async {
      final t = Ddr3CoreSetup(
        'gap',
        config: kc705Small,
        mirror: true,
        rankGap: Ddr3PhyXilinx.rankGapSlots(kc705Phy, 32),
        rdWrGap: Ddr3PhyXilinx.rdWrGapSlots(32),
        wrRdGap: Ddr3PhyXilinx.wrRdGapSlots(kc705Phy),
      );
      final r = await Ddr3CoreRun.start(t, seed: 3, ageCap: 2);
      await r.drive(mixedTraffic(r, 64), inFlight: 8);
      await r.finish();
      expect(r.errors, isEmpty);
      final cl = r.device.readLatency();
      final cwl = r.device.writeLatency();
      // Smallest spacing seen per kind: same direction other rank, RD to
      // WR, WR to RD other rank.
      final least = <String, int>{};
      (int, bool, int)? last;
      for (final (slot, cmd) in r.bench.commands) {
        if (!cmd.isRead && !cmd.isWrite) continue;
        final p = last;
        last = (slot, cmd.isWrite, cmd.rank);
        if (p == null) continue;
        final gap = slot - p.$1;
        final String k;
        if (p.$2 == cmd.isWrite) {
          if (p.$3 == cmd.rank) continue;
          k = cmd.isWrite ? 'WWo' : 'RRo';
        } else {
          k =
              '${p.$2 ? 'W' : 'R'}${cmd.isWrite ? 'W' : 'R'}'
              '${p.$3 == cmd.rank ? 's' : 'o'}';
        }
        if (gap < (least[k] ?? 1 << 30)) least[k] = gap;
      }
      print('least spacing $least, CL $cl CWL $cwl');
      expect(least['RRo'], greaterThanOrEqualTo(t.rankGap));
      expect(least['WWo'], greaterThanOrEqualTo(t.rankGap));
      expect(least['WWo'], lessThan(t.rankGap + 4));
      expect(least['RWs'], greaterThanOrEqualTo(cl + 7 - cwl + t.rdWrGap));
      expect(least['WRo'], greaterThanOrEqualTo(cwl + 6 - cl + t.wrRdGap));
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
