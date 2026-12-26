/// Bench for the delay update unit of [Ddr3PhyXilinx]: a clocked stand-in
/// PHY with the delay port driven, and a model of the logical values with
/// the physical state that [XilinxRef] gives for them.
library;

import 'dart:async';

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_phy_xilinx_ref.dart';

class PhyCase {
  final String name;
  final HarborDdrConfig cfg;
  final Ddr3PhyXilinxConfig p;

  const PhyCase(this.name, this.cfg, this.p);
}

const phyCases = <PhyCase>[
  PhyCase(
    'Arty hw',
    HarborDdrConfig.artyS7(),
    Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: 3000,
      maxRoundTripPs: 2000,
      fixedWriteShift: true,
    ),
  ),
  PhyCase(
    'Arty rt',
    HarborDdrConfig.artyS7(),
    Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: 3000,
      maxRoundTripPs: 2000,
    ),
  ),
  PhyCase(
    'AX7203',
    HarborDdrConfig.ax7203(),
    Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: 2500,
      fixedWriteShift: true,
    ),
  ),
  PhyCase(
    'AX7203 read slack 1',
    HarborDdrConfig.ax7203(),
    Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hr, tCkPs: 2500, readSlack: 1),
  ),
  PhyCase(
    'KC705',
    HarborDdrConfig.kc705(),
    Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hp,
      tCkPs: 2500,
      maxRoundTripPs: 3500,
    ),
  ),
];

/// [t] with one lane, so that a sweep of single pin math runs fast. Two
/// ranks stay two ranks.
PhyCase oneLane(PhyCase t) => PhyCase(
  '${t.name}, one lane',
  HarborDdrConfig(
    speedBin: Ddr3SpeedBin.s1600k,
    type: HarborDdrType.ddr3,
    size: 128 * 1024 * 1024 * t.cfg.ranks,
    dataWidth: 8,
    frequency: 400000000,
    ranks: t.cfg.ranks,
    rowWidth: 14,
    deviceWidth: 8,
  ),
  t.p,
);

int _bits(int n) => n <= 2 ? 1 : (n - 1).bitLength;

/// Logical delay values of every (rank, lane) and the physical state that
/// follows from them.
class UnitModel {
  final XilinxRef ref;
  final Ddr3PhyXilinxConfig p;
  final int ranks;
  final int lanes;
  final bool hp;
  final bool hasLat;
  late final List<int> rdDqs = List.filled(ranks * lanes, 0);
  late final List<int> gate = List.filled(ranks * lanes, 0);
  late final List<int> wrDqs = List.filled(ranks * lanes, 0);

  /// Write latency as the 3-bit two's complement pattern.
  late final List<int> lat = List.filled(ranks * lanes, 0);
  late final List<List<int>> rdDq = [
    for (var i = 0; i < ranks * lanes; i++) List.filled(8, 0),
  ];
  late final List<List<int>> wrDq = [
    for (var i = 0; i < ranks * lanes; i++) List.filled(9, 0),
  ];

  /// Capture beat of each DQ: 0 follows the count, 1 and 2 are fixed.
  late final List<List<int>> rdBeat = [
    for (var i = 0; i < ranks * lanes; i++) List.filled(8, 0),
  ];

  UnitModel(this.p, Ddr3DfiConfig c)
    : ref = XilinxRef(p, c),
      ranks = c.ranks,
      lanes = c.lanes,
      hp = p.hasOdelay,
      hasLat = !p.fixedWriteShift;

  Ddr3DfiConfig get c => ref.c;

  int get gateMax => c.gateTaps - 1;

  /// The request, as the PHY takes it.
  void apply(
    Ddr3DlySel sel,
    Ddr3DlyOp op,
    int val,
    int rank,
    int lane,
    int bit,
  ) {
    final i = rank * lanes + lane;
    final o = op.index;
    switch (sel) {
      case Ddr3DlySel.readDqs:
        rdDqs[i] = ref.next(rdDqs[i], o, val, 5, 31);
      case Ddr3DlySel.readGate:
        gate[i] = ref.next(gate[i], o, val, _bits(c.gateTaps), gateMax);
      case Ddr3DlySel.readDq:
        if (bit < 8) rdDq[i][bit] = ref.next(rdDq[i][bit], o, val, 5, 31);
      case Ddr3DlySel.readDqBeat:
        if (bit < 8 && p.readBeat) {
          rdDq[i][bit] = ref.next(rdDq[i][bit], o, val & 31, 5, 31);
          final beat = val >> 5 & 3;
          rdBeat[i][bit] = beat > 2 ? 2 : beat;
        }
      case Ddr3DlySel.writeDqs:
        if (hp) wrDqs[i] = ref.next(wrDqs[i], o, val, 6, 63);
      case Ddr3DlySel.writeDq:
        if (hp && bit <= 8)
          wrDq[i][bit] = ref.next(wrDq[i][bit], o, val, 6, 63);
      case Ddr3DlySel.writeLat:
        if (hasLat) lat[i] = ref.nextLat(lat[i], o, val);
    }
  }

  int coarseW(int i) => hp ? ref.coarseOfDqs(wrDqs[i]) : 0;

  int latSigned(int i) => lat[i] >= 4 ? lat[i] - 8 : lat[i];

  /// Expected physical value, by signal name, of every signal of (rank,
  /// lane).
  Map<String, int> expected(int rank, int lane) {
    final i = rank * lanes + lane;
    final pin = rank * lanes * 8 + lane * 8;
    final out = <String, int>{
      'rd_coarse_$i': ref.coarseOfGate(gate[i]),
      'rd_fine_$i': ref.fineOfGate(gate[i]),
    };
    for (var b = 0; b < 8; b++) {
      out['idly_cnt_${pin + b}'] = ref.idlyDqCnt(rdDqs[i], rdDq[i][b]);
      out['rd_code_${pin + b}'] = ref.ruCodeBeat(
        gate[i],
        rdDqs[i],
        rdDq[i][b],
        rdBeat[i][b],
      );
    }
    if (hp) {
      for (var b = 0; b < 8; b++) {
        out['odly_cnt_${i * 10 + b}'] = ref.odlyDq(wrDqs[i], wrDq[i][b]);
      }
      out['odly_cnt_${i * 10 + 8}'] = ref.odlyDq(wrDqs[i], wrDq[i][8]);
      out['odly_cnt_${i * 10 + 9}'] = ref.odlyDqs(wrDqs[i]);
    }
    if (hasLat) {
      final s = ref.shiftSum(latSigned(i), coarseW(i));
      out['shift_$i'] = s;
    }
    return out;
  }
}

/// A stand-in PHY on a clock, with the DFI delay port driven by the test.
class UnitBench {
  final PhyCase t;
  final Ddr3PhyXilinxFault fault;
  final Logic clk = SimpleClockGenerator(10).clk;
  final Logic _rst = Logic();
  late final Ddr3PhyXilinx phy;
  late final Ddr3DfiConfig c;
  late final UnitModel model;
  late final Map<String, Logic> sig;

  /// Requests made, and the most cycles to an ack of each class.
  int requests = 0;
  final Map<Ddr3DlySel, int> ackCycles = {};

  UnitBench(this.t, {this.fault = Ddr3PhyXilinxFault.none}) {
    c = Ddr3PhyXilinx.dfiFor(t.cfg, t.p);
    phy = Ddr3PhyXilinx(
      clk,
      _rst,
      dfi: Ddr3Dfi(c),
      config: t.p,
      standIn: true,
      fault: fault,
    );
    model = UnitModel(t.p, c);
  }

  void _drive(String port, int v) => phy.input(port).srcConnection!.inject(v);

  /// Builds, resets and waits for the post-reset clear.
  Future<void> start() async {
    for (final input in phy.inputs.values) {
      final src = input.srcConnection;
      if (input.name != 'clk' && src != null && src.srcConnections.isEmpty) {
        src.put(0);
      }
    }
    _rst.put(1);
    await phy.build();
    sig = {
      for (final s in phy.signals)
        if (s.naming != Naming.unnamed) s.name: s,
    };
    Simulator.setMaxSimTime(4000000000);
    unawaited(Simulator.run());
    await clk.nextNegedge;
    await clk.nextNegedge;
    await clk.nextNegedge;
    _rst.inject(0);
    await waitIdle();
  }

  /// Asserts reset for 3 cycles and waits for the clear.
  Future<void> reset() async {
    await clk.nextNegedge;
    _rst.inject(1);
    for (var i = 0; i < 3; i++) {
      await clk.nextNegedge;
    }
    _rst.inject(0);
    model
      ..rdDqs.fillRange(0, model.rdDqs.length, 0)
      ..gate.fillRange(0, model.gate.length, 0)
      ..wrDqs.fillRange(0, model.wrDqs.length, 0)
      ..lat.fillRange(0, model.lat.length, 0);
    for (final l in [...model.rdDq, ...model.wrDq, ...model.rdBeat]) {
      l.fillRange(0, l.length, 0);
    }
    await waitIdle();
  }

  /// Cycles the clear takes at most.
  int get clearCycles => c.ranks * c.lanes * 9 + 4;

  Future<void> waitIdle() async {
    for (var n = 0; n < clearCycles + 8; n++) {
      await clk.nextNegedge;
      if (sig['dly_st']!.value.isValid && sig['dly_st']!.value.toInt() == 1) {
        return;
      }
    }
    fail('the post-reset clear did not end');
  }

  /// One request and its ack. Returns the cycles from the request to the
  /// ack, 0 for the cycle of the request.
  Future<int> request(
    Ddr3DlySel sel,
    Ddr3DlyOp op,
    int value, {
    int rank = 0,
    int lane = 0,
    int bit = ddr3DlyBitDqs,
  }) async {
    await clk.nextNegedge;
    _drive('dfi_dly_sel', sel.index);
    _drive('dfi_dly_op', op.index);
    _drive('dfi_dly_value', value);
    _drive('dfi_dly_lane', lane);
    _drive('dfi_dly_bit', bit);
    if (c.ranks > 1) _drive('dfi_dly_rank', rank);
    _drive('dfi_dly_req', 1);
    var n = 0;
    while (true) {
      await clk.nextNegedge;
      n++;
      final a = phy.output('dfi_dly_ack').value;
      if (a.isValid && a.toInt() == 1) break;
      if (n > 200) fail('no ack in 200 cycles');
    }
    _drive('dfi_dly_req', 0);
    model.apply(sel, op, value, rank, lane, bit);
    requests++;
    if (n > (ackCycles[sel] ?? 0)) ackCycles[sel] = n;
    return n;
  }

  /// Compares the physical state of (rank, lane) with the model.
  void check(int rank, int lane, [String why = '']) {
    final want = model.expected(rank, lane);
    for (final e in want.entries) {
      final v = sig[e.key]!.value;
      expect(
        v.isValid ? v.toInt() : -1,
        e.value,
        reason: '${e.key} rank $rank lane $lane $why',
      );
    }
  }

  void checkAll([String why = '']) {
    for (var r = 0; r < c.ranks; r++) {
      for (var l = 0; l < c.lanes; l++) {
        check(r, l, why);
      }
    }
  }

  Future<void> end() => Simulator.endSimulation();
}
