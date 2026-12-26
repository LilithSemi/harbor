/// A register window driver and a firmware copy of the hardware training
/// sequence that runs through it.
library;

import 'dart:async';
import 'dart:collection';

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_waist_driver.dart';

/// Register window accesses from edge callbacks, one at a time. A failed
/// access completes with a [StateError].
class WinDriver {
  final Sim s;
  final Queue<(int, int?, int, Completer<int>)> _q = Queue();
  (int, int?, int, Completer<int>)? _cur;

  WinDriver(this.s) {
    s.onFall(() {
      final c = _cur ??= _q.isEmpty ? null : _q.removeFirst();
      s.set('win_stb', c == null ? 0 : 1);
      s.set('win_we', c?.$2 == null ? 0 : 1);
      s.set('win_addr', c?.$1 ?? 0);
      s.set('win_wdata', c?.$2 ?? 0);
      s.set('win_sel', c?.$3 ?? 0xF);
    });
    s.onRise(() {
      final c = _cur;
      if (c != null && s.pre('win_ack') == 1) {
        _cur = null;
        if (s.pre('win_err') == 1) {
          c.$4.completeError(StateError('window error at ${c.$1}'));
        } else {
          c.$4.complete(s.pre('win_rdata') & 0xFFFFFFFF);
        }
      }
    });
  }

  Future<int> read(Ddr3TrainReg r) => readAt(4 * r.index);

  /// A read at byte address [a].
  Future<int> readAt(int a) {
    final c = s.track(Completer<int>());
    _q.add((a, null, 0xF, c));
    return c.future;
  }

  Future<void> write(Ddr3TrainReg r, int v, {int sel = 0xF}) =>
      writeAt(4 * r.index, v, sel: sel);

  /// A write at byte address [a] with byte enables [sel].
  Future<void> writeAt(int a, int v, {int sel = 0xF}) {
    final c = s.track(Completer<int>());
    _q.add((a, v, sel, c));
    return c.future;
  }
}

/// A CMD word.
int cmdWord(
  Ddr3TrainCmd cmd, {
  int rank = 0,
  int lane = 0,
  int bit = 0,
  Ddr3DlySel sel = Ddr3DlySel.writeDqs,
  int value = 0,
  bool gate = false,
}) =>
    cmd.index |
    (gate ? 1 << 4 : 0) |
    sel.index << 5 |
    Ddr3DlyOp.load.index << 8 |
    bit << 10 |
    lane << 14 |
    rank << 20 |
    value << 24;

/// Firmware training through the window. It runs the same steps and the
/// same tap rules as the hardware sequence.
class FwTrain {
  final Ddr3CoreRun r;
  final WinDriver w;
  final Ddr3TrainConfig cfg;

  FwTrain(this.r, this.w, this.cfg);

  Ddr3DfiConfig get c => r.t.dfi;
  int get top => (1 << c.delayWidth) - 1;
  int sat(int v) => v > top ? top : v;

  Future<void> cmd(
    Ddr3TrainCmd cmd, {
    int rank = 0,
    int lane = 0,
    int bit = 0,
    Ddr3DlySel sel = Ddr3DlySel.writeDqs,
    int value = 0,
    bool gate = false,
  }) async {
    await w.write(
      Ddr3TrainReg.cmd,
      cmdWord(
        cmd,
        rank: rank,
        lane: lane,
        bit: bit,
        sel: sel,
        value: value,
        gate: gate,
      ),
    );
    // One status read for the reject bit. While it shows busy, the sim runs
    // until the engine and the window are idle, then the status is read
    // again. A refresh can start in between, so this repeats.
    var st = await w.read(Ddr3TrainReg.status);
    expect(st >> 4 & 1, 0, reason: 'command rejected');
    for (var i = 0; st & 1 == 1; i++) {
      if (i > 100) throw StateError('command did not end');
      await waitUntil(r.s, () => !_busy(), limit: 200000);
      st = await w.read(Ddr3TrainReg.status);
    }
    expect(st >> 8 & 0xF, 0, reason: 'command error');
  }

  late final Logic _engBusy = _signal('eng_busy');
  late final Logic _winPend = _signal('win_pending_q');

  bool _busy() => _engBusy.value.toInt() == 1 || _winPend.value.toInt() == 1;

  Logic _signal(String name) {
    Ddr3Train? find(Module m) {
      if (m is Ddr3Train) return m;
      for (final sm in m.subModules) {
        final t = find(sm);
        if (t != null) return t;
      }
      return null;
    }

    return find(r.s.dut)!.internalSignals.firstWhere((x) => x.name == name);
  }

  Future<int> pass() async {
    final lo = await w.read(Ddr3TrainReg.pass0);
    final hi = c.dataWidth > 32 ? await w.read(Ddr3TrainReg.pass1) : 0;
    return lo | hi << 32;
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

  /// Longest pass run per target over [n] taps: (lo, len). Taps above the
  /// top delay do not pass.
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
    final cur = List.filled(targets.length, 0);
    for (var k = 0; k < n; k++) {
      await load(rank, targets, sel, [
        for (final (l, _) in targets) sat((base?.call(l) ?? 0) + k),
      ]);
      final p = await test();
      for (var i = 0; i < targets.length; i++) {
        final inRange = (base?.call(targets[i].$1) ?? 0) + k <= top;
        if (p[i] && inRange) {
          if (cur[i] + 1 > len[i]) {
            len[i] = cur[i] + 1;
            lo[i] = k - cur[i];
          }
          cur[i]++;
        } else {
          cur[i] = 0;
        }
      }
    }
    return [for (var i = 0; i < targets.length; i++) (lo[i], len[i])];
  }

  void expectEyes(List<(int, int)> win) {
    for (var i = 0; i < win.length; i++) {
      expect(win[i].$2, greaterThanOrEqualTo(cfg.minEye), reason: 'target $i');
    }
  }

  Future<void> run(int ranks) async {
    final lanes = c.lanes;
    const dqsBit = ddr3DlyBitDqs;
    final pbw = c.hasOdelay && c.perBitWrite;
    final wbits = pbw ? 9 : 1;
    final laneT = [for (var l = 0; l < lanes; l++) (l, 0)];
    final dqsT = [for (var l = 0; l < lanes; l++) (l, dqsBit)];
    final wT = [
      for (var l = 0; l < lanes; l++)
        for (var b = 0; b < wbits; b++) (l, b),
    ];
    final rT = [
      for (var l = 0; l < lanes; l++)
        for (var b = 0; b < 8; b++) (l, b),
    ];
    final rbT = c.perBitRead ? rT : laneT;
    final quarter = cfg.quarterTaps(r.t.config.tCkPs);
    int mid((int, int) e) => e.$1 + (e.$2 >> 1);

    for (var rank = 0; rank < ranks; rank++) {
      for (final (sel, t) in [
        if (c.hasOdelay) (Ddr3DlySel.writeDqs, dqsT),
        if (c.hasOdelay) (Ddr3DlySel.writeDq, wT),
        if (c.hasOdelay) (Ddr3DlySel.writeLat, laneT),
        if (c.gateTaps > 0) (Ddr3DlySel.readGate, laneT),
        (Ddr3DlySel.readDqs, dqsT),
        (Ddr3DlySel.readDq, rbT),
      ]) {
        await load(rank, t, sel, [for (final _ in t) 0]);
      }
    }
    for (var rank = 0; rank < ranks; rank++) {
      Future<int> prime() async => pass();
      Future<List<bool>> primeLanes() async {
        final p = await prime();
        return [for (var l = 0; l < lanes; l++) p >> (8 * l) & 1 == 1];
      }

      final dqs = List.filled(lanes, 0);
      final wr = List.filled(lanes, 0);
      if (c.writeLeveling) {
        final z = cfg.wlConfirm;
        final zeros = List.filled(lanes, 0);
        final ones = List.filled(lanes, 0);
        final found = List.filled(lanes, false);
        const base = 0;
        final n = (r.t.config.tCkPs + cfg.tapPs - 1) ~/ cfg.tapPs + 2 * z + 1;
        final range = top + 1;
        for (var k = 0; k < (n < range ? n : range); k++) {
          await load(rank, dqsT, Ddr3DlySel.writeDqs, [
            for (final _ in dqsT) base + k,
          ]);
          await cmd(Ddr3TrainCmd.wrlvl, rank: rank);
          final resp = await w.read(Ddr3TrainReg.resp);
          for (var l = 0; l < lanes; l++) {
            if (found[l]) continue;
            if (resp >> l & 1 == 0) {
              if (zeros[l] < z) zeros[l]++;
              ones[l] = 0;
            } else if (zeros[l] >= z) {
              if (ones[l] == 0) dqs[l] = base + k;
              ones[l]++;
              if (ones[l] >= z) found[l] = true;
            }
          }
        }
        expect(found, everyElement(isTrue));
        await load(rank, dqsT, Ddr3DlySel.writeDqs, dqs);
      }
      if (c.hasOdelay) {
        await load(rank, wT, Ddr3DlySel.writeDq, [
          for (final (l, _) in wT) sat(dqs[l] + quarter),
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
        expectEyes(win);
        await load(rank, laneT, Ddr3DlySel.readGate, [
          for (final e in win) mid(e),
        ]);
      }
      final mwin = await sweep(
        n: cfg.taps,
        targets: dqsT,
        sel: Ddr3DlySel.readDqs,
        rank: rank,
        test: () async {
          await cmd(Ddr3TrainCmd.mprRead, rank: rank);
          return primeLanes();
        },
      );
      expectEyes(mwin);
      await load(rank, dqsT, Ddr3DlySel.readDqs, [
        for (final e in mwin) mid(e),
      ]);
      if (c.hasOdelay) {
        final lat = List.filled(lanes, 0);
        for (var retry = 0; ; retry++) {
          final win = await sweep(
            n: cfg.taps,
            targets: wT,
            sel: Ddr3DlySel.writeDq,
            rank: rank,
            base: (l) => dqs[l],
            test: () async {
              await cmd(Ddr3TrainCmd.patWrite, rank: rank);
              await cmd(Ddr3TrainCmd.patRead, rank: rank);
              final p = await primeLanes();
              return [for (final (l, _) in wT) p[l]];
            },
          );
          final bad = {
            for (var i = 0; i < wT.length; i++)
              if (win[i].$2 < cfg.minEye) wT[i].$1,
          };
          if (bad.isNotEmpty && cfg.writeLatSearch && retry < 2) {
            // Write latency 0, then +1, then -1.
            for (final l in bad) {
              lat[l] = lat[l] == 0 ? 1 : -1;
            }
            await load(rank, laneT, Ddr3DlySel.writeLat, [
              for (final v in lat) v & top,
            ]);
            continue;
          }
          expect(bad, isEmpty);
          for (var l = 0; l < lanes; l++) {
            wr[l] = sat(dqs[l] + mid(win[l * wT.length ~/ lanes]));
          }
          await load(rank, wT, Ddr3DlySel.writeDq, [
            for (var i = 0; i < wT.length; i++)
              sat(dqs[wT[i].$1] + mid(win[i])),
          ]);
          break;
        }
      }
      // The pattern in each column, at the lane write delay less, at and
      // above the column step, then the lane delay again.
      final cols = c.hasOdelay ? 3 : 1;
      final step = () {
        final q = quarter * 3 ~/ 8;
        return q < 1 ? 1 : q;
      }();
      for (var j = 0; j < cols; j++) {
        if (c.hasOdelay) {
          await load(rank, wT, Ddr3DlySel.writeDq, [
            for (final (l, _) in wT)
              j == 0
                  ? (wr[l] >= step ? wr[l] - step : 0)
                  : j == 2
                  ? sat(wr[l] + step)
                  : wr[l],
          ]);
        }
        await cmd(Ddr3TrainCmd.patWrite, rank: rank, value: j);
      }
      if (c.hasOdelay) {
        await load(rank, wT, Ddr3DlySel.writeDq, [
          for (final (l, _) in wT) wr[l],
        ]);
      }
      Future<int> readCols() async {
        var p = 0;
        for (var j = 0; j < cols; j++) {
          await cmd(Ddr3TrainCmd.patRead, rank: rank, value: j);
          p |= await pass();
        }
        return p;
      }

      if (c.perBitRead) {
        await load(rank, dqsT, Ddr3DlySel.readDqs, [
          for (final _ in dqsT) cfg.taps - 1,
        ]);
        final win = await sweep(
          n: cfg.taps,
          targets: rT,
          sel: Ddr3DlySel.readDq,
          rank: rank,
          test: () async {
            final p = await readCols();
            return [for (final (l, b) in rT) p >> (8 * l + b) & 1 == 1];
          },
        );
        expectEyes(win);
        final lmax = [
          for (var l = 0; l < lanes; l++)
            [
              for (var b = 0; b < 8; b++) win[l * 8 + b].$2,
            ].reduce((a, b) => a > b ? a : b),
        ];
        int middle(int i) {
          final (lo, len) = win[i];
          final atLo = lo == 0;
          final atHi = lo + len == cfg.taps;
          final h = lmax[rT[i].$1] >> 1;
          if (atLo && !atHi) return lo + len - h;
          if (atHi && !atLo) return lo + h;
          return lo + (len >> 1);
        }

        final minC = [
          for (var l = 0; l < lanes; l++)
            [
              for (var b = 0; b < 8; b++) middle(l * 8 + b),
            ].reduce((a, b) => a < b ? a : b),
        ];
        await load(rank, rT, Ddr3DlySel.readDq, [
          for (var i = 0; i < rT.length; i++)
            () {
              final v = middle(i) - minC[rT[i].$1];
              return sat(v < 0 ? 0 : v);
            }(),
        ]);
      }
      final cwin = await sweep(
        n: cfg.taps,
        targets: dqsT,
        sel: Ddr3DlySel.readDqs,
        rank: rank,
        test: () async {
          final p = await readCols();
          return [
            for (var l = 0; l < lanes; l++) (p >> (8 * l)) & 0xFF == 0xFF,
          ];
        },
      );
      expectEyes(cwin);
      await load(rank, dqsT, Ddr3DlySel.readDqs, [
        for (final e in cwin) mid(e),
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
                !pbw
                    ? (p >> (8 * l)) & 0xFF == 0xFF
                    : p >> (8 * l + (b < 8 ? b : 0)) & 1 == 1,
            ];
          },
        );
        expectEyes(win);
        await load(rank, wT, Ddr3DlySel.writeDq, [
          for (var i = 0; i < wT.length; i++) sat(dqs[wT[i].$1] + mid(win[i])),
        ]);
      }
    }
    await w.write(Ddr3TrainReg.cmd, Ddr3TrainCmd.release.index);
  }
}
