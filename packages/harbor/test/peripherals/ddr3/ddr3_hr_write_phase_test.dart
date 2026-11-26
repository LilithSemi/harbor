import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_golden.dart' show laneResults;
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_window_driver.dart';
import 'ddr3_waist_driver.dart';

/// The Arty S7 HR build, with the fixed write shift or with the write phase.
Ddr3CoreSetup _arty(String name, {required bool phase, bool window = false}) =>
    Ddr3CoreSetup(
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
      ),
    );

Future<Ddr3CoreRun> _train(Ddr3CoreSetup t, List<int> beats) => trainRun(
  t,
  seed: 1,
  setup: (r) => (r.bench as Ddr3XilinxPinBench).hrLaneBeats = beats,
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
        await r.drive(trainTraffic(r, 30));
        await r.finish();
        expect(r.errors, isEmpty);
        expect(r.liveBeats, greaterThan(4));
      },
      timeout: const Timeout(Duration(minutes: 20)),
    );
  }

  test(
    'the window shows the deskew eye and the write phase of a lane',
    () async {
      final r = await _train(_arty('hr_win', phase: true, window: true), [
        1,
        0,
      ]);
      expect(r.high('cal_done'), isTrue);
      expect(r.out('cal_lane_deskew_pass'), 0xFFFF);
      final w = WinDriver(r.s);
      final phy = r.t.xilinx!;
      for (final (lane, steps) in [(0, 1), (1, 0)]) {
        for (final bit in [0, 5]) {
          await w.write(Ddr3TrainReg.resultSel, lane | bit << 12);
          final d = await w.read(Ddr3TrainReg.deskew);
          final lo = d >> 8 & 0xFF;
          final hi = d >> 16 & 0xFF;
          expect(d & 0xFF, 0xFF, reason: 'lane $lane pass mask');
          expect(
            hi - lo + 1,
            greaterThanOrEqualTo(3),
            reason: 'eye of bit $bit',
          );
        }
        final taps = await w.read(Ddr3TrainReg.taps);
        expect((taps >> 24) ~/ phy.halfTaps, steps, reason: 'lane $lane phase');
      }
      await r.finish();
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
