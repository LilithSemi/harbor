/// A two lane KC705 bench where lane 1 sits one tCK past lane 0 on the
/// fly-by, like lanes 4 to 7 of the board, and the DRAM takes an isolated
/// burst with its DQS a whole tCK off.
library;

import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_kc705_333.dart';
import 'ddr3_waist_driver.dart';

/// Fly-by of lane 0 (write DQS 35 taps) and lane 1 (one tCK and 5 taps).
const wlatFlyByPs = [2730, 3390];

/// Trains [train] on the board PHY, one rank fitted, with the lane fly-by
/// of [flyByPs]. [twoRankBuild] builds two ranks, as the KC705 preset.
Future<Ddr3CoreRun> wlatRun(
  String name,
  Ddr3TrainConfig train, {
  void Function(Ddr3CoreRun r)? setup,
  Set<Ddr3CalState> skip = const {},
  List<int> flyByPs = wlatFlyByPs,
  Ddr3PadParams pads = const Ddr3PadParams(tckOffIsolatedOk: true),
  bool twoRankBuild = false,
}) => trainRun(
  kc705PhySetup(
    name,
    ranks: 1,
    config: twoRankBuild ? kc705SmallAt333 : kc705Small1At333,
    capPads: true,
    train: train,
    pads: pads,
    skip: skip,
    xilinx: HarborDdr3Board.kc705().xilinx!,
  ),
  seed: 1,
  limit: 6000000,
  setup: (r) {
    for (var l = 0; l < 2; l++) {
      r.pads!.setFlyBy(0, l, flyByPs[l]);
    }
    setup?.call(r);
  },
);

/// Both lanes one tCK and 5 to 6 taps late, so both need step 1 and the
/// chain is the same at step 0. This is the whole chain shifted by one tCK
/// from a wrong lane 0 step, which the fly-by check alone cannot see.
const wlatEdgeFlyByPs = [3390, 3450];

/// The KC705 training with a short stress pass and no beat search.
const wlatBoardTrain = Ddr3TrainConfig(
  flyByLatCheck: true,
  stressReads: 8,
  maxAttempts: 4,
);

/// Write latency of [lane] from `cal_lane_wlat`, signed.
int wlatOf(Ddr3CoreRun r, int lane) {
  final v = r.out('cal_lane_wlat') >> (2 * lane) & 3;
  return v == 3 ? -1 : v;
}

/// Back to back writes of 16 bytes (one burst of the 16-bit bus) over
/// 0x800 bytes of row 5, then every burst read.
List<(int, Burst)> streamTraffic(Ddr3CoreRun r) {
  final base = r.at(0, 0, 5, 0);
  var id = 0;
  int nextId() => id++ & ((1 << r.t.idWidth) - 1);
  return [
    for (var a = 0; a < 0x800; a += 16)
      (
        0,
        Burst(
          id: nextId(),
          write: true,
          addr: base + a,
          len: 3,
          size: 2,
          burst: 1,
          data: [for (var i = 0; i < 4; i++) 0x5a3c0000 | a + i],
          strb: const [0xF, 0xF, 0xF, 0xF],
        ),
      ),
    for (var a = 0; a < 0x800; a += 16)
      (
        0,
        Burst(
          id: nextId(),
          write: false,
          addr: base + a,
          len: 3,
          size: 2,
          burst: 1,
        ),
      ),
  ];
}

/// Checks that training passed with the right write latency on both lanes
/// and that streamed writes read back.
Future<void> expectWlatRight(
  Ddr3CoreRun r, {
  List<int> want = const [0, 1],
}) async {
  expect(
    r.high('cal_failed'),
    isFalse,
    reason: 'code ${r.out('cal_fail_code')}',
  );
  for (var l = 0; l < 2; l++) {
    expect(wlatOf(r, l), want[l], reason: 'lane $l');
    final e = r.pads!.dqssError(0, l);
    expect(e.abs() * 4, lessThanOrEqualTo(r.t.config.tCkPs), reason: '$e ps');
  }
  await r.drive(streamTraffic(r), inFlight: 8);
  await r.finish();
  expect(r.errors, isEmpty);
}

/// Reads of lane 0 come back random while `cal_state` is [at] and
/// `cal_attempts` is [untilAttempt] or less: a fault after `wlane` that is
/// not a write latency fault.
void wlatReadFault(
  Ddr3CoreRun r, {
  required int untilAttempt,
  Ddr3CalState at = Ddr3CalState.center,
}) {
  final pads = r.pads!;
  void update() {
    pads.badReadLanes.clear();
    final st = r.s.dut.output('cal_state').value;
    final a = r.s.dut.output('cal_attempts').value;
    if (!st.isValid || !a.isValid) return;
    if (st.toInt() == at.index && a.toInt() <= untilAttempt) {
      pads.badReadLanes.add(0);
    }
  }

  r.s.dut.output('cal_state').changed.listen((_) => update());
  r.s.dut.output('cal_attempts').changed.listen((_) => update());
}

/// The fly-by check, the streamed stress pass and lane 1 one tCK late
/// together, on a one or [twoRankBuild] two rank build.
Future<void> wlatComboCheck(String name, {required bool twoRankBuild}) async {
  final r = await wlatRun(
    name,
    const Ddr3TrainConfig(
      flyByLatCheck: true,
      readBeatSearch: true,
      stressReads: 8,
      maxAttempts: 1,
    ),
    twoRankBuild: twoRankBuild,
  );
  expect(r.out('cal_stress_pass'), 1);
  await expectWlatRight(r);
}
