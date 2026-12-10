/// Loads trained delays into a stand-in PHY with no sweeps.
library;

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_window_driver.dart';

/// Loads the delays the pad model asks for through the window, with no
/// sweeps. A lane whose fly-by is past one tCK takes write latency 1 when
/// [wrapLat] is set.
Future<void> loadCenters(Ddr3CoreRun r, {bool wrapLat = false}) async {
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
      final phy = r.t.xilinx!;
      await dly(rank, l, 0, Ddr3DlySel.readGate, pads.gateFor(rank, l, phy));
      await dly(rank, l, ddr3DlyBitDqs, Ddr3DlySel.readDqs, 31);
      final tCk = r.t.config.tCkPs;
      final lat = wrapLat && pads.flyBy[rank][l] >= tCk ? 1 : 0;
      final dqs = t(pads.flyBy[rank][l] - lat * tCk);
      await dly(rank, l, ddr3DlyBitDqs, Ddr3DlySel.writeDqs, dqs);
      await dly(rank, l, 0, Ddr3DlySel.writeLat, lat);
      for (var b = 0; b < 8; b++) {
        final tap = pads.readTapFor(rank, l, b, phy);
        await dly(rank, l, b, Ddr3DlySel.readDq, 31 - tap);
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
