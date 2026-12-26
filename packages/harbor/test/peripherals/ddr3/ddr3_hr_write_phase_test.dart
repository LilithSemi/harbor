import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_golden.dart' show laneResults;
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

/// The Arty S7 HR build, with the fixed write shift or with the write phase.
Ddr3CoreSetup _arty(
  String name, {
  required bool phase,
  bool window = false,
  bool dmLow = false,
}) => Ddr3CoreSetup(
  name,
  config: const HarborDdrConfig.artyS7(),
  perBitRead: true,
  capPads: true,
  pads: const Ddr3PadParams(),
  train: Ddr3TrainConfig(runtimeTrainable: window),
  xilinx: Ddr3PhyXilinxConfig(
    bank: Ddr3XilinxBank.hr,
    tCkPs: 3000,
    maxRoundTripPs: 2000,
    fixedWriteShift: !phase,
    writePhase: phase,
    forceDmLow: dmLow,
  ),
);

Future<Ddr3CoreRun> _train(
  Ddr3CoreSetup t,
  List<int> beats, {
  Set<int> wide = const {},
}) => trainRun(
  t,
  seed: 1,
  setup: (r) => (r.bench as Ddr3XilinxPinBench)
    ..hrLaneBeats = beats
    ..hrLaneWide = wide,
);

void main() {
  tearDown(() async => endAndReset());

  test('a lane whose DQS needs half a tCK more fails deskew with the fixed '
      'write shift', () async {
    final r = await _train(_arty('hr_fixed', phase: false), [1, 0]);
    expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
    expect(r.high('cal_failed'), isTrue);
    expect(Ddr3CalFail.values[r.out('cal_fail_code')], Ddr3CalFail.deskewNoEye);
    expect(r.out('cal_fail_lane'), 0);
    // The deskew pass bits show the lane with random write data.
    final desk = r.out('cal_lane_deskew_pass');
    print('hr fixed: deskew pass ${desk.toRadixString(2)}');
    expect(desk & 0xFF, isNot(0xFF));
    await r.finish();
  }, timeout: const Timeout(Duration(minutes: 20)));

  for (final (name, beats) in [
    ('half a tCK later on lane 0', [1, 0]),
    ('one tCK later on lane 1', [0, 2]),
    ('half a tCK earlier on lane 0', [-1, 0]),
    // The largest shift the sweep reaches: write latency +1 and phase 1.
    ('one and a half tCK later on lane 0', [3, 0]),
  ]) {
    test(
      'the write phase sweep levels a lane $name',
      () async {
        final r = await _train(_arty('hr_phase', phase: true), beats);
        expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
        expect(r.high('cal_failed'), isFalse);
        expect(r.high('cal_done'), isTrue);
        final phy = r.t.xilinx!;
        // wrDqs gate rdDqs wrDq wlat code per lane; wrDq holds the write
        // phase taps on HR.
        final lanes = laneResults(r);
        final got = [
          for (final l in lanes)
            2 * (l[4] >= 2 ? l[4] - 4 : l[4]) + l[3] ~/ phy.halfTaps,
        ];
        print('hr phase $beats: lanes $lanes, half tCK steps $got');
        expect(got, beats);
        // Each lane writes right in one phase only here.
        expect(r.out('cal_lane_wphase_both'), 0);
        await r.drive(trainTraffic(r, 30));
        await r.finish();
        expect(r.errors, isEmpty);
        expect(r.liveBeats, greaterThan(4));
      },
      timeout: const Timeout(Duration(minutes: 20)),
    );
  }
}
