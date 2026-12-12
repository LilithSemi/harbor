import 'package:harbor/src/peripherals/ddr3/ddr3_compact.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_front.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_read_check.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_scheduler.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:rohd/rohd.dart' show Module;
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_device_core.dart';
import 'ddr3_waist_driver.dart';

const _arty = HarborDdrConfig.artyS7();

Burst _rd(int addr, {int id = 0, int len = 0, int size = 2}) =>
    Burst(id: id, write: false, addr: addr, len: len, size: size, burst: 1);

Burst _wr(int addr, List<int> data, {int id = 0, int size = 2, int? strb}) =>
    Burst(
      id: id,
      write: true,
      addr: addr,
      len: data.length - 1,
      size: size,
      burst: 1,
      data: data,
      strb: List.filled(data.length, strb ?? (1 << (1 << size)) - 1),
    );

void main() {
  tearDown(() async => endAndReset());

  for (final k in HarborDdr3Scheduler.values) {
    final x = k == HarborDdr3Scheduler.full ? '' : '_cmp';

    test(
      '${k.name}: a read after WRESP never sees old data from any waist',
      () async {
        final r = await Ddr3CoreRun.start(
          Ddr3CoreSetup(
            'xwaist$x',
            scheduler: k,
            config: _arty,
            readChannels: 3,
            outstanding: 8,
            sched: const Ddr3SchedConfig(queueDepth: 1, drainHigh: 1),
          ),
          idle: 0,
          stall: 0,
        );
        // The four words of one burst in bank 0, row 0. Waist 0 writes them
        // now and then, waist 1 reads them all the time, and waist 2 keeps bank
        // 0 full with other columns, so the stage backs up and a waist 1 read
        // can reach the bank before an older waist 0 write.
        final words = [for (var w = 0; w < 4; w++) r.at(0, 0, 0, 0) + 4 * w];
        // Per word: (value, sent cycle, WRESP cycle or null), in write order.
        final hist = {
          for (final a in words) a: <(int, int, int?)>[(0, -1, -1)],
        };
        final wrAddr = <int>[];
        final rdSent = <(int, int)>[];
        var wrDone = 0;
        final rng = r.rng;
        const writes = 120;
        var nextWrite = 0;
        var reads = 0;
        var filler = 0;
        for (var n = 0; wrDone < writes && n < 40000; n++) {
          await r.s.cycles(1);
          final now = r.bench.cycle;
          final w0 = r.req[0];
          while (wrDone < w0.writeResp.length) {
            final a = wrAddr[wrDone];
            final h = hist[a]!;
            final i = h.indexWhere((e) => e.$3 == null);
            h[i] = (h[i].$1, h[i].$2, now);
            wrDone++;
          }
          if (w0.writes.length < writes &&
              w0.writes.length == wrDone &&
              now >= nextWrite) {
            nextWrite = now + 20 + rng.nextInt(20);
            final a = words[rng.nextInt(words.length)];
            final v = rng.nextInt(1 << 32);
            hist[a]!.add((v, now, null));
            wrAddr.add(a);
            w0.send(_wr(a, [v]));
          }
          final w1 = r.req[1];
          if (reads - w1.readResp.where((x) => x.isNotEmpty).length < 6) {
            final a = words[rng.nextInt(words.length)];
            rdSent.add((a, now));
            w1.send(_rd(a));
            reads++;
          }
          final w2 = r.req[2];
          if (filler - w2.readResp.where((x) => x.isNotEmpty).length < 6) {
            w2.send(_rd(r.at(0, 0, 0, 2 + rng.nextInt(60)), len: 3));
            filler++;
          }
        }
        await r.s.cycles(400);
        await r.finish();
        var strict = 0;
        var bad = 0;
        for (var i = 0; i < rdSent.length; i++) {
          final resp = r.req[1].readResp[i];
          if (resp.isEmpty) continue;
          final (a, t) = rdSent[i];
          final h = hist[a]!;
          // The newest write with its WRESP before the read was sent, and every
          // write after it.
          var j0 = 0;
          for (var j = 0; j < h.length; j++) {
            final rt = h[j].$3;
            if (rt != null && rt <= t) j0 = j;
          }
          final allowed = {for (var j = j0; j < h.length; j++) h[j].$1};
          if (j0 > 0) strict++;
          if (!allowed.contains(resp.single.$2)) {
            bad++;
            if (bad < 4) {
              r.errors.add(
                'read $i of 0x${a.toRadixString(16)} at $t got '
                '${resp.single.$2.toRadixString(16)}, allowed $allowed',
              );
            }
          }
        }
        final rds = r.opCounts()[Ddr3Op.rd] ?? 0;
        print(
          'cross waist: ${rdSent.length} reads, $strict with a WRESP before, '
          '$bad stale, $rds RD',
        );
        expect(r.errors, isEmpty);
        expect(strict, greaterThan(50));
      },
    );

    test(
      '${k.name}: the fitted KC705 module maps 0x10000 apart from 0x0',
      () async {
        final r = await Ddr3CoreRun.start(
          Ddr3CoreSetup(
            'kc705_fitted$x',
            scheduler: k,
            config: HarborDdrConfig.kc705(),
            waistBits: 64,
            geometry: const Ddr3Geometry(
              colWidth: 10,
              rowWidth: 14,
              ranks: 1,
              sizeMb: 1024,
            ),
            device: const Ddr3DeviceGeometry(
              rowWidth: 14,
              colWidth: 10,
              dataWidth: 64,
            ),
          ),
        );
        await r.drive([
          (0, _wr(0x0, [0x1111], size: 3)),
          (0, _wr(0x10000, [0x2222], size: 3)),
          (0, _wr(0x3fffffc0, [0x3333], size: 3)),
          (0, _rd(0x0, size: 3)),
          (0, _rd(0x10000, size: 3)),
          (0, _rd(0x3fffffc0, size: 3)),
          (0, _rd(0x40000000, size: 3)),
        ]);
        await r.finish();
        expect(r.errors, isEmpty);
        final got = [for (final x in r.req[0].readResp) x.single];
        expect([for (final g in got.take(3)) g.$2], [0x1111, 0x2222, 0x3333]);
        expect(got.last.$3, 1);
        final m = Ddr3AddressMap(r.t.dfi, colWidth: 10, rowWidth: 14, ranks: 1);
        expect(m.decode(0x10000), (0, 0, 1, 0));
      },
    );

    test(
      '${k.name}: the 16 GB two-rank KC705 geometry reaches both ranks',
      () async {
        final r = await Ddr3CoreRun.start(
          Ddr3CoreSetup(
            'kc705_2r$x',
            scheduler: k,
            config: HarborDdrConfig.kc705(),
            waistBits: 64,
            sizeBytes: 1 << 34,
            mirror: true,
          ),
        );
        final a0 = r.at(0, 2, 77, 5);
        final a1 = r.at(1, 2, 77, 5);
        expect(a1 - a0, 1 << 33);
        await r.drive([
          (0, _wr(a0, [0xaaaa], size: 3)),
          (0, _wr(a1, [0x5555], size: 3)),
          (0, _rd(a0, size: 3)),
          (0, _rd(a1, size: 3)),
        ]);
        await r.finish();
        expect(r.errors, isEmpty);
        expect(
          [for (final b in r.req[0].readResp) b.single.$2],
          [0xaaaa, 0x5555],
        );
        for (final rank in [0, 1]) {
          expect(
            r.bench.commands.where(
              (e) => e.$2.isWrite && e.$2.rank == rank && e.$2.row == 0,
            ),
            isNotEmpty,
          );
          expect(
            r.device.peek(2, 77, 5 << 3, rank: rank),
            rank == 0 ? 0xaaaa : 0x5555,
          );
        }
      },
    );

    test('${k.name}: a refused start shows on geo_ok and load_err', () async {
      // Row width 13 holds 128 MB, half of the 256 MB size.
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'geo_refuse$x',
          scheduler: k,
          config: _arty,
          geoLoad: [(Ddr3GeomField.rowWidth.loadIndex, 13)],
        ),
        waitInit: false,
      );
      await r.s.cycles(2000);
      expect(r.high('geo_ok'), isFalse);
      expect(r.high('load_err'), isTrue);
      expect(r.high('init_done'), isFalse);
      expect(r.bench.commands, isEmpty);
    });

    test(
      '${k.name}: a fitting load starts with geo_ok high and no load_err',
      () async {
        final r = await Ddr3CoreRun.start(
          Ddr3CoreSetup(
            'geo_fit$x',
            scheduler: k,
            config: _arty,
            geoLoad: [(Ddr3GeomField.sizeMb.loadIndex, 128)],
          ),
        );
        await r.drive([
          (0, _wr(0x40, [5, 6, 7, 8])),
          (0, _rd(0x40, len: 3)),
        ]);
        await r.finish();
        expect(r.high('geo_ok'), isTrue);
        expect(r.high('load_err'), isFalse);
      },
    );

    test('${k.name}: a write on a read-only waist gets WRESP_ERR', () async {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'ro_write$x',
          scheduler: k,
          config: _arty,
          readChannels: 2,
        ),
      );
      r.req[1].send(_wr(0x80, [1, 2, 3, 4]));
      for (var n = 0; n < 200 && r.req[1].writeResp.isEmpty; n++) {
        await r.s.cycles(1);
      }
      await r.drive([(0, _rd(0x80, len: 3))]);
      await r.finish();
      expect(r.req[1].writeResp, [(0, 1)]);
      expect([for (final b in r.req[0].readResp.single) b.$2], [0, 0, 0, 0]);
    });

    test(
      '${k.name}: a byte store stream fills one burst per 16 stores',
      () async {
        final r = await Ddr3CoreRun.start(
          Ddr3CoreSetup('bytes$x', scheduler: k, config: _arty),
        );
        const n = 32;
        await r.drive([
          for (var i = 0; i < n; i++)
            (
              0,
              Burst(
                id: 0,
                write: true,
                addr: 0x400 + 16 * i,
                len: 15,
                size: 0,
                burst: 1,
                data: [
                  for (var b = 0; b < 16; b++) (i * 16 + b) << (8 * (b % 4)),
                ],
                strb: [for (var b = 0; b < 16; b++) 1 << (b % 4)],
              ),
            ),
          for (var i = 0; i < n; i++) (0, _rd(0x400 + 16 * i, len: 3)),
        ]);
        await r.finish();
        final wr = r.opCounts()[Ddr3Op.wr] ?? 0;
        print(
          'byte stores: ${16 * n} stores, $wr bursts, ${wr / (16 * n)} per store',
        );
        expect(r.errors, isEmpty);
        expect(wr, n);
      },
    );
  }

  test('write bursts group by FIXED, WRAP and INCR rules', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup('groups', config: _arty),
    );
    // A write of [len] + 1 beats. Each beat holds a value from [seed] in the
    // byte lanes of its address, and its strobes cover the bytes from the
    // address to the end of its size.
    int strobe(int a, int size) {
      final lo = a % 4;
      final hi = ((a % 4) & ~((1 << size) - 1)) + (1 << size);
      return ((1 << hi) - 1) & ~((1 << lo) - 1);
    }

    Burst wr(int addr, int len, int size, int burst, int seed) {
      final addrs = beatAddrs(addr, len, size, burst);
      return Burst(
        id: 0,
        write: true,
        addr: addr,
        len: len,
        size: size,
        burst: burst,
        data: [
          for (final (i, a) in addrs.indexed)
            ((seed + i + 1) & ((1 << (8 << size)) - 1)) << (8 * (a % 4)),
        ],
        strb: [for (final a in addrs) strobe(a, size)],
      );
    }

    // The DRAM write bursts each makes: INCR in one burst, FIXED a burst for
    // each beat, WRAP inside a burst, WRAP over bursts, and a byte WRAP window
    // of four bytes. Then an INCR that starts inside a word, and a byte INCR
    // of 32 beats over two bursts. In all 1 + 4 + 1 + 3 + 1 + 1 + 1 + 2.
    final cases = [
      (wr(0x400, 3, 2, 1, 10), 1),
      (wr(0x440, 3, 2, 0, 20), 4),
      (wr(0x488, 3, 2, 2, 30), 1),
      (wr(0x518, 7, 2, 2, 40), 3),
      (wr(0x4c4, 1, 2, 2, 50), 1),
      (wr(0x4d2, 3, 0, 2, 60), 1),
      (wr(0x5a2, 3, 2, 1, 70), 1),
      (wr(0x6f0, 31, 0, 1, 80), 2),
    ];
    await r.drive([for (final (b, _) in cases) (0, b)]);
    await r.drive([
      for (final a in [
        0x400,
        0x440,
        0x488,
        0x4c0,
        0x4d0,
        0x500,
        0x510,
        0x5a0,
        0x6f0,
        0x700,
      ])
        (0, _rd(a, len: 3)),
    ]);
    await r.finish();
    expect(r.opCounts()[Ddr3Op.wr] ?? 0, 14);
    expect(r.errors, isEmpty);
  });

  test(
    'a robDepth that is not a power of two reads and writes right',
    () async {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'rob3',
          config: _arty,
          readChannels: 1,
          outstanding: 8,
          front: const Ddr3FrontConfig(robDepth: 3),
        ),
        idle: 0,
        stall: 0.3,
      );
      final items = <(int, Burst)>[];
      for (var k = 0; k < 24; k++) {
        final a = r.at(0, k % 8, 1 + k ~/ 8, 0);
        items.add((0, _wr(a, [0x100 + k, 0x200 + k], size: 2)));
      }
      for (var k = 0; k < 24; k++) {
        final a = r.at(0, (k * 3) % 8, 1 + ((k * 3) % 24) ~/ 8, 0);
        items.add((0, _rd(a, len: k % 2)));
      }
      await r.drive(items);
      await r.finish();
      expect(r.errors, isEmpty);
      expect(r.req[0].readResp.length, 24);
    },
  );

  for (final fill in Ddr3MaskedFill.values) {
    test('masked bytes carry ${fill.name} and do not reach memory', () async {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'fill_${fill.name}',
          config: _arty,
          front: Ddr3FrontConfig(writeSlots: 1, maskedFill: fill),
          sched: const Ddr3SchedConfig(drainHigh: 1),
        ),
        idle: 0,
        stall: 0,
      );
      final taps = <(List<int>, List<int>)>[];
      r.dfiBench.writeTap = (b, m) => taps.add((List.of(b), List.of(m)));
      final a = r.at(0, 0, 0, 0);
      const full = [0x11223344, 0x55667788, 0x99AABBCC, 0x01234567];
      await r.drive([(0, _wr(a, full))]);
      await r.drive([
        (0, _wr(a, [0xDEADBEEF])),
      ]);
      await r.drive([(0, _rd(a, len: 3))]);
      await r.finish();
      expect(r.errors, isEmpty);
      // The word is new, the rest of the burst is as the first write left it.
      expect(r.req[0].readResp.last.map((e) => e.$2).toList(), [
        0xDEADBEEF,
        ...full.skip(1),
      ]);
      // Two bytes of a DQ beat. The second write has beats 0 and 1 and masks
      // the other six.
      expect(taps.length, 2);
      final (beats, masks) = taps.last;
      final old = [
        for (var i = 0; i < 8; i++) (full[i ~/ 2] >> (16 * (i % 2))) & 0xFFFF,
      ];
      for (var i = 0; i < 8; i++) {
        expect(masks[i], i < 2 ? 0 : 3, reason: 'DM of beat $i');
        if (i < 2) continue;
        final want = switch (fill) {
          Ddr3MaskedFill.zero => 0,
          Ddr3MaskedFill.ones => 0xFFFF,
          Ddr3MaskedFill.raw => old[i],
        };
        expect(beats[i], want, reason: 'DQ of masked beat $i');
      }
    });
  }

  test('a masked read check with blocks and first fail passes', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup(
        'rc_masked',
        config: _arty,
        readCheck: Ddr3ReadCheckConfig(
          bytes: 256,
          passes: 2,
          maskedWrites: true,
          blocks: 4,
          firstFail: true,
        ),
      ),
      idle: 0,
      stall: 0,
    );
    await waitUntil(r.s, () => r.high('rdchk_done'), limit: 60000);
    expect(r.high('rdchk_done'), isTrue);
    expect(r.high('rdchk_bus_err'), isFalse);
    expect(r.high('rdchk_ff_valid'), isFalse);
    for (final n in ['rdchk_total', 'rdchk_block', 'rdchk_ff_xor']) {
      expect(r.s.dut.output(n).value.toBigInt(), BigInt.zero, reason: n);
    }
    await r.finish();
  });

  const evCheck = Ddr3ReadCheckConfig(bytes: 4096, passes: 1, events: true);

  for (final k in HarborDdr3Scheduler.values) {
    test('${k.name}: ZQCS events log the word being written', () async {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'zq_ev_${k.name}',
          config: _arty,
          scheduler: k,
          readCheck: evCheck,
          sched: const Ddr3SchedConfig(zqPeriod: 300),
        ),
        idle: 0,
        stall: 0,
      );
      // The writes the device had seen at each ZQCS.
      final zqAt = <int>[];
      var zqSeen = 0;
      for (var n = 0; n < 60000 && !r.high('rdchk_done'); n++) {
        await r.s.cycles(1);
        final z = r.opCounts()[Ddr3Op.zqcs] ?? 0;
        if (z > zqSeen) zqAt.add(r.opCounts()[Ddr3Op.wr] ?? 0);
        zqSeen = z;
      }
      expect(r.high('rdchk_done'), isTrue);
      int out(String n) => r.s.dut.output(n).value.toInt();
      final n = out('rdchk_ev_zq_n');
      expect(n, greaterThan(0));
      final words = r.s.dut.output('rdchk_ev_zq_word').value.toBigInt();
      final ww = r.s.dut.output('rdchk_ev_zq_word').width ~/ 8;
      final latched = [
        for (var j = 0; j < n.clamp(0, 8); j++)
          (words >> (ww * j) & ((BigInt.one << ww) - BigInt.one)).toInt(),
      ];
      // A request is one burst of 4 words here. The write in progress is
      // the burst the device has seen, or one of the next two.
      for (final w in latched) {
        expect(
          zqAt.any((a) => w ~/ 4 - a >= 0 && w ~/ 4 - a <= 2),
          isTrue,
          reason: 'word $w, writes at ZQCS $zqAt',
        );
      }
      expect(latched, orderedEquals([...latched]..sort()));
      expect(out('rdchk_ev_ref_count'), greaterThan(0));
      expect(out('rdchk_ev_pre_n'), greaterThan(0));
      expect(out('rdchk_ev_upd_n'), 0);
      await r.finish();
    });
  }

  test('zqPeriodMs 0 gives no ZQCS', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup(
        'zq_off',
        config: _arty,
        readCheck: evCheck,
        zqPeriodMs: 0,
      ),
      idle: 0,
      stall: 0,
    );
    await waitUntil(r.s, () => r.high('rdchk_done'), limit: 60000);
    expect(r.high('rdchk_done'), isTrue);
    expect(r.opCounts()[Ddr3Op.zqcs] ?? 0, 0);
    expect(r.s.dut.output('rdchk_ev_zq_n').value.toInt(), 0);
    expect(r.s.dut.output('rdchk_ev_ref_count').value.toInt(), greaterThan(0));
    await r.finish();
  });

  group('read slot reuse', () {
    // A is read and retired, so its data only lives in the hold. Later
    // misses must not take the slot of the hold while a hit can still use it.
    Future<(Ddr3CoreRun, List<int>)> prepare({int robDepth = 8}) async {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(
          'slots',
          config: _arty,
          readChannels: 1,
          outstanding: 8,
          sched: const Ddr3SchedConfig(queueDepth: 2, drainHigh: 2),
          front: Ddr3FrontConfig(robDepth: robDepth),
        ),
        idle: 0,
        stall: 0,
      );
      final addrs = [for (var k = 0; k < 9; k++) r.at(0, k % 8, 1 + k ~/ 8, 0)];
      await r.drive([
        for (var k = 0; k < addrs.length; k++)
          (0, _wr(addrs[k], [0x1000 + 0x111 * k])),
      ]);
      await r.s.cycles(200);
      // Slot 0 holds the data of addrs[0] after this read retires.
      await r.drive([(0, _rd(addrs[0]))]);
      return (r, addrs);
    }

    Future<void> release(Ddr3CoreRun r, int total) async {
      r.req[0].holdRead = false;
      await waitUntil(
        r.s,
        () =>
            r.req[0].readResp.length == total &&
            r.req[0].readResp.every((b) => b.isNotEmpty && b.last.$4 == 1),
        limit: 20000,
      );
      await r.finish();
      expect(r.errors, isEmpty);
    }

    int holdSlot(Ddr3CoreRun r) {
      int? v;
      void walk(Module m) {
        for (final sg in m.signals) {
          if (sg.name.endsWith('_hold_slot') && !sg.name.startsWith('_')) {
            v = sg.value.toInt();
          }
        }
        m.subModules.forEach(walk);
      }

      walk(r.s.dut);
      return v!;
    }

    int dramReads(Ddr3CoreRun r) => r.opCounts()[Ddr3Op.rd] ?? 0;

    test('a hit with a miss between keeps the data of the hold', () async {
      final (r, a) = await prepare();
      final w = r.req[0];
      final before = dramReads(r);
      w.holdRead = true;
      w.send(_rd(a[1]));
      w.send(_rd(a[0]));
      w.send(_rd(a[2]));
      await r.s.cycles(300);
      expect(w.readResp.skip(1).every((b) => b.isEmpty), isTrue);
      await release(r, 4);
      final got = [for (final b in w.readResp.skip(1)) b.single.$2];
      expect(got, [0x1000 + 0x111, 0x1000, 0x1000 + 0x222]);
      expect(dramReads(r) - before, 2);
    });

    test('a follower of a lead and a hit on the hold both get data', () async {
      final (r, a) = await prepare();
      final w = r.req[0];
      w.holdRead = true;
      w.send(_rd(a[3]));
      w.send(_rd(a[3]));
      w.send(_rd(a[0]));
      w.send(_rd(a[4]));
      await r.s.cycles(300);
      await release(r, 5);
      final got = [for (final b in w.readResp.skip(1)) b.single.$2];
      expect(got, [0x1000 + 0x333, 0x1000 + 0x333, 0x1000, 0x1000 + 0x444]);
    });

    test('seven misses and a hit on the hold keep every beat', () async {
      final (r, a) = await prepare();
      final w = r.req[0];
      w.holdRead = true;
      for (var k = 1; k <= 7; k++) {
        w.send(_rd(a[k]));
      }
      w.send(_rd(a[0]));
      await r.s.cycles(400);
      await release(r, 9);
      final got = [for (final b in w.readResp.skip(1)) b.single.$2];
      expect(got, [for (var k = 1; k <= 7; k++) 0x1000 + 0x111 * k, 0x1000]);
    });

    test('robN misses and the hold fill every slot', () async {
      const robN = 4;
      final (r, a) = await prepare(robDepth: robN);
      final w = r.req[0];
      // The hold must not sit in slot 0, the slot a full search falls back
      // to. Read more bursts until it moves.
      for (var k = 1; holdSlot(r) == 0 && k < 4; k++) {
        await r.drive([(0, _rd(a[k]))]);
        await r.s.cycles(5);
      }
      expect(holdSlot(r), isNot(0));
      // The misses go to one bank with a row change each, so the first data
      // returns after every miss has its slot.
      final rows = [for (var k = 0; k < robN; k++) r.at(0, 0, 10 + k, 0)];
      await r.drive([
        for (var k = 0; k < robN; k++) (0, _wr(rows[k], [0x2000 + 0x111 * k])),
      ]);
      await r.s.cycles(200);
      final before = w.readResp.length;
      w.holdRead = true;
      for (final x in rows) {
        w.send(_rd(x));
      }
      await r.s.cycles(600);
      await release(r, before + robN);
      final got = [for (final b in w.readResp.skip(before)) b.single.$2];
      expect(got, [for (var k = 0; k < robN; k++) 0x2000 + 0x111 * k]);
    });
  });
}
