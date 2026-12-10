import 'package:harbor/src/bus/port/fabric_kind.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_compact.dart';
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

void _report(Ddr3CoreRun r, {int cause = 0}) {
  expect(r.errors, isEmpty);
  expect(r.maxDebt, lessThanOrEqualTo(8));
  expect(r.out('sched_err_cause'), cause);
}

const _addrCause = 1 << 5;

/// The resolved scheduler options of the run.
Ddr3SchedConfig _schedOf(Ddr3CoreRun r) {
  final c = (r.s.dut as Ddr3CoreTop).ctrl;
  return c.compact?.sched ?? c.scheduler.sched;
}

/// Cycle of the first WR to the burst of [addr] at or after [from].
int? _wrAt(Ddr3CoreRun r, int addr, int from) {
  final (rank, bank, row, col) = Ddr3AddressMap(r.t.dfi).decode(addr);
  for (final (slot, c) in r.bench.commands) {
    if (slot ~/ r.t.ratio < from) continue;
    if (c.isWrite && c.rank == rank && c.bank == bank && c.col == col << 3) {
      return slot ~/ r.t.ratio;
    }
  }
  return null;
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

  // The CAS pick is one cycle before its grant. This pins the cycles from
  // the send of a row hit to its RD and WR, with the bank open and idle.
  test('full: a row hit RD and WR go out at a fixed cycle', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup(
        'cas_lat',
        config: _arty,
        waistBits: 64,
        tRefiPs: 7800000,
      ),
      idle: 0,
      stall: 0,
    );
    final a = r.at(0, 2, 7, 4);
    final b = r.at(0, 2, 7, 12);
    await r.drive([
      (0, _wr(a, [1], size: 3)),
    ]);
    await r.s.cycles(20);
    final rdSent = r.bench.cycle;
    r.req[0].send(_rd(a, size: 3));
    await _waitRead(r, 0, 0);
    await r.s.cycles(20);
    final wrSent = r.bench.cycle;
    r.req[0].send(_wr(b, [2], size: 3));
    while (r.req[0].writeResp.length < 2) {
      await r.s.cycles(1);
    }
    await r.finish();
    _report(r);
    final map = Ddr3AddressMap(r.t.dfi);
    int? after(int addr, bool write, int from) {
      final (rank, bank, _, col) = map.decode(addr);
      for (final (slot, c) in r.bench.commands) {
        if (slot ~/ r.t.ratio < from) continue;
        expect(c.op, isNot(anyOf(Ddr3Op.act, Ddr3Op.pre)), reason: '$c');
        if ((write ? c.isWrite : c.isRead) &&
            c.rank == rank &&
            c.bank == bank &&
            c.col == col << 3) {
          return slot ~/ r.t.ratio - from;
        }
      }
      return null;
    }

    final rd = after(a, false, rdSent);
    final wr = after(b, true, wrSent);
    print('cas_lat: RD after $rd cycles, WR after $wr cycles');
    // One cycle more than a pick in the grant cycle: 14 and 13.
    expect(rd, 15);
    expect(wr, 14);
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
    final stride = <int, double>{};
    for (final cap in [32, 1023]) {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'starve',
          config: _arty,
          waistBits: 64,
          readChannels: 4,
          outstanding: 16,
          sched: const Ddr3SchedConfig(queueDepth: 8),
          front: const Ddr3FrontConfig(robDepth: 16),
        ),
        ageCap: cap,
        idle: 0,
        stall: 0,
      );
      // Three waists keep bank 0 row 0 full of row hits, more than the
      // bank can serve. Waist 3 asks for row 9 of the same bank.
      final hits = [
        for (var i = 0; i < 900; i++)
          (i % 3, _rd(r.at(0, 0, 0, i % 120), len: 1, size: 3)),
      ];
      final stream = r.drive(hits, inFlight: 16, limit: 60000);
      await r.s.cycles(120);
      r.req[3].send(_rd(r.at(0, 0, 9, 0), len: 1, size: 3));
      lat[cap] = await _waitRead(r, 3, 0, limit: 60000);
      await stream;
      await r.finish();
      // Cycles between RD commands while bank 0 serves row hits alone.
      final rds = [
        for (final (slot, c) in r.bench.commands)
          if (c.isRead && c.bank == 0 && c.row == 0) slot ~/ r.t.ratio,
      ];
      if (rds.length > 100) {
        stride[cap] = (rds[rds.length - 50] - rds[50]) / (rds.length - 100);
      }
      _report(r);
      await endAndReset();
    }
    print(
      'starve: row miss done in ${lat[32]} cycles with age cap 32, '
      '${lat[1023]} cycles with age cap 1023; one bank of row hits issues a '
      'RD every ${stride[1023]?.toStringAsFixed(2)} cycles',
    );
    // From the send: entry into the full bank queue, the cap, then PRE,
    // ACT, RD and the read data.
    expect(lat[32], lessThan(32 + 120));
    expect(lat[1023]!, greaterThan(4 * lat[32]!));
  });

  test('a few writes under a read stream finish soon', () async {
    final waits = <int, List<int>>{};
    final urgentInRead = <int, bool>{};
    for (final cap in [32, 1023]) {
      final r = await Ddr3CoreRun.start(
        const Ddr3CoreSetup(
          'wr_starve',
          config: _arty,
          waistBits: 64,
          readChannels: 3,
          outstanding: 16,
          front: Ddr3FrontConfig(robDepth: 16),
        ),
        ageCap: cap,
        idle: 0,
        stall: 0,
      );
      // An urgent request while the scheduler reads can only be a write.
      var seen = false;
      r.s.onFall(() {
        if (r.high('urgent') && !r.high('mode_write')) seen = true;
      });
      final reads = [
        for (var i = 0; i < 900; i++)
          (1 + i % 2, _rd(r.at(0, i % 8, 0, i ~/ 8 % 64), len: 1, size: 3)),
      ];
      final stream = r.drive(reads, inFlight: 16, limit: 60000);
      await r.s.cycles(150);
      final addrs = [r.at(0, 3, 40, 1), r.at(0, 5, 41, 2), r.at(0, 6, 42, 3)];
      final sent = r.bench.cycle;
      for (final a in addrs) {
        r.req[0].send(_wr(a, [a, a + 1], size: 3));
      }
      while (r.req[0].writeResp.length < addrs.length) {
        await r.s.cycles(1);
      }
      await stream;
      await r.finish();
      _report(r);
      waits[cap] = [
        for (final a in addrs) (_wrAt(r, a, sent) ?? 1 << 30) - sent,
      ];
      urgentInRead[cap] = seen;
      await endAndReset();
    }
    print(
      'writes under reads: WR after ${waits[32]!.join(', ')} cycles with '
      'age cap 32, ${waits[1023]!.join(', ')} with age cap 1023',
    );
    expect(urgentInRead[32], isTrue);
    // A WRESP that waits drains the writes, so they do not wait for the age
    // cap.
    for (final w in [...waits[32]!, ...waits[1023]!]) {
      expect(w, lessThan(32 + 60));
    }
  });

  test('a read under a write stream finishes within the age cap', () async {
    final lat = <int, int>{};
    final urgentInWrite = <int, bool>{};
    for (final cap in [32, 1023]) {
      final r = await Ddr3CoreRun.start(
        const Ddr3CoreSetup(
          'rd_starve',
          config: _arty,
          waistBits: 64,
          readChannels: 2,
          outstanding: 16,
          sched: Ddr3SchedConfig(queueDepth: 8),
          front: Ddr3FrontConfig(writeSlots: 8),
        ),
        ageCap: cap,
        idle: 0,
        stall: 0,
      );
      // An urgent request while the scheduler writes can only be a read.
      var seen = false;
      r.s.onFall(() {
        if (r.high('urgent') && r.high('mode_write')) seen = true;
      });
      // Writes to one bank that change row every time drain far slower than
      // they come, so writes always wait.
      final writes = [
        for (var i = 0; i < 300; i++)
          (0, _wr(r.at(0, 0, 5 * (i % 2), i % 64), [i, i + 1], size: 3)),
      ];
      final stream = r.drive(writes, inFlight: 16, limit: 60000);
      await r.s.cycles(150);
      r.req[1].send(_rd(r.at(0, 4, 30, 0), len: 1, size: 3));
      lat[cap] = await _waitRead(r, 1, 0);
      await stream;
      await r.finish();
      _report(r);
      urgentInWrite[cap] = seen;
      await endAndReset();
    }
    print(
      'read under writes: done in ${lat[32]} cycles with age cap 32, '
      '${lat[1023]} with age cap 1023',
    );
    expect(urgentInWrite[32], isTrue);
    expect(lat[32], lessThan(32 + 60));
    expect(lat[1023]!, greaterThan(lat[32]!));
  });

  for (final k in HarborDdr3Scheduler.values) {
    final x = k == HarborDdr3Scheduler.full ? '' : '_cmp';

    test(
      '${k.name}: a PHY that holds dfi_phyupd_req does not stop refresh',
      () async {
        final r = await Ddr3CoreRun.start(
          Ddr3CoreSetup(
            'phy_stuck$x',
            scheduler: k,
            config: _arty,
            outstanding: 8,
            phyupdAt: const {400},
            phyupdStuck: true,
          ),
        );
        final c0 = r.bench.cycle;
        await r.drive([
          for (var i = 0; i < 500; i++)
            (0, _rd(r.at(0, i % 8, i % 3, i ~/ 8 % 64), len: 3)),
        ], inFlight: 8);
        await r.s.cycles(2000);
        final cycles = r.bench.cycle - c0;
        await r.finish();
        final refs = r.opCounts()[Ddr3Op.ref] ?? 0;
        print('phy stuck: $cycles cycles, $refs REF, max debt ${r.maxDebt}');
        expect(_schedOf(r).zqPeriod, 128000000000 ~/ (r.t.config.tCkPs * 4));
        _report(r, cause: 1 << Ddr3SchedErr.phyupdAck.index);
        expect(refs, greaterThan(cycles ~/ 133 - 9));
      },
    );

    test(
      '${k.name}: a PHY that keeps asking for updates does not stop refresh',
      () async {
        final r = await Ddr3CoreRun.start(
          Ddr3CoreSetup(
            'phy_toggle$x',
            scheduler: k,
            config: _arty,
            outstanding: 8,
            phyupdAt: const {1200},
            phyupdToggle: true,
          ),
        );
        await r.drive([
          for (var i = 0; i < 100; i++)
            (0, _rd(r.at(0, i % 8, i % 3, i ~/ 8 % 64), len: 3)),
        ], inFlight: 8);
        final c0 = r.bench.cycle;
        final refs0 = r.opCounts()[Ddr3Op.ref] ?? 0;
        // From here the PHY holds dfi_phyupd_req for tUpdMax, drops it for one
        // cycle and asks again, for ever.
        await r.s.cycles(12000);
        final cycles = r.bench.cycle - c0;
        await r.finish();
        final refs = (r.opCounts()[Ddr3Op.ref] ?? 0) - refs0;
        print('phy toggle: $cycles cycles, $refs REF, max debt ${r.maxDebt}');
        expect(r.errors, isEmpty);
        expect(r.maxDebt, lessThanOrEqualTo(8));
        expect(refs, greaterThanOrEqualTo(cycles ~/ 133 - 9));
      },
    );

    test('${k.name}: ZQCS runs by default and on a short period', () async {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'zq$x',
          scheduler: k,
          config: _arty,
          sched: const Ddr3SchedConfig(zqPeriod: 400),
        ),
      );
      await r.drive([
        for (var i = 0; i < 300; i++)
          (0, _rd(r.at(0, i % 8, 0, i % 64), len: 3)),
      ]);
      await r.s.cycles(1500);
      final cycles = r.bench.cycle - r.initCycle;
      await r.finish();
      final zq = r.opCounts()[Ddr3Op.zqcs] ?? 0;
      print('zq: $cycles cycles, $zq ZQCS');
      _report(r);
      expect(zq, greaterThanOrEqualTo(cycles ~/ 400 - 1));
      final period = const Ddr3SchedConfig()
          .resolved(odt: false, zqPeriod: 128000000000 ~/ (3000 * 4))
          .zqPeriod;
      expect(period, 10666666);
    });

    test('${k.name}: refresh keeps up under load', () async {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup('refresh$x', scheduler: k, config: _arty, outstanding: 8),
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

    test('${k.name}: wishbone single requests', () async {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'wb_single$x',
          scheduler: k,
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

    test('${k.name}: axi4 exclusive pairs', () async {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'excl$x',
          scheduler: k,
          config: _arty,
          idWidth: 2,
          exclusive: true,
        ),
      );
      final rdOk = <int>[];
      final wrOk = <int>[];
      r.s.onRise(() {
        if (r.s.pre('up0_RDATA_VALID') == 1 &&
            r.s.pre('up0_RDATA_READY') == 1) {
          rdOk.add(r.s.pre('up0_RDATA_EXOKAY'));
        }
        if (r.s.pre('up0_WRESP_VALID') == 1 &&
            r.s.pre('up0_WRESP_READY') == 1) {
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

    test('${k.name}: an address past the size is a bus error', () async {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup('size$x', scheduler: k, config: _arty),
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
      _report(r, cause: _addrCause);
    });
  }
}
