import 'dart:async';

import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_train_ref.dart';
import 'ddr3_train_ref_test.dart' show trainCases;

/// Widths and constants of the ALU in the build of [name].
class _Build {
  final String name;
  final int taps;
  final int tw;
  final int dlw;
  final int quarter;
  final int patStep;

  _Build(this.name, this.taps, this.tw, this.dlw, this.quarter, this.patStep);

  factory _Build.of(String caseName) {
    final tc = trainCases.firstWhere((c) => c.name == caseName);
    final m = tc.build();
    final sweepMax = tc.dfi.writeLeveling ? m.wlTaps : tc.train.taps;
    final nMax = sweepMax > tc.dfi.gateTaps ? sweepMax : tc.dfi.gateTaps;
    return _Build(
      caseName,
      tc.train.taps,
      nMax.bitLength,
      tc.dfi.delayWidth,
      tc.train.quarterTaps(tc.cfg.tCkPs),
      m.patStep,
    );
  }

  TrainMath get math =>
      TrainMath(tw: tw, dlw: dlw, quarter: quarter, patStep: patStep);
}

/// The ALU alone, with its inputs held by the test.
class _Rig {
  final _Build b;
  final Logic clk = SimpleClockGenerator(10).clk;
  final Logic reset = Logic();
  final Logic us = Logic(width: 5);
  final Logic cls = Logic(width: 3);
  final Logic col = Logic(width: 2);
  late final Logic lo = Logic(width: b.tw);
  late final Logic len = Logic(width: b.tw);
  late final Logic laneMax = Logic(width: b.tw);
  late final Logic minC = Logic(width: b.math.cw2);
  late final Logic r = Logic(width: b.math.cw2);
  late final Ddr3TrainAlu alu;

  _Rig(this.b) {
    alu = Ddr3TrainAlu(
      clk,
      reset,
      us: us,
      cls: cls,
      col: col,
      lo: lo,
      len: len,
      laneMax: laneMax,
      minC: minC,
      r: r,
      n: b.taps,
      tw: b.tw,
      dlw: b.dlw,
      quarter: b.quarter,
      patStep: b.patStep,
    );
  }

  Future<void> start() async {
    reset.put(1);
    for (final s in [us, cls, col, lo, len, laneMax, minC, r]) {
      s.put(0);
    }
    await alu.build();
    Simulator.setMaxSimTime(1 << 60);
    unawaited(Simulator.run());
    await clk.nextNegedge;
    await clk.nextNegedge;
    reset.put(0);
  }

  /// Runs micro-steps 0 to 3 of one class and returns X after step 2 and
  /// after step 3, and `sat_x`.
  Future<(int, int, int)> run(
    Ddr3TrainAluClass c, {
    int lo = 0,
    int len = 0,
    int laneMax = 0,
    int minC = 0,
    int r = 0,
    int col = 0,
  }) async {
    this.lo.put(lo);
    this.len.put(len);
    this.laneMax.put(laneMax);
    this.minC.put(minC);
    this.r.put(r);
    this.col.put(col);
    cls.put(c.index);
    us.put(1);
    await clk.nextNegedge;
    us.put(2);
    await clk.nextNegedge;
    us.put(4);
    await clk.nextNegedge;
    final x2 = alu.x.value.toInt();
    us.put(8);
    await clk.nextNegedge;
    return (x2, alu.x.value.toInt(), alu.satX.value.toInt());
  }
}

/// Every [stride]th value of 0 to [max], and the last one.
List<int> _span(int max, [int stride = 1]) => [
  for (var i = 0; i <= max; i += stride) i,
  if (max % stride != 0) max,
];

/// The ALU tests of the builds in [names].
void aluTests(List<String> names) {
  tearDown(Simulator.reset);

  final builds = [
    for (final n in names)
      if (n == 'narrow window, taps 32')
        _Build(n, 32, 6, 8, 8, 3)
      else
        _Build.of(n),
  ];
  for (final b in builds) {
    final math = b.math;
    final top = math.top;
    final ends = [0, 1, b.taps - 1, b.taps];
    final laneMaxes = {0, 1, 2, b.taps ~/ 2, b.taps - 1, b.taps};
    final minCs = [
      0,
      1,
      b.taps ~/ 2,
      b.taps,
      (1 << (math.cw2 - 1)) - 1,
      (1 << math.cw2) - 3,
      (1 << math.cw2) - b.taps,
    ];

    group('${b.name} (taps ${b.taps}, tw ${b.tw}, delay width ${b.dlw})', () {
      test(
        'the middle classes give the run middle, over every lo and len',
        () async {
          final rig = _Rig(b);
          await rig.start();
          var checked = 0;
          for (final lo in _span(b.taps)) {
            for (final len in _span(b.taps)) {
              final (_, _, sat) = await rig.run(
                Ddr3TrainAluClass.mid,
                lo: lo,
                len: len,
              );
              expect(sat, math.centre(lo, len), reason: 'lo $lo len $len');
              checked++;
            }
          }
          print('${b.name} mid: $checked sequences');
          await Simulator.endSimulation();
        },
        timeout: const Timeout(Duration(minutes: 20)),
      );

      test(
        'write classes add every write DQS to the middle of the end windows',
        () async {
          final rig = _Rig(b);
          await rig.start();
          var checked = 0;
          final dqsAll = _span(top);
          // The middle classes already run every lo and len. Here each dqs
          // meets the ends and a few inner windows.
          final windows = <(int, int)>[
            (0, 0),
            (0, 1),
            (1, 0),
            (0, b.taps),
            (b.taps, 0),
            (b.taps, b.taps),
            (b.taps ~/ 2, b.taps ~/ 2),
            (5, 7),
            (b.taps - 1, 1),
          ];
          for (final (lo, len) in windows) {
            for (final dqs in dqsAll) {
              final (_, _, sat) = await rig.run(
                Ddr3TrainAluClass.wr,
                lo: lo,
                len: len,
                r: dqs,
              );
              expect(
                sat,
                math.writeCentre(dqs, lo, len),
                reason: 'dqs $dqs lo $lo len $len',
              );
              checked++;
            }
          }
          print('${b.name} wr: $checked sequences, dqs ${dqsAll.length}');
          await Simulator.endSimulation();
        },
        timeout: const Timeout(Duration(minutes: 25)),
      );

      test('wrInit adds a quarter tCK to every dqs', () async {
        final rig = _Rig(b);
        await rig.start();
        for (var dqs = 0; dqs <= top; dqs++) {
          final (_, _, sat) = await rig.run(Ddr3TrainAluClass.wri, r: dqs);
          expect(sat, math.wrInit(dqs), reason: 'dqs $dqs');
        }
        await Simulator.endSimulation();
      });

      test('the leveling class passes every candidate', () async {
        final rig = _Rig(b);
        await rig.start();
        for (var cand = 0; cand < 1 << b.tw; cand++) {
          final (_, _, sat) = await rig.run(Ddr3TrainAluClass.lvl, r: cand);
          expect(sat, math.wrlvl(cand), reason: 'cand $cand');
        }
        await Simulator.endSimulation();
      });

      test('the pattern class steps the write delay by column', () async {
        final rig = _Rig(b);
        await rig.start();
        for (var wr = 0; wr <= top; wr++) {
          for (var col = 0; col < 4; col++) {
            final (_, _, sat) = await rig.run(
              Ddr3TrainAluClass.pat,
              r: wr,
              col: col,
            );
            expect(sat, math.pattern(wr, col), reason: 'wr $wr col $col');
          }
        }
        await Simulator.endSimulation();
      });

      test(
        'the deskew class subtracts every minC from -taps to 2 x taps',
        () async {
          final rig = _Rig(b);
          await rig.start();
          var checked = 0;
          final mask = (1 << math.cw2) - 1;
          for (final lo in _span(b.taps)) {
            for (final len in [0, 1, 2, b.taps]) {
              for (var m = -b.taps; m <= 2 * b.taps; m++) {
                final (_, _, sat) = await rig.run(
                  Ddr3TrainAluClass.desk,
                  lo: lo,
                  len: len,
                  minC: m & mask,
                );
                expect(
                  sat,
                  math.deskew(lo, len, b.taps, 0, m & mask),
                  reason: 'lo $lo len $len minC $m',
                );
                checked++;
              }
            }
          }
          print('${b.name} dense minC: $checked sequences');
          await Simulator.endSimulation();
        },
        timeout: const Timeout(Duration(minutes: 20)),
      );

      test(
        'the deskew class applies the edge rule and the lowest middle',
        () async {
          final rig = _Rig(b);
          await rig.start();
          var checked = 0;
          for (final lo in _span(b.taps)) {
            for (final len in _span(b.taps)) {
              for (final laneMax in laneMaxes) {
                final ms = math.middleSigned(lo, len, b.taps, laneMax);
                for (final minC in laneMax == laneMaxes.first ? minCs : [0]) {
                  final (x2, _, sat) = await rig.run(
                    Ddr3TrainAluClass.desk,
                    lo: lo,
                    len: len,
                    laneMax: laneMax,
                    minC: minC,
                  );
                  final reason = 'lo $lo len $len max $laneMax minC $minC';
                  expect(x2, ms, reason: 'middle $reason');
                  expect(
                    sat,
                    math.deskew(lo, len, b.taps, laneMax, minC),
                    reason: reason,
                  );
                  checked++;
                }
              }
            }
          }
          for (final lo in ends) {
            for (final len in ends) {
              for (final laneMax in laneMaxes) {
                for (final minC in minCs) {
                  final (_, _, sat) = await rig.run(
                    Ddr3TrainAluClass.desk,
                    lo: lo,
                    len: len,
                    laneMax: laneMax,
                    minC: minC,
                  );
                  expect(
                    sat,
                    math.deskew(lo, len, b.taps, laneMax, minC),
                    reason: 'lo $lo len $len max $laneMax minC $minC',
                  );
                  checked++;
                }
              }
            }
          }
          print('${b.name} desk: $checked sequences');
          await Simulator.endSimulation();
        },
        timeout: const Timeout(Duration(minutes: 20)),
      );
    });
  }
}
