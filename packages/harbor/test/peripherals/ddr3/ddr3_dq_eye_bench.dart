/// A one lane module whose lane is like lane 7 of the KC705 board, for the
/// read beat and stress training tests.
library;

import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';

/// The lane of [rank] sits like lane 7 of the KC705 board: its gate takes
/// fine step 3, so the DQ eyes of the lane are near IDELAYE2 count 0. DQ 5
/// is late by about half a beat, so its eye at the first beat is cut by
/// the floor. Its even beats have less eye, and a pulse loses more for each
/// other lane bit that changes the other way. [rhoPs] is the round trip
/// that gives fine step 3 at the tCK of the run.
void dq61Lane(
  Ddr3XilinxPadModel pads, {
  required int rhoPs,
  int rank = 0,
  Ddr3BitEye eye = dq61Eye,
}) {
  pads.rho[rank][0] = rhoPs;
  const skew = [0, 100, -50, 150, 0, 660, 50, -100];
  for (var b = 0; b < 8; b++) {
    pads.sigma[rank][b] = skew[b];
  }
  pads.bitEye[(rank, 0, dq61Bit)] = eye;
}

/// The eye of the late DQ of [dq61Lane].
const dq61Eye = Ddr3BitEye(
  evenShiftPs: -40,
  pulsePs: 20,
  xtalkPs: 12,
  bandPs: 10,
);

/// The eye of the first model, with more loss on a pulse: the stress eye
/// with 7 aggressors is shorter than `minEye`.
const dq61EyeRound1 = Ddr3BitEye(
  evenShiftPs: -40,
  pulsePs: 40,
  xtalkPs: 20,
  bandPs: 30,
);

/// Errors of [r] that are not on [dq61Bit] at an even beat, with the x8 bus
/// beats one byte each in a waist word. The bench eye has the same loss for
/// a lone 1 and a lone 0, so both levels can fail.
List<String> dq61OtherErrors(Ddr3CoreRun r) {
  final out = <String>[];
  final tuple = RegExp(r'\((\w+),(\w+),(\w+),(\w+)\)');
  for (final e in r.errors) {
    final at = e.indexOf(' want ');
    if (!e.contains(': got ') || at < 0) {
      out.add(e);
      continue;
    }
    final got = tuple.allMatches(e.substring(0, at)).toList();
    final want = tuple.allMatches(e.substring(at)).toList();
    if (got.length != want.length) {
      out.add(e);
      continue;
    }
    for (var i = 0; i < got.length; i++) {
      final g = BigInt.parse(got[i][2]!, radix: 16);
      final w = BigInt.parse(want[i][2]!, radix: 16);
      final x = g ^ w;
      for (var b = 0; b < x.bitLength; b++) {
        if ((x >> b) & BigInt.one == BigInt.zero) continue;
        if (b % 8 != dq61Bit || (b ~/ 8).isOdd) out.add('bit $b in $e');
      }
    }
  }
  return out;
}

/// Round trip of [dq61Lane] at tCK 2500 and 3000.
const dq61Rho2500 = 1407;
const dq61Rho3000 = 1782;

/// DQ of the late bit of [dq61Lane].
const dq61Bit = 5;

/// A one lane x8 module with [ranks] ranks, on the KC705 HP PHY stand-in at
/// [tCkPs], with fly-by and write leveling. The PHY takes `readDqBeat`
/// when [train] searches the beat. tCK 3000 takes the PHY of the KC705
/// board preset.
Ddr3CoreSetup dq61Setup(
  String name, {
  required Ddr3TrainConfig train,
  int ranks = 1,
  int tCkPs = 2500,
  Ddr3PadParams pads = const Ddr3PadParams(),
  Set<Ddr3CalState> skip = const {},
}) => Ddr3CoreSetup(
  name,
  pads: pads,
  trainSkip: skip,
  capPads: tCkPs == 3000,
  config: HarborDdrConfig(
    speedBin: Ddr3SpeedBin.s1600k,
    type: HarborDdrType.ddr3,
    size: 128 * 1024 * 1024 * ranks,
    dataWidth: 8,
    frequency: 1000000000000 ~/ tCkPs,
    ranks: ranks,
    rowWidth: 14,
    deviceWidth: 8,
    rank1Mirrored: ranks > 1,
  ),
  mirror: true,
  train: train,
  writeLeveling: true,
  hasOdelay: true,
  perBitRead: true,
  perBitWrite: true,
  rttNom: Ddr3Rtt.rzq4,
  rttWr: Ddr3RttWr.rzq2,
  xilinx: tCkPs == 3000
      ? HarborDdr3Board.kc705().xilinx!
      : Ddr3PhyXilinxConfig(
          bank: Ddr3XilinxBank.hp,
          tCkPs: tCkPs,
          maxRoundTripPs: 3500,
          readBeat: train.readBeatSearch,
        ),
  geometry: Ddr3Geometry(
    colWidth: 10,
    rowWidth: 14,
    ranks: ranks,
    sizeMb: 128 * ranks,
  ),
);

/// The IDELAYE2 count of [dq61Bit] on [rank] after training.
int dq61Count(Ddr3CoreRun r, {int rank = 0}) =>
    r.bench.delay(rank, 0, dq61Bit, Ddr3DlySel.readDq);
