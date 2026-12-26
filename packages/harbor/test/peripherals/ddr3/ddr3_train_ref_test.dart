import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_train_ref.dart';

/// Index of each named hardware sub-state, read from the enum of the source
/// of [Ddr3Train].
Future<Map<String, int>> hardwareSubStates(List<String> names) async {
  final uri = await Isolate.resolvePackageUri(
    Uri.parse('package:harbor/src/peripherals/ddr3/ddr3_train.dart'),
  );
  final file = File.fromUri(uri!);
  final match = RegExp(
    r'enum _H \{([^}]*)\}',
  ).firstMatch(file.readAsStringSync());
  if (match == null) throw StateError('no enum _H in ${file.path}');
  final all = [
    for (final n in match.group(1)!.split(','))
      if (n.trim().isNotEmpty) n.trim(),
  ];
  expect(all.length, lessThanOrEqualTo(16), reason: 'the field has 4 bits');
  for (final n in names) {
    expect(all, contains(n), reason: 'sub-state $n in ${file.path}');
  }
  return {for (final n in names) n: all.indexOf(n)};
}

/// A standalone [Ddr3Train] with its inputs undriven.
Ddr3Train buildTrain(
  HarborDdrConfig cfg,
  Ddr3DfiConfig dfi,
  Ddr3TrainConfig train, {
  Ddr3Rtt rttNom = Ddr3Rtt.off,
  Logic? clk,
}) {
  clk ??= Logic();
  final reset = Logic();
  final timers = Ddr3Timers(
    clk,
    reset,
    preset: cfg.timings.clocks(),
    geometry: Ddr3Geometry.fromConfig(cfg),
    maxGeometry: Ddr3Geometry.fromConfig(cfg),
    baseBits: 8,
  );
  return Ddr3Train(
    clk,
    reset,
    start: Logic(),
    geoRanks: timers.geo(Ddr3GeomField.ranks),
    timers: timers,
    rddata: Logic(width: 2 * dfi.dataWidth * dfi.ratio),
    rddataValid: Logic(width: dfi.ratio),
    wrlvlResp: Logic(width: dfi.lanes),
    wrlvlRespValid: Logic(),
    rdlvlResp: Logic(width: dfi.lanes),
    dlyAck: Logic(),
    phyupdReq: Logic(),
    tCkPs: cfg.tCkPs,
    preset: cfg.timings.clocks(),
    dfi: dfi,
    train: train,
    rttNom: rttNom,
  );
}

/// One build of the train module under test.
class TrainCase {
  final String name;
  final HarborDdrConfig cfg;
  final Ddr3DfiConfig dfi;
  final Ddr3TrainConfig train;
  final Ddr3Rtt rtt;

  const TrainCase(
    this.name,
    this.cfg,
    this.dfi,
    this.train, {
    this.rtt = Ddr3Rtt.off,
  });

  Ddr3Train build() => buildTrain(cfg, dfi, train, rttNom: rtt);

  Ddr3Train build2(Logic clk) =>
      buildTrain(cfg, dfi, train, rttNom: rtt, clk: clk);
}

final trainCases = <TrainCase>[
  TrainCase(
    'KC705 HP, two ranks, taps 32',
    const HarborDdrConfig.kc705(),
    Ddr3PhyXilinx.dfiFor(
      const HarborDdrConfig.kc705(),
      const Ddr3PhyXilinxConfig(
        bank: Ddr3XilinxBank.hp,
        tCkPs: 2500,
        maxRoundTripPs: 3500,
      ),
    ),
    const Ddr3TrainConfig(),
    rtt: Ddr3Rtt.rzq4,
  ),
  TrainCase(
    'KC705 HP, taps 64',
    const HarborDdrConfig.kc705(),
    Ddr3PhyXilinx.dfiFor(
      const HarborDdrConfig.kc705(),
      const Ddr3PhyXilinxConfig(
        bank: Ddr3XilinxBank.hp,
        tCkPs: 2500,
        maxRoundTripPs: 3500,
      ),
    ),
    const Ddr3TrainConfig(taps: 64),
    rtt: Ddr3Rtt.rzq4,
  ),
  TrainCase(
    'AX7203 HR',
    const HarborDdrConfig.ax7203(),
    Ddr3PhyXilinx.dfiFor(
      const HarborDdrConfig.ax7203(),
      const Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hr, tCkPs: 2500),
    ),
    const Ddr3TrainConfig(),
  ),
  TrainCase(
    'Arty S7 HR',
    const HarborDdrConfig.artyS7(),
    Ddr3PhyXilinx.dfiFor(
      const HarborDdrConfig.artyS7(),
      const Ddr3PhyXilinxConfig(
        bank: Ddr3XilinxBank.hr,
        tCkPs: 3000,
        maxRoundTripPs: 2000,
      ),
    ),
    const Ddr3TrainConfig(),
  ),
  TrainCase(
    'OrangeCrab ECP5, taps 128',
    const HarborDdrConfig.orangeCrab(),
    Ddr3PhyEcp5.dfiFor(
      const HarborDdrConfig.orangeCrab(),
      const Ddr3PhyEcp5Config.orangeCrab(),
    ),
    ecp5Train(const Ddr3PhyEcp5Config.orangeCrab()),
  ),
];

/// Signals of [m] by name.
Map<String, Logic> signalsOf(Module m) => {
  for (final s in m.signals)
    if (s.naming != Naming.unnamed) s.name: s,
};

/// Runs micro-steps 0 to [last] of the ALU in [m], with the inputs of one
/// target held by the test. The registers that feed the ALU take new values
/// at every clock edge, so the test puts them again at each falling edge.
/// Returns X at the start of each micro-step.
Future<List<int>> runMicro(
  Logic clk,
  Map<String, Logic> sig,
  Logic aluX,
  int last,
  Map<String, int> values,
) async {
  final xs = <int>[];
  for (var us = 0; us <= last; us++) {
    await clk.nextNegedge;
    xs.add(aluX.value.isValid ? aluX.value.toInt() : -1);
    for (final e in values.entries) {
      sig[e.key]!.put(e.value);
    }
    sig['hw_us']!.put(1 << us);
  }
  return xs;
}

void main() {
  tearDown(Simulator.reset);

  Future<(Ddr3Train, Logic, Map<String, Logic>)> startTrain(
    TrainCase tc,
  ) async {
    final clk = SimpleClockGenerator(10).clk;
    final m = tc.build2(clk);
    for (final input in m.inputs.values) {
      final src = input.srcConnection!;
      if (input.name != 'clk' && src is! Const && src.srcConnections.isEmpty) {
        src.put(0);
      }
    }
    m.input('reset').srcConnection!.put(1);
    await m.build();
    Simulator.setMaxSimTime(100000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 3; i++) {
      await clk.nextNegedge;
    }
    m.input('reset').srcConnection!.inject(0);
    for (var i = 0; i < 3; i++) {
      await clk.nextNegedge;
    }
    return (m, clk, signalsOf(m));
  }

  for (final tc in trainCases) {
    test(
      'fin math of ${tc.name} equals the RTL',
      () async {
        final (m, clk, sig) = await startTrain(tc);
        final alu = m.subModules.whereType<Ddr3TrainAlu>().single;
        final lanes = tc.dfi.lanes;
        final tw = sig['e_lo']!.width;
        final math = TrainMath(
          tw: tw,
          dlw: tc.dfi.delayWidth,
          quarter: tc.train.quarterTaps(tc.cfg.tCkPs),
          patStep: m.patStep,
        );
        expect(sig['pick_min_c']!.width, math.cw2);
        expect(alu.width, math.cw2);
        final hSub = await hardwareSubStates(['calc']);
        final rng = Random(7);
        final top = math.top;
        var checked = 0;
        for (final step in m.steps) {
          final n = m.sweepTaps(step);
          int pick(List<int> edge, int max) => rng.nextInt(4) == 0
              ? edge[rng.nextInt(edge.length)]
              : rng.nextInt(max + 1);
          for (var i = 0; i < 300; i++) {
            // Windows from the sweep, and any pair for the wrapped sums.
            final real = i % 3 != 0;
            final lo = real ? pick([0, 1, n - 1], n - 1) : rng.nextInt(1 << tw);
            final len = real
                ? pick([0, 1, 2, n - lo, n - lo - 1], n - lo)
                : rng.nextInt(1 << tw);
            final laneMax = pick([0, 1, n], n);
            final minC = switch (rng.nextInt(4)) {
              0 => (1 << (math.cw2 - 1)) - 1,
              1 => rng.nextInt(1 << math.cw2),
              2 => rng.nextInt(n + 1),
              _ => (1 << math.cw2) - 1 - rng.nextInt(n),
            };
            final dqs = pick([0, 1, top - 1, top], top);
            final wr = pick([
              0,
              1,
              math.patStep - 1,
              math.patStep,
              top - 1,
              top,
            ], top);
            final cand = rng.nextInt(1 << tw);
            final col = rng.nextInt(4);
            final lane = rng.nextInt(lanes);
            final r = switch (step) {
              Ddr3CalState.wrlvl => cand,
              Ddr3CalState.patInit => wr,
              _ => dqs,
            };
            final xs = await runMicro(clk, sig, alu.x, 4, {
              'hw_lane_q': lane,
              'hw_sub': hSub['calc']!,
              'hw_step': step.index,
              'e_q': lo | (len << tw),
              'pick_max': laneMax,
              'pick_min_c': minC,
              'alu_r_q': r,
              'hw_col': col,
            });
            await clk.nextNegedge;
            final ms = math.middleSigned(lo, len, n, laneMax);
            if (step == Ddr3CalState.deskew) {
              // After micro-step 2, X is the signed middle.
              expect(
                xs[3],
                ms,
                reason: '$step lo $lo len $len n $n max $laneMax',
              );
            }
            final want = switch (step) {
              Ddr3CalState.wrlvl => math.wrlvl(cand),
              Ddr3CalState.patInit => math.pattern(wr, col),
              Ddr3CalState.wrInit => math.wrInit(dqs),
              Ddr3CalState.deskew => math.deskew(lo, len, n, laneMax, minC),
              Ddr3CalState.wlane ||
              Ddr3CalState.wcenter => math.writeCentre(dqs, lo, len),
              _ => math.centre(lo, len),
            };
            expect(
              sig['hw_value']!.value.toInt(),
              want,
              reason:
                  '$step lo $lo len $len n $n max $laneMax minC $minC dqs $dqs '
                  'wr $wr col $col cand $cand',
            );
            checked++;
          }
        }
        await Simulator.endSimulation();
        print('${tc.name}: $checked fin checks, tw $tw, dlw ${math.dlw}');
      },
      timeout: const Timeout(Duration(minutes: 10)),
    );
  }

  for (final tc in trainCases.where((c) => !c.name.contains('taps 64'))) {
    test(
      'eval compares of ${tc.name} equal the RTL',
      () async {
        final (m, clk, sig) = await startTrain(tc);
        final alu = m.subModules.whereType<Ddr3TrainAlu>().single;
        final lanes = tc.dfi.lanes;
        final tw = sig['e_lo']!.width;
        final math = TrainMath(
          tw: tw,
          dlw: tc.dfi.delayWidth,
          quarter: tc.train.quarterTaps(tc.cfg.tCkPs),
          patStep: m.patStep,
        );
        void set(String n, int v) {
          final l = sig[n]!;
          l.inject(
            LogicValue.ofBigInt(BigInt.from(v).toUnsigned(l.width), l.width),
          );
        }

        final rng = Random(11);
        final hSub = await hardwareSubStates(['upd', 'evalA', 'evalB']);
        var checked = 0;
        for (final step in m.steps) {
          final n = m.sweepTaps(step);
          for (var i = 0; i < 120; i++) {
            final lane = rng.nextInt(lanes);
            final lo = i % 4 == 0 ? 0 : rng.nextInt(n);
            final len = i % 5 == 0 ? n - lo : rng.nextInt(n - lo + 1);
            final laneMax = rng.nextInt(n + 1);
            final minC = switch (rng.nextInt(3)) {
              0 => (1 << (math.cw2 - 1)) - 1,
              1 => rng.nextInt(n + 1),
              _ => (1 << math.cw2) - 1 - rng.nextInt(n),
            };
            final found = rng.nextBool();
            final failBefore = rng.nextInt(2);
            for (final kind in hSub.keys) {
              if (kind == 'upd' && step != Ddr3CalState.wrlvl) continue;
              if (kind == 'evalB' && step != Ddr3CalState.deskew) continue;
              await clk.nextNegedge;
              for (var l = 0; l < lanes; l++) {
                set('lane_fail_q$l', l == lane ? failBefore : 0);
              }
              final held = <String, int>{
                'hw_lane_q': lane,
                'hw_on': 1,
                'hw_sub': hSub[kind]!,
                'hw_step': step.index,
                'e_q': lo | (len << tw),
                'pick_max': laneMax,
                'pick_min_c': minC,
                'lane_found': found ? 1 : 0,
              };
              void putAll(int us) {
                for (final e in held.entries) {
                  sig[e.key]!.put(e.value);
                }
                sig['hw_us']!.put(1 << us);
              }

              putAll(0);
              if (kind == 'upd') {
                // Write leveling counters: zeros, ones, cand and found.
                final zw = sig['lane_zeros']!.width;
                final wc = tc.train.wlConfirm;
                final zeros = rng.nextInt(wc + 2).clamp(0, (1 << zw) - 1);
                final ones = rng.nextInt(wc + 2).clamp(0, (1 << zw) - 1);
                final resp = rng.nextBool();
                final cand = rng.nextInt(1 << tw);
                sig['lane_zeros']!.put(zeros);
                sig['lane_ones']!.put(ones);
                sig['pick_cand']!.put(cand);
                sig['lane_resp']!.put(resp ? 1 : 0);
                sig['hw_tap']!.put(laneMax % (1 << tw));
                final w2 = sig['lane_ram_wd']!.value;
                var at = math.cw2 + tw;
                final foundOut = w2[at].toInt();
                at += 1;
                final candOut = w2.getRange(at, at + tw).toInt();
                at += tw;
                final onesOut = w2.getRange(at, at + zw).toInt();
                at += zw;
                final zerosOut = w2.getRange(at, at + zw).toInt();
                final mask = (1 << zw) - 1;
                var wz = zeros, wo = ones, wcand = cand, wf = found ? 1 : 0;
                if (!found) {
                  if (!resp) {
                    if (zeros < wc) wz = zeros + 1;
                    wo = 0;
                  } else if (zeros >= wc) {
                    if (ones == 0) wcand = laneMax % (1 << tw);
                    wo = (ones + 1) & mask;
                    if (((ones + 1) & mask) >= wc) wf = 1;
                  }
                }
                expect(zerosOut, wz & mask, reason: 'zeros $zeros resp $resp');
                expect(
                  onesOut,
                  wo,
                  reason: 'ones $ones zeros $zeros resp $resp',
                );
                expect(candOut, wcand, reason: 'cand');
                expect(foundOut, wf, reason: 'found $found');
                checked++;
                continue;
              }
              if (kind == 'evalA') {
                // Micro-step 0 registers the compare flags, micro-step 1
                // writes the longest run and the lane fail flag.
                await clk.nextNegedge;
                putAll(1);
                final wd = sig['lane_ram_wd']!.value;
                final maxOut = wd.getRange(math.cw2, math.cw2 + tw).toInt();
                expect(
                  maxOut,
                  math.evalMax(len, laneMax),
                  reason: '$step len $len max $laneMax',
                );
                await clk.nextPosedge;
                await clk.nextNegedge;
                final fail =
                    failBefore == 1 ||
                    (step == Ddr3CalState.wrlvl
                        ? !found
                        : math.evalFail(len, tc.train.minEye));
                expect(
                  sig['lane_fail_q$lane']!.value.toInt(),
                  fail ? 1 : 0,
                  reason: '$step len $len',
                );
              } else {
                // Micro-steps 0 to 2 make the signed middle in X, then the
                // compare with the lowest middle gives the lane RAM write.
                for (var us = 0; us <= 3; us++) {
                  if (us > 0) await clk.nextNegedge;
                  putAll(us);
                }
                final minOut = sig['lane_ram_wd']!.value
                    .getRange(0, math.cw2)
                    .toInt();
                expect(
                  minOut,
                  math.evalMinC(lo, len, n, laneMax, minC),
                  reason: '$step lo $lo len $len n $n max $laneMax minC $minC',
                );
                expect(alu.x.value.isValid, isTrue);
              }
              checked++;
            }
          }
        }
        await Simulator.endSimulation();
        print('${tc.name}: $checked eval checks');
      },
      timeout: const Timeout(Duration(minutes: 10)),
    );
  }
}
