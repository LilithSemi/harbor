import 'dart:collection';

import 'package:harbor/src/bus/port/fabric_kind.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_compact.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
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
/// late. No burst gets two writes.
List<(int, Burst)> _traffic(Ddr3CoreRun r, int n) {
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
    if (keys.any(used.contains) || beats > 256) continue;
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

/// Runs [t] and checks that each WRESP on `up0` comes in the cycle that the
/// last DFI write data of its write is out, or later.
Future<void> _check(Ddr3CoreSetup t, {int n = 80}) async {
  final r = await Ddr3CoreRun.start(t, stall: 0);
  final bench = r.dfiBench;
  final map = Ddr3AddressMap(
    t.dfi,
    colWidth: t.geo.colWidth,
    rowWidth: t.geo.rowWidth,
    ranks: t.geo.ranks,
  );
  int key(int rank, int bank, int row, int col) =>
      map.encode(rank, bank, row, col) ~/ map.burstBytes;

  // WR commands in order, as burst keys, and the cycle each one has all its
  // data on the DFI.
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
        wrs.add(key(cmd.rank, cmd.bank, row, cmd.col >> 3));
      }
    }
    dataOut[wrs.removeFirst()] = bench.cycle;
  };

  final p = 'up0';
  final reqAt = <int, Queue<int>>{};
  final writesOf = <int, Queue<Burst>>{};
  var sent = 0;
  final slack = <int>[];
  final latency = <int>[];
  r.s.onRise(() {
    final s = r.s;
    final w = r.req[0].writes;
    for (; sent < w.length; sent++) {
      writesOf.putIfAbsent(w[sent].id, Queue.new).add(w[sent]);
    }
    if (s.pre('${p}_REQ_VALID') == 1 &&
        s.pre('${p}_REQ_READY') == 1 &&
        s.pre('${p}_REQ_WRITE') == 1) {
      reqAt.putIfAbsent(s.pre('${p}_REQ_ID'), Queue.new).add(bench.cycle);
    }
    if (s.pre('${p}_WRESP_VALID') != 1 || s.pre('${p}_WRESP_READY') != 1) {
      return;
    }
    final id = s.pre('${p}_WRESP_ID');
    final b = writesOf[id]!.removeFirst();
    latency.add(bench.cycle - reqAt[id]!.removeFirst());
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

  await r.drive(_traffic(r, n), limit: 60000);
  await r.finish();
  final mean = latency.isEmpty
      ? 0
      : latency.reduce((a, b) => a + b) / latency.length;
  print(
    '${t.name}: ${latency.length} WRESP, request to WRESP mean '
    '${mean.toStringAsFixed(1)} cycles, WRESP after the DFI data '
    '${slack.isEmpty ? '-' : '${slack.reduce((a, b) => a < b ? a : b)} to '
              '${slack.reduce((a, b) => a > b ? a : b)}'} cycles',
  );
  expect(r.errors, isEmpty);
  expect(latency, hasLength(r.req[0].writes.length));
  expect(slack.every((e) => e >= 0), isTrue);
}

void main() {
  tearDown(() async => endAndReset());

  const kc705 = HarborDdrConfig.kc705();
  const arty = HarborDdrConfig.artyS7();

  group('WRESP waits for the DFI write data', () {
    test('KC705 preset: full scheduler, AXI4 waist', () async {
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

    test('Arty S7 preset: compact scheduler, AXI4 waist', () async {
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
}
