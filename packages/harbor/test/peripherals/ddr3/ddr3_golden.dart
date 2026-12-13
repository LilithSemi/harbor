/// Board benches that train through a PHY stand-in, and the lane results
/// they give for fixed seeds.
library;

import 'package:harbor/src/peripherals/ddr3/ddr3_compact.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';

/// Arty S7 as built with hardware training only: HR bank, fixed write shift.
Ddr3CoreSetup artyHwSetup(
  String name, {
  HarborDdr3Scheduler scheduler = HarborDdr3Scheduler.full,
}) => Ddr3CoreSetup(
  name,
  scheduler: scheduler,
  config: const HarborDdrConfig.artyS7(),
  perBitRead: true,
  capPads: true,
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
Ddr3CoreSetup artyRtSetup(
  String name, {
  HarborDdr3Scheduler scheduler = HarborDdr3Scheduler.full,
}) => Ddr3CoreSetup(
  name,
  scheduler: scheduler,
  config: const HarborDdrConfig.artyS7(),
  perBitRead: true,
  capPads: true,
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
  capPads: true,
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
  final fw = code.width ~/ (c.ranks * c.lanes);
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

/// The per-bit delays of one run, rank first: the 8 read DQ taps then the 9
/// write DQ taps of each lane.
List<List<int>> bitResults(Ddr3CoreRun r) {
  final d = benchDelays(r);
  return [
    for (var rank = 0; rank < r.t.geo.ranks; rank++)
      for (var l = 0; l < r.t.dfi.lanes; l++)
        [
          for (var b = 0; b < 8; b++) d['r$rank l$l b$b readDq'] ?? 0,
          for (var b = 0; b < 9; b++) d['r$rank l$l b$b writeDq'] ?? 0,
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

/// Trains [setup] on [seed] and checks the lane results, the per-bit delays
/// and the seam values against [want], [bits] and [seam]. Then [traffic]
/// bursts go through the trained PHY, and every read is checked.
Future<void> checkGolden(
  Ddr3CoreSetup setup, {
  required int seed,
  required List<List<int>> want,
  required List<List<int>> bits,
  required List<int> seam,
  required int attempts,
  int traffic = 0,
}) async {
  final r = await trainRun(setup, seed: seed);
  expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
  expect(r.high('cal_failed'), isFalse);
  expect(r.high('cal_done'), isTrue);
  // The Xilinx PHY has the flag, the other PHYs do not.
  expect(
    r.s.dut.tryOutput('phy_wr_dly_overlap') != null,
    r.t.xilinx != null,
    reason: 'phy_wr_dly_overlap port',
  );
  if (r.t.xilinx != null) {
    expect(
      r.high('phy_wr_dly_overlap'),
      isFalse,
      reason: 'training sends no write data with a write delay request',
    );
  }
  expect(seamValues(r), seam, reason: seamNames.join(' '));
  expect(r.out('cal_attempts'), attempts);
  final lanes = r.t.geo.ranks * r.t.dfi.lanes;
  expect(r.out('cal_lane_done'), (1 << lanes) - 1, reason: 'cal_lane_done');
  expect(r.out('cal_lane_pass'), (1 << lanes) - 1, reason: 'cal_lane_pass');
  expect(laneResults(r), want, reason: 'wrDqs gate rdDqs wrDq wlat code');
  final got = bitResults(r);
  final lanesPerRank = r.t.dfi.lanes;
  if (r.t.geo.ranks > 1) {
    expect(
      got.sublist(0, lanesPerRank),
      isNot(got.sublist(lanesPerRank, 2 * lanesPerRank)),
      reason: 'rank 0 and rank 1 per-bit rows must differ',
    );
  }
  expect(got, bits, reason: 'readDq x8 then writeDq x9');
  if (traffic > 0) {
    await r.drive(trainTraffic(r, traffic));
    await r.finish();
    expect(r.errors, isEmpty);
    expect(r.liveBeats, greaterThan(4));
  }
}
