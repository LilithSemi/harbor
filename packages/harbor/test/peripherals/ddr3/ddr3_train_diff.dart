/// Hardware training against the window sequence on one pad model seed.
library;

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_golden.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_window_driver.dart';
import 'ddr3_waist_driver.dart';

/// [t] with the hardware sequence off: firmware starts training through the
/// window.
Ddr3TrainConfig fwTrainConfig(Ddr3TrainConfig t) => Ddr3TrainConfig(
  taps: t.taps,
  minEye: t.minEye,
  maxAttempts: t.maxAttempts,
  tapPs: t.tapPs,
  wlConfirm: t.wlConfirm,
  writeLatSearch: t.writeLatSearch,
  runtimeTrainable: true,
  firmwareStart: true,
  dlyTimeout: t.dlyTimeout,
  respTimeout: t.respTimeout,
  allowShortLeveling: t.allowShortLeveling,
);

/// The lane results that the delays of a firmware run stand for, in the
/// order of [laneResults]: write DQS, gate, read DQS, write DQ, write
/// latency and fail code.
List<List<int>> fwLaneResults(Ddr3CoreRun r) {
  final c = r.t.dfi;
  final pbw = c.hasOdelay && c.perBitWrite;
  int lat(int v) => v == 0 ? 0 : (v == 1 ? 1 : 3);
  return [
    for (var rank = 0; rank < r.t.geo.ranks; rank++)
      for (var l = 0; l < c.lanes; l++)
        [
          r.bench.delay(rank, l, ddr3DlyBitDqs, Ddr3DlySel.writeDqs),
          r.bench.delay(rank, l, 0, Ddr3DlySel.readGate),
          r.bench.delay(rank, l, ddr3DlyBitDqs, Ddr3DlySel.readDqs),
          r.bench.delay(rank, l, pbw ? 8 : 0, Ddr3DlySel.writeDq),
          lat(r.bench.delay(rank, l, 0, Ddr3DlySel.writeLat)),
          0,
        ],
  ];
}

/// The lane results and bench delays of one training run.
typedef DiffResult = ({List<List<int>> lanes, Map<String, int> delays});

/// Trains one board with the hardware sequence and returns what it left.
Future<DiffResult> diffHw(
  Ddr3CoreSetup Function(Ddr3TrainConfig train) setup,
  Ddr3TrainConfig train, {
  required int seed,
  void Function(Ddr3CoreRun r)? setupRun,
}) async {
  final hw = await trainRun(setup(train), seed: seed, setup: setupRun);
  expect(hw.bench.violation, isNull, reason: '${hw.bench.violation}');
  expect(
    hw.high('cal_done'),
    isTrue,
    reason:
        'hardware training done, failed ${hw.high('cal_failed')} code ${hw.out('cal_fail_code')} state ${hw.out('cal_state')} cycles ${hw.trainCycles}',
  );
  final res = (lanes: laneResults(hw), delays: benchDelays(hw));
  final bits = bitResults(hw);
  await endAndReset();
  expect(bits, isNotEmpty);
  expect(res.delays, isNotEmpty);
  return res;
}

/// Trains one board through the window and compares it with [hw].
Future<void> diffFw(
  Ddr3CoreSetup Function(Ddr3TrainConfig train) setup,
  Ddr3TrainConfig train,
  DiffResult hw, {
  required int seed,
  bool laneDelays = true,
  void Function(Ddr3CoreRun r)? setupRun,
}) async {
  final fwTrain = fwTrainConfig(train);
  final fw = await Ddr3CoreRun.start(
    setup(fwTrain),
    seed: seed,
    setup: setupRun,
  );
  final w = WinDriver(fw.s);
  expect(fw.out('cal_state'), Ddr3CalState.firmware.index);
  await FwTrain(fw, w, fwTrain).run(fw.t.geo.ranks);
  var st = 0;
  for (var i = 0; i < 400 && st >> 1 & 1 == 0; i++) {
    st = await w.read(Ddr3TrainReg.status);
  }
  expect(st >> 1 & 1, 1, reason: 'released');
  expect(st >> 2 & 1, 1, reason: 'cal_done');
  expect(fw.bench.violation, isNull, reason: '${fw.bench.violation}');
  // The ECP5 bench shows only the read DQ taps.
  if (laneDelays) {
    expect(
      hw.lanes,
      fwLaneResults(fw),
      reason: 'wrDqs gate rdDqs wrDq wlat code, hardware against window',
    );
  }
  expect(benchDelays(fw), hw.delays);
}

/// Trains one board twice from the same pad model seed, once with the
/// hardware sequence and once through the window, and compares the lane
/// results and every delay the bench holds.
Future<void> diffTrain(
  Ddr3CoreSetup Function(Ddr3TrainConfig train) setup,
  Ddr3TrainConfig train, {
  required int seed,
  bool laneDelays = true,
  void Function(Ddr3CoreRun r)? setupRun,
}) async {
  final hw = await diffHw(setup, train, seed: seed, setupRun: setupRun);
  await diffFw(
    setup,
    train,
    hw,
    seed: seed,
    laneDelays: laneDelays,
    setupRun: setupRun,
  );
}
