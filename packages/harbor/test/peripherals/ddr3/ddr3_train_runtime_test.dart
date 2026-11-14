import 'dart:async';
import 'dart:collection';

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

/// Register window accesses from edge callbacks, one at a time.
class WinDriver {
  final Sim s;
  final Queue<(int, int?, Completer<int>)> _q = Queue();
  (int, int?, Completer<int>)? _cur;

  WinDriver(this.s) {
    s.onFall(() {
      final c = _cur ??= _q.isEmpty ? null : _q.removeFirst();
      s.set('win_stb', c == null ? 0 : 1);
      s.set('win_we', c?.$2 == null ? 0 : 1);
      s.set('win_addr', c?.$1 ?? 0);
      s.set('win_wdata', c?.$2 ?? 0);
      s.set('win_sel', 0xF);
    });
    s.onRise(() {
      final c = _cur;
      if (c != null && s.pre('win_ack') == 1) {
        _cur = null;
        if (s.pre('win_err') == 1) {
          c.$3.completeError(StateError('window error at ${c.$1}'));
        } else {
          c.$3.complete(s.pre('win_rdata') & 0xFFFFFFFF);
        }
      }
    });
  }

  Future<int> read(Ddr3TrainReg r) {
    final c = s.track(Completer<int>());
    _q.add((4 * r.index, null, c));
    return c.future;
  }

  Future<void> write(Ddr3TrainReg r, int v) {
    final c = s.track(Completer<int>());
    _q.add((4 * r.index, v, c));
    return c.future;
  }
}

/// Firmware training through the window. It runs the same steps and the
/// same tap rules as the hardware sequence.
class FwTrain {
  final Ddr3CoreRun r;
  final WinDriver w;
  final Ddr3TrainConfig cfg;

  FwTrain(this.r, this.w, this.cfg);

  Ddr3DfiConfig get c => r.t.dfi;

  Future<void> cmd(
    Ddr3TrainCmd cmd, {
    int rank = 0,
    int lane = 0,
    int bit = 0,
    Ddr3DlySel sel = Ddr3DlySel.writeDqs,
    int value = 0,
    bool gate = false,
  }) async {
    final word =
        cmd.index |
        (gate ? 1 << 4 : 0) |
        sel.index << 5 |
        Ddr3DlyOp.load.index << 8 |
        bit << 10 |
        lane << 14 |
        rank << 20 |
        value << 24;
    await w.write(Ddr3TrainReg.cmd, word);
    final st = await w.read(Ddr3TrainReg.status);
    expect(st >> 4 & 1, 0, reason: 'command rejected');
    for (var i = 0; ; i++) {
      final st = await w.read(Ddr3TrainReg.status);
      if (st & 1 == 0) {
        expect(st >> 8 & 0xF, 0, reason: 'command error');
        return;
      }
      if (i > 2000) throw StateError('command did not end');
    }
  }

  Future<int> pass() async {
    final lo = await w.read(Ddr3TrainReg.pass0);
    final hi = c.dataWidth > 32 ? await w.read(Ddr3TrainReg.pass1) : 0;
    return lo | hi << 32;
  }

  int sat(int v) => v > (1 << c.delayWidth) - 1 ? (1 << c.delayWidth) - 1 : v;

  /// Longest pass run per target over [n] taps: (lo, len).
  Future<List<(int, int)>> sweep({
    required int n,
    required List<(int, int)> targets,
    required Ddr3DlySel sel,
    required Future<List<bool>> Function() test,
    required int rank,
    int Function(int lane)? base,
  }) async {
    final lo = List.filled(targets.length, 0);
    final len = List.filled(targets.length, 0);
    final curLo = List.filled(targets.length, 0);
    final curLen = List.filled(targets.length, 0);
    for (var k = 0; k < n; k++) {
      for (final (l, b) in targets) {
        await cmd(
          Ddr3TrainCmd.dly,
          rank: rank,
          lane: l,
          bit: b,
          sel: sel,
          value: sat((base?.call(l) ?? 0) + k),
        );
      }
      final p = await test();
      for (var i = 0; i < targets.length; i++) {
        if (p[i]) {
          if (curLen[i] == 0) curLo[i] = k;
          curLen[i]++;
          if (curLen[i] > len[i]) {
            len[i] = curLen[i];
            lo[i] = curLo[i];
          }
        } else {
          curLen[i] = 0;
        }
      }
    }
    for (var i = 0; i < targets.length; i++) {
      expect(len[i], greaterThanOrEqualTo(cfg.minEye), reason: 'target $i');
    }
    return [for (var i = 0; i < targets.length; i++) (lo[i], len[i])];
  }

  Future<void> load(
    int rank,
    List<(int, int)> targets,
    Ddr3DlySel sel,
    List<int> values,
  ) async {
    for (var i = 0; i < targets.length; i++) {
      final (l, b) = targets[i];
      await cmd(
        Ddr3TrainCmd.dly,
        rank: rank,
        lane: l,
        bit: b,
        sel: sel,
        value: values[i],
      );
    }
  }

  Future<void> run(int ranks) async {
    final lanes = c.lanes;
    final dqsBit = ddr3DlyBitDqs;
    for (var rank = 0; rank < ranks; rank++) {
      final laneT = [for (var l = 0; l < lanes; l++) (l, 0)];
      final dqsT = [for (var l = 0; l < lanes; l++) (l, dqsBit)];
      final wbits = c.perBitWrite ? 9 : 1;
      final wT = [
        for (var l = 0; l < lanes; l++)
          for (var b = 0; b < wbits; b++) (l, b),
      ];
      final rT = [
        for (var l = 0; l < lanes; l++)
          for (var b = 0; b < 8; b++) (l, b),
      ];
      Future<List<bool>> lanePass() async {
        final p = await pass();
        return [for (var l = 0; l < lanes; l++) (p >> (8 * l)) & 0xFF == 0xFF];
      }

      // Write leveling.
      final dqs = List.filled(lanes, 0);
      if (c.writeLeveling) {
        final seen0 = List.filled(lanes, false);
        final ones = List.filled(lanes, false);
        final found = List.filled(lanes, false);
        for (var k = 0; k < cfg.taps; k++) {
          await load(rank, dqsT, Ddr3DlySel.writeDqs, [
            for (final _ in dqsT) k,
          ]);
          await cmd(Ddr3TrainCmd.wrlvl, rank: rank);
          final resp = await w.read(Ddr3TrainReg.resp);
          for (var l = 0; l < lanes; l++) {
            if (found[l]) continue;
            if (resp >> l & 1 == 0) {
              seen0[l] = true;
              ones[l] = false;
            } else if (seen0[l] && !ones[l]) {
              ones[l] = true;
              dqs[l] = k;
            } else if (seen0[l] && ones[l]) {
              found[l] = true;
            }
          }
        }
        expect(found, everyElement(isTrue));
        await load(rank, dqsT, Ddr3DlySel.writeDqs, dqs);
      }
      if (c.hasOdelay) {
        await load(rank, wT, Ddr3DlySel.writeDq, [
          for (final (l, _) in wT) sat(dqs[l] + cfg.quarterTaps),
        ]);
      }
      if (c.gateTaps > 0) {
        final win = await sweep(
          n: c.gateTaps,
          targets: laneT,
          sel: Ddr3DlySel.readGate,
          rank: rank,
          test: () async {
            await cmd(Ddr3TrainCmd.mprRead, rank: rank, gate: true);
            final resp = await w.read(Ddr3TrainReg.resp);
            return [for (var l = 0; l < lanes; l++) resp >> l & 1 == 1];
          },
        );
        await load(rank, laneT, Ddr3DlySel.readGate, [
          for (final (lo, len) in win) lo + (len >> 1),
        ]);
      }
      await cmd(Ddr3TrainCmd.patWrite, rank: rank);
      if (c.perBitRead) {
        final win = await sweep(
          n: cfg.taps,
          targets: rT,
          sel: Ddr3DlySel.readDq,
          rank: rank,
          test: () async {
            await cmd(Ddr3TrainCmd.patRead, rank: rank);
            final p = await pass();
            return [for (final (l, b) in rT) p >> (8 * l + b) & 1 == 1];
          },
        );
        final minLo = [
          for (var l = 0; l < lanes; l++)
            [
              for (var b = 0; b < 8; b++) win[l * 8 + b].$1,
            ].reduce((a, b) => a < b ? a : b),
        ];
        await load(rank, rT, Ddr3DlySel.readDq, [
          for (var i = 0; i < rT.length; i++) win[i].$1 - minLo[rT[i].$1],
        ]);
      }
      final rwin = await sweep(
        n: cfg.taps,
        targets: dqsT,
        sel: Ddr3DlySel.readDqs,
        rank: rank,
        test: () async {
          await cmd(Ddr3TrainCmd.patRead, rank: rank);
          return lanePass();
        },
      );
      await load(rank, dqsT, Ddr3DlySel.readDqs, [
        for (final (lo, len) in rwin) lo + (len >> 1),
      ]);
      if (c.hasOdelay) {
        final win = await sweep(
          n: cfg.taps,
          targets: wT,
          sel: Ddr3DlySel.writeDq,
          rank: rank,
          base: (l) => dqs[l],
          test: () async {
            await cmd(Ddr3TrainCmd.patWrite, rank: rank);
            await cmd(Ddr3TrainCmd.patRead, rank: rank);
            final p = await pass();
            return [
              for (final (l, b) in wT)
                b < 8 && c.perBitWrite
                    ? p >> (8 * l + b) & 1 == 1
                    : (p >> (8 * l)) & 0xFF == 0xFF,
            ];
          },
        );
        await load(rank, wT, Ddr3DlySel.writeDq, [
          for (var i = 0; i < wT.length; i++)
            sat(dqs[wT[i].$1] + win[i].$1 + (win[i].$2 >> 1)),
        ]);
      }
    }
    await w.write(Ddr3TrainReg.cmd, Ddr3TrainCmd.release.index);
  }
}

void main() {
  tearDown(() async => endAndReset());

  test(
    'window commands reach the same taps as the hardware',
    () async {
      const seed = 3;
      const hw = Ddr3TrainConfig(runtimeTrainable: true);
      const fw = Ddr3TrainConfig(runtimeTrainable: true, firmwareStart: true);

      final a = await trainRun(
        hpSetup('rt_hw', ranks: 1, train: hw),
        seed: seed,
      );
      print('hw: ${a.trainCycles} cycles');
      expect(a.bench.violation, isNull, reason: '${a.bench.violation}');
      expect(a.high('cal_done'), isTrue);
      final want = benchDelays(a);
      await endAndReset();

      final b = await Ddr3CoreRun.start(
        hpSetup('rt_fw', ranks: 1, train: fw),
        seed: seed,
      );
      final w = WinDriver(b.s);
      expect(b.out('cal_state'), Ddr3CalState.firmware.index);
      final from = b.bench.cycle;
      await FwTrain(b, w, fw).run(1);
      await waitUntil(b.s, () => b.high('cal_done'), limit: 2000);
      print('fw: ${b.bench.cycle - from} cycles');
      expect(b.bench.violation, isNull, reason: '${b.bench.violation}');
      expect(benchDelays(b), want);
      var st = 0;
      for (var i = 0; i < 200 && st >> 1 & 1 == 0; i++) {
        st = await w.read(Ddr3TrainReg.status);
      }
      expect(st >> 1 & 1, 1, reason: 'released');
      expect(st >> 12 & 0xF, Ddr3CalState.done.index);
      await b.s.cycles(40);
      await b.drive(trainTraffic(b, 20));
      await b.finish();
      expect(b.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 28)),
  );
}
