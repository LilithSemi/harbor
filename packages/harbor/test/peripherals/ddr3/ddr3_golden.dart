/// Board benches that train through a PHY stand-in, and the lane results
/// they give for fixed seeds.
library;

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';

/// Arty S7 as built with hardware training only: HR bank, fixed write shift.
Ddr3CoreSetup artyHwSetup(String name) => Ddr3CoreSetup(
  name,
  config: const HarborDdrConfig.artyS7(),
  perBitRead: true,
  padRoundTripCapPs: 2000,
  gateTaps: 32,
  pads: const Ddr3PadParams(),
  train: const Ddr3TrainConfig(),
  xilinx: const Ddr3PhyXilinxConfig(
    bank: Ddr3XilinxBank.hr,
    tCkPs: 3000,
    maxRoundTripPs: 2000,
    fixedWriteShift: true,
  ),
);

/// Arty S7 with the training window: the write shift is not fixed. The
/// hardware sequence starts at once.
Ddr3CoreSetup artyRtSetup(String name) => Ddr3CoreSetup(
  name,
  config: const HarborDdrConfig.artyS7(),
  perBitRead: true,
  padRoundTripCapPs: 2000,
  gateTaps: 32,
  pads: const Ddr3PadParams(),
  train: const Ddr3TrainConfig(runtimeTrainable: true),
  xilinx: const Ddr3PhyXilinxConfig(
    bank: Ddr3XilinxBank.hr,
    tCkPs: 3000,
    maxRoundTripPs: 2000,
  ),
);

/// AX7203 as built: HR bank, fixed write shift, 2500 ps round trip.
Ddr3CoreSetup ax7203HwSetup(String name) => Ddr3CoreSetup(
  name,
  config: const HarborDdrConfig.ax7203(),
  perBitRead: true,
  padRoundTripCapPs: 2500,
  gateTaps: 32,
  pads: const Ddr3PadParams(),
  train: const Ddr3TrainConfig(),
  xilinx: const Ddr3PhyXilinxConfig(
    bank: Ddr3XilinxBank.hr,
    tCkPs: 2500,
    maxRoundTripPs: 2500,
    fixedWriteShift: true,
  ),
);

/// Lane results of one run, rank first: write DQS, gate, read DQS and
/// write DQ taps, write latency and result code of each lane.
List<List<int>> laneResults(Ddr3CoreRun r) {
  final c = r.t.dfi;
  final wlat = r.s.dut.output('cal_lane_wlat').value;
  final code = r.s.dut.output('cal_lane_code').value;
  final fw = code.width ~/ (r.t.geo.ranks * c.lanes);
  return [
    for (var rank = 0; rank < r.t.geo.ranks; rank++)
      for (var l = 0; l < c.lanes; l++)
        [
          ...laneTaps(r, rank, l),
          wlat
              .getRange(2 * (rank * c.lanes + l), 2 * (rank * c.lanes + l) + 2)
              .toInt(),
          code
              .getRange(
                fw * (rank * c.lanes + l),
                fw * (rank * c.lanes + l) + fw,
              )
              .toInt(),
        ],
  ];
}

/// Values a PHY gives the seam, per board.
List<int> seamValues(Ddr3CoreRun r) {
  final c = r.t.dfi;
  return [
    c.gateTaps,
    c.tphyRdlat,
    c.rankGap,
    c.rdWrGap,
    c.wrRdGap,
    c.delayWidth,
  ];
}

/// Names of [seamValues].
const seamNames = [
  'gateTaps',
  'tphyRdlat',
  'rankGap',
  'rdWrGap',
  'wrRdGap',
  'delayWidth',
];

/// Dart text of [laneResults] for a constant.
String goldenText(List<List<int>> v) =>
    '[\n${v.map((e) => '    $e,\n').join()}  ]';

/// Trains [setup] on [seed] and checks the lane results and the seam values
/// against [want] and [seam].
Future<void> checkGolden(
  Ddr3CoreSetup setup, {
  required int seed,
  required List<List<int>> want,
  required List<int> seam,
  required int attempts,
}) async {
  final r = await trainRun(setup, seed: seed);
  expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
  expect(r.high('cal_failed'), isFalse);
  expect(r.high('cal_done'), isTrue);
  expect(seamValues(r), seam, reason: seamNames.join(' '));
  expect(r.out('cal_attempts'), attempts);
  expect(laneResults(r), want, reason: 'wrDqs gate rdDqs wrDq wlat code');
}
