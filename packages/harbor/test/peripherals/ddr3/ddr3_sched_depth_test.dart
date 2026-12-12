import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_front.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_scheduler.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_device_core.dart';
import 'ddr3_waist_driver.dart';

const _arty = HarborDdrConfig.artyS7();

Burst _rd(int addr, {int id = 0}) =>
    Burst(id: id, write: false, addr: addr, len: 7, size: 3, burst: 1);

Burst _wr(int addr, int seed) => Burst(
  id: 0,
  write: true,
  addr: addr,
  len: 7,
  size: 3,
  burst: 1,
  data: [for (var i = 0; i < 8; i++) seed + i],
  strb: List.filled(8, 0xff),
);

/// Cycles and ACT count of the read phase when [pattern] gives the reads.
Future<(int, int)> _run(
  int depth,
  int channels,
  List<(int, Burst)> Function(Ddr3CoreRun) pattern,
) async {
  final r = await Ddr3CoreRun.start(
    Ddr3CoreSetup(
      'depth',
      config: _arty,
      waistBits: 64,
      idWidth: 2,
      outstanding: 8,
      readChannels: channels,
      tRefiPs: 7800000,
      sched: Ddr3SchedConfig(queueDepth: depth),
      front: const Ddr3FrontConfig(robDepth: 8),
    ),
    idle: 0,
    stall: 0,
  );
  final reads = pattern(r);
  await r.drive([
    for (final (_, b) in reads) (0, _wr(b.addr, b.addr)),
  ]);
  await r.s.cycles(100);
  final act0 = r.opCounts()[Ddr3Op.act] ?? 0;
  final c0 = r.bench.cycle;
  await r.drive(reads, inFlight: 8);
  final c1 = r.bench.cycle;
  final acts = (r.opCounts()[Ddr3Op.act] ?? 0) - act0;
  await r.finish();
  expect(r.errors, isEmpty);
  return (c1 - c0, acts);
}

void main() {
  tearDown(() async => endAndReset());

  for (final depth in [1, 2, 4]) {
    test('A B A B reads of two rows of one bank, queue depth $depth', () async {
      final (cycles, acts) = await _run(depth, 1, (r) {
        final a = [for (var k = 0; k < 8; k++) r.at(0, 3, 10, k)];
        final b = [for (var k = 0; k < 8; k++) r.at(0, 3, 20, k)];
        return [
          for (var k = 0; k < 8; k++) ...[(0, _rd(a[k])), (0, _rd(b[k]))],
        ];
      });
      print('ABAB depth $depth: $cycles cycles, $acts ACT');
      expect(acts, greaterThan(0));
    });

    test('two read channels on two rows of one bank, depth $depth', () async {
      final (cycles, acts) = await _run(depth, 2, (r) {
        return [
          for (var k = 0; k < 16; k++) ...[
            (0, _rd(r.at(0, 3, 10, k), id: 0)),
            (1, _rd(r.at(0, 3, 20, k), id: 1)),
          ],
        ];
      });
      print('two channels depth $depth: $cycles cycles, $acts ACT');
      expect(acts, greaterThan(0));
    });
  }
}
