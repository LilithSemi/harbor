import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_device_core.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_phy_xilinx_load.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('HP PHY stand-in, KC705 two ranks, loaded delays, the bus turns around '
      'at the smallest gaps', () async {
    final r = await Ddr3CoreRun.start(
      kc705PhySetup(
        'phy_hp_mix',
        train: const Ddr3TrainConfig(
          runtimeTrainable: true,
          firmwareStart: true,
        ),
      ),
      seed: 1,
      ageCap: 2,
    );
    await loadCenters(r);
    final bench = r.bench as Ddr3XilinxPinBench;
    final rd = bench.readLoads;
    final wr = bench.writeLoads;
    await r.drive(mixedTraffic(r, 48), inFlight: 8);
    await r.finish();
    expect(r.errors, isEmpty);
    expect(r.liveBeats, greaterThan(4));
    print(
      'rank loads: read ${bench.readLoads - rd}, '
      'write ${bench.writeLoads - wr}',
    );
    expect(bench.readLoads - rd, greaterThan(2));
    expect(bench.writeLoads - wr, greaterThan(2));
    // The turnarounds keep their floors and come within a cycle of them.
    final least = leastSpacing(r);
    print('least spacing $least');
    expectTightTurnarounds(r, least);
    // Every kind of turnaround happened.
    final kinds = <String>{};
    Ddr3Cmd? last;
    for (final (_, cmd) in bench.commands) {
      if (!cmd.isWrite && !cmd.isRead) continue;
      final p = last;
      if (p != null && p.isWrite != cmd.isWrite) {
        kinds.add(
          '${p.isWrite ? 'W' : 'R'}${cmd.isWrite ? 'W' : 'R'}'
          '${p.rank == cmd.rank ? 's' : 'o'}',
        );
      }
      last = cmd;
    }
    print('turnarounds $kinds');
    expect(kinds, containsAll(['RWs', 'WRs', 'WRo', 'RWo']));
  }, timeout: const Timeout(Duration(minutes: 20)));
}
