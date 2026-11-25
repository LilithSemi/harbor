/// Training setups and checks shared by the training tests.
library;

import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_compact.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_waist_driver.dart';

/// [kc705Small] built for one rank.
const kc705Small1 = HarborDdrConfig(
  speedBin: Ddr3SpeedBin.s1600k,
  type: HarborDdrType.ddr3,
  size: 256 * 1024 * 1024,
  dataWidth: 16,
  frequency: 400000000,
  ranks: 1,
  rowWidth: 14,
  density: DdrDensity.gb2,
  deviceWidth: 8,
);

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

/// HR bank PHY: per bit IDELAY, a gate delay, no ODELAY, no fly-by. The
/// AX7203 32-bit bus, or with [small] an Arty S7 16-bit bus.
Ddr3CoreSetup hrSetup(
  String name, {
  Ddr3TrainConfig train = const Ddr3TrainConfig(),
  bool small = false,
  Set<Ddr3CalState> skip = const {},
  Set<int> phyupdAt = const {},
  bool phyupdStuck = false,
  HarborDdr3Scheduler scheduler = HarborDdr3Scheduler.full,
}) => Ddr3CoreSetup(
  name,
  scheduler: scheduler,
  config: small
      ? const HarborDdrConfig.artyS7()
      : const HarborDdrConfig.ax7203(),
  train: train,
  perBitRead: true,
  gateTaps: 32,
  pads: const Ddr3PadParams(),
  trainSkip: skip,
  phyupdAt: phyupdAt,
  phyupdStuck: phyupdStuck,
);

/// HP bank PHY on a fly-by module: per bit IDELAY and ODELAY, a gate delay,
/// write leveling, two ranks, Rtt_Nom RZQ/4 and dynamic ODT RZQ/2. [ranks]
/// sets the run time geometry.
Ddr3CoreSetup hpSetup(
  String name, {
  int ranks = 2,
  Ddr3TrainConfig train = const Ddr3TrainConfig(),
  int tRefiPs = 1600000,
  int delayWidth = 8,
  Set<Ddr3CalState> skip = const {},
  bool perBit = true,
  Ddr3PadParams pads = const Ddr3PadParams(),
  int? wrdataLead,
  bool leadCheck = true,
}) => Ddr3CoreSetup(
  name,
  config: kc705Small,
  mirror: true,
  train: train,
  writeLeveling: true,
  hasOdelay: true,
  perBitRead: perBit,
  perBitWrite: perBit,
  gateTaps: 32,
  delayWidth: delayWidth,
  rttNom: Ddr3Rtt.rzq4,
  rttWr: Ddr3RttWr.rzq2,
  pads: pads,
  trainSkip: skip,
  wrdataLead: wrdataLead,
  trainLeadCheck: leadCheck,
  tRefiPs: tRefiPs,
  geometry: Ddr3Geometry(
    colWidth: 10,
    rowWidth: 14,
    ranks: ranks,
    sizeMb: 256 * ranks,
  ),
);

/// AX7203 on the 7-series HR PHY stand-in.
Ddr3CoreSetup ax7203PhySetup(
  String name, {
  Ddr3PhyXilinxFault fault = Ddr3PhyXilinxFault.none,
  Ddr3PadParams pads = const Ddr3PadParams(),
  Ddr3TrainConfig train = const Ddr3TrainConfig(),
  int readSlack = 0,
  bool fixedWriteShift = false,
  int initReadyTimeout = 1 << 24,
}) => Ddr3CoreSetup(
  name,
  config: const HarborDdrConfig.ax7203(),
  initReadyTimeout: initReadyTimeout,
  train: train,
  perBitRead: true,
  gateTaps: 32,
  pads: pads,
  xilinx: Ddr3PhyXilinxConfig(
    bank: Ddr3XilinxBank.hr,
    tCkPs: 2500,
    readSlack: readSlack,
    fixedWriteShift: fixedWriteShift,
  ),
  phyFault: fault,
);

/// Training for [Ddr3PhyEcp5]: one sweep step is [Ddr3PhyEcp5Config.dqStep]
/// DELAYF steps, and a delay request may wait for a long DELAYF move.
Ddr3TrainConfig ecp5Train(Ddr3PhyEcp5Config p, {int maxAttempts = 2}) =>
    Ddr3TrainConfig(
      taps: p.readTaps,
      tapPs: p.stepPs,
      dlyTimeout: Ddr3PhyEcp5.dlyAckMax(p) + 8,
      maxAttempts: maxAttempts,
    );

/// OrangeCrab on the ECP5 PHY stand-in.
Ddr3CoreSetup orangeCrabPhySetup(
  String name, {
  Ddr3PhyEcp5Config phy = const Ddr3PhyEcp5Config.orangeCrab(),
  Ddr3PhyEcp5Fault fault = Ddr3PhyEcp5Fault.none,
  Ddr3PadParams pads = const Ddr3PadParams(),
  double? rtTck,
  int initReadyTimeout = 1 << 24,
  Ddr3TrainConfig? train,
}) => Ddr3CoreSetup(
  name,
  config: const HarborDdrConfig.orangeCrab(),
  initReadyTimeout: initReadyTimeout,
  train: train ?? ecp5Train(phy),
  pads: pads,
  ecp5: phy,
  ecp5Fault: fault,
  ecp5RtTck: rtTck,
);

/// Fly-by of 0 to 150 ps. With CK of lane 0 set to 40 ps, lane 0 levels
/// one tCK late and needs write latency -1, which only the write data lead
/// can give.
const flyBy0Pads = Ddr3PadParams(
  flyByLoPs: 0,
  flyByHiPs: 150,
  bitSkewPs: 100,
  writeBitPs: 70,
);

/// A small KC705 module on the 7-series HP PHY stand-in: fly-by, write
/// leveling, [ranks] ranks.
Ddr3CoreSetup kc705PhySetup(
  String name, {
  int ranks = 2,
  HarborDdrConfig config = kc705Small,
  Ddr3PadParams pads = const Ddr3PadParams(),
  Ddr3TrainConfig train = const Ddr3TrainConfig(),
  Ddr3PhyXilinxFault fault = Ddr3PhyXilinxFault.none,
  Set<Ddr3CalState> skip = const {},
  bool capPads = false,
  Ddr3PhyXilinxConfig xilinx = const Ddr3PhyXilinxConfig(
    bank: Ddr3XilinxBank.hp,
    tCkPs: 2500,
    maxRoundTripPs: 3500,
  ),
}) {
  assert(ranks <= config.ranks, 'ranks fitted exceed the ranks of config');
  return Ddr3CoreSetup(
    name,
    capPads: capPads,
    config: config,
    trainSkip: skip,
    mirror: true,
    train: train,
    writeLeveling: true,
    hasOdelay: true,
    perBitRead: true,
    perBitWrite: true,
    rttNom: Ddr3Rtt.rzq4,
    rttWr: Ddr3RttWr.rzq2,
    pads: pads,
    xilinx: xilinx,
    phyFault: fault,
    geometry: Ddr3Geometry(
      colWidth: 10,
      rowWidth: 14,
      ranks: ranks,
      sizeMb: 256 * ranks,
    ),
  );
}

/// Starts [t] and waits for training to end.
Future<Ddr3CoreRun> trainRun(
  Ddr3CoreSetup t, {
  required int seed,
  void Function(Ddr3CoreRun r)? setup,
  int limit = 400000,
  int ageCap = 255,
}) async {
  final r = await Ddr3CoreRun.start(
    t,
    seed: seed,
    setup: setup,
    ageCap: ageCap,
  );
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
  int bits(int n) => n <= 2 ? 1 : (n - 1).bitLength;
  final widths = [
    c.delayWidth,
    bits(c.gateTaps < 2 ? 2 : c.gateTaps),
    bits(r.t.train!.taps),
    c.delayWidth,
  ];
  final per = widths.reduce((a, b) => a + b);
  final v = r.s.dut.output('cal_lane_taps').value;
  var at = (rank * c.lanes + lane) * per;
  return [for (final w in widths) v.getRange(at, at += w).toInt()];
}

/// Every delay the bench holds, by rank, lane, bit and sel.
Map<String, int> benchDelays(Ddr3CoreRun r) {
  final c = r.t.dfi;
  List<int> bits(Ddr3DlySel sel) => switch (sel) {
    Ddr3DlySel.writeDqs || Ddr3DlySel.readDqs => [ddr3DlyBitDqs],
    Ddr3DlySel.writeDq when c.perBitWrite => [for (var b = 0; b < 9; b++) b],
    Ddr3DlySel.readDq when c.perBitRead => [for (var b = 0; b < 8; b++) b],
    _ => [0],
  };
  final out = <String, int>{};
  for (var rank = 0; rank < c.ranks; rank++) {
    for (var l = 0; l < c.lanes; l++) {
      for (final sel in Ddr3DlySel.values) {
        for (final b in bits(sel)) {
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

/// Smallest CAS to CAS spacing in slots per kind: RRo and WWo for the same
/// direction on the other rank, and RW or WR with s or o for a turnaround
/// on the same or the other rank.
Map<String, int> leastSpacing(Ddr3CoreRun r) {
  final least = <String, int>{};
  (int, bool, int)? last;
  for (final (slot, cmd) in r.bench.commands) {
    if (!cmd.isRead && !cmd.isWrite) continue;
    final p = last;
    last = (slot, cmd.isWrite, cmd.rank);
    if (p == null) continue;
    final gap = slot - p.$1;
    final String k;
    if (p.$2 == cmd.isWrite) {
      if (p.$3 == cmd.rank) continue;
      k = cmd.isWrite ? 'WWo' : 'RRo';
    } else {
      k =
          '${p.$2 ? 'W' : 'R'}${cmd.isWrite ? 'W' : 'R'}'
          '${p.$3 == cmd.rank ? 's' : 'o'}';
    }
    if (gap < (least[k] ?? 1 << 30)) least[k] = gap;
  }
  return least;
}

/// Checks that the turnarounds of [least] keep the seam gaps and that each
/// one came within a cycle of its floor, so the floors were tested.
void expectTightTurnarounds(Ddr3CoreRun r, Map<String, int> least) {
  final c = r.t.dfi;
  final cl = r.device.readLatency();
  final cwl = r.device.writeLatency();
  final rw = cl + 7 - cwl + c.rdWrGap;
  final wrOther = cwl + 6 - cl + c.wrRdGap;
  final wtr = r.t.timings.clocks().tWtr;
  final wrSame = max(cwl + 4 + wtr, wrOther);
  final multi = r.t.geo.ranks > 1;
  for (final k in ['RWs', if (multi) 'RWo']) {
    expect(least[k], greaterThanOrEqualTo(rw), reason: k);
    expect(least[k], lessThan(rw + 4), reason: k);
  }
  if (multi) {
    expect(least['WRo'], greaterThanOrEqualTo(wrOther));
    expect(least['WRo'], lessThan(wrOther + 4));
  }
  expect(least['WRs'], greaterThanOrEqualTo(wrSame));
  if (!multi) expect(least['WRs'], lessThan(wrSame + 4));
}

/// Writes and reads in turn, so the bus turns around often: writes to one
/// rank with reads of a row of the other, then writes to a third row with
/// reads of the first writes. Then writes and reads that change rank each
/// time.
List<(int, Burst)> mixedTraffic(Ddr3CoreRun r, int n) {
  final gen = BurstGen(
    r.rng,
    busBytes: r.busBytes,
    idWidth: r.t.idWidth,
    span: 0x400,
    errBase: r.t.size,
    long: 0,
  );
  final ranks = r.t.geo.ranks;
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
  final out = <(int, Burst)>[];
  final first = <Burst>[];
  for (var i = 0; i < n ~/ 4; i++) {
    final w = at(
      gen.next(write: true),
      r.at(i % ranks, i % 4, 5, 0),
      write: true,
    );
    first.add(w);
    out
      ..add((0, w))
      ..add((
        0,
        at(
          gen.next(write: false),
          r.at((i + 1) % ranks, (i + 1) % 4, 7, 0),
          write: false,
        ),
      ));
  }
  for (var i = 0; i < n ~/ 4; i++) {
    out
      ..add((
        0,
        at(
          gen.next(write: true),
          r.at(i % ranks, (i + 2) % 4, 9, 0),
          write: true,
        ),
      ))
      ..add((0, at(first[i], 0, write: false)));
  }
  // Writes, then reads, that change rank each time.
  final last = <Burst>[];
  for (var i = 0; i < n ~/ 4; i++) {
    final w = at(
      gen.next(write: true),
      r.at(i % ranks, i % 4, 11, 0),
      write: true,
    );
    last.add(w);
    out.add((0, w));
  }
  for (final w in last) {
    out.add((0, at(w, 0, write: false)));
  }
  return out;
}

/// Checks a passing training run, then sends traffic through the normal
/// path and checks every read.
Future<void> expectTrainedAndData(Ddr3CoreRun r, {int bursts = 40}) async {
  expectTrained(r);
  if (bursts == 0) {
    await r.finish();
    expect(r.errors, isEmpty);
    return;
  }
  await r.drive(trainTraffic(r, bursts));
  await r.finish();
  expect(r.errors, isEmpty);
  expect(r.liveBeats, greaterThan(4));
}

/// Checks a passing training run and the pads at the trained delays.
void expectTrained(Ddr3CoreRun r) {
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
}

/// Checks a failed training: its code, lane, rank and attempts, and that
/// the bus went to the scheduler. Ends the run.
Future<void> expectFailed(
  Ddr3CoreRun r, {
  required Ddr3CalFail code,
  required int lane,
  int rank = 0,
}) async {
  expect(r.bench.violation, isNull, reason: '${r.bench.violation}');
  expect(r.high('cal_failed'), isTrue);
  expect(r.high('cal_done'), isFalse);
  expect(r.out('cal_state'), Ddr3CalState.failed.index);
  expect(r.out('cal_attempts'), r.t.train!.maxAttempts);
  expect(Ddr3CalFail.values[r.out('cal_fail_code')], code);
  expect(r.out('cal_fail_lane'), lane);
  expect(r.out('cal_fail_rank'), rank);
  expect(r.out('cal_lane_pass'), 0);
  final c = r.t.dfi;
  final codes = r.out('cal_lane_code');
  expect(codes >> (4 * (rank * c.lanes + lane)) & 0xF, code.index);
  // The scheduler runs, so the bus does not hang.
  await r.finish();
  expect(r.errors, isEmpty);
}

/// Seed of [goldenDelays].
const goldenSeed = 3;

/// Bench delays after hardware training of `hpSetup(ranks: 1)` on
/// [goldenSeed].
const goldenDelays = <String, int>{
  'r0 l0 b9 writeDqs': 4,
  'r0 l0 b0 writeDq': 13,
  'r0 l0 b1 writeDq': 12,
  'r0 l0 b2 writeDq': 11,
  'r0 l0 b3 writeDq': 18,
  'r0 l0 b4 writeDq': 14,
  'r0 l0 b5 writeDq': 9,
  'r0 l0 b6 writeDq': 15,
  'r0 l0 b7 writeDq': 10,
  'r0 l0 b8 writeDq': 13,
  'r0 l0 b9 readDqs': 14,
  'r0 l0 b0 readDq': 4,
  'r0 l0 b1 readDq': 5,
  'r0 l0 b2 readDq': 3,
  'r0 l0 b3 readDq': 5,
  'r0 l0 b4 readDq': 2,
  'r0 l0 b5 readDq': 1,
  'r0 l0 b6 readDq': 2,
  'r0 l0 b0 readGate': 13,
  'r0 l1 b9 writeDqs': 20,
  'r0 l1 b0 writeDq': 29,
  'r0 l1 b1 writeDq': 26,
  'r0 l1 b2 writeDq': 25,
  'r0 l1 b3 writeDq': 31,
  'r0 l1 b4 writeDq': 27,
  'r0 l1 b5 writeDq': 29,
  'r0 l1 b6 writeDq': 30,
  'r0 l1 b7 writeDq': 34,
  'r0 l1 b8 writeDq': 29,
  'r0 l1 b9 readDqs': 20,
  'r0 l1 b0 readDq': 1,
  'r0 l1 b2 readDq': 4,
  'r0 l1 b3 readDq': 5,
  'r0 l1 b4 readDq': 2,
  'r0 l1 b5 readDq': 2,
  'r0 l1 b6 readDq': 3,
  'r0 l1 b7 readDq': 5,
  'r0 l1 b0 readGate': 10,
};
