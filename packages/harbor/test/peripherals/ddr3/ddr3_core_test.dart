import 'package:harbor/src/bus/port/fabric_kind.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_compact.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_scheduler.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_device_core.dart';
import 'ddr3_waist_driver.dart';

const arty = HarborDdrConfig.artyS7();

/// Arty S7 parts on two ranks, mirrored on rank 1.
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

/// Random bursts in [span] bytes at the start of a few rows of each rank,
/// so reads often see earlier writes and rows conflict. Waists above 0
/// only read.
List<(int, Burst)> randomTraffic(
  Ddr3CoreRun r,
  int n, {
  double errors = 0.05,
  int span = 0x400,
  double writes = 0.5,
}) {
  final gen = BurstGen(
    r.rng,
    busBytes: r.busBytes,
    idWidth: r.t.idWidth,
    span: span,
    errBase: r.t.size,
    errors: errors,
  );
  final ranks = r.t.size > r.at(1, 0, 0, 0) ? r.t.config.ranks : 1;
  final bases = [
    for (var rank = 0; rank < ranks; rank++)
      for (final row in [0, 1, 7, 300]) r.at(rank, 0, row, 0),
  ];
  return [
    for (var i = 0; i < n; i++)
      () {
        final k = r.rng.nextInt(r.t.readChannels);
        final w = k == 0 && r.rng.nextDouble() < writes;
        return (
          k,
          shiftBurst(
            gen.next(write: w),
            r.t.size,
            bases[r.rng.nextInt(bases.length)],
          ),
        );
      }(),
  ];
}

Burst shiftBurst(Burst b, int size, int base) => b.addr >= size
    ? b
    : Burst(
        id: b.id,
        write: b.write,
        addr: b.addr + base,
        len: b.len,
        size: b.size,
        burst: b.burst,
        data: b.data,
        strb: b.strb,
      );

Future<void> traffic(Ddr3CoreSetup t, {int n = 160, int seed = 1}) async {
  final r = await Ddr3CoreRun.start(t, seed: seed);
  await r.drive(randomTraffic(r, n));
  await r.finish();
  final ops = r.opCounts();
  print(
    '${t.name}: ops $ops max debt ${r.maxDebt} beats ${r.checkedBeats} '
    'live ${r.liveBeats} cycles ${r.bench.cycle - r.initCycle} '
    'err ${r.out('sched_err_cause')}',
  );
  expect(r.errors, isEmpty);
  expect(r.liveBeats, greaterThan(10));
  expect(r.maxDebt, lessThanOrEqualTo(8));
  expect(ops[Ddr3Op.ref] ?? 0, greaterThan(0));
  // Only the address past size cause, from the error bursts.
  expect(r.out('sched_err_cause'), 1 << Ddr3SchedErr.values.length);
}

void main() {
  tearDown(() async => endAndReset());

  for (final k in HarborDdr3Scheduler.values) {
    final x = k == HarborDdr3Scheduler.full ? '' : '_cmp';
    group('${k.name}: random traffic against a reference memory', () {
      test('wishbone, 1:4, one rank', () async {
        await traffic(
          Ddr3CoreSetup(
            'wb_x4_r1$x',
            config: arty,
            kind: HarborFabricKind.wishbone,
            scheduler: k,
          ),
        );
      });

      test('wishbone, 1:8, two ranks, mirror, Rtt_Nom', () async {
        await traffic(
          Ddr3CoreSetup(
            'wb_x8_r2$x',
            config: arty2,
            kind: HarborFabricKind.wishbone,
            ratio: 8,
            mirror: true,
            rttNom: Ddr3Rtt.rzq4,
            scheduler: k,
          ),
        );
      });

      test('axi4, 4 ids, 2 read channels, 1:4, one rank, updates', () async {
        await traffic(
          Ddr3CoreSetup(
            'axi_x4_r1$x',
            config: arty,
            idWidth: 2,
            readChannels: 2,
            phyupdAt: const {900, 2500},
            sched: const Ddr3SchedConfig(ctrlupdPeriod: 700),
            scheduler: k,
          ),
        );
      });

      test('axi4, 4 ids, 2 read channels, 1:8, two ranks, Rtt_WR', () async {
        await traffic(
          Ddr3CoreSetup(
            'axi_x8_r2$x',
            config: arty2,
            idWidth: 2,
            readChannels: 2,
            ratio: 8,
            mirror: true,
            rttWr: Ddr3RttWr.rzq2,
            sched: const Ddr3SchedConfig(zqPeriod: 500),
            scheduler: k,
          ),
        );
      });
    });
  }
}
