import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'package:harbor/src/bus/port/fabric_kind.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_compact.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_front.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_scheduler.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_device_core.dart';
import 'ddr3_waist_driver.dart';

/// Queue and ODT options of the board presets.
const _sched = Ddr3SchedConfig(queueDepth: 2);

/// Writes to new bursts in a few rows of each bank, with reads of written
/// words between them, so rows conflict and the scheduler drains writes
/// late. No burst gets two writes. [pastSize] writes go past the size.
List<(int, Burst)> _traffic(Ddr3CoreRun r, int n, {int pastSize = 0}) {
  final c = r.t.dfi;
  final map = Ddr3AddressMap(
    c,
    colWidth: r.t.geo.colWidth,
    rowWidth: r.t.geo.rowWidth,
    ranks: r.t.geo.ranks,
  );
  final bb = map.burstBytes;
  final beatsPerBurst = bb ~/ r.busBytes;
  final ranks = r.t.size > r.at(1, 0, 0, 0) ? r.t.geo.ranks : 1;
  final used = <int>{};
  final written = <int>[];
  final out = <(int, Burst)>[];
  final ids = 1 << r.t.idWidth;
  while (out.length < n) {
    if (written.isNotEmpty && r.rng.nextDouble() < 0.3) {
      final a = written[r.rng.nextInt(written.length)];
      out.add((
        0,
        Burst(
          id: r.rng.nextInt(ids),
          write: false,
          addr: a,
          len: 0,
          size: r.t.waist.dataWidth ~/ 8 == 8 ? 3 : 2,
          burst: 1,
        ),
      ));
      continue;
    }
    if (pastSize > 0 && out.length % (n ~/ pastSize) == 1) {
      out.add((
        0,
        Burst(
          id: r.rng.nextInt(ids),
          write: true,
          addr: r.t.size + r.rng.nextInt(64) * bb,
          len: 0,
          size: r.busBytes == 8 ? 3 : 2,
          burst: 1,
          data: [0x77],
          strb: [(1 << r.busBytes) - 1],
        ),
      ));
      continue;
    }
    final rank = r.rng.nextInt(ranks);
    final bank = r.rng.nextInt(c.banks);
    final row = r.rng.nextInt(4);
    final col = r.rng.nextInt(16);
    final start = r.at(rank, bank, row, col);
    // One to three bursts, from a word inside the first one.
    final word = r.rng.nextInt(beatsPerBurst);
    final bursts = 1 + r.rng.nextInt(3);
    final beats = bursts * beatsPerBurst - word;
    final addr = start + word * r.busBytes;
    final keys = {
      for (var i = 0; i < beats; i++) (addr + i * r.busBytes) ~/ bb,
    };
    // An AXI4 INCR may not cross 4 KB.
    final cross = (addr & 0xfff) + beats * r.busBytes > 0x1000;
    if (keys.any(used.contains) || beats > 256 || cross) continue;
    used.addAll(keys);
    final size = r.busBytes == 8 ? 3 : 2;
    out.add((
      0,
      Burst(
        id: r.rng.nextInt(ids),
        write: true,
        addr: addr,
        len: beats - 1,
        size: size,
        burst: 1,
        data: [for (var i = 0; i < beats; i++) r.rng.nextInt(1 << 30) + 1],
        strb: List.filled(beats, (1 << r.busBytes) - 1),
      ),
    ));
    written.add(addr);
  }
  return out;
}

/// The WR commands of a DFI bench run as burst numbers, with the cycle each
/// one has all its data on the DFI.
Map<int, int> _dataOut(Ddr3CoreRun r, Ddr3AddressMap map) {
  final bench = r.dfiBench;
  final openRow = <(int, int), int>{};
  final wrs = Queue<int>();
  final dataOut = <int, int>{};
  var seen = 0;
  bench.writeTap = (_, _) {
    for (; seen < bench.commands.length; seen++) {
      final cmd = bench.commands[seen].$2;
      if (cmd.op == Ddr3Op.act) openRow[(cmd.rank, cmd.bank)] = cmd.row;
      if (cmd.isWrite) {
        final row = openRow[(cmd.rank, cmd.bank)]!;
        wrs.add(
          map.encode(cmd.rank, cmd.bank, row, cmd.col >> 3) ~/ map.burstBytes,
        );
      }
    }
    dataOut[wrs.removeFirst()] = bench.cycle;
  };
  return dataOut;
}

Ddr3AddressMap _map(Ddr3CoreSetup t) => Ddr3AddressMap(
  t.dfi,
  colWidth: t.geo.colWidth,
  rowWidth: t.geo.rowWidth,
  ranks: t.geo.ranks,
);

/// Runs [t] and checks that each WRESP on `up0` comes in the cycle that the
/// last DFI write data of its write is out, or later, and that WRESPs come
/// in the order the writes were taken, across IDs.
Future<void> _check(
  Ddr3CoreSetup t, {
  int n = 80,
  double stall = 0,
  int pastSize = 0,
}) async {
  final r = await Ddr3CoreRun.start(t, stall: stall);
  final bench = r.dfiBench;
  final map = _map(t);
  final dataOut = _dataOut(r, map);

  final p = 'up0';
  final taken = Queue<(Burst, int)>();
  var takenN = 0;
  final slack = <int>[];
  final latency = <int>[];
  var errResp = 0;
  r.s.onRise(() {
    final s = r.s;
    if (s.pre('${p}_REQ_VALID') == 1 &&
        s.pre('${p}_REQ_READY') == 1 &&
        s.pre('${p}_REQ_WRITE') == 1) {
      taken.add((r.req[0].writes[takenN++], bench.cycle));
    }
    if (s.pre('${p}_WRESP_VALID') != 1 || s.pre('${p}_WRESP_READY') != 1) {
      return;
    }
    final id = s.pre('${p}_WRESP_ID');
    final (b, at0) = taken.removeFirst();
    if (b.id != id) {
      r.errors.add('WRESP id $id out of order, want ${b.id}');
      return;
    }
    latency.add(bench.cycle - at0);
    if (b.addr >= t.size) {
      errResp++;
      return;
    }
    var last = -1;
    for (var i = 0; i <= b.len; i++) {
      final k = (b.addr + i * r.busBytes) ~/ map.burstBytes;
      final at = dataOut[k];
      if (at == null) {
        r.errors.add(
          'WRESP at cycle ${bench.cycle} for the write at '
          '0x${b.addr.toRadixString(16)} before burst $k is on the DFI',
        );
        return;
      }
      if (at > last) last = at;
    }
    slack.add(bench.cycle - last);
  });

  await r.drive(_traffic(r, n, pastSize: pastSize), limit: 60000);
  await r.finish();
  final mean = latency.isEmpty
      ? 0
      : latency.reduce((a, b) => a + b) / latency.length;
  print(
    '${t.name}: ${latency.length} WRESP ($errResp past the size), request '
    'to WRESP mean ${mean.toStringAsFixed(1)} cycles, WRESP after the DFI '
    'data ${slack.isEmpty ? '-' : '${slack.reduce(min)} to '
              '${slack.reduce(max)}'} cycles',
  );
  expect(r.errors, isEmpty);
  expect(latency, hasLength(r.req[0].writes.length));
  expect(errResp, pastSize);
  expect(slack.every((e) => e >= 0), isTrue);
}

/// Single writes on waist 0 while waist 1 reads all the time. Returns the
/// request to WRESP cycles of each write, and the reads per 1000 cycles
/// with no writes and while the writes run.
Future<(List<int>, double, double)> _loneWrites(
  Ddr3CoreSetup t, {
  int writes = 6,
}) async {
  // The age cap of HarborDdr3.
  final r = await Ddr3CoreRun.start(t, stall: 0, idle: 0, ageCap: 1023);
  int? reqAt;
  final latency = <int>[];
  var reads = 0;
  r.s.onRise(() {
    final s = r.s;
    if (s.pre('up0_REQ_VALID') == 1 && s.pre('up0_REQ_READY') == 1) {
      reqAt = r.bench.cycle;
    }
    if (s.pre('up0_WRESP_VALID') == 1 && s.pre('up0_WRESP_READY') == 1) {
      latency.add(r.bench.cycle - reqAt!);
    }
    if (s.pre('up1_RDATA_VALID') == 1 &&
        s.pre('up1_RDATA_READY') == 1 &&
        s.pre('up1_RDATA_LAST') == 1) {
      reads++;
    }
  });
  final size = r.busBytes == 8 ? 3 : 2;
  final beats = r.t.dfi.dataWidth ~/ r.busBytes;
  // Full burst reads over two rows of every bank. There are more than the
  // run takes, so reads never stop.
  final rdItems = [
    for (var i = 0; i < 20000; i++)
      (
        1,
        Burst(
          id: 0,
          write: false,
          addr: r.at(0, i % 8, 10 + (i ~/ 8) % 2, (i ~/ 16) % 32),
          len: beats - 1,
          size: size,
          burst: 1,
        ),
      ),
  ];
  unawaited(r.drive(rdItems, limit: 1 << 30));
  await r.s.cycles(500);
  var rd0 = reads;
  var c0 = r.bench.cycle;
  await r.s.cycles(2000);
  final idleRate = 1000 * (reads - rd0) / (r.bench.cycle - c0);
  rd0 = reads;
  c0 = r.bench.cycle;
  for (var k = 0; k < writes; k++) {
    await r.drive([
      (
        0,
        Burst(
          id: 0,
          write: true,
          addr: r.at(0, k % 8, 40, k),
          len: 0,
          size: size,
          burst: 1,
          data: [0x1234 + k],
          strb: [(1 << r.busBytes) - 1],
        ),
      ),
    ], limit: 5000);
    await r.s.cycles(200);
  }
  final wrRate = 1000 * (reads - rd0) / (r.bench.cycle - c0);
  await r.s.stop();
  print(
    '${t.name}: lone write request to WRESP $latency cycles, reads per '
    '1000 cycles ${idleRate.toStringAsFixed(1)} with no writes, '
    '${wrRate.toStringAsFixed(1)} with the writes',
  );
  expect(r.errors, isEmpty);
  return (latency, idleRate, wrRate);
}

/// Reads on waists 1 and 2 as fast as the ports take them, while waist 0
/// mixes short writes and reads. Returns read bytes per cycle on waists 1
/// and 2 and the mean request to WRESP cycles of the waist 0 writes.
Future<(double, double)> _mixed(Ddr3CoreSetup t, {int n = 300}) async {
  final r = await Ddr3CoreRun.start(t, stall: 0, idle: 0, ageCap: 1023);
  int? reqAt;
  final latency = <int>[];
  var bytes = 0;
  var counting = false;
  r.s.onRise(() {
    final s = r.s;
    if (s.pre('up0_REQ_VALID') == 1 &&
        s.pre('up0_REQ_READY') == 1 &&
        s.pre('up0_REQ_WRITE') == 1) {
      reqAt = r.bench.cycle;
    }
    if (s.pre('up0_WRESP_VALID') == 1 && s.pre('up0_WRESP_READY') == 1) {
      latency.add(r.bench.cycle - reqAt!);
    }
    if (!counting) return;
    for (final k in [1, 2]) {
      if (s.pre('up${k}_RDATA_VALID') == 1 &&
          s.pre('up${k}_RDATA_READY') == 1) {
        bytes += r.busBytes;
      }
    }
  });
  final size = r.busBytes == 8 ? 3 : 2;
  final beats = r.t.dfi.dataWidth ~/ r.busBytes;
  for (final k in [1, 2]) {
    unawaited(
      r.drive(
        [
          for (var i = 0; i < 20000; i++)
            (
              k,
              Burst(
                id: 0,
                write: false,
                addr: r.at(0, i % 8, 10 + k, (i ~/ 8) % 64),
                len: beats - 1,
                size: size,
                burst: 1,
              ),
            ),
        ],
        inFlight: 16,
        limit: 1 << 30,
      ),
    );
  }
  await r.s.cycles(300);
  counting = true;
  final c0 = r.bench.cycle;
  // Waist 0: one write in three, each one or two beats, the others reads
  // of one beat, so writes come one at a time between reads.
  final items = <(int, Burst)>[];
  for (var i = 0; i < n; i++) {
    final a = r.at(0, r.rng.nextInt(8), 40 + r.rng.nextInt(2), i % 64);
    if (i % 3 == 0) {
      final len = r.rng.nextInt(2);
      items.add((
        0,
        Burst(
          id: 0,
          write: true,
          addr: a,
          len: len,
          size: size,
          burst: 1,
          data: [for (var j = 0; j <= len; j++) i + j],
          strb: List.filled(len + 1, (1 << r.busBytes) - 1),
        ),
      ));
    } else {
      items.add((
        0,
        Burst(id: 0, write: false, addr: a, len: 0, size: size, burst: 1),
      ));
    }
  }
  await r.drive(items, limit: 200000);
  final cycles = r.bench.cycle - c0;
  await r.s.stop();
  final rate = bytes / cycles;
  final mean = latency.reduce((a, b) => a + b) / latency.length;
  print(
    '${t.name}: waist 1 and 2 reads ${rate.toStringAsFixed(2)} B/cycle '
    'over $cycles cycles, ${latency.length} waist 0 writes, request to '
    'WRESP mean ${mean.toStringAsFixed(1)} cycles',
  );
  expect(r.errors, isEmpty);
  return (rate, mean);
}

void main() {
  tearDown(() async => endAndReset());

  const kc705 = HarborDdrConfig.kc705();
  const arty = HarborDdrConfig.artyS7();

  group('WRESP waits for the DFI write data', () {
    test(
      'KC705 preset: full scheduler, raw waist, B stalls, past size',
      () async {
        await _check(
          const Ddr3CoreSetup(
            'wresp_kc705',
            config: kc705,
            rawWaist: true,
            waistBits: 64,
            idWidth: 2,
            outstanding: 8,
            mirror: true,
            rttNom: Ddr3Rtt.rzq4,
            rttWr: Ddr3RttWr.rzq2,
            sched: _sched,
          ),
          stall: 0.5,
          pastSize: 4,
        );
      },
    );

    test('KC705 preset: AXI4 port, 4 IDs, B stalls', () async {
      await _check(
        const Ddr3CoreSetup(
          'wresp_kc705_axi',
          config: kc705,
          waistBits: 64,
          idWidth: 2,
          outstanding: 8,
          mirror: true,
          rttNom: Ddr3Rtt.rzq4,
          rttWr: Ddr3RttWr.rzq2,
          sched: _sched,
        ),
        stall: 0.3,
        pastSize: 2,
      );
    });

    test('KC705 preset over Wishbone', () async {
      await _check(
        const Ddr3CoreSetup(
          'wresp_kc705_wb',
          config: kc705,
          kind: HarborFabricKind.wishbone,
          waistBits: 64,
          mirror: true,
          rttNom: Ddr3Rtt.rzq4,
          rttWr: Ddr3RttWr.rzq2,
          sched: _sched,
        ),
        n: 40,
      );
    });

    test('Arty S7 preset: compact scheduler, raw waist', () async {
      await _check(
        const Ddr3CoreSetup(
          'wresp_arty_cmp',
          config: arty,
          rawWaist: true,
          idWidth: 2,
          outstanding: 8,
          rttNom: Ddr3Rtt.rzq4,
          sched: _sched,
          scheduler: HarborDdr3Scheduler.compact,
        ),
        stall: 0.3,
        pastSize: 2,
      );
    });

    test('Arty S7 with the full scheduler', () async {
      await _check(
        const Ddr3CoreSetup(
          'wresp_arty_full',
          config: arty,
          rawWaist: true,
          idWidth: 2,
          outstanding: 8,
          rttNom: Ddr3Rtt.rzq4,
          sched: _sched,
        ),
      );
    });

    test('Arty S7 compact over Wishbone', () async {
      await _check(
        const Ddr3CoreSetup(
          'wresp_arty_cmp_wb',
          config: arty,
          kind: HarborFabricKind.wishbone,
          rttNom: Ddr3Rtt.rzq4,
          sched: _sched,
          scheduler: HarborDdr3Scheduler.compact,
        ),
        n: 40,
      );
    });
  });

  // A write that waits alone under reads must not wait for the age cap. A
  // drain costs at most a read to write turnaround, an ACT and the write,
  // which is well under 100 cycles at 83 MHz.
  test(
    'KC705 preset: a lone write under a read stream gets WRESP soon',
    () async {
      final (lat, _, _) = await _loneWrites(
        const Ddr3CoreSetup(
          'wresp_kc705_lone',
          config: kc705,
          waistBits: 64,
          readChannels: 2,
          outstanding: 8,
          rttNom: Ddr3Rtt.rzq4,
          rttWr: Ddr3RttWr.rzq2,
          tRefiPs: 7800000,
          sched: _sched,
        ),
      );
      expect(lat, hasLength(6));
      expect(lat.every((e) => e < 100), isTrue, reason: '$lat');
    },
  );

  test('KC705 preset: saturated reads with short writes', () async {
    await _mixed(
      const Ddr3CoreSetup(
        'wresp_kc705_mixed',
        config: kc705,
        waistBits: 64,
        readChannels: 3,
        outstanding: 16,
        front: Ddr3FrontConfig(robDepth: 16),
        rttNom: Ddr3Rtt.rzq4,
        rttWr: Ddr3RttWr.rzq2,
        tRefiPs: 7800000,
        sched: _sched,
      ),
    );
  });

  // A waist that waits for a write slot holds off wr_flush, so fewer slots
  // than the drain mark could leave writes for the age cap.
  test('fewer write slots than drainHigh is refused', () {
    const t = Ddr3CoreSetup(
      'wresp_slots',
      config: arty,
      front: Ddr3FrontConfig(writeSlots: 2),
      sched: Ddr3SchedConfig(drainHigh: 3),
    );
    expect(() => Ddr3CoreTop(t, Ddr3Dfi(t.dfi)), throwsArgumentError);
  });
}
