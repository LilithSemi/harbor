import 'package:harbor/src/bus/port/fabric_kind.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_compact.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_scheduler.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_core_test.dart' show arty, arty2, randomTraffic;
import 'ddr3_device_core.dart';
import 'ddr3_waist_driver.dart';

const _cmp = HarborDdr3Scheduler.compact;

Burst _rd(int addr, {int id = 0, int len = 0, int size = 3}) =>
    Burst(id: id, write: false, addr: addr, len: len, size: size, burst: 1);

Burst _wr(int addr, List<int> data, {int id = 0, int size = 3}) => Burst(
  id: id,
  write: true,
  addr: addr,
  len: data.length - 1,
  size: size,
  burst: 1,
  data: data,
  strb: List.filled(data.length, (1 << (1 << size)) - 1),
);

/// Random traffic of [n] bursts. The device model checks every command
/// against the JEDEC timings, and the driver checks every read beat.
Future<Ddr3CoreRun> _random(
  Ddr3CoreSetup t, {
  int n = 300,
  int seed = 3,
  double writes = 0.5,
  int span = 0x400,
}) async {
  final r = await Ddr3CoreRun.start(t, seed: seed);
  // One burst at a time is slow, so the run may take many cycles.
  await r.drive(randomTraffic(r, n, writes: writes, span: span), limit: 400000);
  await r.finish();
  final ops = r.opCounts();
  print(
    '${t.name}: ops $ops max debt ${r.maxDebt} beats ${r.checkedBeats} '
    'live ${r.liveBeats} cycles ${r.bench.cycle - r.initCycle}',
  );
  expect(r.errors, isEmpty);
  expect(r.liveBeats, greaterThan(10));
  expect(r.maxDebt, lessThanOrEqualTo(8));
  expect(ops[Ddr3Op.ref] ?? 0, greaterThan(0));
  expect(r.out('sched_err_cause') & ~(1 << Ddr3SchedErr.values.length), 0);
  return r;
}

void main() {
  tearDown(() async => endAndReset());

  group('compact: random traffic with JEDEC timing checks', () {
    test('axi4 64-bit, 4 ids, 2 read channels, 1:4, updates', () async {
      await _random(
        const Ddr3CoreSetup(
          'cmp_axi64',
          config: arty,
          waistBits: 64,
          idWidth: 2,
          outstanding: 8,
          readChannels: 2,
          phyupdAt: {700, 2100},
          sched: Ddr3SchedConfig(ctrlupdPeriod: 900, zqPeriod: 1500),
          scheduler: _cmp,
        ),
      );
    });

    test('axi4 32-bit, two ranks, 1:8, mirror, Rtt_WR', () async {
      await _random(
        const Ddr3CoreSetup(
          'cmp_axi_r2',
          config: arty2,
          idWidth: 2,
          ratio: 8,
          mirror: true,
          rttWr: Ddr3RttWr.rzq2,
          scheduler: _cmp,
        ),
      );
    });

    test('tilelink, two ranks, 1:4, mostly writes', () async {
      await _random(
        const Ddr3CoreSetup(
          'cmp_tl_r2',
          config: arty2,
          kind: HarborFabricKind.tilelink,
          scheduler: _cmp,
        ),
        writes: 0.8,
        seed: 5,
      );
    });

    test('row conflicts in every bank, short tREFI', () async {
      // A wide span reaches many rows of each bank, so most bursts need a
      // PRE and an ACT: tRAS, tRC, tRP, tRRD, tFAW, tWR and tRTP all bind.
      await _random(
        const Ddr3CoreSetup(
          'cmp_conflict',
          config: arty,
          waistBits: 64,
          idWidth: 2,
          tRefiPs: 400000,
          scheduler: _cmp,
        ),
        span: 0x8000,
        seed: 9,
      );
    });
  });

  test('compact: streaming reads and writes keep rows open', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup(
        'cmp_stream',
        config: arty,
        waistBits: 64,
        idWidth: 2,
        outstanding: 8,
        tRefiPs: 7800000,
        scheduler: _cmp,
      ),
    );
    const bytes = 0x4000;
    final writes = [
      for (var a = 0; a < bytes; a += 64)
        (
          0,
          _wr(a, [for (var i = 0; i < 8; i++) a + 8 * i + 1], id: a >> 6 & 3),
        ),
    ];
    final reads = [
      for (var a = 0; a < bytes; a += 64) (0, _rd(a, len: 7, id: a >> 6 & 3)),
    ];
    final c0 = r.bench.cycle;
    await r.drive(writes);
    final c1 = r.bench.cycle;
    await r.drive(reads);
    final c2 = r.bench.cycle;
    final wrRate = bytes / (c1 - c0);
    final rdRate = bytes / (c2 - c1);
    await r.finish();
    final ops = r.opCounts();
    final cas = (ops[Ddr3Op.rd] ?? 0) + (ops[Ddr3Op.wr] ?? 0);
    final acts = ops[Ddr3Op.act] ?? 0;
    final preas = ops[Ddr3Op.prea] ?? 0;
    print(
      'cmp_stream: ops $ops row hit '
      '${(100 * (1 - acts / cas)).toStringAsFixed(1)}% '
      'write ${wrRate.toStringAsFixed(2)} B/cycle '
      'read ${rdRate.toStringAsFixed(2)} B/cycle',
    );
    expect(r.errors, isEmpty);
    // The stream fills one row of each bank. Only a refresh closes them.
    expect(acts, lessThanOrEqualTo(r.t.config.banks * (preas + 1)));
    // A floor a little under the rates of the first build: 2.05 B/cycle
    // write and 1.50 B/cycle read.
    expect(wrRate, greaterThan(1.9));
    expect(rdRate, greaterThan(1.4));
    // One WR per burst, and one RD per burst.
    expect(ops[Ddr3Op.wr], bytes ~/ r.t.config.dataWidth);
    expect(ops[Ddr3Op.rd], bytes ~/ r.t.config.dataWidth);
  });

  test('compact: narrow sequential reads use the held burst', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup(
        'cmp_hold',
        config: arty,
        waistBits: 64,
        scheduler: _cmp,
      ),
    );
    await r.drive([
      for (var a = 0; a < 0x400; a += 8) (0, _wr(a, [a * 3 + 1])),
    ]);
    final rd0 = r.opCounts()[Ddr3Op.rd] ?? 0;
    const n = 0x400 ~/ 8;
    await r.drive([for (var a = 0; a < 0x400; a += 8) (0, _rd(a))]);
    final rds = (r.opCounts()[Ddr3Op.rd] ?? 0) - rd0;
    await r.finish();
    expect(r.errors, isEmpty);
    expect(rds, n ~/ 2);
  });

  test('compact: a waist that always asks does not keep another out', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup(
        'cmp_fair',
        config: arty,
        waistBits: 64,
        readChannels: 2,
        outstanding: 8,
        scheduler: _cmp,
      ),
      idle: 0,
      stall: 0,
    );
    // Waist 1 keeps reads in flight all the time, all hits on one burst.
    await r.drive([
      (0, _wr(0x40, [0x5a5a0001])),
    ]);
    var sent = 0;
    var worst = 0;
    for (var i = 0; i < 20; i++) {
      r.req[0].send(_wr(0x1000 + 8 * i, [i + 1]));
      var n = 0;
      while (r.req[0].writeResp.length <= i) {
        if (sent - r.req[1].readResp.where((x) => x.isNotEmpty).length < 6) {
          r.req[1].send(_rd(0x40));
          sent++;
        }
        await r.s.cycles(1);
        if (++n > 400) fail('write $i got no WRESP in 400 cycles');
      }
      if (n > worst) worst = n;
    }
    // The sends above bypass the reference memory of the driver, so the
    // read back is checked here.
    r.req[0].send(_rd(0x1000, len: 19));
    bool busy() =>
        r.req[0].readResp.isEmpty ||
        r.req[1].readResp.where((x) => x.isNotEmpty).length < sent;
    for (var n = 0; n < 2000 && busy(); n++) {
      await r.s.cycles(1);
    }
    await r.finish();
    print('cmp_fair: worst WRESP wait $worst cycles, $sent reads on waist 1');
    expect(r.errors, isEmpty);
    final w1 = r.req[1].readResp.where((x) => x.isNotEmpty).toList();
    expect(w1, hasLength(sent));
    for (final b in w1) {
      expect(b.single.$2, 0x5a5a0001);
      expect(b.single.$3, 0);
    }
    expect(
      [for (final b in r.req[0].readResp.single) b.$2],
      [for (var i = 0; i < 20; i++) i + 1],
    );
  });
}
