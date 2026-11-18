/// Two rank HP fly-by case of the hardware against window training diff.
///
/// The case runs too long for one file, so the hardware half and the window
/// half run in separate files and share the hardware result in [hp2Hw].
library;

import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_diff.dart';

const hp2Seed = 31;

const hp2Train = Ddr3TrainConfig(taps: 16);

// Two ranks with a mirrored rank 1 and a write latency retry on rank 0.
// Per bit delays on two ranks run too long for one file, the KC705 two
// rank golden covers them.
Ddr3CoreSetup hp2Setup(Ddr3TrainConfig t) => hpSetup(
  'diff_hp2',
  ranks: 2,
  perBit: false,
  train: t,
  pads: const Ddr3PadParams(
    flyByLoPs: 0,
    flyByHiPs: 150,
    bitSkewPs: 100,
    writeBitPs: 70,
  ),
);

void hp2SetupRun(Ddr3CoreRun r) => r.pads!.setFlyBy(0, 0, 40);

/// What the hardware sequence leaves on [hp2Seed].
const DiffResult hp2Hw = (
  lanes: [
    [33, 14, 12, 41, 3, 0],
    [3, 7, 9, 12, 0, 0],
    [33, 5, 11, 40, 3, 0],
    [2, 13, 14, 11, 0, 0],
  ],
  delays: {
    'r0 l0 b9 writeDqs': 33,
    'r0 l0 b0 writeDq': 41,
    'r0 l0 b9 readDqs': 12,
    'r0 l0 b0 readGate': 14,
    'r0 l0 b0 writeLat': 255,
    'r0 l1 b9 writeDqs': 3,
    'r0 l1 b0 writeDq': 12,
    'r0 l1 b9 readDqs': 9,
    'r0 l1 b0 readGate': 7,
    'r1 l0 b9 writeDqs': 33,
    'r1 l0 b0 writeDq': 40,
    'r1 l0 b9 readDqs': 11,
    'r1 l0 b0 readGate': 5,
    'r1 l0 b0 writeLat': 255,
    'r1 l1 b9 writeDqs': 2,
    'r1 l1 b0 writeDq': 11,
    'r1 l1 b9 readDqs': 14,
    'r1 l1 b0 readGate': 13,
  },
);
