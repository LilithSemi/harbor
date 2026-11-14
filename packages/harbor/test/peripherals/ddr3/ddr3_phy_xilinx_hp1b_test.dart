import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_device_core.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_window_driver.dart';
import 'ddr3_waist_driver.dart';

/// Loads the delays the pad model asks for through the window, with no
/// sweeps.
Future<void> loadCenters(Ddr3CoreRun r) async {
  const tap = 78;
  final pads = r.pads! as Ddr3XilinxPadModel;
  final c = r.t.dfi;
  final w = WinDriver(r.s);
  final fw = FwTrain(r, w, r.t.train!);
  final q = r.t.train!.quarterTaps(r.t.config.tCkPs);
  int t(int ps) => (ps + tap ~/ 2) ~/ tap;
  Future<void> dly(int rank, int lane, int bit, Ddr3DlySel sel, int v) =>
      fw.cmd(
        Ddr3TrainCmd.dly,
        rank: rank,
        lane: lane,
        bit: bit,
        sel: sel,
        value: v < 0 ? 0 : v,
      );
  for (var rank = 0; rank < r.t.geo.ranks; rank++) {
    for (var l = 0; l < c.lanes; l++) {
      await dly(rank, l, 0, Ddr3DlySel.readGate, pads.gateCenter[rank][l]);
      await dly(rank, l, ddr3DlyBitDqs, Ddr3DlySel.readDqs, 31);
      final dqs = t(pads.flyBy[rank][l]);
      await dly(rank, l, ddr3DlyBitDqs, Ddr3DlySel.writeDqs, dqs);
      await dly(rank, l, 0, Ddr3DlySel.writeLat, 0);
      for (var b = 0; b < 8; b++) {
        final skew = pads.readSkew[rank][l * 8 + b];
        await dly(rank, l, b, Ddr3DlySel.readDq, 31 - t(skew));
        final ws = pads.writeSkew[rank][l * 8 + b];
        await dly(rank, l, b, Ddr3DlySel.writeDq, dqs + q + t(ws));
      }
      final dm = pads.dmSkew[rank][l];
      await dly(rank, l, ddr3DlyBitDm, Ddr3DlySel.writeDq, dqs + q + t(dm));
    }
  }
  await w.write(Ddr3TrainReg.cmd, Ddr3TrainCmd.release.index);
  for (var i = 0; ; i++) {
    if ((await w.read(Ddr3TrainReg.status)) >> 1 & 1 == 1) return;
    if (i > 4000) throw StateError('no release');
  }
}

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
