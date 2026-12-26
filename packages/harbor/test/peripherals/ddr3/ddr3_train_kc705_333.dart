/// The KC705 board PHY at its 333.33 MHz CK on small modules, for the
/// training runs at tCK 3000 ps.
library;

import 'package:harbor/harbor.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';

/// [kc705Small1] at 333.33 MHz.
const kc705Small1At333 = HarborDdrConfig(
  speedBin: Ddr3SpeedBin.s1600k,
  type: HarborDdrType.ddr3,
  size: 256 * 1024 * 1024,
  dataWidth: 16,
  frequency: 333333333,
  ranks: 1,
  rowWidth: 14,
  density: DdrDensity.gb2,
  deviceWidth: 8,
);

/// [kc705Small] at 333.33 MHz.
const kc705SmallAt333 = HarborDdrConfig(
  speedBin: Ddr3SpeedBin.s1600k,
  type: HarborDdrType.ddr3,
  size: 512 * 1024 * 1024,
  dataWidth: 16,
  frequency: 333333333,
  ranks: 2,
  rowWidth: 14,
  density: DdrDensity.gb2,
  deviceWidth: 8,
  rank1Mirrored: true,
);

/// The setup with the PHY of the KC705 board preset.
Ddr3CoreSetup kc705At333Setup(
  String name, {
  required int ranks,
  Ddr3PadParams pads = const Ddr3PadParams(),
  Ddr3TrainConfig train = const Ddr3TrainConfig(),
  Set<Ddr3CalState> skip = const {},
}) => kc705PhySetup(
  name,
  ranks: ranks,
  config: ranks == 1 ? kc705Small1At333 : kc705SmallAt333,
  capPads: true,
  pads: pads,
  train: train,
  skip: skip,
  xilinx: HarborDdr3Board.kc705().xilinx!,
);
