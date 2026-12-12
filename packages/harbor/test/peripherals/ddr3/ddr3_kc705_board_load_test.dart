import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_phy_xilinx_load.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'KC705 board PHY, 64-bit, loaded delays, lanes 4 to 7 past one tCK',
    () async {
      final board = HarborDdr3Board.kc705();
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'kc705_board_load',
          capPads: true,
          waistBits: 64,
          config: const HarborDdrConfig.kc705(),
          mirror: true,
          train: const Ddr3TrainConfig(
            runtimeTrainable: true,
            firmwareStart: true,
            deskewDump: true,
            readBeatSearch: true,
            stressReads: 8,
          ),
          writeLeveling: true,
          hasOdelay: true,
          perBitRead: true,
          perBitWrite: true,
          rttNom: Ddr3Rtt.rzq4,
          rttWr: Ddr3RttWr.rzq2,
          pads: const Ddr3PadParams(),
          xilinx: board.xilinx!,
          geometry: const Ddr3Geometry(
            colWidth: 10,
            rowWidth: 14,
            ranks: 1,
            sizeMb: 1024,
          ),
        ),
        seed: 1,
        ageCap: 255,
      );
      final pads = r.pads! as Ddr3XilinxPadModel;
      for (var l = 0; l < 8; l++) {
        pads.setFlyBy(0, l, l < 4 ? 2730 + 80 * l : 3390 + 60 * l);
      }
      await loadCenters(r, wrapLat: true);
      // Writes as a host makes them: 4 bytes, 8 bytes and 16 bytes, all
      // ones and data unlike any training pattern, then every word read.
      final rng = Random(5);
      var id = 0;
      int nextId() => id++ & ((1 << r.t.idWidth) - 1);
      final bursts = <(int, Burst)>[];
      for (final (row, bytes) in [(1, 4), (2, 8), (3, 16)]) {
        final base = r.at(0, 0, row, 0);
        for (var a = 0; a < 0x800; a += bytes) {
          final n = bytes ~/ 8;
          final data = [
            for (var i = 0; i < (n == 0 ? 1 : n); i++)
              row == 1
                  ? 0xFFFFFFFFFFFFFFFF
                  : rng.nextInt(1 << 32) << 32 | rng.nextInt(1 << 32),
          ];
          final upper = a & 4;
          bursts.add((
            0,
            Burst(
              id: nextId(),
              write: true,
              addr: base + a,
              len: n == 0 ? 0 : n - 1,
              size: n == 0 ? 2 : 3,
              burst: 1,
              data: data,
              strb: [
                for (var i = 0; i < (n == 0 ? 1 : n); i++)
                  n == 0 ? (upper == 0 ? 0x0F : 0xF0) : 0xFF,
              ],
            ),
          ));
        }
        for (var a = 0; a < 0x800; a += 8) {
          bursts.add((
            0,
            Burst(
              id: nextId(),
              write: false,
              addr: base + a,
              len: 0,
              size: 3,
              burst: 1,
            ),
          ));
        }
      }
      await r.drive(bursts);
      // One 4-byte write to the upper half of beat 3: the PHY gets data
      // and masks for lanes 4 to 7 of that beat only.
      await r.drive([
        (
          0,
          Burst(
            id: nextId(),
            write: true,
            addr: r.at(0, 0, 4, 0) + 0x1c,
            len: 0,
            size: 3,
            burst: 1,
            data: [0x5aa5c33c << 32],
            strb: [0xF0],
          ),
        ),
      ]);
      // WRESP comes before the burst reaches the DFI.
      await r.s.cycles(200);
      expect(lastWriteBytes(r), {(3, 4), (3, 5), (3, 6), (3, 7)});
      await r.drive(trainTraffic(r, 40));
      await r.finish();
      for (final e in r.errors.take(30)) {
        print(e);
      }
      expect(r.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 30)),
  );
}

/// The (beat, lane) bytes that `phy_dbg_wr_last` shows unmasked.
Set<(int, int)> lastWriteBytes(Ddr3CoreRun r) {
  final c = r.t.dfi;
  final v = r.s.dut.output('phy_dbg_wr_last').value.toBigInt();
  final ratio = c.ratio;
  final dataW = 2 * c.dataWidth * ratio;
  final maskW = 2 * c.lanes * ratio;
  BigInt bits(int lo, int n) => v >> lo & ((BigInt.one << n) - BigInt.one);
  final en = bits(0, ratio).toInt();
  final masks = [
    for (var i = 0; i < 2; i++) bits(ratio + 2 * dataW + i * maskW, maskW),
  ];
  final out = <(int, int)>{};
  var beat = 0;
  for (var i = 0; i < 2 * ratio && beat < 8; i++) {
    final cyc = i ~/ ratio;
    final p = i % ratio;
    if (cyc == 0 && en >> p & 1 == 0) continue;
    for (var h = 0; h < 2; h++) {
      for (var l = 0; l < c.lanes; l++) {
        if (masks[cyc] >> (p * 2 * c.lanes + h * c.lanes + l) & BigInt.one ==
            BigInt.zero) {
          out.add((beat, l));
        }
      }
      beat++;
    }
  }
  return out;
}
