import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_scheduler.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_device_core.dart';
import 'ddr3_waist_driver.dart';

const _arty = HarborDdrConfig.artyS7();

Burst _rd(int addr, {int len = 0, int size = 2}) =>
    Burst(id: 0, write: false, addr: addr, len: len, size: size, burst: 1);

Burst _wr(int addr, List<int> data, {int size = 2}) => Burst(
  id: 0,
  write: true,
  addr: addr,
  len: data.length - 1,
  size: size,
  burst: 1,
  data: data,
  strb: List.filled(data.length, (1 << (1 << size)) - 1),
);

void _report(Ddr3CoreRun r) {
  expect(r.errors, isEmpty);
  expect(r.maxDebt, lessThanOrEqualTo(8));
  expect(r.out('sched_err_cause'), 0);
}

void main() {
  tearDown(() async => endAndReset());

  test('a forced refresh during a row conflict stream does not hang', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup(
        'ref_conflict',
        config: _arty,
        outstanding: 8,
        sched: Ddr3SchedConfig(postponeMax: 1),
      ),
    );
    final c0 = r.bench.cycle;
    // Cycles with rank 0 in its drain and an ACT picked but not granted.
    final sch = (r.s.dut as Ddr3CoreTop).ctrl.scheduler;
    Logic sig(String n) => sch.signals.firstWhere((l) => l.name == n);
    final maint = sig('maint0');
    final rowGo = sig('row_go_q');
    final rowAct = sig('row_is_act_q');
    var window = 0;
    r.s.onFall(() {
      if (maint.value.isValid &&
          maint.value.toInt() == 1 &&
          rowGo.value == LogicValue.one &&
          rowAct.value == LogicValue.one) {
        window++;
      }
    });
    // Bank 0 goes between row 0 and row 1, so ACT and PRE picks run all
    // the time and meet each forced refresh. Writes make some of the
    // bursts end sooner, so the drain can find the rank quiet before the
    // ACT.
    await r.drive(
      [
        for (var i = 0; i < 1500; i++)
          (
            0,
            i % 4 == 3
                ? _wr(r.at(0, 0, i % 2, i % 64), [i, i + 1, i + 2, i + 3])
                : _rd(r.at(0, 0, i % 2, i % 64), len: 3),
          ),
      ],
      inFlight: 8,
      limit: 40000,
    );
    final cycles = r.bench.cycle - c0;
    await r.finish();
    final refs = r.opCounts()[Ddr3Op.ref] ?? 0;
    final period = r.t.timings.clocks().tRefi ~/ 4;
    print(
      'ref conflict: $cycles cycles, $refs REF, tREFI $period cycles, '
      'max debt ${r.maxDebt}, $window drain cycles with an ACT pending',
    );
    expect(window, greaterThan(0));
    expect(r.errors, isEmpty);
    expect(r.out('sched_err_cause'), 0);
    // A REF is forced at one owed, and one more can fall due before it
    // goes out.
    expect(r.maxDebt, lessThanOrEqualTo(2));
    expect(refs, greaterThanOrEqualTo(cycles ~/ period - 2));
  });

  test('CAS picks meet refresh, updates and direction changes', () async {
    // Two ranks with reads and writes to the same rows, short refresh and
    // update periods, and PHY updates, so CAS picks run next to drains,
    // PREA, REF, updates and direction changes.
    const arty2 = HarborDdrConfig(
      speedBin: Ddr3SpeedBin.s1600k,
      type: HarborDdrType.ddr3l,
      size: 512 * 1024 * 1024,
      frequency: 333333333,
      ranks: 2,
      rowWidth: 14,
      density: DdrDensity.gb2,
      rank1Mirrored: true,
    );
    final r = await Ddr3CoreRun.start(
      Ddr3CoreSetup(
        'cas_race',
        config: arty2,
        mirror: true,
        waistBits: 64,
        outstanding: 8,
        tRefiPs: 800000,
        sched: const Ddr3SchedConfig(
          queueDepth: 4,
          drainHigh: 2,
          postponeMax: 1,
          ctrlupdPeriod: 300,
        ),
        phyupdAt: {for (var i = 0; i < 40; i++) 1500 + 263 * i},
      ),
      stall: 0,
      idle: 0,
    );
    final c0 = r.bench.cycle;
    await r.drive(
      [
        for (var i = 0; i < 1600; i++)
          (
            0,
            i % 3 == 0
                ? _wr(r.at(i % 2, i % 4 & 1, i % 5 == 0 ? 1 : 0, i % 16), [
                    i,
                    i + 1,
                  ], size: 3)
                : _rd(r.at(i % 2, i % 4 & 1, 0, (i * 3) % 16), len: 1, size: 3),
          ),
      ],
      inFlight: 8,
      limit: 60000,
    );
    final cycles = r.bench.cycle - c0;
    await r.finish();
    final ops = r.opCounts();
    print(
      'cas race: $cycles cycles, ${ops[Ddr3Op.ref] ?? 0} REF, '
      '${ops[Ddr3Op.rd] ?? 0} RD, ${ops[Ddr3Op.wr] ?? 0} WR, '
      'max debt ${r.maxDebt}',
    );
    _report(r);
    expect(r.liveBeats, greaterThan(0));
    expect(r.maxDebt, lessThanOrEqualTo(2));
  });

  test(
    'the PHY update late flag starts after the last allowed ack cycle',
    () async {
      // Measure the ack delay of an idle controller, then allow exactly that
      // many cycles, and one less.
      Future<(int, bool, bool)> run(int resp) async {
        final r = await Ddr3CoreRun.start(
          Ddr3CoreSetup(
            'phy_edge_$resp',
            config: _arty,
            tPhyupdResp: resp,
            phyupdAt: const {1500},
          ),
        );
        // The bench stops counting at its first rule error.
        await r.s.cycles(1700 - r.bench.cycle);
        await r.finish();
        final late =
            r.out('sched_err_cause') & (1 << Ddr3SchedErr.phyupdLate.index) !=
            0;
        final rule = r.errors.any((e) => e.contains('no dfi_phyupd_ack'));
        final d = r.dfiBench.phyupdAckDelay ?? -1;
        await endAndReset();
        return (d, late, rule);
      }

      final (delay, _, _) = await run(256);
      final (d1, late1, rule1) = await run(delay);
      final (_, late2, rule2) = await run(delay - 1);
      print('phy edge: ack after $delay cycles');
      expect(d1, delay);
      expect(late1, isFalse);
      expect(rule1, isFalse);
      expect(late2, isTrue);
      expect(rule2, isTrue);
    },
  );

  test('a PHY update held off by refresh is late from its request', () async {
    // Requests every 7 cycles from 2000 on, so some come during a refresh
    // and wait for it longer than tPhyupdResp.
    final r = await Ddr3CoreRun.start(
      Ddr3CoreSetup(
        'phy_late',
        config: _arty,
        tPhyupdResp: 12,
        phyupdAt: {for (var i = 0; i < 300; i++) 2000 + 7 * i},
      ),
    );
    await r.s.cycles(4500);
    await r.finish();
    // The bench follows each rule error with the commands before it.
    final rules = r.errors.where((e) => e.startsWith('Ddr3RuleViolation'));
    print(
      'phy late: ${r.opCounts()[Ddr3Op.ref] ?? 0} REF, '
      '${rules.length} late acks',
    );
    expect(rules, isNotEmpty);
    expect(rules, everyElement(contains('no dfi_phyupd_ack')));
    expect(
      r.out('sched_err_cause') & (1 << Ddr3SchedErr.phyupdLate.index),
      isNonZero,
    );
  });
}
