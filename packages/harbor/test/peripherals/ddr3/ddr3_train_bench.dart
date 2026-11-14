/// Training setups and checks shared by the training tests.
library;

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_waist_driver.dart';

/// A 16-bit, two rank DDR3 module at 400 MHz, as a small KC705 SODIMM.
const kc705Small = HarborDdrConfig(
  speedBin: Ddr3SpeedBin.s1600k,
  type: HarborDdrType.ddr3,
  size: 512 * 1024 * 1024,
  dataWidth: 16,
  frequency: 400000000,
  ranks: 2,
  rowWidth: 14,
  density: DdrDensity.gb2,
  deviceWidth: 8,
  rank1Mirrored: true,
);

/// HR bank PHY: per bit IDELAY, a gate delay, no ODELAY, no fly-by.
Ddr3CoreSetup hrSetup(
  String name, {
  Ddr3TrainConfig train = const Ddr3TrainConfig(),
}) => Ddr3CoreSetup(
  name,
  config: const HarborDdrConfig.ax7203(),
  train: train,
  perBitRead: true,
  gateTaps: 32,
  pads: const Ddr3PadParams(),
);

/// HP bank PHY on a fly-by module: per bit IDELAY and ODELAY, a gate delay,
/// write leveling, two ranks. [ranks] sets the run time geometry.
Ddr3CoreSetup hpSetup(
  String name, {
  int ranks = 2,
  Ddr3TrainConfig train = const Ddr3TrainConfig(),
  int tRefiPs = 1600000,
}) => Ddr3CoreSetup(
  name,
  config: kc705Small,
  mirror: true,
  train: train,
  writeLeveling: true,
  hasOdelay: true,
  perBitRead: true,
  perBitWrite: true,
  gateTaps: 32,
  pads: const Ddr3PadParams(),
  tRefiPs: tRefiPs,
  geometry: Ddr3Geometry(
    colWidth: 10,
    rowWidth: 14,
    ranks: ranks,
    sizeMb: 256 * ranks,
  ),
);

/// Starts [t] and waits for training to end.
Future<Ddr3CoreRun> trainRun(
  Ddr3CoreSetup t, {
  required int seed,
  void Function(Ddr3CoreRun r)? setup,
  int limit = 400000,
}) async {
  final r = await Ddr3CoreRun.start(t, seed: seed, setup: setup);
  final from = r.bench.cycle;
  await waitUntil(
    r.s,
    () =>
        r.high('cal_done') || r.high('cal_failed') || r.bench.violation != null,
    limit: limit,
  );
  // The bus goes to the scheduler a few cycles later.
  await r.s.cycles(80);
  r.trainCycles = r.bench.cycle - from;
  return r;
}

/// Taps of [rank] and [lane] from `cal_lane_taps`: write DQS, gate, read
/// DQS, write DQ.
List<int> laneTaps(Ddr3CoreRun r, int rank, int lane) {
  final c = r.t.dfi;
  final per = 4 * c.delayWidth;
  final v = r.s.dut.output('cal_lane_taps').value;
  final at = (rank * c.lanes + lane) * per;
  return [
    for (var i = 0; i < 4; i++)
      v.getRange(at + i * c.delayWidth, at + (i + 1) * c.delayWidth).toInt(),
  ];
}

/// Every delay the bench holds, by rank, lane, bit and sel.
Map<String, int> benchDelays(Ddr3CoreRun r) {
  final c = r.t.dfi;
  final out = <String, int>{};
  for (var rank = 0; rank < c.ranks; rank++) {
    for (var l = 0; l < c.lanes; l++) {
      for (final sel in Ddr3DlySel.values) {
        for (var b = 0; b <= ddr3DlyBitDqs; b++) {
          final v = r.bench.delay(rank, l, b, sel);
          if (v != 0) out['r$rank l$l b$b ${sel.name}'] = v;
        }
      }
    }
  }
  return out;
}

/// Random write bursts over a few rows of each enabled rank, each one
/// read back later in a shuffled order with random reads mixed in.
List<(int, Burst)> trainTraffic(Ddr3CoreRun r, int n) {
  final gen = BurstGen(
    r.rng,
    busBytes: r.busBytes,
    idWidth: r.t.idWidth,
    span: 0x400,
    errBase: r.t.size,
    long: 0,
  );
  final bases = [
    for (var rank = 0; rank < r.t.geo.ranks; rank++)
      // Training wrote its pattern to row 0 of bank 0.
      for (final row in [1, 3, 200]) r.at(rank, 0, row, 0),
  ];
  Burst at(Burst b, int base, {required bool write}) => Burst(
    id: b.id,
    write: write,
    addr: b.addr + base,
    len: b.len,
    size: b.size,
    burst: b.burst,
    data: b.data,
    strb: b.strb,
  );
  final writes = [
    for (var i = 0; i < n ~/ 2; i++)
      at(
        gen.next(write: true),
        bases[r.rng.nextInt(bases.length)],
        write: true,
      ),
  ];
  final reads = [
    for (final w in writes) at(w, 0, write: false),
    for (var i = 0; i < n ~/ 4; i++)
      at(
        gen.next(write: false),
        bases[r.rng.nextInt(bases.length)],
        write: false,
      ),
  ]..shuffle(r.rng);
  return [
    for (final b in [...writes, ...reads]) (0, b),
  ];
}

/// Checks a passing training run, then sends traffic through the normal
/// path and checks every read.
Future<void> expectTrainedAndData(Ddr3CoreRun r, {int bursts = 40}) async {
  final c = r.t.dfi;
  expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
  expect(
    r.high('cal_failed'),
    isFalse,
    reason:
        'code ${r.out('cal_fail_code')}'
        ' lane ${r.out('cal_fail_lane')} rank ${r.out('cal_fail_rank')}',
  );
  expect(r.high('cal_done'), isTrue);
  expect(r.out('cal_state'), Ddr3CalState.done.index);
  final ranks = r.t.geo.ranks;
  final passMask = r.out('cal_lane_pass');
  for (var rank = 0; rank < ranks; rank++) {
    for (var l = 0; l < c.lanes; l++) {
      expect(passMask >> (rank * c.lanes + l) & 1, 1, reason: 'r$rank l$l');
      if (c.writeLeveling) {
        expect(
          r.pads!.dqssError(rank, l).abs() * 4,
          lessThan(r.t.config.tCkPs),
        );
      }
      for (var b = 0; b < 8; b++) {
        expect(
          r.pads!.readOk(rank, l, b),
          isTrue,
          reason: 'read r$rank l$l b$b',
        );
        expect(
          r.pads!.writeOk(rank, l, b),
          isTrue,
          reason: 'write r$rank l$l b$b',
        );
      }
    }
  }
  expect(r.maxTrainDebt, lessThanOrEqualTo(2));
  await r.drive(trainTraffic(r, bursts));
  await r.finish();
  expect(r.errors, isEmpty);
  expect(r.liveBeats, greaterThan(4));
}
