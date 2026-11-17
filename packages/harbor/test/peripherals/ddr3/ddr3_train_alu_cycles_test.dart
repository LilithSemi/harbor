import 'dart:isolate';
import 'dart:io';

import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

Ddr3Train? _findTrain(Module m) {
  if (m is Ddr3Train) return m;
  for (final s in m.subModules) {
    final t = _findTrain(s);
    if (t != null) return t;
  }
  return null;
}

/// Index of each named hardware sub-state in the source of [Ddr3Train].
Future<Map<String, int>> _subStates() async {
  final uri = await Isolate.resolvePackageUri(
    Uri.parse('package:harbor/src/peripherals/ddr3/ddr3_train.dart'),
  );
  final match = RegExp(
    r'enum _H \{([^}]*)\}',
  ).firstMatch(File.fromUri(uri!).readAsStringSync());
  final all = [
    for (final n in match!.group(1)!.split(','))
      if (n.trim().isNotEmpty) n.trim(),
  ];
  return {for (var i = 0; i < all.length; i++) all[i]: i};
}

/// Index of the engine state `finish` in the source of [Ddr3Train].
Future<int> _engineFinish() async {
  final uri = await Isolate.resolvePackageUri(
    Uri.parse('package:harbor/src/peripherals/ddr3/ddr3_train.dart'),
  );
  final match = RegExp(
    r'enum _E \{([^}]*)\}',
  ).firstMatch(File.fromUri(uri!).readAsStringSync());
  final all = [
    for (final n in match!.group(1)!.split(','))
      if (n.trim().isNotEmpty) n.trim(),
  ];
  return all.indexOf('finish');
}

void main() {
  tearDown(() async => endAndReset());

  test(
    'the ALU sub-states run the cycles that the watchdog bound counts',
    () async {
      final sub = await _subStates();
      var calc = 0;
      var evalA = 0;
      var evalB = 0;
      late Ddr3Train train;
      late Logic subSig;
      final r = await Ddr3CoreRun.start(
        hpSetup(
          'alu_cycles',
          ranks: 2,
          perBit: false,
          pads: const Ddr3PadParams(
            flyByLoPs: 0,
            flyByHiPs: 150,
            bitSkewPs: 100,
            writeBitPs: 70,
          ),
        ),
        seed: 31,
        // CK of lane 0 at 40 ps: lane 0 levels one tCK late and needs a
        // write latency retry.
        setup: (r) => r.pads!.setFlyBy(0, 0, 40),
      );
      train = _findTrain(r.s.dut)!;
      subSig = train.internalSignals.firstWhere((s) => s.name == 'hw_sub');
      final finQ = train.internalSignals.firstWhere(
        (s) => s.name == 'eng_fin_q',
      );
      final engSt = train.internalSignals.firstWhere(
        (s) => s.name == 'eng_state',
      );
      final finishState = await _engineFinish();
      var finCycles = 0;
      r.s.onRise(() {
        // The flag is high exactly when the engine is in its finish state.
        if (finQ.value.isValid && engSt.value.isValid) {
          expect(finQ.value.toInt() == 1, engSt.value.toInt() == finishState);
          if (finQ.value.toInt() == 1) finCycles++;
        }
        final v = subSig.value;
        if (!v.isValid) return;
        final x = v.toInt();
        if (x == sub['calc']) calc++;
        if (x == sub['evalA']) evalA++;
        if (x == sub['evalB']) evalB++;
      });
      await waitUntil(
        r.s,
        () => r.high('cal_done') || r.high('cal_failed'),
        limit: 600000,
      );
      expect(r.high('cal_done'), isTrue);
      expect(r.out('cal_attempts'), 1);
      final lat = r.out('cal_lane_wlat');
      // Retry rounds of the write latency step of each rank: 1 for +1, 2
      // for -1.
      int rounds(int rank) {
        var m = 0;
        for (var l = 0; l < r.t.dfi.lanes; l++) {
          final v = lat >> (2 * (rank * r.t.dfi.lanes + l)) & 3;
          final n = v == 0 ? 0 : (v == 1 ? 1 : 2);
          if (n > m) m = n;
        }
        return m;
      }

      expect(rounds(0), greaterThan(0), reason: 'a retry ran');
      var wantCalc = 0;
      var wantA = 0;
      var wantB = 0;
      var added = 0;
      for (var rank = 0; rank < r.t.geo.ranks; rank++) {
        final t = train.aluTargets(wlaneSweeps: 1 + rounds(rank));
        wantCalc += 5 * t.fin;
        wantA += 2 * t.evalA;
        wantB += 4 * t.evalB;
        added += 5 * t.fin + t.evalA + 3 * t.evalB;
      }
      expect(calc, wantCalc, reason: 'calc cycles');
      expect(evalA, wantA, reason: 'evalA cycles');
      expect(evalB, wantB, reason: 'evalB cycles');
      // The watchdog bound counts the most retries of every rank.
      expect(added, lessThanOrEqualTo(r.t.geo.ranks * train.aluCycles));
      final preset = r.t.timings.clocks();
      expect(
        train.watchdogBound(preset) - train.watchdogBase(preset),
        train.train.maxAttempts * r.t.geo.ranks * train.aluCycles,
      );
      expect(train.watchdogBound(preset), greaterThan(calc + evalA + evalB));
      expect(finCycles, greaterThan(0));
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
