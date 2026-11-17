import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_window_driver.dart';
import 'ddr3_waist_driver.dart';

Ddr3Train? _findTrain(Module m) {
  if (m is Ddr3Train) return m;
  for (final s in m.subModules) {
    final t = _findTrain(s);
    if (t != null) return t;
  }
  return null;
}

void main() {
  tearDown(() async => endAndReset());

  test('window rejects and errors', () async {
    const fw = Ddr3TrainConfig(runtimeTrainable: true, firmwareStart: true);
    final r = await Ddr3CoreRun.start(
      hpSetup('hp_g1_win', ranks: 1, train: fw),
      seed: 26,
    );
    final w = WinDriver(r.s);
    Future<int> status() => w.read(Ddr3TrainReg.status);
    int reject(int st) => st >> 4 & 1;

    // Bad addresses answer with ERR.
    for (final a in [0x24, 0x3C, 0x02]) {
      await expectLater(w.readAt(a), throwsStateError);
    }
    await expectLater(w.writeAt(0x24, 0), throwsStateError);

    // Reads have no side effects.
    final a = await status();
    final b = await status();
    expect(b, a);
    expect(await w.read(Ddr3TrainReg.cmd), 0);

    // A part word write is rejected and starts nothing.
    await w.write(Ddr3TrainReg.cmd, cmdWord(Ddr3TrainCmd.patWrite), sel: 0x3);
    expect(reject(await status()), 1);
    expect(await w.read(Ddr3TrainReg.cmd), 0);

    // A part word write does not set resultSel.
    await w.write(Ddr3TrainReg.resultSel, 1, sel: 0x1);
    expect(await w.read(Ddr3TrainReg.resultSel), 0);
    await w.write(Ddr3TrainReg.resultSel, 1);
    expect(await w.read(Ddr3TrainReg.resultSel), 1);
    await w.write(Ddr3TrainReg.resultSel, 0);

    // A read or write of rank 1 is rejected with geo_ranks 1, a delay load
    // is not.
    await w.write(Ddr3TrainReg.cmd, cmdWord(Ddr3TrainCmd.patRead, rank: 1));
    expect(reject(await status()), 1);
    await w.write(
      Ddr3TrainReg.cmd,
      cmdWord(Ddr3TrainCmd.dly, rank: 1, sel: Ddr3DlySel.readDqs, bit: 9),
    );
    expect(reject(await status()), 0);
    while (await status() & 1 == 1) {}

    // A third command while one runs and one waits is rejected.
    await w.write(Ddr3TrainReg.cmd, cmdWord(Ddr3TrainCmd.patWrite));
    await w.write(
      Ddr3TrainReg.cmd,
      cmdWord(Ddr3TrainCmd.dly, sel: Ddr3DlySel.readDqs, bit: 9),
    );
    await w.write(Ddr3TrainReg.cmd, cmdWord(Ddr3TrainCmd.patRead));
    expect(reject(await status()), 1);
    while (await status() & 1 == 1) {}

    // Commands are rejected while the hardware sequence runs.
    await w.write(Ddr3TrainReg.cmd, Ddr3TrainCmd.runHw.index);
    await w.write(Ddr3TrainReg.cmd, cmdWord(Ddr3TrainCmd.patRead));
    expect(reject(await status()), 1);
    await waitUntil(r.s, () => r.high('cal_done'), limit: 200000);
    var st = 0;
    while (st >> 1 & 1 == 0) {
      st = await status();
    }

    // And after the release.
    await w.write(Ddr3TrainReg.cmd, cmdWord(Ddr3TrainCmd.patRead));
    expect(reject(await status()), 1);
    expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
    await r.finish();
    expect(r.errors, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 20)));

  test(
    'a hardware run leaves the error of the last window command',
    () async {
      const fw = Ddr3TrainConfig(runtimeTrainable: true, firmwareStart: true);
      final r = await Ddr3CoreRun.start(
        hrSetup('hr_err', small: true, train: fw),
        seed: 14,
      );
      final w = WinDriver(r.s);
      Future<int> status() => w.read(Ddr3TrainReg.status);
      r.dfiBench.dlyDeadLane = 1;
      await w.write(
        Ddr3TrainReg.cmd,
        cmdWord(Ddr3TrainCmd.dly, lane: 1, sel: Ddr3DlySel.readDqs, bit: 9),
      );
      var st = await status();
      while (st & 1 == 1) {
        st = await status();
      }
      expect(st >> 8 & 0xF, Ddr3CalFail.dlyTimeout.index);

      // The next hardware run ends with no error. The window error stays.
      r.dfiBench.dlyDeadLane = null;
      await w.write(Ddr3TrainReg.cmd, Ddr3TrainCmd.runHw.index);
      await waitUntil(r.s, () => r.high('cal_done'), limit: 400000);
      await r.s.cycles(80);
      st = await status();
      expect(st >> 2 & 1, 1, reason: 'cal_done');
      expect(st >> 8 & 0xF, Ddr3CalFail.dlyTimeout.index);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'the result words follow resultSel for every rank and lane',
    () async {
      // The hardware sequence starts at once. The driver starts after it,
      // because it costs sim time on every cycle.
      const rt = Ddr3TrainConfig(runtimeTrainable: true);
      final r = await Ddr3CoreRun.start(
        hpSetup(
          'hp_win_res',
          ranks: 2,
          perBit: false,
          train: rt,
          pads: const Ddr3PadParams(
            flyByLoPs: 0,
            flyByHiPs: 150,
            bitSkewPs: 100,
            writeBitPs: 70,
          ),
        ),
        seed: 31,
        // Lane 0 levels one tCK late and needs a write latency retry, so the
        // lanes hold different results.
        setup: (r) => r.pads!.setFlyBy(0, 0, 40),
      );
      final t = _findTrain(r.s.dut)!;
      final lanes = r.t.dfi.lanes;
      final ranks = r.t.geo.ranks;
      await waitUntil(
        r.s,
        () => r.high('cal_done') || r.high('cal_failed'),
        limit: 600000,
      );
      expect(r.high('cal_done'), isTrue);
      await r.s.cycles(40);
      final w = WinDriver(r.s);

      final fwBits = Ddr3Train.failWidth;
      final tapsBits = t.tapsBits;
      BigInt port(String n) => r.s.dut.output(n).value.toBigInt();
      BigInt field(BigInt v, int at, int w) =>
          v >> at & ((BigInt.one << w) - BigInt.one);
      final code = port('cal_lane_code');
      final done = port('cal_lane_done');
      final pass = port('cal_lane_pass');
      final lat = port('cal_lane_wlat');
      final taps = port('cal_lane_taps');
      // Selects in an order that moves both the rank and the lane bits on
      // every step, each followed at once by the two result reads.
      final order = [
        for (var l = 0; l < lanes; l++)
          for (var k = 0; k < ranks; k++) (ranks - 1 - k, lanes - 1 - l),
      ];
      for (final (rank, lane) in order) {
        final i = rank * lanes + lane;
        await w.write(Ddr3TrainReg.resultSel, rank << 8 | lane);
        final res = await w.read(Ddr3TrainReg.result);
        final tp = await w.read(Ddr3TrainReg.taps);
        final want =
            field(code, i * fwBits, fwBits).toInt() |
            field(pass, i, 1).toInt() << 4 |
            field(done, i, 1).toInt() << 5 |
            field(lat, 2 * i, 2).toInt() << 6;
        expect(res, want, reason: 'result of rank $rank lane $lane');
        final wantTaps = field(taps, i * tapsBits, tapsBits);
        final dlw = r.t.dfi.delayWidth;
        final gw = t.gateWidth;
        final rw = t.tapWidth;
        final wl = field(wantTaps, 0, dlw).toInt();
        final gate = field(wantTaps, dlw, gw).toInt();
        final rd = field(wantTaps, dlw + gw, rw).toInt();
        final wr = field(wantTaps, dlw + gw + rw, dlw).toInt();
        expect(
          tp,
          wl | gate << 8 | rd << 16 | wr << 24,
          reason: 'taps of rank $rank lane $lane',
        );
      }
      expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
