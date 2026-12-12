import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_window_driver.dart';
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

  test(
    'a lane with margin for both phases takes phase 0 and shows it',
    () async {
      final r = await _train(
        _arty('hr_both', phase: true, window: true),
        [0, 0],
        wide: {1},
      );
      expect(r.high('cal_done'), isTrue);
      expect(r.out('cal_lane_wphase_both'), 2, reason: 'lane 1 only');
      final w = WinDriver(r.s);
      for (final (lane, both) in [(0, 0), (1, 1)]) {
        await w.write(Ddr3TrainReg.resultSel, lane);
        expect((await w.read(Ddr3TrainReg.result)) >> 8 & 1, both);
        final taps = await w.read(Ddr3TrainReg.taps);
        expect((taps >> 24) ~/ r.t.xilinx!.halfTaps, 0, reason: 'phase 0');
      }
      await r.drive(trainTraffic(r, 20));
      await r.finish();
      expect(r.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'a lane with no write eye shows each latency try on the ports',
    () async {
      final r = await trainRun(
        _arty('hr_noeye', phase: true),
        seed: 1,
        setup: (r) => (r.bench as Ddr3XilinxPinBench).hrLaneBeats = [6, 0],
      );
      expect(r.high('cal_failed'), isTrue);
      expect(
        Ddr3CalFail.values[r.out('cal_fail_code')],
        Ddr3CalFail.writeNoEye,
      );
      expect(r.out('cal_fail_lane'), 0);
      const tw = 6;
      final len = r.out('cal_wlane_len');
      int lenOf(int lane, int t) => len >> ((lane * 3 + t) * tw) & 0x3F;
      print(
        'hr no eye: lane 0 lengths ${[for (var t = 0; t < 3; t++) lenOf(0, t)]}',
      );
      for (var t = 0; t < 3; t++) {
        expect(lenOf(0, t), 0, reason: 'lane 0 try $t');
      }
      expect(lenOf(1, 0), greaterThan(0), reason: 'lane 1 passes at once');
      await r.finish();
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'forceDmLow keeps DM at 0 and training still passes',
    () async {
      final r = await Ddr3CoreRun.start(
        _arty('hr_dm0', phase: true, dmLow: true),
        waitInit: false,
        setup: (r) => (r.bench as Ddr3XilinxPinBench).hrLaneBeats = [1, 0],
      );
      var dmHigh = false;
      r.s.onRise(() {
        final v = r.s.dut.output('sim_dm_d').value;
        if (v.isValid && v.toInt() != 0) dmHigh = true;
      });
      await waitUntil(
        r.s,
        () => r.high('cal_done') || r.high('cal_failed'),
        limit: 400000,
      );
      expect(r.high('cal_done'), isTrue);
      expect(dmHigh, isFalse);
      await r.finish();
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'the debug ports show the mode registers, commands and lane drive',
    () async {
      final r = await _train(_arty('hr_dbg', phase: true), [1, 0]);
      expect(r.high('cal_done'), isTrue);
      // The mode registers as the DRAM got them: CL 5, WR 5, BL8 and DLL
      // reset in MR0, CWL 5 in MR2, no Rtt and RZQ/6 drive in MR1, MPR off.
      expect(r.out('mr0'), encodeMr0(cl: 5, wr: 5));
      expect(r.out('mr1'), encodeMr1());
      expect(r.out('mr2'), encodeMr2(cwl: 5));
      expect(r.out('mr3'), encodeMr3());
      final wr0 = r.out('wr_cmd_count');
      final rd0 = r.out('rd_cmd_count');
      expect(wr0, greaterThan(0), reason: 'training writes');
      expect(rd0, greaterThan(0), reason: 'training reads');
      expect(r.out('phy_dqs_oe_seen'), 3);
      expect(r.out('phy_dq_oe_seen'), 3);
      // The last wlane probe read the pattern back on each lane.
      final word = r.out('cal_wlane_word');
      print(
        'hr dbg: mr ${[for (var i = 0; i < 4; i++) r.out('mr$i').toRadixString(16)]}'
        ' wr $wr0 rd $rd0 word ${word.toRadixString(16)}',
      );
      expect(word & 0xFFFFFFFF, isNot(0));
      // Read data came back, in wlane too, and no RD or WR met a closed bank.
      expect(r.out('cal_rd_valid_count'), greaterThan(0));
      expect(r.out('cal_wlane_rd_count'), greaterThan(0));
      expect(r.out('dbg_cas_no_row'), 0);
      // The first ACT and RD: phase 0 of cs_n, ras_n, cas_n, we_n (one rank,
      // 4 phases, so bits 0, 4, 8 and 12).
      int cmd(String n, int b) => r.out(n) >> b & 1;
      expect(
        [
          for (final b in [0, 4, 8, 12]) cmd('dbg_first_act', b),
        ],
        [0, 0, 1, 1],
      );
      expect(
        [
          for (final b in [0, 4, 8, 12]) cmd('dbg_first_rd', b),
        ],
        [0, 1, 0, 1],
      );
      await r.drive(trainTraffic(r, 10));
      expect(r.out('wr_cmd_count'), greaterThan(wr0));
      expect(r.out('rd_cmd_count'), greaterThan(rd0));
      await r.finish();
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
