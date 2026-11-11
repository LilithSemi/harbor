import 'package:harbor/src/bus/port/fabric_kind.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_front.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_scheduler.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_device_core.dart';
import 'ddr3_waist_driver.dart';

const _arty = HarborDdrConfig.artyS7();

Burst _rd(int addr, {int id = 0, int len = 0, int size = 2}) =>
    Burst(id: id, write: false, addr: addr, len: len, size: size, burst: 1);

Burst _wr(
  int addr,
  List<int> data, {
  int id = 0,
  int size = 2,
  List<int>? strb,
}) => Burst(
  id: id,
  write: true,
  addr: addr,
  len: data.length - 1,
  size: size,
  burst: 1,
  data: data,
  strb: strb ?? List.filled(data.length, (1 << (1 << size)) - 1),
);

/// Cycles until read [i] of waist [k] has its last beat.
Future<int> _waitRead(Ddr3CoreRun r, int k, int i, {int limit = 20000}) async {
  for (var n = 0; n < limit; n++) {
    final resp = r.req[k].readResp;
    if (resp.length > i && resp[i].isNotEmpty && resp[i].last.$4 == 1) {
      return n;
    }
    await r.s.cycles(1);
  }
  throw StateError('read $i of waist $k did not finish');
}

void _report(Ddr3CoreRun r) {
  expect(r.errors, isEmpty);
  expect(r.maxDebt, lessThanOrEqualTo(8));
}

void main() {
  tearDown(() async => endAndReset());

  test('streaming reads and writes hit open rows', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup(
        'stream',
        config: _arty,
        waistBits: 64,
        idWidth: 2,
        outstanding: 8,
        tRefiPs: 7800000,
      ),
    );
    const bytes = 0x10000;
    final writes = [
      for (var a = 0; a < bytes; a += 64)
        (
          0,
          _wr(
            a,
            [for (var i = 0; i < 8; i++) a + 8 * i + 1],
            size: 3,
            id: a >> 6 & 3,
          ),
        ),
    ];
    final reads = [
      for (var a = 0; a < bytes; a += 64)
        (0, _rd(a, len: 7, size: 3, id: a >> 6 & 3)),
    ];
    final c0 = r.bench.cycle;
    await r.drive(writes, inFlight: 8);
    final c1 = r.bench.cycle;
    await r.drive(reads, inFlight: 8);
    final c2 = r.bench.cycle;
    await r.finish();
    final ops = r.opCounts();
    final cas = (ops[Ddr3Op.rd] ?? 0) + (ops[Ddr3Op.wr] ?? 0);
    final hit = 1 - (ops[Ddr3Op.act] ?? 0) / cas;
    final burst = r.t.config.dataWidth;
    print(
      'stream: ops $ops row hit ${(100 * hit).toStringAsFixed(1)}% '
      'write ${(bytes / (c1 - c0)).toStringAsFixed(2)} B/cycle '
      'read ${(bytes / (c2 - c1)).toStringAsFixed(2)} B/cycle '
      'waist peak 8 B/cycle, DRAM peak $burst B/cycle',
    );
    _report(r);
    expect(hit, greaterThan(0.9));
  });

  test('narrow sequential reads use the held burst', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup('hold', config: _arty, waistBits: 64),
    );
    // Seed, then a sequential 64-bit read stream.
    await r.drive([
      for (var a = 0; a < 0x800; a += 8) (0, _wr(a, [a * 3 + 1], size: 3)),
    ]);
    final rd0 = r.opCounts()[Ddr3Op.rd] ?? 0;
    const n = 0x800 ~/ 8;
    await r.drive([for (var a = 0; a < 0x800; a += 8) (0, _rd(a, size: 3))]);
    final rds = (r.opCounts()[Ddr3Op.rd] ?? 0) - rd0;
    final rd1 = r.opCounts()[Ddr3Op.rd] ?? 0;
    await r.drive([
      for (var a = 0x800; a < 0x1000; a += 8) (0, _rd(a, size: 3)),
    ], inFlight: 1);
    final rdsOne = (r.opCounts()[Ddr3Op.rd] ?? 0) - rd1;
    // Interleaved: read a word, write the other word of its burst, partial,
    // then read both again.
    final mixed = <(int, Burst)>[];
    for (var a = 0x1000; a < 0x1400; a += 16) {
      mixed
        ..add((0, _rd(a, size: 3)))
        ..add((0, _wr(a + 8, [a ^ 0x5a5a], size: 3, strb: [0x3c])))
        ..add((0, _rd(a + 8, size: 3)))
        ..add((0, _wr(a, [~a], size: 3, strb: [0x81])))
        ..add((0, _rd(a, size: 3)));
    }
    await r.drive(mixed, inFlight: 4);
    await r.finish();
    print(
      'hold: $n reads of 64 bits, 8 in flight: $rds RD, hit rate '
      '${(100 * (1 - rds / n)).toStringAsFixed(1)}%; one in flight: '
      '$rdsOne RD, hit rate ${(100 * (1 - rdsOne / n)).toStringAsFixed(1)}%',
    );
    _report(r);
    expect(rds, n ~/ 2);
    expect(rdsOne, n ~/ 2);
  });

  test('an old row miss beats a stream of row hits', () async {
    final lat = <int, int>{};
    for (final cap in [32, 1023]) {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'starve',
          config: _arty,
          waistBits: 64,
          readChannels: 3,
          outstanding: 8,
          sched: const Ddr3SchedConfig(queueDepth: 8),
          front: const Ddr3FrontConfig(robDepth: 16),
        ),
        ageCap: cap,
      );
      // Two waists keep bank 0 row 0 full of row hits, faster than one
      // burst per cycle. Waist 2 asks for row 9 of the same bank.
      final hits = [
        for (var i = 0; i < 600; i++)
          (i % 2, _rd(r.at(0, 0, 0, i % 64), len: 1, size: 3)),
      ];
      final stream = r.drive(hits, inFlight: 8);
      await r.s.cycles(60);
      r.req[2].send(_rd(r.at(0, 0, 9, 0), len: 1, size: 3));
      lat[cap] = await _waitRead(r, 2, 0);
      await stream;
      await r.finish();
      _report(r);
      await endAndReset();
    }
    print(
      'starve: row miss done in ${lat[32]} cycles with age cap 32, '
      '${lat[1023]} cycles with age cap 1023',
    );
    expect(lat[32], lessThan(32 + 60));
  });

  test('refresh keeps up under load', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup('refresh', config: _arty, outstanding: 8),
    );
    final c0 = r.bench.cycle;
    await r.drive([
      for (var i = 0; i < 600; i++)
        (0, _rd(r.at(0, i % 8, 0, i ~/ 8 % 64), len: 3)),
    ], inFlight: 8);
    final cycles = r.bench.cycle - c0;
    await r.finish();
    final refs = r.opCounts()[Ddr3Op.ref] ?? 0;
    final period = r.t.timings.clocks().tRefi ~/ 4;
    print(
      'refresh: $cycles cycles, $refs REF, tREFI $period cycles, '
      'max debt ${r.maxDebt}',
    );
    _report(r);
    expect(refs, greaterThanOrEqualTo(cycles ~/ period - 9));
  });

  test('wishbone single requests', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup(
        'wb_single',
        config: _arty,
        kind: HarborFabricKind.wishbone,
      ),
    );
    final c0 = r.bench.cycle;
    await r.drive([
      (0, _wr(0x40, [0x12345678])),
    ]);
    final c1 = r.bench.cycle;
    await r.drive([(0, _rd(0x40))]);
    final c2 = r.bench.cycle;
    await r.drive([(0, _rd(0x80040))]);
    final c3 = r.bench.cycle;
    await r.finish();
    print(
      'wishbone: write ${c1 - c0} cycles, read ${c2 - c1} cycles, '
      'row miss read ${c3 - c2} cycles',
    );
    _report(r);
    expect(r.req[0].readResp[0].single.$2, 0x12345678);
  });

  test('axi4 exclusive pairs', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup('excl', config: _arty, idWidth: 2, exclusive: true),
    );
    final rdOk = <int>[];
    final wrOk = <int>[];
    r.s.onRise(() {
      if (r.s.pre('up0_RDATA_VALID') == 1 && r.s.pre('up0_RDATA_READY') == 1) {
        rdOk.add(r.s.pre('up0_RDATA_EXOKAY'));
      }
      if (r.s.pre('up0_WRESP_VALID') == 1 && r.s.pre('up0_WRESP_READY') == 1) {
        wrOk.add(r.s.pre('up0_WRESP_EXOKAY'));
      }
    });
    Future<void> step(Burst b, {required bool excl}) async {
      r.s.onFall(() => r.s.set('up0_REQ_EXCLUSIVE', excl ? 1 : 0));
      await r.s.cycles(2);
      await r.drive([(0, b)]);
    }

    await step(_rd(0x100), excl: true);
    await step(_wr(0x100, [0xaaaa]), excl: true);
    await step(_rd(0x100), excl: true);
    await step(_wr(0x100, [0xbbbb], id: 1), excl: false);
    await step(_wr(0x100, [0xcccc]), excl: true);
    await step(_rd(0x100, id: 2), excl: false);
    await r.finish();
    expect(rdOk, [1, 1, 0]);
    expect(wrOk, [1, 0, 0]);
    expect(r.req[0].readResp.last.single.$2, 0xbbbb);
  });

  test('an address past the size is a bus error', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup('size', config: _arty),
    );
    final size = r.t.size;
    expect(r.out('sched_err'), 0);
    await r.drive([
      (0, _wr(size, [1, 2])),
      (0, _rd(size - 8, len: 1)),
      (0, _rd(size + 0x40)),
    ]);
    await r.finish();
    expect(r.req[0].writeResp.single.$2, 1);
    expect([for (final b in r.req[0].readResp[0]) b.$3], [0, 0]);
    expect(r.req[0].readResp[1].single.$3, 1);
    expect(r.out('sched_err'), 1);
    _report(r);
  });
}
