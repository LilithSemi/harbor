/// DDR3 PHY for 7-series HR and HP banks behind the DFI seam.
library;

import 'package:rohd/rohd.dart';

import '../../blackbox/xilinx/xilinx.dart';
import 'ddr3_bank_machine.dart' show ddr3Decode, ddr3Pick;
import 'ddr3_config.dart';
import 'ddr3_dfi.dart';

int _bits(int n) => n <= 2 ? 1 : (n - 1).bitLength;

/// I/O bank kind. HR banks have IDELAYE2 only, HP banks also ODELAYE2.
enum Ddr3XilinxBank { hr, hp }

/// Faults for tests that prove a part of the PHY is needed.
enum Ddr3PhyXilinxFault {
  none,

  /// A negative `writeLat` gives no earlier launch, as with no write data
  /// lead.
  noLead,

  /// The delays of a rank load only on a delay request, never on a rank
  /// change.
  noRankReload,

  /// The gate samples DQS at the read DQS taps, and the capture moves by
  /// the coarse gate only, not by the IDELAYE2 of each bit.
  fixedGate,

  /// The PHY takes a seam with no turnaround gaps.
  noTurnaroundGap,

  /// A read delay request does not wait for the reads in flight.
  noReadHold,
}

/// Build options of [Ddr3PhyXilinx].
class Ddr3PhyXilinxConfig {
  final Ddr3XilinxBank bank;

  /// CK period in ps.
  final int tCkPs;

  /// IDELAYCTRL reference in MHz. It sets the tap size.
  final int refClkMhz;

  /// Cycles to wait for IDELAYCTRL RDY. After that `phy_init_timeout` sets
  /// and `dfi_init_complete` stays low.
  final int rdyTimeout;

  /// IDELAYCTRL cells. A bank with delay lines needs one in its clock region
  /// (UG471, IDELAYCTRL Locations). With one cell and no LOC, nextpnr-xilinx
  /// and Vivado copy it into every region that has delay cells.
  /// `phy_idelay_rdy` is the AND of the RDY of all cells.
  final int idelayBanks;

  /// IODELAY_GROUP of the IDELAYCTRLs and every delay line.
  final String iodelayGroup;

  /// LOC of the IDELAYCTRL of each bank in [idelayBanks], such as
  /// `IDELAYCTRL_X1Y0`. Empty leaves the placement to the tool.
  final List<String> idelayLocs;

  /// Controller cycles the IDELAYCTRL RST stays high after reset or after
  /// the reference clock loses lock. It must cover TIDELAYCTRL_RPW.
  final int idelayRstCycles;

  /// Most read round trip in ps from the command at the pins to the read
  /// data at the pins, past RL. The gate range must cover it with the
  /// reach of a full IDELAYE2.
  final int maxRoundTripPs;

  /// Words of read capture slack on each side of the nominal read window,
  /// 0 or 1, for latencies that differ from UG471 on the board. One word
  /// makes the gate range 24 half tCK, the read latency one cycle longer and
  /// the rank and turnaround gaps larger. Its 288 gate values need a delay
  /// width of 9, and the training register window carries 8 value bits, so
  /// firmware cannot set a gate above 255 through the window.
  final int readSlack;

  /// An HR build whose write shift is the fixed lead and never changes.
  /// Hardware training of an HR bank does not move the write latency, so
  /// a write latency request is acked and has no effect. This takes the
  /// write latency registers and the write shift selection out. It needs an
  /// HR bank, and a board with no training window.
  final bool fixedWriteShift;

  const Ddr3PhyXilinxConfig({
    required this.bank,
    required this.tCkPs,
    this.refClkMhz = 200,
    this.rdyTimeout = 4096,
    this.idelayBanks = 1,
    this.iodelayGroup = 'ddr3_iodelay',
    this.idelayLocs = const [],
    this.idelayRstCycles = 16,
    this.maxRoundTripPs = 2500,
    this.readSlack = 0,
    this.fixedWriteShift = false,
  });

  bool get hasOdelay => bank == Ddr3XilinxBank.hp;

  /// Tap size in ps: 1 / (64 x REFCLK) (UG471, IDELAYE2).
  int get tapPs => (1000000 / (64 * refClkMhz)).round();

  /// Taps in half a tCK, the step of the coarse write DQS shift.
  int get halfTaps => (tCkPs / 2 / tapPs).round();

  /// Taps in a quarter tCK: DQ and DM go out on the 90 degree CK.
  int get quarterTaps => (tCkPs ~/ 4 + tapPs ~/ 2) ~/ tapPs;

  /// Taps of one fine gate step, an eighth of a half tCK.
  int get fineTaps {
    final f = (halfTaps + 4) ~/ 8;
    return f < 1 ? 1 : f;
  }

  /// Fine gate steps per coarse step. They span 1.4 half tCK, so a whole
  /// clean DQS window always fits in the steps of one coarse step.
  static const int fineSteps = 12;

  /// Gate taps this PHY wants: [fineSteps] per half tCK over 8 half tCK,
  /// plus 8 on each side with read slack.
  int get gateTaps => fineSteps * (8 + 16 * readSlack);

  /// Half tCK beats that a full 31 tap delay line spans.
  int get lineBeats => (31 * tapPs + tCkPs ~/ 2 - 1) ~/ (tCkPs ~/ 2);

  /// tWLO in slots, 9 ns at most (JESD79-3F Table 68).
  int get tWloSlots => (9000 + tCkPs - 1) ~/ tCkPs;

  String get tag =>
      '${bank.name}_t${tCkPs}_r${refClkMhz}_y${rdyTimeout}_b${idelayBanks}'
      '_s${idelayRstCycles}_m${maxRoundTripPs}_k${readSlack}'
      '_f${fixedWriteShift ? 1 : 0}_$iodelayGroup'
      '${idelayLocs.isEmpty ? '' : '_${idelayLocs.join('_')}'}';

  void validate() {
    if (refClkMhz != 200) {
      throw ArgumentError.value(refClkMhz, 'refClkMhz', 'not 200');
    }
    if (halfTaps < 4 || 16 + halfTaps ~/ 2 > 31) {
      throw ArgumentError.value(tCkPs, 'tCkPs', 'half tCK out of tap range');
    }
    if (rdyTimeout < 16) throw ArgumentError.value(rdyTimeout, 'rdyTimeout');
    // The DQS IDELAYE2 takes 5 bits, so all fine steps must fit in 31 taps.
    if ((fineSteps - 1) * fineTaps > 31) {
      throw ArgumentError.value(
        tCkPs,
        'tCkPs',
        'the fine gate steps need ${(fineSteps - 1) * fineTaps} DQS taps, '
            'above 31',
      );
    }
    if (idelayBanks < 1) throw ArgumentError.value(idelayBanks, 'idelayBanks');
    if (idelayLocs.isNotEmpty && idelayLocs.length != idelayBanks) {
      throw ArgumentError.value(
        idelayLocs,
        'idelayLocs',
        'one LOC for each of the $idelayBanks banks',
      );
    }
    if (fixedWriteShift && hasOdelay) {
      throw ArgumentError('a fixed write shift needs an HR bank');
    }
    if (readSlack < 0 || readSlack > 1) {
      throw ArgumentError.value(readSlack, 'readSlack', 'not 0 or 1');
    }
    if (idelayRstCycles < 4) {
      throw ArgumentError.value(idelayRstCycles, 'idelayRstCycles');
    }
  }
}

/// Clocks of [Ddr3PhyXilinx] from [buildXilinxDdr3ClockTree]. The PHY
/// clock is the controller clock (CK/4).
class Ddr3PhyXilinxClocks {
  /// DDR CK: CK, command and DQS OSERDESE2 CLK, ISERDESE2 CLK.
  final Logic ck;

  /// CK at 90 degrees: DQ and DM OSERDESE2 CLK.
  final Logic ck90;

  /// IDELAYCTRL reference.
  final Logic ref;

  final double refMhz;
  final double ckMhz;

  /// The clock tree is locked, so the reference clock is stable.
  final Logic? locked;

  const Ddr3PhyXilinxClocks({
    required this.ck,
    required this.ck90,
    required this.ref,
    required this.refMhz,
    required this.ckMhz,
    this.locked,
  });

  factory Ddr3PhyXilinxClocks.fromTree(XilinxDdr3Clocks t) =>
      Ddr3PhyXilinxClocks(
        ck: t.ddrCk,
        ck90: t.ddrCk90,
        ref: t.idelayRef,
        refMhz: t.idelayRefMhz,
        ckMhz: t.ddrCkMhz,
        locked: t.locked,
      );
}

/// Bidirectional pads of [Ddr3PhyXilinx].
class Ddr3XilinxPads {
  final LogicNet dq;
  final LogicNet dqsP;
  final LogicNet dqsN;

  const Ddr3XilinxPads({
    required this.dq,
    required this.dqsP,
    required this.dqsN,
  });
}

/// DDR3 PHY on 7-series OSERDESE2, ISERDESE2, IDELAYE2 and, on HP banks,
/// ODELAYE2, at DFI ratio 4.
///
/// Pins: CK is an OSERDESE2 pattern on CK that rises in the middle of each
/// slot, with one serializer and one OBUFDS for each rank. The command group
/// and RESET# go through 4:1 SDR OSERDESE2 on CK, so commands change between
/// CK rising edges. DQS goes out on CK, DQ and DM on the 90 degree CK
/// through 8:1 DDR OSERDESE2, so DQ is a quarter tCK after DQS. The SDR
/// serializer is one CLK faster than the DDR one (UG471 Table 3-11), so the
/// fabric puts commands one slot later. Commands and write data reach the pins
/// 4 cycles after the seam. Reads come back through IDELAYE2 and an 8:1
/// NETWORKING ISERDESE2 on CK.
///
/// Delays, each sel per rank with one copy per rank in fabric:
/// - `readDq` and `readDqs`: the IDELAYE2 of DQ bit b has `readDqs` less
///   `readDq` taps, at least 0, so the sample point follows DQS minus DQ
///   as the seam says.
/// - `readGate`: g = 12 c + f. The DQS IDELAYE2 has f fine steps of an
///   eighth of a half tCK, so some f samples DQS clear of its edges whatever
///   the round trip phase. A read burst is captured c half tCK after its first
///   possible beat, and each bit moves by the whole half tCK its IDELAYE2 adds
///   past that DQS sample point: floor((DQ taps - f steps + a quarter tCK) /
///   half tCK). A good gate is a run of fine steps.
/// - `writeDqs` (HP): taps of DQS. Above the range of one ODELAYE2 the lane
///   moves by whole half tCK and the ODELAYE2 takes the rest.
/// - `writeDq` (HP): taps of DQ bit b and DM (bit 8) on the same scale, so a
///   quarter tCK above `writeDqs` is the 90 degree launch with 0 taps more.
/// - `writeLat`: whole tCK on the lane, two's complement, also on HR.
///
/// Write data of a lane is delayed by `2 x (wrdataLead + writeLat)` half
/// tCK plus the coarse DQS shift, from 0 to 7. DQS has a one tCK preamble
/// and a half tCK postamble. The tristate of DQ and DQS changes per cycle
/// (TRISTATE_WIDTH 1, UG471 Table 3-8), so a lane drives for the whole
/// cycles that hold its burst, and on HP one cycle more, as the ODELAYE2
/// delays the data and not the tristate. [rdWrGapSlots] and [wrRdGapSlots]
/// give the turnaround slots the controller adds for that.
///
/// The ODELAYE2 sits after OSERDESE2 OQ, which UG471 asks to have CLK and
/// CLKDIV nominally phase aligned. DQ and DM use CK at 90 degrees as CLK,
/// a quarter tCK from CLKDIV, so the CLKDIV to CLK transfer has that much
/// less margin and must pass timing in place and route.
///
/// Rank change: the IDELAYE2 load the read delays of a rank 2 cycles after
/// the seam asks for a read of it, a cycle before its preamble can reach
/// the pins. The ODELAYE2 of a lane load the write delays of a rank in the
/// cycle before the first beat of its burst, 2 to 4 cycles after the burst
/// comes in on the seam. A load waits for nothing, so the burst before it must
/// have gone through the delay line: [rankGapSlots] gives the slots a CAS
/// needs from a CAS of the other rank for that, with lane shifts of the two
/// ranks at most one tCK apart. While `dfi_wrlvl_en` is high the write delays
/// of the rank of the last `writeDqs` request are in effect.
///
/// A delay request changes the copy of its rank and, for the rank in
/// effect, loads the IDELAYE2 2 cycles later and the ODELAYE2 4 cycles
/// later, when the new lane shift reaches the pins. `dfi_dly_ack` comes 5
/// cycles after the request. A read delay request waits for the read
/// pipeline to be idle, and so does its ack. The controller must start no
/// read of the rank between a request and its ack, as the new taps and the
/// old capture code would meet. The trainer sends one request at a time and
/// waits for each ack.
///
/// Init: `dfi_init_complete` follows IDELAYCTRL RDY. With no RDY in
/// [Ddr3PhyXilinxConfig.rdyTimeout] cycles `phy_init_timeout` sets and init
/// never completes, so the controller ends with its init timeout.
/// `phy_idelay_rdy` is RDY now, `phy_rdy_lost` is set when RDY fell after
/// it was high. `phy_dly_overlap` is set, and stays, when a read starts while
/// a read delay request is pending.
///
/// Read data comes back [readLatencySlots] after `dfi_rddata_en`.
/// `dfi_rdlvl_resp` is high for a lane when DQS showed its preamble and
/// toggled through the burst. Write leveling samples DQ0 of each lane a
/// fixed time after the strobe. The PHY never asks for an update and never
/// acks `dfi_ctrlupd_req`. It does not use `dfi_rdlvl_gate_en`: the gate
/// response is there on every read.
///
/// With [standIn] the primitives are left out: their inputs go to `sim_*`
/// outputs and the ISERDESE2 data comes in on `sim_*` inputs, so a bench
/// can model the primitives and the pads.
class Ddr3PhyXilinx extends Module {
  final Ddr3DfiConfig dfiConfig;
  final Ddr3PhyXilinxConfig config;
  final bool standIn;
  final Ddr3PhyXilinxFault fault;

  /// Cycles from the seam to the pins, commands and write data.
  static const int pinCycles = 4;

  /// ISERDESE2 latency in cycles in NETWORKING mode (UG471).
  static const int iserdesCycles = 2;

  /// OSERDESE2 D1 to D8 for the 8 beats of [word], beat 0 low: D1 goes out
  /// first (UG471).
  static List<Logic> oserdesD(Logic word) => [
    for (var j = 0; j < 8; j++) word[j],
  ];

  /// The 8 beats of an ISERDESE2 word, first beat first, from its Q outputs:
  /// Q8 holds the first bit (UG471).
  static List<Logic> iserdesBeats(Logic Function(int q) q) => [
    for (var j = 0; j < 8; j++) q(8 - j),
  ];

  /// Read data latency in slots.
  static int readLatencySlots(Ddr3PhyXilinxConfig p, int gateTaps) =>
      4 * (_ReadGeo(p, gateTaps).outCycle + 1);

  /// Fewest slots from a CAS to a CAS of the other rank, so that the delay
  /// lines load between the bursts.
  static int rankGapSlots(Ddr3PhyXilinxConfig p, int gateTaps) {
    final r = _ReadGeo(p, gateTaps);
    final rd = (23 + r.rtHi + p.lineBeats + 8 * p.readSlack + 1) ~/ 2;
    final wr = (19 + p.lineBeats + 1) ~/ 2;
    final g = rd > wr ? rd : wr;
    return g < 6 ? 6 : g;
  }

  /// Slots to add to the RD to WR spacing of CL + 7 - CWL. The PHY drives
  /// DQ and DQS for whole cycles, so it may drive up to 7 beats before the
  /// write preamble, and a lane may launch one tCK early. The read burst
  /// with its postamble must be off the pins before that.
  static int rdWrGapSlots(Ddr3PhyXilinxConfig p, int gateTaps) {
    final g = (19 + _ReadGeo(p, gateTaps).rtHi + 1) ~/ 2 - 7;
    return g < 0 ? 0 : g;
  }

  /// Slots to add to the WR to RD spacing of CWL + 6 - CL. The drive ends at
  /// the end of the cycle that holds the postamble of the latest lane, and
  /// on an HP bank one cycle later, as the ODELAYE2 delays OQ but not TQ.
  static int wrRdGapSlots(Ddr3PhyXilinxConfig p, int gateTaps) {
    final end = 23 + (p.hasOdelay ? 8 : 0);
    final g = (end + 2 - _ReadGeo(p, gateTaps).rtLo + 1) ~/ 2 - 6;
    return g < 0 ? 0 : g;
  }

  /// The seam this PHY implements for [c].
  static Ddr3DfiConfig dfiFor(
    HarborDdrConfig c,
    Ddr3PhyXilinxConfig p, {
    bool writeLeveling = true,
    int? gateTaps,
    int? wrdataLead,
  }) {
    final gt = gateTaps ?? p.gateTaps;
    final wl = writeLeveling && p.hasOdelay;
    return Ddr3DfiConfig.fromConfig(
      c,
      writeLeveling: wl,
      hasOdelay: p.hasOdelay,
      perBitRead: true,
      perBitWrite: p.hasOdelay,
      gateTaps: gt,
      // A delay value must hold every gate value.
      delayWidth: gt > 256 ? 9 : 8,
      wrdataLead: wrdataLead ?? 1,
      tphyRdlat: readLatencySlots(p, gt),
      rankGap: c.ranks > 1 ? rankGapSlots(p, gt) : 6,
      rdWrGap: rdWrGapSlots(p, gt),
      wrRdGap: wrRdGapSlots(p, gt),
    );
  }

  Ddr3PhyXilinx(
    Logic clk,
    Logic reset, {
    required Ddr3Dfi dfi,
    required this.config,
    Ddr3PhyXilinxClocks? clocks,
    Ddr3XilinxPads? pads,
    this.standIn = false,
    this.fault = Ddr3PhyXilinxFault.none,
    super.name = 'ddr3_phy_xilinx',
  }) : dfiConfig = dfi.config,
       super(
         definitionName: ddr3DefinitionName(
           'Ddr3PhyXilinx',
           '${dfi.config.tag}_${config.tag}'
               '_${standIn ? 's' : 'p'}${fault.index}',
         ),
       ) {
    final c = dfiConfig;
    config.validate();
    _check(c);
    if (!standIn && (clocks == null || pads == null)) {
      throw ArgumentError('a PHY with primitives needs clocks and pads');
    }
    if (clocks != null) {
      if ((clocks.refMhz - config.refClkMhz).abs() > 2) {
        throw ArgumentError.value(clocks.refMhz, 'refMhz', 'not REFCLK');
      }
      final ckPs = 1e6 / clocks.ckMhz;
      if ((ckPs - config.tCkPs).abs() > config.tCkPs * 0.02) {
        throw ArgumentError.value(clocks.ckMhz, 'ckMhz', 'not tCK');
      }
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    final ck = clocks == null
        ? null
        : Ddr3PhyXilinxClocks(
            ck: addInput('ck', clocks.ck),
            ck90: addInput('ck90', clocks.ck90),
            ref: addInput('ref_clk', clocks.ref),
            refMhz: clocks.refMhz,
            ckMhz: clocks.ckMhz,
            locked: clocks.locked == null
                ? null
                : addInput('ref_locked', clocks.locked!),
          );
    final d = Ddr3Dfi(c)
      ..connectIO(
        this,
        dfi,
        inputTags: {PairDirection.fromConsumer},
        outputTags: {PairDirection.fromProvider},
      );
    _build(clk, reset, d, ck, pads);
  }

  void _check(Ddr3DfiConfig c) {
    if (c.ratio != 4) {
      throw ArgumentError.value(
        c.ratio,
        'ratio',
        'this PHY is 4:1 only: 1:8 needs 16 beats per cycle, above the 8:1 '
            'OSERDESE2 and ISERDESE2',
      );
    }
    if (c.hasOdelay != config.hasOdelay) {
      throw ArgumentError('hasOdelay must match the bank kind');
    }
    if (c.writeLeveling && !config.hasOdelay) {
      throw ArgumentError('write leveling needs ODELAYE2 (HP bank)');
    }
    if (!c.perBitRead || c.perBitWrite != config.hasOdelay) {
      throw ArgumentError('perBitRead must be set, perBitWrite on HP only');
    }
    const fs = Ddr3PhyXilinxConfig.fineSteps;
    if (c.gateTaps % fs != 0 ||
        c.gateTaps ~/ fs - 16 * config.readSlack < 4 ||
        c.gateTaps > 1 << c.delayWidth) {
      throw ArgumentError.value(
        c.gateTaps,
        'gateTaps',
        'not $fs fine steps per half tCK over at least 4 half tCK',
      );
    }
    if (c.tphyWrlat != 0) {
      throw ArgumentError.value(
        c.tphyWrlat,
        'tphyWrlat',
        'commands and write data share one pipeline here',
      );
    }
    final lat = readLatencySlots(config, c.gateTaps);
    if (c.tphyRdlat < lat) {
      throw ArgumentError.value(c.tphyRdlat, 'tphyRdlat', 'below $lat');
    }
    // The coarse gate range must hold the round trip and the fine step.
    final half = config.tCkPs ~/ 2;
    final reach = (config.maxRoundTripPs + half - 1) ~/ half + 1;
    final range = c.gateTaps ~/ fs - 16 * config.readSlack;
    if (reach > range) {
      throw ArgumentError.value(
        c.gateTaps,
        'gateTaps',
        'covers $range half tCK, the round trip and the fine gate step need '
            '$reach',
      );
    }
    if (c.delayWidth < 6) {
      throw ArgumentError.value(c.delayWidth, 'delayWidth', 'below 6');
    }
    final rdWr = rdWrGapSlots(config, c.gateTaps);
    final wrRd = wrRdGapSlots(config, c.gateTaps);
    if (fault != Ddr3PhyXilinxFault.noTurnaroundGap &&
        (c.rdWrGap < rdWr || c.wrRdGap < wrRd)) {
      throw ArgumentError(
        'turnaround gaps below $rdWr RD to WR and $wrRd WR to RD: the PHY '
        'drives whole cycles',
      );
    }
    if (c.ranks > 1 && c.rankGap < rankGapSlots(config, c.gateTaps)) {
      throw ArgumentError.value(
        c.rankGap,
        'rankGap',
        'below ${rankGapSlots(config, c.gateTaps)}: the delay lines of a '
            'rank load between bursts',
      );
    }
  }

  void _build(
    Logic clk,
    Logic reset,
    Ddr3Dfi d,
    Ddr3PhyXilinxClocks? clocks,
    Ddr3XilinxPads? pads,
  ) {
    final c = dfiConfig;
    final p = config;
    final ranks = c.ranks;
    final lanes = c.lanes;
    final dw = c.dataWidth;
    final rw = c.rankWidth;
    final hp = p.hasOdelay;
    final multi = ranks > 1;
    final gw = _bits(c.gateTaps);
    final geo = _ReadGeo(p, c.gateTaps);
    const fs = Ddr3PhyXilinxConfig.fineSteps;
    final cw = _bits(c.gateTaps ~/ fs);
    // g / 12 and g % 12 with compares, no divider.
    Logic gateCoarse(Logic g) {
      Logic cc = Const(0, width: cw);
      for (var i = 1; i < c.gateTaps ~/ fs; i++) {
        cc = cc + g.gte(i * fs).zeroExtend(cw);
      }
      return cc;
    }

    Logic gateFine(Logic g) {
      final cc = gateCoarse(g).zeroExtend(gw);
      final twelve = (cc << 3) + (cc << 2);
      return (g - twelve).getRange(0, 4);
    }

    final hist = geo.hist;
    final outCycle = geo.outCycle;

    Logic reg(Logic v, String n, {int init = 0}) {
      final q = Logic(name: n, width: v.width);
      Sequential(clk, reset: reset, resetValues: {q: init}, [q < v]);
      return q;
    }

    Logic k(int v, int w) => Const(v, width: w);
    Logic orAll(List<Logic> l) =>
        l.isEmpty ? Const(0) : l.reduce((a, b) => a | b);
    Logic andAll(List<Logic> l) =>
        l.isEmpty ? Const(1) : l.reduce((a, b) => a & b);

    // Command group: a register, then each slot one later, so slot 3 of a
    // cycle goes out in slot 0 of the next.
    final cmdPins = <(String, Logic, int, bool)>[
      ('reset_n', [for (var s = 0; s < 4; s++) d.resetN].rconcat(), 1, false),
      ('cke', d.cke, ranks, false),
      ('cs_n', d.csN, ranks, true),
      ('odt', d.odt, ranks, false),
      ('ras_n', d.rasN, 1, true),
      ('cas_n', d.casN, 1, true),
      ('we_n', d.weN, 1, true),
      ('ba', d.bank, c.bankWidth, false),
      ('addr', d.address, c.addressWidth, false),
    ];
    final cmdWords = <String, List<Logic>>{};
    for (final (n, bus, w, high) in cmdPins) {
      final ones = high ? (1 << (4 * w)) - 1 : 0;
      final c1 = reg(bus, 'cmd_${n}_c1', init: ones);
      final c2 = reg(c1, 'cmd_${n}_c2', init: ones);
      final shifted = [
        c2.getRange(3 * w, 4 * w),
        c1.getRange(0, 3 * w),
      ].rconcat();
      final q = reg(shifted, 'cmd_${n}_d', init: ones);
      cmdWords[n] = [
        for (var i = 0; i < w; i++)
          [for (var s = 0; s < 4; s++) q[s * w + i]].rconcat(),
      ];
    }

    // Delay port and per rank copies.
    final dlyIdle = Logic(name: 'dly_idle');
    final dlyTake = (d.dlyReq & dlyIdle).named('dly_take');
    final sel = d.dlySel;
    Logic selIs(Ddr3DlySel s) => sel.eq(s.index);
    final op = d.dlyOp;
    final val = d.dlyValue;
    final dlyRank = multi ? d.dlyRank : Const(0);
    final dlyLane = d.dlyLane;
    final dlyBit = d.dlyBit;

    Logic satLoad(int w, int max) {
      final big = val.gt(max);
      return mux<Logic>(big, k(max, w), val.getRange(0, w));
    }

    Logic nextVal(Logic old, int w, int max) => mux<Logic>(
      op.eq(Ddr3DlyOp.load.index),
      satLoad(w, max),
      mux<Logic>(
        op.eq(Ddr3DlyOp.stepUp.index),
        mux<Logic>(old.eq(max), old, old + 1),
        mux<Logic>(old.eq(0), old, old - 1),
      ),
    );

    // Copies indexed (rank, lane[, bit]) with one update unit per sel.
    List<Logic> shadow(
      String n,
      int perLane,
      int w,
      Logic hit,
      Logic Function(Logic old) next,
    ) {
      final regs = [
        for (var i = 0; i < ranks * lanes * perLane; i++)
          Logic(name: '${n}_$i', width: w),
      ];
      const iw = 12;
      // Sums of shifts, so a constant product needs no multiplier.
      Logic times(Logic x, int m) {
        var acc = k(0, iw);
        for (var b = 0; m >> b != 0; b++) {
          if (m >> b & 1 == 1) acc = acc + (x << b);
        }
        return acc;
      }

      final rankBase = multi ? times(dlyRank.zeroExtend(iw), lanes) : k(0, iw);
      final idx =
          (times(rankBase + dlyLane.zeroExtend(iw), perLane) +
                  (perLane == 1 ? k(0, iw) : dlyBit.zeroExtend(iw)))
              .named('${n}_idx');
      final old = ddr3Pick(regs, idx).named('${n}_old');
      final nv = next(old).named('${n}_next');
      final we = (dlyTake & hit).named('${n}_we');
      final one = ddr3Decode(idx, regs.length);
      Sequential(clk, reset: reset, [
        for (var i = 0; i < regs.length; i++)
          If(we & one[i], then: [regs[i] < nv]),
      ]);
      return regs;
    }

    final bitDq = dlyBit.lt(8);
    final rdDqs = shadow(
      'sh_rd_dqs',
      1,
      5,
      selIs(Ddr3DlySel.readDqs),
      (o) => nextVal(o, 5, 31),
    );
    final rdDq = shadow(
      'sh_rd_dq',
      8,
      5,
      selIs(Ddr3DlySel.readDq) & bitDq,
      (o) => nextVal(o, 5, 31),
    );
    final gate = shadow(
      'sh_gate',
      1,
      gw,
      selIs(Ddr3DlySel.readGate),
      (o) => nextVal(o, gw, c.gateTaps - 1),
    );
    List<Logic> wrDqs = const [];
    List<Logic> wrDq = const [];
    List<Logic> wrLat = const [];
    if (hp) {
      wrDqs = shadow(
        'sh_wr_dqs',
        1,
        6,
        selIs(Ddr3DlySel.writeDqs),
        (o) => nextVal(o, 6, 63),
      );
      wrDq = shadow(
        'sh_wr_dq',
        9,
        6,
        selIs(Ddr3DlySel.writeDq) & dlyBit.lte(8),
        (o) => nextVal(o, 6, 63),
      );
    }

    final fixedShift = p.fixedWriteShift;
    wrLat = fixedShift
        ? [for (var i = 0; i < ranks * lanes; i++) k(0, 3)]
        : shadow('sh_wr_lat', 1, 3, selIs(Ddr3DlySel.writeLat), (o) {
            // Two's complement, -4 to 3.
            final neg = val[c.delayWidth - 1];
            final load = mux<Logic>(
              neg,
              mux<Logic>(
                val.lt((1 << c.delayWidth) - 4),
                k(4, 3),
                val.slice(2, 0),
              ),
              mux<Logic>(val.gt(3), k(3, 3), val.slice(2, 0)),
            );
            return mux<Logic>(
              op.eq(Ddr3DlyOp.load.index),
              load,
              mux<Logic>(
                op.eq(Ddr3DlyOp.stepUp.index),
                mux<Logic>(o.eq(3), o, o + 1),
                mux<Logic>(o.eq(4), o, o - 1),
              ),
            );
          });

    // Write side per rank and lane: coarse half tCK shift of DQS, its fine
    // taps, and the lane shift in half tCK.
    final ht = p.halfTaps;
    final lead = c.wrdataLead;
    Logic coarse(Logic dqs6) {
      var cc = k(0, 2);
      for (var t = 1; t <= 3; t++) {
        final th = 16 + (2 * t - 1) * ht ~/ 2;
        if (th > 63) break;
        cc = mux<Logic>(dqs6.gte(th), k(t, 2), cc);
      }
      return cc;
    }

    Logic satFineDyn(Logic v6, Logic sub8) {
      final v = v6.zeroExtend(8);
      return mux<Logic>(
        v.lt(sub8),
        k(0, 5),
        mux<Logic>((v - sub8).gt(31), k(31, 5), (v - sub8).getRange(0, 5)),
      );
    }

    final coarseOf = <Logic>[];
    final shiftOf = <Logic>[];
    final shiftOh = <Logic>[];
    for (var i = 0; i < ranks * lanes; i++) {
      final cc = hp ? coarse(wrDqs[i]).named('coarse_$i') : k(0, 2);
      coarseOf.add(cc);
      // 2 x (lead + lat) + coarse, from 0 to 7.
      final lat = fault == Ddr3PhyXilinxFault.noLead
          ? mux<Logic>(wrLat[i][2], k(0, 6), wrLat[i].signExtend(6))
          : wrLat[i].signExtend(6);
      final sum = (k(2 * lead, 6) + (lat << 1) + cc.zeroExtend(6)).named(
        'shift_sum_$i',
      );
      final sh = mux<Logic>(
        sum[5],
        k(0, 3),
        mux<Logic>(sum.gt(7), k(7, 3), sum.getRange(0, 3)),
      );
      // Registered, binary for the burst timing and one-hot for the window.
      final ohNow = [for (var v = 0; v < 8; v++) sh.eq(v)].rconcat();
      shiftOf.add(fixedShift ? sh : reg(sh, 'shift_$i'));
      shiftOh.add(fixedShift ? ohNow : reg(ohNow, 'shift_oh_$i'));
    }

    // Delay port sequence: take, load, ack, wait for the request to drop.
    final dlySt = Logic(name: 'dly_st', width: 3);
    final dlyRankQ = Logic(name: 'dly_rank_q', width: rw);
    final dlyLaneQ = Logic(name: 'dly_lane_q', width: c.laneWidth);
    final dlyRdQ = Logic(name: 'dly_rd_q');
    final dlyWrQ = Logic(name: 'dly_wr_q');
    final isRdSel =
        selIs(Ddr3DlySel.readDqs) |
        selIs(Ddr3DlySel.readDq) |
        selIs(Ddr3DlySel.readGate);
    // A read delay changes the taps and the capture code of a lane. A burst
    // in the read pipeline would see the new taps with the old code, so the
    // request waits, and its ack with it, until no read is in flight.
    final rdBusy = Logic(name: 'rd_busy');
    final hold = fault != Ddr3PhyXilinxFault.noReadHold;
    final rdHold = hold ? rdBusy : Const(0);
    dlyIdle <= dlySt.eq(0) & ~(isRdSel & rdHold);
    final isWrSel =
        selIs(Ddr3DlySel.writeDqs) |
        selIs(Ddr3DlySel.writeDq) |
        selIs(Ddr3DlySel.writeLat);
    final dlyAck = Logic(name: 'dly_ack_q');
    Sequential(clk, reset: reset, [
      dlyAck < 0,
      If.block([
        Iff(dlyIdle & d.dlyReq, [
          dlySt < 1,
          dlyRankQ < (multi ? d.dlyRank : Const(0)),
          dlyLaneQ < d.dlyLane,
          dlyRdQ < isRdSel,
          dlyWrQ < isWrSel,
        ]),
        ElseIf(dlySt.eq(1) & dlyRdQ & rdHold, []),
        ElseIf(dlySt.eq(4), [dlySt < 5, dlyAck < 1]),
        ElseIf(dlySt.eq(5), [
          If(~d.dlyReq, then: [dlySt < 0]),
        ]),
        ElseIf(dlySt.neq(0), [dlySt < dlySt + 1]),
      ]),
    ]);
    d.dlyAck <= dlyAck;
    // Read delays load in state 1. Write delays load in state 3, so the
    // fine taps reach the pins with the lane shift, which is registered.
    final dlyLoadNow = dlySt.eq(1) & ~rdHold;
    final dlyWrLoadNow = dlySt.eq(3);
    final noReload = fault == Ddr3PhyXilinxFault.noRankReload;

    // Read rank in effect at the IDELAYE2, from dfi_rddata_cs a cycle late.
    final en0 = d.rddataEn;
    final enPrev = Logic(name: 'rd_en_prev');
    Sequential(clk, reset: reset, [enPrev < en0[3]]);
    final first = [
      for (var q = 0; q < 4; q++) en0[q] & ~(q == 0 ? enPrev : en0[q - 1]),
    ].rconcat().named('rd_first');
    Logic csAtFirstEn(Logic en, Logic cs) {
      if (!multi) return Const(0);
      var r = cs.getRange(3 * rw, 4 * rw);
      for (var q = 2; q >= 0; q--) {
        r = mux<Logic>(en[q], cs.getRange(q * rw, (q + 1) * rw), r);
      }
      return r;
    }

    final enD = <Logic>[en0];
    final csD = <Logic>[d.rddataCs];
    final firstD = <Logic>[first];
    for (var i = 1; i <= outCycle; i++) {
      enD.add(reg(enD.last, 'rd_en_d$i'));
      csD.add(reg(csD.last, 'rd_cs_d$i'));
      firstD.add(reg(firstD.last, 'rd_first_d$i'));
    }
    rdBusy <= enD.map((e) => e.or()).reduce((a, b) => a | b);
    final rActive = Logic(name: 'rd_rank', width: rw);
    final rLd = Logic(name: 'rd_ld');
    // With read slack the data can come a word earlier, so the load is a
    // cycle earlier too.
    final sw = 1 - p.readSlack;
    final rdNew = csAtFirstEn(enD[sw], csD[sw]).named('rd_rank_new');
    final rdSwitch = noReload || !multi
        ? Const(0)
        : (enD[sw].or() & rdNew.neq(rActive)).named('rd_switch');
    Sequential(clk, reset: reset, [
      If(rdSwitch, then: [rActive < rdNew]),
      rLd <
          rdSwitch |
              (dlyLoadNow & dlyRdQ & (multi ? dlyRankQ.eq(rActive) : Const(1))),
    ]);

    // IDELAYE2 values of the rank in effect.
    Logic pickR(List<Logic> l, int perLane, int lane, int bit, Logic rank) {
      if (!multi) return l[lane * perLane + bit];
      return mux<Logic>(
        rank[0],
        l[(lanes + lane) * perLane + bit],
        l[lane * perLane + bit],
      );
    }

    // Read capture codes per rank: the coarse gate step of each lane, its
    // fine step, and per DQ the capture shift: coarse plus the whole beats
    // its IDELAYE2 moves it past the DQS sample point,
    // floor((dq taps - fine taps + half tCK / 2) / half tCK). One unit makes
    // them for the lane of a read delay request in state 1, so the read
    // path only picks a registered code.
    final ht2 = p.halfTaps;
    final fineMax = (fs - 1) * p.fineTaps;
    final shW = _bits(geo.shMax + 1);
    final fw = _bits(fs);
    final ex0 = -geo.extraMin;
    final fineQ = [
      for (var i = 0; i < ranks * lanes; i++)
        Logic(name: 'rd_fine_$i', width: fw),
    ];
    final coarseQ = [
      for (var i = 0; i < ranks * lanes; i++)
        Logic(name: 'rd_coarse_$i', width: shW),
    ];
    final codeQ = [
      for (var i = 0; i < ranks * dw; i++)
        Logic(name: 'rd_code_$i', width: shW),
    ];
    final ruIdx =
        ((multi ? dlyRankQ.zeroExtend(8) * k(lanes, 8) : k(0, 8)) +
                dlyLaneQ.zeroExtend(8))
            .named('ru_idx');
    final ruGate = ddr3Pick(gate, ruIdx).named('ru_gate');
    final ruDqs = ddr3Pick(rdDqs, ruIdx).named('ru_dqs');
    final ruCoarse = gateCoarse(ruGate).zeroExtend(shW).named('ru_coarse');
    final ruFine = gateFine(ruGate).named('ru_fine');
    final ruFineTaps = (ruFine.zeroExtend(7) * k(p.fineTaps, 7)).named(
      'ru_fine_taps',
    );
    final ruCodes = <Logic>[];
    for (var b = 0; b < 8; b++) {
      final dq = ddr3Pick([
        for (var i = 0; i < ranks * lanes; i++) rdDq[i * 8 + b],
      ], ruIdx);
      final t = mux<Logic>(dq.gt(ruDqs), k(0, 5), ruDqs - dq).zeroExtend(7);
      // v = t - fine + half / 2 + the most fine taps, never below 0.
      final v = (t + k(ht2 ~/ 2 + fineMax, 7) - ruFineTaps).named('ru_v_$b');
      var ex = k(0, shW);
      for (var m = geo.extraMin + 1; m <= geo.extraMax; m++) {
        ex = ex + v.gte(m * ht2 + fineMax).zeroExtend(shW);
      }
      if (fault == Ddr3PhyXilinxFault.fixedGate) ex = k(ex0, shW);
      ruCodes.add((ruCoarse + ex).named('ru_code_$b'));
    }
    final ruWrite = (dlySt.eq(1) & dlyRdQ & ~rdHold).named('ru_write');
    Sequential(
      clk,
      reset: reset,
      resetValues: {for (final q in codeQ) q: ex0},
      [
        for (var i = 0; i < ranks * lanes; i++)
          If(
            ruWrite & ruIdx.eq(i),
            then: [
              fineQ[i] < ruFine,
              coarseQ[i] < ruCoarse,
              for (var b = 0; b < 8; b++) codeQ[i * 8 + b] < ruCodes[b],
            ],
          ),
      ],
    );

    final idlyDqCnt = <Logic>[];
    final idlyDqsCnt = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      final dqs = pickR(rdDqs, 1, l, 0, rActive);
      // DQS is sampled at the fine gate step, so the gate sees a clean DQS
      // at some step whatever the round trip phase.
      idlyDqsCnt.add(
        (fault == Ddr3PhyXilinxFault.fixedGate
                ? dqs
                : pickR(fineQ, 1, l, 0, rActive).zeroExtend(5) *
                      k(p.fineTaps, 5))
            .named('idly_dqs_cnt_$l'),
      );
      for (var b = 0; b < 8; b++) {
        final dq = pickR(rdDq, 8, l, b, rActive);
        idlyDqCnt.add(
          mux<Logic>(dq.gt(dqs), k(0, 5), dqs - dq).named('idly_dq_cnt_$l$b'),
        );
      }
    }

    // Write stream: the seam word now, then two words back. Beat j of a word
    // is phase j / 2, half j % 2.
    final wlEn = d.wrlvlEn;
    final wlStb = d.wrlvlStrobe;
    final enBeats = [for (var j = 0; j < 8; j++) d.wrdataEn[j >> 1]].rconcat();
    final stbBeats = [
      for (var j = 0; j < 8; j++) j == 1 ? wlStb & wlEn : Const(0),
    ].rconcat();
    final dqBeats = <Logic>[];
    final dmBeats = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      dqBeats.add(
        [
          for (var j = 0; j < 8; j++)
            d.wrdata.getRange(
              (j >> 1) * 2 * dw + (j & 1) * dw + l * 8,
              (j >> 1) * 2 * dw + (j & 1) * dw + l * 8 + 8,
            ),
        ].rconcat(),
      );
      dmBeats.add(
        [
          for (var j = 0; j < 8; j++)
            d.wrdataMask[(j >> 1) * 2 * lanes + (j & 1) * lanes + l],
        ].rconcat(),
      );
    }
    final en1 = reg(enBeats, 'w_en_1');
    final en2 = reg(en1, 'w_en_2');
    // Leveling drives DQS for whole cycles with no lane shift, so DQS turns
    // on and off with the commands.
    final lvl1 = reg(wlEn, 'w_lvl_1');
    final stb1 = reg(stbBeats, 'w_stb_1');
    final stb2 = reg(stb1, 'w_stb_2');
    final enS = [en2, en1, enBeats].rconcat().named('w_en_s');
    final stbS = [stb2, stb1, stbBeats].rconcat().named('w_stb_s');
    final dqsOeS = [
      for (var j = 0; j < 24; j++)
        enS[j] |
            (j < 23 ? enS[j + 1] : Const(0)) |
            (j > 0 ? enS[j - 1] : Const(0)),
    ].rconcat().named('w_dqs_oe_s');
    final dqsValS = [
      for (var j = 0; j < 24; j++) (j.isOdd ? enS[j] : Const(0)) | stbS[j],
    ].rconcat().named('w_dqs_val_s');

    // Burst starts and the rank of each write burst, from the WR commands.
    final enCnt = Logic(name: 'w_en_cnt', width: 2);
    var cb = enCnt;
    final starts = <Logic>[];
    for (var q = 0; q < 4; q++) {
      starts.add(d.wrdataEn[q] & cb.eq(0));
      cb = mux<Logic>(d.wrdataEn[q], cb + 1, k(0, 2));
    }
    Sequential(clk, reset: reset, [enCnt < cb]);
    final startAny = orAll(starts).named('w_start');
    // Phase of the burst start, 0 to 3.
    var startPh = k(3, 2);
    for (var q = 2; q >= 0; q--) {
      startPh = mux<Logic>(starts[q], k(q, 2), startPh);
    }
    startPh = startPh.named('w_start_phase');

    final fifoErr = Logic(name: 'w_fifo_err');
    Logic popRank = Const(0, width: rw);
    if (multi) {
      final wrCmd = [
        for (var q = 0; q < 4; q++)
          d.rasN[q] &
              ~d.casN[q] &
              ~d.weN[q] &
              ~d.csN.getRange(2 * q, 2 * q + 2).and(),
      ];
      final push = orAll(wrCmd).named('w_push');
      final pushRank = orAll([
        for (var q = 0; q < 4; q++) wrCmd[q] & d.csN[2 * q],
      ]).named('w_push_rank');
      final fq = [for (var i = 0; i < 4; i++) Logic(name: 'w_fifo_$i')];
      final wp = Logic(name: 'w_fifo_wp', width: 2);
      final rp = Logic(name: 'w_fifo_rp', width: 2);
      final cnt = Logic(name: 'w_fifo_n', width: 3);
      popRank = ddr3Pick(fq, rp).named('w_pop_rank');
      final pop = startAny;
      Sequential(clk, reset: reset, [
        If(
          push,
          then: [
            for (var i = 0; i < 4; i++) If(wp.eq(i), then: [fq[i] < pushRank]),
            wp < wp + 1,
          ],
        ),
        If(pop, then: [rp < rp + 1]),
        cnt <
            cnt +
                mux<Logic>(push, k(1, 3), k(0, 3)) -
                mux<Logic>(pop, k(1, 3), k(0, 3)),
        If(
          (pop & cnt.eq(0) & ~push) | (push & ~pop & cnt.eq(4)),
          then: [fifoErr < 1],
        ),
      ]);
    } else {
      Sequential(clk, reset: reset, [fifoErr < 0]);
    }

    // Last writeDqs rank, for write leveling.
    final wlRank = Logic(name: 'wl_rank', width: rw);
    Sequential(clk, reset: reset, [
      If(dlyTake & selIs(Ddr3DlySel.writeDqs), then: [wlRank < dlyRank]),
    ]);

    // Per lane: the rank whose shift the output uses, and the rank whose
    // ODELAYE2 values are in effect, 2 cycles later.
    final dqD = <Logic>[];
    final dmD = <Logic>[];
    final dqsD = <Logic>[];
    final dqT = <Logic>[];
    final dqsT = <Logic>[];
    final odlyLd = <Logic>[];
    final odlyDqCnt = <Logic>[];
    final odlyDmCnt = <Logic>[];
    final odlyDqsCnt = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      final dqx1 = reg(dqBeats[l], 'w_dq_1_$l');
      final dqx2 = reg(dqx1, 'w_dq_2_$l');
      final dmx1 = reg(dmBeats[l], 'w_dm_1_$l');
      final dmx2 = reg(dmx1, 'w_dm_2_$l');
      final dqS = [dqx2, dqx1, dqBeats[l]].rconcat();
      final dmS = [dmx2, dmx1, dmBeats[l]].rconcat();

      Logic shiftOfRank(Logic r) =>
          multi ? mux<Logic>(r[0], shiftOf[lanes + l], shiftOf[l]) : shiftOf[l];
      Logic ohOfRank(Logic r) =>
          multi ? mux<Logic>(r[0], shiftOh[lanes + l], shiftOh[l]) : shiftOh[l];

      final sRank = Logic(name: 'w_srank_$l', width: rw);
      final wActive = Logic(name: 'w_arank_$l', width: rw);
      final pend = Logic(name: 'w_pend_$l');
      final pRank = Logic(name: 'w_prank_$l', width: rw);
      final pCnt = Logic(name: 'w_pcnt_$l', width: 2);
      final ldT = Logic(name: 'w_ldt_$l');
      final ldQ = Logic(name: 'w_ld_$l');
      Logic sNow;
      if (multi && hp) {
        // The new burst's first DQS beat is beat 2 x phase - 1 + shift of
        // the word now: f = -1, 0 or 1 words on.
        final bNew = shiftOfRank(popRank);
        final x = (startPh.zeroExtend(5) << 1) + bNew.zeroExtend(5);
        final fNeg = x.eq(0);
        final fOne = x.gte(9);
        final cur = mux<Logic>(pend, pRank, sRank);
        final want = noReload
            ? Const(0)
            : (startAny & popRank.neq(cur)).named('w_want_$l');
        final lvlWant = noReload
            ? Const(0)
            : (wlEn & ~pend & ~startAny & wlRank.neq(sRank)).named(
                'w_lvl_want_$l',
              );
        final now = (want & fNeg) | (pend & pCnt.eq(0)) | lvlWant;
        final nowRank = mux<Logic>(
          want & fNeg,
          popRank,
          mux<Logic>(lvlWant, wlRank, pRank),
        );
        sNow = mux<Logic>(now, nowRank, sRank).named('w_srank_now_$l');
        Sequential(clk, reset: reset, [
          If.block([
            Iff(want & ~fNeg, [
              pend < 1,
              pRank < popRank,
              pCnt < mux<Logic>(fOne, k(1, 2), k(0, 2)),
            ]),
            ElseIf(pend & pCnt.eq(0), [pend < 0]),
            ElseIf(pend, [pCnt < pCnt - 1]),
          ]),
          sRank < sNow,
          ldT < now,
          If(ldT, then: [wActive < sRank]),
          ldQ < ldT | (dlyWrLoadNow & dlyWrQ & dlyRankQ.eq(wActive)),
        ]);
      } else {
        sNow = Const(0, width: rw);
        Sequential(clk, reset: reset, [
          sRank < 0,
          wActive < 0,
          pend < 0,
          pRank < 0,
          pCnt < 0,
          ldT < 0,
          ldQ < (hp ? dlyWrLoadNow & dlyWrQ : Const(0)),
        ]);
      }
      odlyLd.add(ldQ);

      // Output word: beat i is stream beat 8 + i - shift.
      final oh = ohOfRank(sNow).named('w_shift_oh_$l');
      Logic window(Logic s, int bpb) => [
        for (var v = 0; v < 8; v++)
          s.getRange((8 - v) * bpb, (16 - v) * bpb) & oh[v].replicate(8 * bpb),
      ].reduce((a, b) => a | b);

      final enW = window(enS, 1).named('w_en_win_$l');
      final dqW = window(dqS, 8);
      final dmW = window(dmS, 1);
      final dqsOeW = window(dqsOeS, 1);
      final dqsValW = window(dqsValS, 1);
      dqD.add(reg(dqW, 'dq_d_$l'));
      dmD.add(reg(dmW & enW, 'dm_d_$l'));
      dqsD.add(reg(dqsValW, 'dqs_d_$l'));
      // On HP the ODELAYE2 delays the data but not the tristate, so the
      // drive holds one cycle more for the delayed end of a burst.
      final dqOe = enW.or().named('dq_oe_$l');
      final dqsOe = dqsOeW.or().named('dqs_oe_$l');
      final dqHold = hp ? reg(dqOe, 'dq_oe_hold_$l') : Const(0);
      final dqsHold = hp ? reg(dqsOe, 'dqs_oe_hold_$l') : Const(0);
      dqT.add(reg(~(dqOe | dqHold), 'dq_t_$l', init: 1));
      dqsT.add(reg(~(dqsOe | dqsHold | lvl1), 'dqs_t_$l', init: 1));

      if (hp) {
        final i0 = l;
        final i1 = lanes + l;
        Logic pickW(List<Logic> v, int per, int bit) => multi
            ? mux<Logic>(wActive[0], v[i1 * per + bit], v[i0 * per + bit])
            : v[i0 * per + bit];
        final cc = multi
            ? mux<Logic>(wActive[0], coarseOf[i1], coarseOf[i0])
            : coarseOf[i0];
        final sub = mux<Logic>(
          cc[1],
          mux<Logic>(cc[0], k(3 * ht, 8), k(2 * ht, 8)),
          mux<Logic>(cc[0], k(ht, 8), k(0, 8)),
        ).named('w_csub_$l');
        odlyDqsCnt.add(
          satFineDyn(pickW(wrDqs, 1, 0), sub).named('odly_dqs_cnt_$l'),
        );
        final subQ = (sub + k(p.quarterTaps, 8)).named('w_qsub_$l');
        for (var bit = 0; bit < 8; bit++) {
          odlyDqCnt.add(
            satFineDyn(pickW(wrDq, 9, bit), subQ).named('odly_dq_cnt_$l$bit'),
          );
        }
        odlyDmCnt.add(satFineDyn(pickW(wrDq, 9, 8), subQ).named('odly_dm_$l'));
      }
    }

    // Read data: words of the ISERDESE2, the newest first in [qDq].
    final qDq = Logic(name: 'q_dq', width: dw * 8);
    final qDqs = Logic(name: 'q_dqs', width: lanes * 8);
    final yDq = <Logic>[qDq];
    final yDqs = <Logic>[qDqs];
    for (var i = 1; i < hist; i++) {
      yDq.add(reg(yDq.last, 'y_dq_$i'));
      yDqs.add(reg(yDqs.last, 'y_dqs_$i'));
    }
    final enO = enD[outCycle];
    final firstO = firstD[outCycle];
    final rdOut = <Logic>[for (var q = 0; q < 4; q++) Logic(width: 2 * dw)];
    final rdBeats = List.generate(4, (_) => List.generate(2, (_) => <Logic>[]));
    final resp = <Logic>[];
    // Codes of the rank of the read, picked a cycle early and registered.
    final rankPre = csAtFirstEn(
      enD[outCycle - 1],
      csD[outCycle - 1],
    ).named('rd_rank_pre');
    Logic pickCode(List<Logic> v, int i, int per) => reg(
      multi ? mux<Logic>(rankPre[0], v[per + i], v[i]) : v[i],
      '${v[i].name}_sel',
    );
    // The code shifts the words: a barrel shifter of log2 stages.
    Logic select(Logic z, Logic code, int base, int n) =>
        (z >>> code).getRange(base, base + n);

    for (var l = 0; l < lanes; l++) {
      for (var bit = 0; bit < 8; bit++) {
        final pin = l * 8 + bit;
        final code = pickCode(codeQ, pin, dw);
        final z = [
          for (var i = hist - 1; i >= 0; i--)
            yDq[i].getRange(pin * 8, pin * 8 + 8),
        ].rconcat();
        final sv = select(z, code, 8 + geo.extraMin, 8);
        for (var q = 0; q < 4; q++) {
          for (var h = 0; h < 2; h++) {
            rdBeats[q][h].add(sv[2 * q + h]);
          }
        }
      }
      final zs = [
        for (var i = hist - 1; i >= 0; i--) yDqs[i].getRange(l * 8, l * 8 + 8),
      ].rconcat();
      final s = select(
        zs,
        pickCode(coarseQ, l, lanes),
        6,
        10,
      ).named('rd_dqs_s_$l');
      final ok = [
        for (var q = 0; q < 4; q++)
          ~enO[q] |
              (s[2 + 2 * q] &
                  ~s[3 + 2 * q] &
                  (~firstO[q] | (~s[2 * q] & ~s[1 + 2 * q]))),
      ];
      resp.add(andAll(ok) & enO.or());
    }
    for (var q = 0; q < 4; q++) {
      rdOut[q] <= [rdBeats[q][0].rconcat(), rdBeats[q][1].rconcat()].rconcat();
    }
    d.rddata <= reg(rdOut.rconcat(), 'rd_data_q');
    d.rddataValid <= reg(enO, 'rd_valid_q');
    d.rdlvlResp <= reg(resp.rconcat(), 'rd_resp_q');

    // Write leveling: sample DQ0 of each lane a fixed time after the
    // strobe.
    final wlWait = 8 + (3 + p.tWloSlots + 3) ~/ 4;
    final wlCnt = Logic(name: 'wl_cnt', width: _bits(wlWait + 1));
    final wlValid = Logic(name: 'wl_valid_q');
    final wlResp = Logic(name: 'wl_resp_q', width: lanes);
    final wlSample = [
      for (var l = 0; l < lanes; l++) qDq[l * 64 + 7],
    ].rconcat();
    Sequential(clk, reset: reset, [
      wlValid < 0,
      If.block([
        Iff(wlCnt.eq(0) & wlStb & wlEn, [wlCnt < wlWait]),
        ElseIf(wlCnt.eq(1), [wlCnt < 0, wlValid < 1, wlResp < wlSample]),
        ElseIf(wlCnt.neq(0), [wlCnt < wlCnt - 1]),
      ]),
    ]);
    d.wrlvlResp <= wlResp;
    d.wrlvlRespValid <= wlValid;
    d.ctrlupdAck <= Const(0);
    d.phyupdReq <= Const(0);

    // Init: IDELAYCTRL RDY through two flops. With no RDY in time the PHY
    // flags it and never completes init, so the controller init times out.
    // IDELAYCTRL RST: high in reset and while the reference is not locked,
    // then for idelayRstCycles more.
    // The lock comes from the clock tree, so two flops first.
    final locked = clocks?.locked == null
        ? Const(1)
        : reg(reg(clocks!.locked!, 'locked_s1'), 'locked_s2');
    final rstW = _bits(p.idelayRstCycles + 1);
    final rstCnt = Logic(name: 'idelay_rst_cnt', width: rstW);
    Sequential(
      clk,
      reset: reset,
      resetValues: {rstCnt: p.idelayRstCycles},
      [
        rstCnt <
            mux<Logic>(
              ~locked,
              Const(p.idelayRstCycles, width: rstW),
              mux<Logic>(rstCnt.eq(0), rstCnt, rstCnt - 1),
            ),
      ],
    );
    final idelayRst = (reset | rstCnt.neq(0)).named('idelay_rst');
    final rdy = Logic(name: 'idelay_rdy');
    final rdy1 = reg(rdy, 'rdy_s1');
    final rdy2 = reg(rdy1, 'rdy_s2');
    final initT = Logic(name: 'init_count', width: _bits(p.rdyTimeout + 1));
    final timeout = Logic(name: 'init_timeout');
    final initDone = Logic(name: 'init_done');
    final rdySeen = Logic(name: 'rdy_seen');
    final rdyLost = Logic(name: 'rdy_lost');
    Sequential(clk, reset: reset, [
      If(
        d.initStart & ~rdy2 & ~timeout,
        then: [
          If(
            initT.eq(p.rdyTimeout),
            then: [timeout < 1],
            orElse: [initT < initT + 1],
          ),
        ],
      ),
      initDone < d.initStart & rdy2 & ~timeout,
      If(rdySeen & ~rdy2, then: [rdyLost < 1]),
      If(rdy2, then: [rdySeen < 1]),
    ]);
    d.initComplete <= initDone;
    addOutput('phy_init_timeout') <= timeout;
    addOutput('phy_idelay_rdy') <= rdy2;
    addOutput('phy_rdy_lost') <= rdyLost;
    addOutput('phy_rank_fifo_err') <= fifoErr;
    // Sticky: a read started while a read delay request was pending and not
    // yet loaded.
    final overlap = Logic(name: 'dly_overlap');
    Sequential(clk, reset: reset, [
      If(
        first.or() &
            ((dlySt.eq(1) & dlyRdQ) | (dlySt.eq(0) & d.dlyReq & isRdSel)),
        then: [overlap < 1],
      ),
    ]);
    addOutput('phy_dly_overlap') <= overlap;

    final wire = _Wiring(
      cmdWords: cmdWords,
      dqD: dqD,
      dmD: dmD,
      dqsD: dqsD,
      dqT: dqT,
      dqsT: dqsT,
      idlyLd: rLd,
      idlyDqCnt: idlyDqCnt,
      idlyDqsCnt: idlyDqsCnt,
      odlyLd: odlyLd,
      odlyDqCnt: odlyDqCnt,
      odlyDmCnt: odlyDmCnt,
      odlyDqsCnt: odlyDqsCnt,
      qDq: qDq,
      qDqs: qDqs,
      rdy: rdy,
      idelayRst: idelayRst,
    );
    if (standIn) {
      _standInPorts(wire);
    } else {
      _primitives(clk, reset, wire, clocks!, pads!);
    }
  }

  void _standInPorts(_Wiring w) {
    final c = dfiConfig;
    for (final e in w.cmdWords.entries) {
      addOutput('sim_${e.key}', width: 4 * e.value.length) <= e.value.rconcat();
    }
    addOutput('sim_dq_d', width: c.dataWidth * 8) <=
        [
          for (var l = 0; l < c.lanes; l++)
            for (var b = 0; b < 8; b++)
              [for (var j = 0; j < 8; j++) w.dqD[l][8 * j + b]].rconcat(),
        ].rconcat();
    addOutput('sim_dm_d', width: c.lanes * 8) <= w.dmD.rconcat();
    addOutput('sim_dqs_d', width: c.lanes * 8) <= w.dqsD.rconcat();
    addOutput('sim_dq_t', width: c.lanes) <= w.dqT.rconcat();
    addOutput('sim_dqs_t', width: c.lanes) <= w.dqsT.rconcat();
    addOutput('sim_idelay_ld') <= w.idlyLd;
    addOutput('sim_idelay_dq_cnt', width: c.dataWidth * 5) <=
        w.idlyDqCnt.rconcat();
    addOutput('sim_idelay_dqs_cnt', width: c.lanes * 5) <=
        w.idlyDqsCnt.rconcat();
    if (config.hasOdelay) {
      addOutput('sim_odelay_ld', width: c.lanes) <= w.odlyLd.rconcat();
      addOutput('sim_odelay_dq_cnt', width: c.dataWidth * 5) <=
          w.odlyDqCnt.rconcat();
      addOutput('sim_odelay_dm_cnt', width: c.lanes * 5) <=
          w.odlyDmCnt.rconcat();
      addOutput('sim_odelay_dqs_cnt', width: c.lanes * 5) <=
          w.odlyDqsCnt.rconcat();
    }
    w.qDq <=
        addInput(
          'sim_dq_q',
          Logic(width: c.dataWidth * 8),
          width: c.dataWidth * 8,
        );
    w.qDqs <=
        addInput('sim_dqs_q', Logic(width: c.lanes * 8), width: c.lanes * 8);
    w.rdy <= addInput('sim_idelay_rdy', Logic());
    addOutput('sim_idelay_rst') <= w.idelayRst;
  }

  void _primitives(
    Logic clk,
    Logic reset,
    _Wiring w,
    Ddr3PhyXilinxClocks clocks,
    Ddr3XilinxPads pads,
  ) {
    final c = dfiConfig;
    final hp = config.hasOdelay;
    final ref = config.refClkMhz.toDouble();
    final dqIo = addInOut('ddr3_dq', pads.dq, width: c.dataWidth);
    final dqsPIo = addInOut('ddr3_dqs_p', pads.dqsP, width: c.lanes);
    final dqsNIo = addInOut('ddr3_dqs_n', pads.dqsN, width: c.lanes);

    // One CK serializer and one OBUFDS per rank, as a SODIMM has a CK pair
    // for each rank.
    final ckP = <Logic>[];
    final ckN = <Logic>[];
    for (var r = 0; r < c.ranks; r++) {
      final sfx = c.ranks == 1 ? '' : '_$r';
      final ckSer = XilinxOserdese2(
        clk: clocks.ck,
        clkdiv: clk,
        d: [for (var j = 0; j < 8; j++) Const(j & 1)],
        hasTristate: false,
        rst: reset,
        name: 'ck_oserdes$sfx',
      );
      final ckBuf = XilinxObufds(i: ckSer.oq, name: 'ck_obufds$sfx');
      ckP.add(ckBuf.o);
      ckN.add(ckBuf.ob);
    }
    addOutput('ddr3_ck_p', width: c.ranks) <= ckP.rconcat();
    addOutput('ddr3_ck_n', width: c.ranks) <= ckN.rconcat();

    const high = {'cs_n', 'ras_n', 'cas_n', 'we_n'};
    for (final e in w.cmdWords.entries) {
      final outs = <Logic>[];
      for (var i = 0; i < e.value.length; i++) {
        final word = e.value[i];
        final ser = XilinxOserdese2(
          clk: clocks.ck,
          clkdiv: clk,
          d: [for (var s = 0; s < 4; s++) word[s]],
          dataRateOq: 'SDR',
          dataWidth: 4,
          hasTristate: false,
          initOq: high.contains(e.key) ? "1'b1" : "1'b0",
          rst: reset,
          name: '${e.key}_oserdes_$i',
        );
        outs.add(XilinxObuf(i: ser.oq, name: '${e.key}_obuf_$i').o);
      }
      addOutput('ddr3_${e.key}', width: outs.length) <= outs.rconcat();
    }

    Logic odelay(
      Logic v,
      Logic ld,
      Logic cnt,
      String n, {
      bool clock = false,
    }) => XilinxOdelaye2(
      odatain: v,
      odelayType: 'VAR_LOAD',
      c: clk,
      ld: ld,
      cntValueIn: cnt,
      refClkFrequency: ref,
      iodelayGroup: config.iodelayGroup,
      signalPattern: clock ? 'CLOCK' : 'DATA',
      name: n,
    ).dataout;

    List<Logic> capture(Logic pad, Logic cnt, String n, {bool clock = false}) {
      final idl = XilinxIdelaye2(
        idatain: pad,
        idelayType: 'VAR_LOAD',
        c: clk,
        ld: w.idlyLd,
        cntValueIn: cnt,
        refClkFrequency: ref,
        iodelayGroup: config.iodelayGroup,
        signalPattern: clock ? 'CLOCK' : 'DATA',
        name: '${n}_idelay',
      );
      final ser = XilinxIserdese2(
        clk: clocks.ck,
        clkb: clocks.ck,
        clkdiv: clk,
        ddly: idl.dataout,
        bitslip: Const(0),
        rst: reset,
        dataWidth: 8,
        name: '${n}_iserdes',
      );
      return iserdesBeats((q) => ser.output('Q$q'));
    }

    final qDq = <Logic>[];
    final qDqs = <Logic>[];
    final dm = <Logic>[];
    for (var l = 0; l < c.lanes; l++) {
      for (var b = 0; b < 8; b++) {
        final pin = l * 8 + b;
        final ser = XilinxOserdese2(
          clk: clocks.ck90,
          clkdiv: clk,
          d: oserdesD(
            [for (var j = 0; j < 8; j++) w.dqD[l][8 * j + b]].rconcat(),
          ),
          t1: w.dqT[l],
          dataRateTq: 'SDR',
          rst: reset,
          name: 'dq_oserdes_$pin',
        );
        final out = hp
            ? odelay(ser.oq, w.odlyLd[l], w.odlyDqCnt[pin], 'dq_odelay_$pin')
            : ser.oq;
        final iob = XilinxIobuf(
          i: out,
          t: ser.tq,
          io: dqIo[pin],
          name: 'dq_iobuf_$pin',
        );
        qDq.addAll(capture(iob.o, w.idlyDqCnt[pin], 'dq_$pin'));
      }
      final sDqs = XilinxOserdese2(
        clk: clocks.ck,
        clkdiv: clk,
        d: oserdesD(w.dqsD[l]),
        t1: w.dqsT[l],
        dataRateTq: 'SDR',
        rst: reset,
        name: 'dqs_oserdes_$l',
      );
      final dqsOut = hp
          ? odelay(
              sDqs.oq,
              w.odlyLd[l],
              w.odlyDqsCnt[l],
              'dqs_odelay_$l',
              clock: true,
            )
          : sDqs.oq;
      final iobds = XilinxIobufds(
        i: dqsOut,
        t: sDqs.tq,
        io: dqsPIo[l],
        iob: dqsNIo[l],
        name: 'dqs_iobufds_$l',
      );
      qDqs.addAll(capture(iobds.o, w.idlyDqsCnt[l], 'dqs_$l', clock: true));

      final sDm = XilinxOserdese2(
        clk: clocks.ck90,
        clkdiv: clk,
        d: oserdesD(w.dmD[l]),
        hasTristate: false,
        rst: reset,
        name: 'dm_oserdes_$l',
      );
      final dmOut = hp
          ? odelay(sDm.oq, w.odlyLd[l], w.odlyDmCnt[l], 'dm_odelay_$l')
          : sDm.oq;
      dm.add(XilinxObuf(i: dmOut, name: 'dm_obuf_$l').o);
    }
    addOutput('ddr3_dm', width: c.lanes) <= dm.rconcat();
    w.qDq <= qDq.rconcat();
    w.qDqs <= qDqs.rconcat();
    w.rdy <=
        [
          for (var b = 0; b < config.idelayBanks; b++)
            XilinxIdelayctrl(
              refclk: clocks.ref,
              rst: w.idelayRst,
              iodelayGroup: config.iodelayGroup,
              loc: config.idelayLocs.isEmpty ? null : config.idelayLocs[b],
              name: 'idelayctrl_$b',
            ).rdy,
        ].reduce((a, b) => a & b);
  }
}

/// Read capture geometry. Beats count from the nominal first beat of a
/// burst at the pins. The gate value g is 12 fine steps per coarse step:
/// c = g / 12 delays the capture by c beats, less 8 per slack
/// word, and each bit moves by extra beats for its IDELAYE2.
class _ReadGeo {
  final int extraMin;
  final int extraMax;
  final int rtLo;
  final int rtHi;
  final int shMax;
  final int hist;
  final int outCycle;

  factory _ReadGeo(Ddr3PhyXilinxConfig p, int gateTaps) {
    final s = p.readSlack;
    final ht = p.halfTaps;
    const fs = Ddr3PhyXilinxConfig.fineSteps;
    final cMax = gateTaps ~/ fs - 1;
    final exMin = ((ht ~/ 2 - (fs - 1) * p.fineTaps) / ht).floor();
    final exMax = ((31 + ht ~/ 2) / ht).floor();
    final shMax = cMax + exMax - exMin;
    // Words from the one before the nominal word, less the slack word, to
    // the last beat a capture can take.
    final hist = (15 + cMax + exMax) ~/ 8 + 1;
    final outCycle =
        Ddr3PhyXilinx.pinCycles -
        1 -
        s +
        hist -
        1 +
        Ddr3PhyXilinx.iserdesCycles;
    return _ReadGeo._(
      exMin,
      exMax,
      exMin - 8 * s,
      cMax - 8 * s + exMax,
      shMax,
      hist,
      outCycle,
    );
  }

  _ReadGeo._(
    this.extraMin,
    this.extraMax,
    this.rtLo,
    this.rtHi,
    this.shMax,
    this.hist,
    this.outCycle,
  );
}

class _Wiring {
  final Map<String, List<Logic>> cmdWords;
  final List<Logic> dqD;
  final List<Logic> dmD;
  final List<Logic> dqsD;
  final List<Logic> dqT;
  final List<Logic> dqsT;
  final Logic idlyLd;
  final List<Logic> idlyDqCnt;
  final List<Logic> idlyDqsCnt;
  final List<Logic> odlyLd;
  final List<Logic> odlyDqCnt;
  final List<Logic> odlyDmCnt;
  final List<Logic> odlyDqsCnt;
  final Logic qDq;
  final Logic qDqs;
  final Logic rdy;
  final Logic idelayRst;

  _Wiring({
    required this.cmdWords,
    required this.dqD,
    required this.dmD,
    required this.dqsD,
    required this.dqT,
    required this.dqsT,
    required this.idlyLd,
    required this.idlyDqCnt,
    required this.idlyDqsCnt,
    required this.odlyLd,
    required this.odlyDqCnt,
    required this.odlyDmCnt,
    required this.odlyDqsCnt,
    required this.qDq,
    required this.qDqs,
    required this.rdy,
    required this.idelayRst,
  });
}
