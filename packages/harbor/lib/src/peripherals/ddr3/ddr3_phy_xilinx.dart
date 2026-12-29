/// DDR3 PHY for 7-series HR and HP banks behind the DFI seam.
library;

import 'package:rohd/rohd.dart';

import '../../blackbox/xilinx/xilinx.dart';
import '../../clock/cdc.dart' show harborMarkSync;
import 'ddr3_bank_machine.dart' show ddr3AndOr, ddr3Pick;
import 'ddr3_config.dart';
import 'ddr3_dfi.dart';
import '../../soc/idelay_ctrl.dart';
import '../../soc/target.dart' show HarborPreserveRegisters;
import 'ddr3_train.dart' show Ddr3TrainRam;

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

  /// A lane sweep of a read delay request acks before its last pin has its
  /// code, and the code of that pin is not written.
  earlyCodeAck,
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

  /// An HR bank with no write delay lines whose `writeDqs` moves the whole
  /// lane write by half a tCK for each [halfTaps] taps, up to 3 steps, on
  /// top of the write latency. Training sweeps 32 taps of it, the phases 0
  /// and 1 at 3000 ps, and the write latency retry adds whole tCK, so a lane
  /// moves -1 to +1.5 tCK. Needs a write shift that is not fixed.
  final bool writePhase;

  /// Bring-up only: DM is 0 on every lane, so no byte is ever masked. A
  /// write with byte enables then writes whole bursts and a partial write
  /// changes bytes it must not. Calibration does not need DM on HR.
  final bool forceDmLow;

  /// Bring-up only: moves the DQ and DQS drive window of a write by -1, 0
  /// or +1 controller cycles against the data, with the data unchanged.
  /// [rdWrGapSlots] or [wrRdGapSlots] grows by a cycle on the side the
  /// drive moves to. With [alignedDqClkDiv], -1 puts logic in front of the
  /// falling edge drive flop, in a half cycle.
  final int writeDriveSlip;

  /// Bring-up only: drives DQ and DQS one cycle before and one cycle after
  /// the normal window. Both turnaround gaps grow by a cycle. With
  /// [alignedDqClkDiv] it puts logic in front of the falling edge drive
  /// flop, in a half cycle.
  final bool writeDriveWiden;

  /// Bring-up only: moves the DQS of a write, its D pattern and its drive,
  /// by -2, 0 or +2 beats (one tCK) against DQ, into the next or the last
  /// CLKDIV word as needed. DQS is clocked by CK, edge aligned with CLKDIV,
  /// and UG471 (OSERDESE2 latencies) says the latency can then vary by one
  /// cycle, while DQ on the 90 degree CK has the table latency.
  final int dqsBeatSlip;

  /// Clocks the DQ and DM OSERDESE2s with a CLKDIV whose edges are on CK90
  /// edges, as UG471 asks, from `ddr_clkdiv90_fast` (the controller clock
  /// at 112.5 degrees). The D words and T1 leave flops on the falling edge
  /// of the controller clock and go through one more register on that
  /// clock, which takes them 9.75 ns later. The DQ windows read 2 beats
  /// newer to keep DQ where an aligned CLKDIV at 22.5 degrees puts it.
  final bool alignedDqClkDiv;

  /// Takes `readDqBeat`: a capture beat field for each DQ. Off, the PHY
  /// acks `readDqBeat` with no change.
  final bool readBeat;

  /// Adds `phy_dbg_idelay_dq`, the IDELAYE2 tap of every DQ of every rank,
  /// rank 0 low, `phy_dbg_rd_code`, the capture code of every DQ of every
  /// rank, rank 0 low, and `phy_dbg_wr_last`, the DFI enables, data and masks
  /// of the last write: enables low, then the data of two cycles, then their
  /// masks. Also adds `phy_dbg_flags`, the sticky flags in one word.
  final bool deskewDump;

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
    this.writePhase = false,
    this.forceDmLow = false,
    this.writeDriveSlip = 0,
    this.writeDriveWiden = false,
    this.dqsBeatSlip = 0,
    this.alignedDqClkDiv = false,
    this.deskewDump = false,
    this.readBeat = false,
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

  /// The longest tCK whose fine gate steps fit in the 31 DQS taps.
  int get maxFineTckPs {
    final maxHalf = 8 * (31 ~/ (fineSteps - 1)) + 3;
    return (2 * maxHalf + 1) * tapPs - 1;
  }

  /// Half tCK steps of coarse gate that [maxRoundTripPs] and the fine gate
  /// steps take.
  int get gateReach {
    final half = tCkPs ~/ 2;
    return (maxRoundTripPs + (fineSteps - 1) * fineTaps * tapPs + half - 1) ~/
        half;
  }

  /// Half tCK beats that a full 31 tap delay line spans.
  int get lineBeats => (31 * tapPs + tCkPs ~/ 2 - 1) ~/ (tCkPs ~/ 2);

  /// tWLO in slots, 9 ns at most (JESD79-3F Table 68).
  int get tWloSlots => (9000 + tCkPs - 1) ~/ tCkPs;

  String get tag =>
      '${bank.name}_t${tCkPs}_r${refClkMhz}_y${rdyTimeout}_b${idelayBanks}'
      '_s${idelayRstCycles}_m${maxRoundTripPs}_k${readSlack}'
      '_f${fixedWriteShift ? 1 : 0}${writePhase ? '_wp' : ''}'
      '${forceDmLow ? '_dm0' : ''}'
      '${writeDriveSlip == 0 ? '' : '_ds$writeDriveSlip'}'
      '${writeDriveWiden ? '_dw' : ''}'
      '${dqsBeatSlip == 0 ? '' : '_qs$dqsBeatSlip'}'
      '${alignedDqClkDiv ? '_ad' : ''}${deskewDump ? '_dd' : ''}'
      '${readBeat ? '_rb' : ''}'
      '_$iodelayGroup'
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
            'above 31. The tCK must be $maxFineTckPs ps or less',
      );
    }
    if (gateReach > 8) {
      throw ArgumentError.value(
        maxRoundTripPs,
        'maxRoundTripPs',
        'needs $gateReach half tCK of gate, the coarse gate has 8',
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
    if (writeDriveSlip < -1 || writeDriveSlip > 1) {
      throw ArgumentError.value(
        writeDriveSlip,
        'writeDriveSlip',
        'not -1 to 1',
      );
    }
    if (dqsBeatSlip != 0 && dqsBeatSlip != 2 && dqsBeatSlip != -2) {
      throw ArgumentError.value(dqsBeatSlip, 'dqsBeatSlip', 'not -2, 0 or 2');
    }
    if (writePhase && (hasOdelay || fixedWriteShift)) {
      throw ArgumentError(
        'a write phase needs an HR bank and a write shift that is not fixed',
      );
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

  /// The CLKDIV of the DQ and DM OSERDESE2s with
  /// [Ddr3PhyXilinxConfig.alignedDqClkDiv].
  final Logic? clkDiv90;

  /// IDELAYCTRL reference, or null for a PHY that builds no IDELAYCTRL.
  final Logic? ref;

  final double refMhz;
  final double ckMhz;

  /// The clock tree is locked, so the reference clock is stable.
  final Logic? locked;

  const Ddr3PhyXilinxClocks({
    required this.ck,
    required this.ck90,
    this.ref,
    required this.refMhz,
    required this.ckMhz,
    this.locked,
    this.clkDiv90,
  });

  factory Ddr3PhyXilinxClocks.fromTree(XilinxDdr3Clocks t) =>
      Ddr3PhyXilinxClocks(
        ck: t.ddrCk,
        ck90: t.ddrCk90,
        clkDiv90: t.ddrClkDiv90,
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

/// One flop with a synchronous reset to [init], kept by synthesis. With
/// `reset` tied to 0 the flop has no reset and [init] has no effect. The
/// SystemVerilog has a `keep` attribute on it, and it is a
/// [HarborPreserveRegisters] module, so the FPGA flow sets `keep` on its
/// flop cell and yosys does not merge it with equal flops.
class Ddr3KeepFlop extends Module
    with SystemVerilog
    implements HarborPreserveRegisters {
  final int init;

  /// The flop takes [d] on the falling edge of the clock.
  final bool negedge;

  Logic get q => output('q');

  Ddr3KeepFlop(
    Logic clk,
    Logic reset,
    Logic d, {
    this.init = 0,
    this.negedge = false,
    super.name = 'ddr3_keep_flop',
  }) : super(
         definitionName: 'Ddr3KeepFlop_i$init${negedge ? '_n' : ''}',
         reserveDefinitionName: true,
       ) {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    d = addInput('d', d);
    final qr = Logic(name: 'q_r');
    Sequential.multi(
      negedge ? [] : [clk],
      negedgeTriggers: negedge ? [clk] : [],
      reset: reset,
      resetValues: {qr: init},
      [qr < d],
    );
    addOutput('q') <= qr;
  }

  @override
  String? definitionVerilog(String definitionType) =>
      '''
module $definitionType (
  input logic clk,
  input logic reset,
  input logic d,
  output logic q
);
  (* keep = "true" *) logic q_r;
  always_ff @(${negedge ? 'negedge' : 'posedge'} clk) begin
    if (reset) q_r <= 1'b$init;
    else q_r <= d;
  end
  assign q = q_r;
endmodule''';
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
/// - `readDqBeat` ([Ddr3PhyXilinxConfig.readBeat]): `readDq` and the
///   capture beat of the bit. Beat 0 is the
///   rule above. Beats 1 and 2 hold the code of the bit at the beats of
///   count 0 and one more, whatever its count, so training can put a bit on
///   an eye that is past a beat edge of the rule.
/// - `writeDqs` (HP): taps of DQS. Above the range of one ODELAYE2 the lane
///   moves by whole half tCK and the ODELAYE2 takes the rest.
/// - `writeDq` (HP): taps of DQ bit b and DM (bit 8) on the same scale, so a
///   quarter tCK above `writeDqs` is the 90 degree launch with 0 taps more.
/// - `writeLat`: whole tCK on the lane, two's complement, also on HR.
///
/// Write data of a lane is delayed by `2 x (wrdataLead + writeLat)` half
/// tCK plus the coarse DQS shift, from 0 to 7. DQS has a one tCK preamble
/// and a half tCK postamble. The tristate of DQ and DQS changes per cycle:
/// the OSERDESE2 passes T1 to TQ (DATA_RATE_TQ BUF, UG471), and T1 comes
/// from a fabric flop on the controller clock. The fabric path to the pad
/// is not timed against OQ, so a lane starts to drive one cycle before the
/// first cycle that holds its burst. It stops at the end of the last cycle
/// of the burst, and on HP one cycle later, as the ODELAYE2 delays the data
/// and not the tristate. [rdWrGapSlots] and [wrRdGapSlots] give the
/// turnaround slots the controller adds for that.
///
/// The ODELAYE2 sits after OSERDESE2 OQ, which UG471 asks to have CLK and
/// CLKDIV nominally phase aligned. DQ and DM use CK at 90 degrees as CLK,
/// a quarter tCK from CLKDIV, so the CLKDIV to CLK transfer has that much
/// less margin and must pass timing in place and route.
///
/// Every seam input goes through one register first ([inputCycles]), so
/// commands, write data and read enables all come one cycle later and
/// keep their relative timing. The write rank state runs on the seam
/// before that register, so the output words of a lane take their rank
/// from a flop. With [Ddr3PhyXilinxConfig.alignedDqClkDiv] and one rank
/// for all writes, the DQ and DM words are made one cycle early, so the
/// first two beats of the seam word go through one LUT for DQ, and at
/// most two for DM, into a flop in the same cycle. With rank changes on
/// each burst, the write shift of the next rank goes into a flop from that
/// rank state, so the seam goes through the rank state and one 2:1 mux
/// into that flop.
///
/// Rank change: the IDELAYE2 load the read delays of a rank 2 cycles after
/// the input register has a read of it, a cycle before its preamble can
/// reach the pins. The ODELAYE2 of a lane load the write delays of a rank in
/// the cycle before the first beat of its burst, 2 to 4 cycles after the
/// burst comes out of the input register. A load waits for nothing, so the
/// burst before it must have gone through the delay line: [rankGapSlots]
/// gives the slots a CAS needs from a CAS of the other rank for that, with
/// lane shifts of the two ranks at most one tCK apart. While `dfi_wrlvl_en`
/// is high the write delays of the rank of the last `writeDqs` request are
/// in effect.
///
/// The logical value of each delay is in LUT RAM, and the physical state is
/// in flops: the IDELAYE2 and ODELAYE2 counts of each pin, the capture codes,
/// the coarse and fine gate steps and the write shifts of each rank. One
/// update unit handles one request. It reads the words of the request,
/// changes one field, writes the words back and then writes the physical
/// state of the pins one pin a cycle: 1 pin for `readDq` and `writeDq`, the 8
/// DQ pins of the lane for `readDqs` and `readGate`, and the 9 DQ and DM pins
/// and DQS for `writeDqs`. For the rank in effect the IDELAYE2 or ODELAYE2
/// load comes after the last write, and `dfi_dly_ack` one cycle after the
/// load. It comes 7 cycles after a `readDq` or `readDqBeat` request, 14
/// after `readDqs`,
/// 16 after `readGate`, 15 after `writeDqs` and 5 after `writeDq` and
/// `writeLat`, at most [dlyAckMax] with the wait for the reads. A read delay
/// request waits for the read pipeline to be idle, and so does its ack. The
/// controller must start no read of the rank between a request and its ack,
/// as the new taps and the old capture code would meet. It must also send
/// no write data between a `writeLat` or `writeDqs` request and its ack:
/// with [Ddr3PhyXilinxConfig.alignedDqClkDiv] the DQ and DM words take a
/// new write shift one cycle after DQS and the drive. Write data that came
/// before the request has left the DQ window before that cycle.
/// `phy_wr_dly_overlap` is set, and stays, when write data comes while a
/// `writeLat` or `writeDqs` request waits for its ack. The trainer sends
/// one request at a time and waits for each ack. After reset the unit clears
/// the RAM, and `dfi_init_complete` waits for that.
///
/// Init: `dfi_init_complete` follows IDELAYCTRL RDY. With no RDY in
/// [Ddr3PhyXilinxConfig.rdyTimeout] cycles `phy_init_timeout` sets and init
/// never completes, so the controller ends with its init timeout.
/// `phy_idelay_rdy` is RDY now, `phy_rdy_lost` is set when RDY fell after
/// it was high. `phy_dly_overlap` is set, and stays, when a read starts while
/// a read delay request is pending. With [Ddr3PhyXilinxConfig.deskewDump]
/// `phy_dbg_flags` has the sticky flags in one word: bit 0
/// `phy_init_timeout`, 1 `phy_rdy_lost`, 2 `phy_rank_fifo_err`, 3
/// `phy_dly_overlap` and 4 `phy_wr_dly_overlap`.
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
///
/// With [idelayCtrl] false the PHY builds no IDELAYCTRL. It gives the RST
/// that it needs on [HarborIdelayCtrlUser.rstPort], takes RDY on
/// [HarborIdelayCtrlUser.rdyPort], and its delay lines are in the group
/// [HarborIdelayCtrlUser.group].
class Ddr3PhyXilinx extends Module {
  final Ddr3DfiConfig dfiConfig;
  final Ddr3PhyXilinxConfig config;
  final bool standIn;

  /// The PHY builds its IDELAYCTRL cells.
  final bool idelayCtrl;
  final Ddr3PhyXilinxFault fault;

  /// Cycles of the input register on every seam input.
  static const int inputCycles = 1;

  /// Cycles from the input register to the pins, commands and write data.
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
      4 * (inputCycles + _ReadGeo(p, gateTaps).outCycle + 1);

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
  /// write preamble, and a lane may launch one tCK early. The drive also
  /// starts one cycle early, which is 4 slots more. The read burst with its
  /// postamble must be off the pins before that.
  static int rdWrGapSlots(Ddr3PhyXilinxConfig p, int gateTaps) {
    final g = (19 + _ReadGeo(p, gateTaps).rtHi + 1) ~/ 2 - 7;
    // The DQ words of the aligned CLKDIV start 2 beats after the CLKDIV
    // words, so the DQ drive can start up to 6 beats earlier.
    final early =
        p.writeDriveWiden ||
            p.writeDriveSlip < 0 ||
            p.dqsBeatSlip < 0 ||
            p.alignedDqClkDiv
        ? 4
        : 0;
    return (g < 0 ? 0 : g) + 4 + early;
  }

  /// Slots to add to the WR to RD spacing of CWL + 6 - CL. The drive ends at
  /// the end of the cycle that holds the postamble of the latest lane, and
  /// on an HP bank one cycle later, as the ODELAYE2 delays OQ but not TQ.
  static int wrRdGapSlots(Ddr3PhyXilinxConfig p, int gateTaps) {
    final end = 23 + (p.hasOdelay ? 8 : 0);
    final g = (end + 2 - _ReadGeo(p, gateTaps).rtLo + 1) ~/ 2 - 6;
    final late =
        p.writeDriveWiden ||
            p.writeDriveSlip > 0 ||
            p.dqsBeatSlip > 0 ||
            p.alignedDqClkDiv
        ? 4
        : 0;
    return (g < 0 ? 0 : g) + late;
  }

  /// Cycles from a delay request to its ack for the slowest class, the gate
  /// request: the input register, the update unit that ends 13 cycles after
  /// the take, the load in the next cycle and the ack in the one after that.
  static const int dlyUnitCycles = 17;

  /// Most cycles from `dfi_dly_req` to `dfi_dly_ack`: the unit and the wait
  /// for the reads in flight, which is the length of the read pipeline and
  /// the register that holds the busy flag.
  static int dlyAckMax(Ddr3PhyXilinxConfig p, int gateTaps) =>
      dlyUnitCycles + _ReadGeo(p, gateTaps).outCycle + 2;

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
      readBeat: p.readBeat,
      writePhase: p.writePhase,
      writePhaseTaps: p.writePhase ? p.halfTaps : 0,
      gateTaps: gt,
      // A delay value must hold every gate value.
      delayWidth: gt > 256 ? 9 : 8,
      wrdataLead: wrdataLead ?? 1,
      tphyRdlat: readLatencySlots(p, gt),
      rankGap: c.ranks > 1 ? rankGapSlots(p, gt) : 6,
      rdWrGap: rdWrGapSlots(p, gt),
      wrRdGap: wrRdGapSlots(p, gt),
      dlyAckMax: dlyAckMax(p, gt),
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
    this.idelayCtrl = true,
    this.fault = Ddr3PhyXilinxFault.none,
    super.name = 'ddr3_phy_xilinx',
  }) : dfiConfig = dfi.config,
       super(
         definitionName: ddr3DefinitionName(
           'Ddr3PhyXilinx',
           '${dfi.config.tag}_${config.tag}'
               '_${standIn ? 's' : 'p'}${fault.index}'
               '${idelayCtrl ? '' : '_nc'}',
         ),
       ) {
    final c = dfiConfig;
    config.validate();
    _check(c);
    if (!standIn && (clocks == null || pads == null)) {
      throw ArgumentError('a PHY with primitives needs clocks and pads');
    }
    if (!standIn && idelayCtrl && clocks!.ref == null) {
      throw ArgumentError('a PHY with an IDELAYCTRL needs clocks.ref');
    }
    if (!idelayCtrl && config.idelayBanks != 1) {
      throw ArgumentError.value(
        config.idelayBanks,
        'idelayBanks',
        'a PHY with no IDELAYCTRL takes the RDY of one cell',
      );
    }
    if (clocks != null && config.alignedDqClkDiv && clocks.clkDiv90 == null) {
      throw ArgumentError('alignedDqClkDiv needs clocks.clkDiv90');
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
            clkDiv90: config.alignedDqClkDiv
                ? addInput('clkdiv90', clocks.clkDiv90!)
                : null,
            ref: idelayCtrl ? addInput('ref_clk', clocks.ref!) : null,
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
    // Input register: every seam input comes one cycle late. Only the write
    // rank state, the shift of the next rank and the early DQ and DM words
    // read the seam before it.
    const idleHigh = {'dfi_cs_n', 'dfi_ras_n', 'dfi_cas_n', 'dfi_we_n'};
    final q = Ddr3Dfi(c);
    final inQ = <Logic, Logic>{};
    final inInit = <Logic, int>{};
    for (final MapEntry(key: n, value: p) in d.getPorts({
      PairDirection.fromConsumer,
    }).entries) {
      final r = Logic(name: '${n}_q', width: p.width);
      inQ[r] = p;
      inInit[r] = idleHigh.contains(n) ? (1 << p.width) - 1 : 0;
      q.port(n) <= r;
    }
    Sequential(clk, reset: reset, resetValues: inInit, [
      for (final MapEntry(key: r, value: p) in inQ.entries) r < p,
    ]);
    for (final n in d.getPorts({PairDirection.fromProvider}).keys) {
      d.port(n) <= q.port(n);
    }
    _build(clk, reset, q, d, ck, pads);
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
    Ddr3Dfi raw,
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
    // HR with a write phase keeps a write DQS value: the half tCK steps of
    // the lane write.
    final hasWdqs = hp || p.writePhase;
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

    final hist = geo.hist;
    final outCycle = geo.outCycle;

    Logic reg(Logic v, String n, {int init = 0}) {
      final q = Logic(name: n, width: v.width);
      Sequential(clk, reset: reset, resetValues: {q: init}, [q < v]);
      return q;
    }

    // No reset: a reset would be a long path into the half cycle, and the
    // drive of the pins is off during reset.
    Logic regN(Logic v, String n) {
      final q = Logic(name: n, width: v.width);
      Sequential.multi([], negedgeTriggers: [clk], [q < v]);
      return q;
    }

    Logic k(int v, int w) => Const(v, width: w);
    Logic orAll(List<Logic> l) =>
        l.isEmpty ? Const(0) : l.reduce((a, b) => a | b);
    Logic andAll(List<Logic> l) =>
        l.isEmpty ? Const(1) : l.reduce((a, b) => a & b);

    // With no chip select pin, a slot with `dfi_cs_n` high goes out as a NOP.
    Logic nop(Logic n) => c.chipSelect ? n : n | d.csN;

    // Command group: a register, then each slot one later, so slot 3 of a
    // cycle goes out in slot 0 of the next.
    final cmdPins = <(String, Logic, int, bool)>[
      ('reset_n', [for (var s = 0; s < 4; s++) d.resetN].rconcat(), 1, false),
      ('cke', d.cke, ranks, false),
      if (c.chipSelect) ('cs_n', d.csN, ranks, true),
      ('odt', d.odt, ranks, false),
      ('ras_n', nop(d.rasN), 1, true),
      ('cas_n', nop(d.casN), 1, true),
      ('we_n', nop(d.weN), 1, true),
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

    // Delay port and update unit. The logical value of each delay is a
    // field of a LUT RAM word. A request reads its words, changes one
    // field, writes the words back, then updates the physical state: the
    // counts, the capture codes and the write shifts that all pins need at
    // once. The pins go through a pipeline, one a cycle.
    final sel = d.dlySel;
    Logic selIs(Ddr3DlySel s) => sel.eq(s.index);
    final op = d.dlyOp;
    final val = d.dlyValue;
    final dlyRank = multi ? d.dlyRank : Const(0);
    final dlyLane = d.dlyLane;
    final dlyBit = d.dlyBit;
    final fixedShift = p.fixedWriteShift;
    final hasLat = !fixedShift;
    final rb = p.readBeat;
    final isRdDqB = rb ? selIs(Ddr3DlySel.readDqBeat) : Const(0);
    final isRdDq = rb
        ? selIs(Ddr3DlySel.readDq) | isRdDqB
        : selIs(Ddr3DlySel.readDq);
    final isRdDqs = selIs(Ddr3DlySel.readDqs);
    final isGate = selIs(Ddr3DlySel.readGate);
    final isWrDqs = selIs(Ddr3DlySel.writeDqs);
    final isWrDq = selIs(Ddr3DlySel.writeDq);
    final isLat = selIs(Ddr3DlySel.writeLat);
    final isRdSel = (isRdDq | isRdDqs | isGate).named('dly_is_rd');
    final isWrSel = (isWrDqs | isWrDq | isLat).named('dly_is_wr');
    // A read delay request waits, and so does its ack, until no read is in
    // flight. A burst in the read pipeline would see the new taps with the
    // old capture code.
    final rdBusy = Logic(name: 'rd_busy');
    final hold = fault != Ddr3PhyXilinxFault.noReadHold;
    final rdHold = hold ? rdBusy : Const(0);

    // Unit state: 0 clears the RAMs after reset, 1 idle, 2 runs a request,
    // 3 waits for the request to drop after the ack.
    final ust = Logic(name: 'dly_st', width: 2);
    final tq = Logic(name: 'dly_t', width: 4);
    final ixQ = Logic(name: 'dly_ix', width: 4);
    final clrB = Logic(name: 'dly_clr_b', width: 4);
    final clrL = Logic(name: 'dly_clr_l', width: c.laneWidth);
    final clrR = multi ? Logic(name: 'dly_clr_r', width: rw) : null;
    final clr = ust.eq(0).named('dly_clear');
    final idle = ust.eq(1).named('dly_idle');
    final run = ust.eq(2).named('dly_run');
    final take = (idle & d.dlyReq & ~(isRdSel & rdHold)).named('dly_take');
    final t1 = (run & tq.eq(1)).named('dly_t1');
    final t2 = (run & tq.eq(2)).named('dly_t2');

    // The cycle of the last write of each class, the take being cycle 0,
    // and the issue of the pins of a loop class.
    final early = fault == Ddr3PhyXilinxFault.earlyCodeAck;

    // Classes that change something. A bit out of range, or a write delay
    // on an HR bank, is acked with no change. The classes and their cycles
    // are registered while idle, so the request has them from cycle 1.
    Logic live(Logic v, String n) {
      final q = Logic(name: n, width: v.width);
      Sequential(clk, reset: reset, [
        If(idle, then: [q < v]),
      ]);
      return q;
    }

    final lRdDq = isRdDq & dlyBit.lt(8);
    final lWrDqs = hasWdqs ? isWrDqs : Const(0);
    final lWrDq = hp ? isWrDq & dlyBit.lte(8) : Const(0);
    final lLat = hasLat ? isLat : Const(0);
    final cRdDq = live(lRdDq, 'dly_c_rddq');
    final cRdBeat = rb
        ? live(isRdDqB & dlyBit.lt(8), 'dly_c_rdbeat')
        : Const(0);
    final cRdDqs = live(isRdDqs, 'dly_c_rddqs');
    final cGate = live(isGate, 'dly_c_gate');
    final cWrDqs = live(lWrDqs, 'dly_c_wrdqs');
    final cWrDq = live(lWrDq, 'dly_c_wrdq');
    final cLat = live(lLat, 'dly_c_lat');
    final rdCls = live(lRdDq | isRdDqs | isGate, 'dly_cls_rd');
    final wrCls = live(lWrDq | lWrDqs, 'dly_cls_wr');
    final loopCls = live(isRdDqs | isGate | lWrDqs, 'dly_cls_loop');
    final bitCls = live(lRdDq | lWrDq, 'dly_cls_bit');
    final laneCls = live(isRdDqs | isGate | lWrDqs | lLat, 'dly_cls_lane');
    final isRdQ = live(isRdSel, 'dly_cls_isrd');
    final isWrQ = live(isWrSel, 'dly_cls_iswr');
    Logic endL = k(2, 4);
    endL = mux<Logic>(lRdDq, k(4, 4), endL);
    endL = mux<Logic>(isRdDqs, k(early ? 10 : 11, 4), endL);
    endL = mux<Logic>(isGate, k(early ? 12 : 13, 4), endL);
    endL = mux<Logic>(lWrDqs, k(12, 4), endL);
    final endK = live(endL, 'dly_end_k');
    // The pin counter runs from the take, so the first pin of a class that
    // starts late is at 0 in its issue cycle.
    final ix0w = mux<Logic>(
      isGate,
      k(14, 4),
      mux<Logic>(lWrDqs, k(15, 4), k(0, 4)),
    );
    final nSel = live(mux<Logic>(lWrDqs, k(10, 4), k(8, 4)), 'dly_n_k');
    final endNow = (run & tq.eq(endK)).named('dly_end');

    // A loop class goes over the pins of the lane, a bit class does the pin
    // of the request. The RAM read of a pin is in its issue cycle and its
    // arithmetic in the next one.
    final loopIssue = (run & loopCls & ixQ.lt(nSel)).named('dly_loop_issue');
    final bitIssue = (t1 & bitCls).named('dly_bit_issue');
    final issue = loopIssue | bitIssue;
    final issueIdx = mux<Logic>(bitCls, dlyBit, ixQ);

    Sequential(clk, reset: reset, [
      If.block([
        Iff(clr, [
          If(
            clrB.eq(8),
            then: [
              clrB < 0,
              If(
                clrL.eq(lanes - 1),
                then: [
                  clrL < 0,
                  if (multi)
                    If(
                      clrR!.eq(ranks - 1),
                      then: [clrR < 0, ust < 1],
                      orElse: [clrR < clrR + 1],
                    )
                  else
                    ust < 1,
                ],
                orElse: [clrL < clrL + 1],
              ),
            ],
            orElse: [clrB < clrB + 1],
          ),
        ]),
        ElseIf(take, [ust < 2, tq < 1, ixQ < ix0w]),
        ElseIf(run, [
          If(endNow, then: [ust < 3], orElse: [tq < tq + 1]),
          ixQ < ixQ + 1,
        ]),
        ElseIf(ust.eq(3) & ~d.dlyReq, [ust < 1]),
      ]),
    ]);

    // One-hot rank and lane of the request, index rank * lanes + lane.
    final rlOne = [
      for (var r = 0; r < ranks; r++)
        for (var l = 0; l < lanes; l++)
          (dlyLane.eq(l) & (multi ? dlyRank.eq(r) : Const(1))),
    ];

    // Logical values. The lane word has the lane fields, the bit word the
    // fields of a DQ pin. [fRd] to [fWr] hold the words of the request.
    final fDqs = Logic(name: 'dly_f_dqs', width: 5);
    final fGate = Logic(name: 'dly_f_gate', width: gw);
    final fWdqs = hasWdqs ? Logic(name: 'dly_f_wdqs', width: 6) : null;
    final fLat = hasLat ? Logic(name: 'dly_f_lat', width: 3) : null;
    final fRd = Logic(name: 'dly_f_rd', width: 5);
    final fWr = hp ? Logic(name: 'dly_f_wr', width: 6) : null;
    // Capture beat of the pin: 0 follows the count, 1 and 2 are fixed.
    final fBeat = Logic(name: 'dly_f_beat', width: 2);
    final laneFields = [fDqs, fGate, ?fWdqs, ?fLat];
    final bitFields = [fRd, ?fWr, if (rb) fBeat];
    final beatOff = hp ? 11 : 5;
    final laneW = laneFields.fold(0, (a, f) => a + f.width);
    final bitW = bitFields.fold(0, (a, f) => a + f.width);
    final rkw = multi ? rw : 0;
    final lw = c.laneWidth;
    Logic laneAddr(Logic rank, Logic lane) => [lane, if (multi) rank].rconcat();
    Logic bitAddr(Logic rank, Logic lane, Logic bit) =>
        [bit, lane, if (multi) rank].rconcat();
    final ramLaneWe = (clr | (t2 & laneCls)).named('dly_lane_we');
    final ramBitWe = (clr | (t2 & bitCls)).named('dly_bit_we');
    final bitRdIdx = mux<Logic>(idle, dlyBit, ixQ);
    final laneRam = Ddr3TrainRam(
      clk,
      width: laneW,
      depth: 1 << (lw + rkw),
      wrEn: ramLaneWe,
      wrAddr: mux<Logic>(
        clr,
        laneAddr(clrR ?? Const(0), clrL),
        laneAddr(dlyRank, dlyLane),
      ),
      wrData: mux<Logic>(clr, Const(0, width: laneW), laneFields.rconcat()),
      rdAddr: laneAddr(dlyRank, dlyLane),
      name: 'dly_lane_ram',
    );
    final bitRam = Ddr3TrainRam(
      clk,
      width: bitW,
      depth: 1 << (4 + lw + rkw),
      wrEn: ramBitWe,
      wrAddr: mux<Logic>(
        clr,
        bitAddr(clrR ?? Const(0), clrL, clrB),
        bitAddr(dlyRank, dlyLane, dlyBit),
      ),
      wrData: mux<Logic>(clr, Const(0, width: bitW), bitFields.rconcat()),
      rdAddr: bitAddr(dlyRank, dlyLane, bitRdIdx),
      name: 'dly_bit_ram',
    );

    // The next value of the field of the request. The old value is picked
    // from the RAM words while idle.
    final wN = gw > 6 ? gw : 6;
    final laneRd = laneRam.rdData;
    final bitRd0 = bitRam.rdData;
    var off = 0;
    final laneRdF = <Logic>[];
    for (final f in laneFields) {
      laneRdF.add(laneRd.getRange(off, off += f.width));
    }
    final oldNow = ddr3AndOr(
      [lRdDq, isRdDqs, isGate, lWrDqs, lWrDq],
      [
        bitRd0.getRange(0, 5).zeroExtend(wN),
        laneRdF[0].zeroExtend(wN),
        laneRdF[1].zeroExtend(wN),
        hasWdqs ? laneRdF[2].zeroExtend(wN) : Const(0, width: wN),
        hp ? bitRd0.getRange(5, 11).zeroExtend(wN) : Const(0, width: wN),
      ],
    );
    final oldV = live(oldNow, 'dly_old');
    final maxV = live(
      ddr3AndOr(
        [lRdDq | isRdDqs, isGate, lWrDqs | lWrDq],
        [k(31, wN), k(c.gateTaps - 1, wN), k(63, wN)],
      ),
      'dly_max',
    );
    // A load above the top of the field gives the top. The kind of the
    // operation and the compare with the top are registered while idle.
    final up = live(op.eq(Ddr3DlyOp.stepUp.index), 'dly_up');
    final isLoad = live(op.eq(Ddr3DlyOp.load.index), 'dly_load');
    final big5 = val.getRange(5, val.width).or();
    final big6 = val.width > 6 ? val.getRange(6, val.width).or() : Const(0);
    final bigG = val.gt(c.gateTaps - 1);
    final big = live(
      ((rb ? lRdDq & ~isRdDqB : lRdDq) | isRdDqs) & big5 |
          ((lWrDqs | lWrDq) & big6) |
          (isGate & bigG),
      'dly_big',
    );
    final valAll = val.width >= wN ? val.getRange(0, wN) : val.zeroExtend(wN);
    // With readBeat, readDqBeat takes its taps from value bits 4:0.
    final valW = rb
        ? mux<Logic>(isRdDqB, val.getRange(0, 5).zeroExtend(wN), valAll)
        : valAll;
    final beatV = rb
        ? mux<Logic>(val[6], Const(2, width: 2), val.getRange(5, 7))
        : null;
    final nextV = mux<Logic>(
      isLoad,
      mux<Logic>(big, maxV, valW),
      mux<Logic>(
        mux<Logic>(up, oldV.eq(maxV), oldV.eq(0)),
        oldV,
        oldV + mux<Logic>(up, k(1, wN), Const((1 << wN) - 1, width: wN)),
      ),
    ).named('dly_next');
    // The write latency is two's complement, -4 to 3.
    final nextLat = fLat == null
        ? null
        : () {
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
              isLoad,
              load,
              mux<Logic>(
                up,
                mux<Logic>(fLat.eq(3), fLat, fLat + 1),
                mux<Logic>(fLat.eq(4), fLat, fLat - 1),
              ),
            ).named('dly_next_lat');
          }();

    // The words are read while idle and for each pin of a loop. A bit
    // class keeps its word and changes it in cycle 1.
    final loopRun = (run & loopCls).named('dly_loop_run');
    final bitRd = idle | loopRun;
    Sequential(clk, reset: reset, [
      for (var i = 0; i < laneFields.length; i++)
        If(idle, then: [laneFields[i] < laneRdF[i]]),
      If(t1 & cRdDqs, then: [fDqs < nextV.getRange(0, 5)]),
      If(t1 & cGate, then: [fGate < nextV.getRange(0, gw)]),
      if (hasWdqs) If(t1 & cWrDqs, then: [fWdqs! < nextV.getRange(0, 6)]),
      if (hasLat) If(t1 & cLat, then: [fLat! < nextLat!]),
      If(bitRd, then: [fRd < bitRd0.getRange(0, 5)]),
      If(t1 & cRdDq, then: [fRd < nextV.getRange(0, 5)]),
      if (rb) ...[
        If(bitRd, then: [fBeat < bitRd0.getRange(beatOff, beatOff + 2)]),
        If(t1 & cRdBeat, then: [fBeat < beatV!]),
      ],
      if (hp) ...[
        If(bitRd, then: [fWr! < bitRd0.getRange(5, 11)]),
        If(t1 & cWrDq, then: [fWr < nextV.getRange(0, 6)]),
      ],
    ]);

    // Physical state. Every pin needs it at once, so it stays in flops.
    final ht = p.halfTaps;
    final lead = c.wrdataLead;
    final fineMax = (fs - 1) * p.fineTaps;
    final shW = _bits(geo.shMax + 1);
    final fw = _bits(fs);
    final ex0 = -geo.extraMin;
    // Indexed rank * pins + pin, rank * lanes + lane and
    // (rank * lanes + lane) * 10 + pin, with DM 8 and DQS 9.
    final idlyQ = [
      for (var i = 0; i < ranks * dw; i++) Logic(name: 'idly_cnt_$i', width: 5),
    ];
    final codeQ = [
      for (var i = 0; i < ranks * dw; i++)
        Logic(name: 'rd_code_$i', width: shW),
    ];
    final fineQ = [
      for (var i = 0; i < ranks * lanes; i++)
        Logic(name: 'rd_fine_$i', width: fw),
    ];
    final coarseQ = [
      for (var i = 0; i < ranks * lanes; i++)
        Logic(name: 'rd_coarse_$i', width: shW),
    ];
    final odlyQ = [
      if (hp)
        for (var i = 0; i < ranks * lanes * 10; i++)
          Logic(name: 'odly_cnt_$i', width: 5),
    ];
    final dqsPhys = [
      if (fault == Ddr3PhyXilinxFault.fixedGate)
        for (var i = 0; i < ranks * lanes; i++)
          Logic(name: 'idly_dqs_phys_$i', width: 5),
    ];
    int clampShift(int s) => s < 0 ? 0 : (s > 7 ? 7 : s);
    final sh0 = clampShift(2 * lead);
    final shiftOf = [
      for (var i = 0; i < ranks * lanes; i++)
        fixedShift ? k(sh0, 3) : Logic(name: 'shift_$i', width: 3),
    ];

    // Coarse half tCK shift of the write DQS and the DQ count after it.
    Logic coarse(Logic dqs6) {
      var cc = k(0, 2);
      for (var t = 1; t <= 3; t++) {
        final th = 16 + (2 * t - 1) * ht ~/ 2;
        if (th > 63) break;
        cc = mux<Logic>(dqs6.gte(th), k(t, 2), cc);
      }
      return cc;
    }

    // HR write phase: one half tCK step for each half tCK of taps.
    Logic phaseSteps(Logic dqs6) {
      var cc = k(0, 2);
      for (var t = 1; t <= 3; t++) {
        cc = mux<Logic>(dqs6.gte(t * ht), k(t, 2), cc);
      }
      return cc;
    }

    final ccQ = Logic(name: 'dly_cc', width: 2);
    final gC = Logic(name: 'dly_gc', width: cw);
    final cntQ = Logic(name: 'dly_cnt_q', width: 5);
    final kfQ = Logic(name: 'dly_kf', width: 7);
    final vQ = Logic(name: 'dly_v', width: 7);
    final coarseSelQ = Logic(name: 'dly_coarse_sel', width: shW);
    final bV = Logic(name: 'dly_b_v');
    final cV = Logic(name: 'dly_c_v');
    final dV = Logic(name: 'dly_d_v');
    final bI = Logic(name: 'dly_b_i', width: 4);
    final bDqs = Logic(name: 'dly_b_dqs');
    final cI = Logic(name: 'dly_c_i', width: 4);
    final dI = Logic(name: 'dly_d_i', width: 4);

    // Stage B: one subtraction. A read pin has its DQS taps less its DQ
    // taps. A write pin has its taps less the coarse shift and, for DQ and
    // DM, the quarter tCK. Negative gives 0 and above 31 gives 31.
    Logic ccConst(List<int> v) => mux<Logic>(
      ccQ[1],
      mux<Logic>(ccQ[0], k(v[3], 8), k(v[2], 8)),
      mux<Logic>(ccQ[0], k(v[1], 8), k(v[0], 8)),
    );
    final qt = p.quarterTaps;
    final sub = ccConst([0, ht, 2 * ht, 3 * ht]);
    final subQ = ccConst([qt, ht + qt, 2 * ht + qt, 3 * ht + qt]);
    final isDqsItem = bDqs;
    final wrV = hp ? mux<Logic>(isDqsItem, fWdqs!, fWr!) : Const(0, width: 6);
    final opA = mux<Logic>(rdCls, fDqs.zeroExtend(6), wrV);
    final opB = mux<Logic>(
      rdCls,
      fRd.zeroExtend(8),
      mux<Logic>(isDqsItem, sub, subQ),
    );
    final diff = (opA.zeroExtend(10) - opB.zeroExtend(10)).named('dly_diff');
    final t5 = mux<Logic>(
      diff[9],
      k(0, 5),
      mux<Logic>(diff.getRange(5, 9).or(), k(31, 5), diff.getRange(0, 5)),
    ).named('dly_cnt');

    // Stage C: the code before the whole beats. v is the count plus half of
    // half tCK and the most fine taps, less the fine taps of the lane.
    final fineSel = ddr3AndOr(rlOne, fineQ);
    final kfNow =
        k(ht ~/ 2 + fineMax, 7) - fineSel.zeroExtend(7) * k(p.fineTaps, 7);

    // Stage D: the whole beats the IDELAYE2 moves it past the DQS sample
    // point, floor((count - fine taps + half tCK / 2) / half tCK).
    // A pin with a fixed beat takes the beats of count 0, plus one for 2.
    final beatC = Logic(name: 'dly_beat_c', width: 2);
    final beatD = Logic(name: 'dly_beat_d', width: 2);
    var ex = k(0, shW);
    for (var m = geo.extraMin + 1; m <= geo.extraMax; m++) {
      ex = ex + vQ.gte(m * ht + fineMax).zeroExtend(shW);
    }
    Logic exPin = ex;
    if (rb) {
      var exZero = k(0, shW);
      for (var m = geo.extraMin + 1; m <= geo.extraMax; m++) {
        exZero = exZero + kfQ.gte(m * ht + fineMax).zeroExtend(shW);
      }
      exPin = mux<Logic>(
        beatD.eq(0),
        ex,
        exZero + beatD[1].zeroExtend(shW),
      ).named('dly_ex_pin');
    }
    final code =
        (coarseSelQ +
                (fault == Ddr3PhyXilinxFault.fixedGate ? k(ex0, shW) : exPin))
            .named('dly_code');

    // Gate: the coarse step in a cycle, then the fine step as the rest.
    final gateWr = (run & cGate & tq.eq(3)).named('dly_gate_wr');
    final fineNow =
        (fGate - ((gC.zeroExtend(gw) << 3) + (gC.zeroExtend(gw) << 2)))
            .getRange(0, fw);

    // Write shift: 2 x (lead + lat) + coarse, from 0 to 7.
    final shiftWr = (run & ((cLat & tq.eq(2)) | (cWrDqs & tq.eq(3)))).named(
      'dly_shift_wr',
    );
    final latV = !hasLat
        ? k(0, 6)
        : fault == Ddr3PhyXilinxFault.noLead
        ? mux<Logic>(fLat![2], k(0, 6), fLat.signExtend(6))
        : fLat!.signExtend(6);
    final sum = (k(2 * lead, 6) + (latV << 1) + ccQ.zeroExtend(6)).named(
      'dly_shift_sum',
    );
    final shNow = mux<Logic>(
      sum[5],
      k(0, 3),
      mux<Logic>(sum.gt(7), k(7, 3), sum.getRange(0, 3)),
    );

    final flush = early ? endNow : Const(0);
    final wIdly = (bV & rdCls).named('dly_w_idly');
    final wOdly = (bV & wrCls).named('dly_w_odly');
    Sequential(
      clk,
      reset: reset,
      resetValues: {
        for (final q in codeQ) q: ex0,
        if (!fixedShift)
          for (var i = 0; i < ranks * lanes; i++) ...{shiftOf[i]: sh0},
      },
      [
        bV < (issue & ~flush),
        bI < issueIdx,
        bDqs < issueIdx.eq(ddr3DlyBitDqs),
        cV < (bV & rdCls & ~flush),
        cI < bI,
        dV < (cV & ~flush),
        dI < cI,
        ccQ <
            (hp
                ? coarse(fWdqs!)
                : p.writePhase
                ? phaseSteps(fWdqs!)
                : k(0, 2)),
        gC < gateCoarse(fGate),
        cntQ < t5,
        if (rb) ...[beatC < fBeat, beatD < beatC],
        kfQ < kfNow,
        vQ < (cntQ.zeroExtend(7) + kfQ),
        coarseSelQ < ddr3AndOr(rlOne, coarseQ),
        for (var i = 0; i < ranks * lanes; i++) ...[
          for (var b = 0; b < 8; b++)
            If(wIdly & rlOne[i] & bI.eq(b), then: [idlyQ[i * 8 + b] < t5]),
          for (var b = 0; b < 8; b++)
            If(dV & rlOne[i] & dI.eq(b), then: [codeQ[i * 8 + b] < code]),
          If(
            gateWr & rlOne[i],
            then: [coarseQ[i] < gC.zeroExtend(shW), fineQ[i] < fineNow],
          ),
          if (hp)
            for (var b = 0; b < 10; b++)
              If(wOdly & rlOne[i] & bI.eq(b), then: [odlyQ[i * 10 + b] < t5]),
          if (!fixedShift) If(shiftWr & rlOne[i], then: [shiftOf[i] < shNow]),
          if (dqsPhys.isNotEmpty)
            If(t2 & cRdDqs & rlOne[i], then: [dqsPhys[i] < fDqs]),
        ],
      ],
    );

    // The ack follows the last load by one cycle.
    final ackP = Logic(name: 'dly_ack_p');
    final dlyAck = Logic(name: 'dly_ack_q');
    Sequential(clk, reset: reset, [ackP < endNow, dlyAck < ackP]);
    d.dlyAck <= dlyAck;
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
    // Registered, so a read of the cycle of the request is seen one cycle
    // late and a request that comes with a read is flagged as an overlap.
    final busyNow = enD.map((e) => e.or()).reduce((a, b) => a | b);
    Sequential(clk, reset: reset, [rdBusy < busyNow]);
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
              (endNow & isRdQ & (multi ? dlyRank.eq(rActive) : Const(1))),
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

    final idlyDqCnt = <Logic>[];
    final idlyDqsCnt = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      // DQS is sampled at the fine gate step, so the gate sees a clean DQS
      // at some step whatever the round trip phase.
      idlyDqsCnt.add(
        (fault == Ddr3PhyXilinxFault.fixedGate
                ? pickR(dqsPhys, 1, l, 0, rActive)
                : pickR(fineQ, 1, l, 0, rActive).zeroExtend(5) *
                      k(p.fineTaps, 5))
            .named('idly_dqs_cnt_$l'),
      );
      for (var b = 0; b < 8; b++) {
        idlyDqCnt.add(pickR(idlyQ, 8, l, b, rActive).named('idly_dq_cnt_$l$b'));
      }
    }

    // Write stream: the seam word now, then two words back. Beat j of a word
    // is phase j / 2, half j % 2.
    final wlEn = d.wrlvlEn;
    final wlStb = d.wrlvlStrobe;
    Logic enOf(Ddr3Dfi x) =>
        [for (var j = 0; j < 8; j++) x.wrdataEn[j >> 1]].rconcat();
    Logic dqOf(Ddr3Dfi x, int l) => [
      for (var j = 0; j < 8; j++)
        x.wrdata.getRange(
          (j >> 1) * 2 * dw + (j & 1) * dw + l * 8,
          (j >> 1) * 2 * dw + (j & 1) * dw + l * 8 + 8,
        ),
    ].rconcat();
    Logic dmOf(Ddr3Dfi x, int l) => [
      for (var j = 0; j < 8; j++)
        x.wrdataMask[(j >> 1) * 2 * lanes + (j & 1) * lanes + l],
    ].rconcat();
    final enBeats = enOf(d);
    final stbBeats = [
      for (var j = 0; j < 8; j++) j == 1 ? wlStb & wlEn : Const(0),
    ].rconcat();
    final dqBeats = [for (var l = 0; l < lanes; l++) dqOf(d, l)];
    final dmBeats = [for (var l = 0; l < lanes; l++) dmOf(d, l)];
    final en1 = reg(enBeats, 'w_en_1');
    final en2 = reg(en1, 'w_en_2');
    // Leveling drives DQS for whole cycles with no lane shift, so DQS turns
    // on and off with the commands.
    final lvl1 = reg(wlEn, 'w_lvl_1');
    // Per lane: DQ and DQS drive for a write burst, as (dq, dqs).
    final oeSeen = <(Logic, Logic)>[];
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
    // With a DQS beat slip the DQS streams have one older word in front, so
    // a window can reach 2 beats past either end of the normal one.
    final qs = p.dqsBeatSlip;
    final Logic dqsOeX;
    final Logic dqsValX;
    if (qs == 0) {
      dqsOeX = dqsOeS;
      dqsValX = dqsValS;
    } else {
      final en3 = reg(en2, 'w_en_3');
      final stb3 = reg(stb2, 'w_stb_3');
      final enX = [en3, en2, en1, enBeats].rconcat();
      final stbX = [stb3, stb2, stb1, stbBeats].rconcat();
      dqsOeX = [
        for (var j = 0; j < 32; j++)
          enX[j] |
              (j < 31 ? enX[j + 1] : Const(0)) |
              (j > 0 ? enX[j - 1] : Const(0)),
      ].rconcat().named('w_dqs_oe_x');
      dqsValX = [
        for (var j = 0; j < 32; j++) (j.isOdd ? enX[j] : Const(0)) | stbX[j],
      ].rconcat().named('w_dqs_val_x');
    }

    // Burst starts and the rank of each write burst, from the WR commands.
    // This rank state runs on the seam before the input register, one cycle
    // ahead of the write stream, so its register `w_srank` is in time with
    // the stream. Each start and each bit of the next count is a table of
    // the 4 enables and the count, so each is one LUT6 after the seam.
    final enCnt = Logic(name: 'w_en_cnt', width: 2);
    final stIdx = [raw.wrdataEn, enCnt].rconcat().named('w_start_idx');
    // Tables 0 to 3: start in phase q. 4: any start. 5 and 6: next count.
    final stTab = List.filled(7, BigInt.zero);
    for (var i = 0; i < 64; i++) {
      var cb = i >> 4;
      for (var q = 0; q < 4; q++) {
        final en = (i >> q) & 1 == 1;
        if (en && cb == 0) {
          stTab[q] |= BigInt.one << i;
          stTab[4] |= BigInt.one << i;
        }
        cb = en ? (cb + 1) & 3 : 0;
      }
      for (var b = 0; b < 2; b++) {
        if ((cb >> b) & 1 == 1) stTab[5 + b] |= BigInt.one << i;
      }
    }
    Logic look(int t) =>
        Const(stTab[t], width: 64).named('w_start_tab$t')[stIdx];
    final starts = [for (var q = 0; q < 4; q++) look(q).named('w_start_ph$q')];
    final cbNext = [look(5), look(6)].rconcat().named('w_en_cnt_next');
    Sequential(clk, reset: reset, [enCnt < cbNext]);
    final startAny = look(4).named('w_start');

    final fifoErr = Logic(name: 'w_fifo_err');
    Logic popRank = Const(0, width: rw);
    if (multi) {
      final wrCmd = [
        for (var q = 0; q < 4; q++)
          raw.rasN[q] &
              ~raw.casN[q] &
              ~raw.weN[q] &
              ~raw.csN.getRange(2 * q, 2 * q + 2).and(),
      ];
      final push = orAll(wrCmd).named('w_push');
      final pushRank = orAll([
        for (var q = 0; q < 4; q++) wrCmd[q] & raw.csN[2 * q],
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
      If(take & isWrDqs, then: [wlRank < dlyRank]),
    ]);

    // Per lane: the rank whose shift the output uses, and the rank whose
    // ODELAYE2 values are in effect, 2 cycles later.
    final dqD = <Logic>[];
    final dmD = <Logic>[];
    final dqsD = <Logic>[];
    final dqT = <Logic>[];
    final dqsT = <Logic>[];
    final dqTSrc = <Logic>[];
    final dqsTSrc = <Logic>[];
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

      final sRank = Logic(name: 'w_srank_$l', width: rw);
      // The D of [sRank]: the rank of the output words in the next cycle.
      Logic sRankNext = Const(0, width: rw);
      final wActive = Logic(name: 'w_arank_$l', width: rw);
      final pend = Logic(name: 'w_pend_$l');
      final pRank = Logic(name: 'w_prank_$l', width: rw);
      final pCnt = Logic(name: 'w_pcnt_$l', width: 2);
      final sRankD = Logic(name: 'w_srank_d_$l', width: rw);
      final ldE = Logic(name: 'w_lde_$l');
      final ldT = Logic(name: 'w_ldt_$l');
      final ldQ = Logic(name: 'w_ld_$l');
      if (multi && hp) {
        // The new burst's first DQS beat is beat 2 x phase - 1 + shift of
        // the word now: f = -1, 0 or 1 words on.
        // The compares of the shift come from flops, and the start phase
        // picks one, so no adder is on the path from the seam.
        final bNew = shiftOfRank(popRank);
        final fNeg = starts[0] & bNew.eq(0);
        Logic fOne = bNew.zeroExtend(4).gte(9 - 2 * 3);
        for (var q = 2; q >= 0; q--) {
          fOne = mux<Logic>(starts[q], bNew.zeroExtend(4).gte(9 - 2 * q), fOne);
        }
        final cur = mux<Logic>(pend, pRank, sRank);
        final want = noReload
            ? Const(0)
            : (startAny & popRank.neq(cur)).named('w_want_$l');
        final lvlWant = noReload
            ? Const(0)
            : (raw.wrlvlEn & ~pend & ~startAny & wlRank.neq(sRank)).named(
                'w_lvl_want_$l',
              );
        final now = (want & fNeg) | (pend & pCnt.eq(0)) | lvlWant;
        final nowRank = mux<Logic>(
          want & fNeg,
          popRank,
          mux<Logic>(lvlWant, wlRank, pRank),
        );
        final sNow = mux<Logic>(now, nowRank, sRank).named('w_srank_now_$l');
        sRankNext = sNow;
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
          sRankD < sRank,
          ldE < now,
          ldT < ldE,
          If(ldT, then: [wActive < sRankD]),
          ldQ < ldT | (endNow & isWrQ & dlyRank.eq(wActive)),
        ]);
      } else {
        Sequential(clk, reset: reset, [
          sRank < 0,
          sRankD < 0,
          ldE < 0,
          wActive < 0,
          pend < 0,
          pRank < 0,
          pCnt < 0,
          ldT < 0,
          ldQ < (hp ? endNow & isWrQ : Const(0)),
        ]);
      }
      odlyLd.add(ldQ);

      // Output word: beat i is stream beat 8 + i - shift. A mux tree on the
      // shift bits is two LUT6 and a MUXF7 for each output bit.
      final sh = shiftOfRank(sRank).named('w_shift_$l');
      Logic window(Logic s, int bpb, {int off = 8, Logic? shift}) {
        final by = shift ?? sh;
        var legs = [
          for (var v = 0; v < 8; v++)
            s.getRange((off - v) * bpb, (off + 8 - v) * bpb),
        ];
        for (var b = 0; b < 3; b++) {
          legs = [
            for (var j = 0; j < legs.length; j += 2)
              mux<Logic>(by[b], legs[j + 1], legs[j]),
          ];
        }
        return legs.single;
      }

      // The window of the next cycle, from the stream one cycle early: the
      // two words in flops and the seam word before the input register.
      // Only the legs that read the seam word have it after the tree, so
      // that word goes through one LUT. The shift is that of this cycle,
      // so a new shift is in the output one cycle after the load, on or
      // before the ack.
      Logic earlyWord(
        Logic x1,
        Logic x0,
        Logic rawW,
        int bpb,
        int off,
        Logic s,
      ) {
        final w = window(
          [x1, x0, Const(0, width: 8 * bpb)].rconcat(),
          bpb,
          off: off,
          shift: s,
        );
        return [
          for (var i = 0; i < 8; i++)
            () {
              var o = w.getRange(i * bpb, (i + 1) * bpb);
              for (var v = 7; v >= 0; v--) {
                final j = off - v + i - 16;
                if (j < 0) continue;
                o = mux<Logic>(
                  s.eq(v),
                  rawW.getRange(j * bpb, (j + 1) * bpb),
                  o,
                );
              }
              return o;
            }(),
        ].rconcat();
      }

      // The aligned CLKDIV stage sends DQ 2 beats later, so DQ reads 2
      // beats newer.
      final dqOff = p.alignedDqClkDiv ? 10 : 8;
      final enW = window(enS, 1, off: dqOff).named('w_en_win_$l');
      // A later DQS reads older beats of its stream.
      final dqsOff = qs == 0 ? 8 : 16 - qs;
      final dqsOeW = window(dqsOeX, 1, off: dqsOff);
      final dqsValW = window(dqsValX, 1, off: dqsOff);
      if (!p.alignedDqClkDiv) {
        dqD.add(reg(window(dqS, 8, off: dqOff), 'dq_d_$l'));
        dmD.add(
          p.forceDmLow
              ? Const(0, width: 8)
              : reg(window(dmS, 1, off: dqOff) & enW, 'dm_d_$l'),
        );
      } else if (multi && hp) {
        // With the aligned CLKDIV, the DQ and DM flops take the word on the
        // falling edge, 9.75 ns before the CLKDIV stage takes it. The rank
        // can change on each burst, so the shift of the next rank goes into
        // a flop, and the falling edge flops take the window of that shift:
        // one LUT6 and a MUXF7, and one more LUT for DM. A new shift is in
        // the output one cycle after the load, on or before the ack.
        // Each pair of DQ pins and DM has its own kept copy of that flop, so
        // no copy drives more than 32 LUT in the half cycle.
        final shN = shiftOfRank(sRankNext).named('w_shift_next_$l');
        Logic shCopy(String g) => [
          for (var b = 0; b < 3; b++)
            Ddr3KeepFlop(
              clk,
              reset,
              shN[b],
              init: (sh0 >> b) & 1,
              name: 'w_shift_q_${l}_${g}_$b',
            ).q,
        ].rconcat().named('w_shift_q_${l}_$g');
        final dqWord = List<Logic?>.filled(64, null);
        for (var g = 0; g < 4; g++) {
          final pins = [2 * g, 2 * g + 1];
          final sub = [
            for (var j = 0; j < 24; j++)
              for (final b in pins) dqS[j * 8 + b],
          ].rconcat();
          final w = window(sub, 2, off: dqOff, shift: shCopy('$g'));
          for (var i = 0; i < 8; i++) {
            for (final (n, b) in pins.indexed) {
              dqWord[i * 8 + b] = w[i * 2 + n];
            }
          }
        }
        dqD.add(regN([for (final x in dqWord) x!].rconcat(), 'dq_d_$l'));
        dmD.add(
          p.forceDmLow
              ? Const(0, width: 8)
              : regN(
                  window(dmS & enS, 1, off: dqOff, shift: shCopy('dm')),
                  'dm_d_$l',
                ),
        );
      } else {
        // With the aligned CLKDIV, the DQ and DM flops take the word on the
        // falling edge, 9.75 ns before the CLKDIV stage takes it. The window
        // is made one cycle early into a rising edge flop, so each falling
        // edge flop takes a flop output with no logic in a half cycle.
        final dqE = reg(
          earlyWord(dqx1, dqBeats[l], dqOf(raw, l), 8, dqOff, sh),
          'dq_e_$l',
        );
        dqD.add(regN(dqE, 'dq_d_$l'));
        if (p.forceDmLow) {
          dmD.add(Const(0, width: 8));
        } else {
          // DM is the mask and the enable of each beat. Both windows have
          // the same shift, so one window of the product is enough.
          final dmE = reg(
            earlyWord(
              dmx1 & en1,
              dmBeats[l] & enBeats,
              dmOf(raw, l) & enOf(raw),
              1,
              dqOff,
              sh,
            ),
            'dm_e_$l',
          );
          dmD.add(regN(dmE, 'dm_d_$l'));
        }
      }
      dqsD.add(reg(dqsValW, 'dqs_d_$l'));
      // On HP the ODELAYE2 delays the data but not the tristate, so the
      // drive holds one cycle more for the delayed end of a burst.
      final dqOe = enW.or().named('dq_oe_$l');
      final dqsOe = dqsOeW.or().named('dqs_oe_$l');
      oeSeen.add((dqOe, dqsOe));
      final dqHold = hp ? reg(dqOe, 'dq_oe_hold_$l') : Const(0);
      final dqsHold = hp ? reg(dqsOe, 'dqs_oe_hold_$l') : Const(0);
      // OSERDESE2 TQ is BUF: T1 goes to the pad as it is, high for high-Z,
      // with no inverter after the flop. The OSERDESE2 sends a word 2 cycles
      // after it, so the last flop takes the tristate of that word and of
      // the next one: the drive starts a cycle early and stops on time.
      // The 2 cycles are the bench model: the D register, then D1 on OQ 4 CK
      // (one CLKDIV cycle) after the CLKDIV edge that loads it, for DDR at
      // DATA_WIDTH 8, the setting here (UG471, OSERDESE2 latency). With
      // DATA_RATE_TQ BUF, T1 reaches TQ with no clocked stage. The board
      // has not shown these numbers yet, so [writeDriveSlip] and
      // [writeDriveWiden] can move the window for bring-up.
      // The last flop is its own kept cell for each lane and DQS, so
      // synthesis does not merge the equal flops of the lanes into one that
      // drives every T1 over a long untimed path.
      void tq(
        Logic t,
        String n,
        List<Logic> src,
        List<Logic> io, {
        bool negedge = false,
      }) {
        src.add(reg(t, n, init: 1));
        late final p = reg(src.last, '${n}_p', init: 1);
        final Logic d;
        if (config.writeDriveWiden) {
          d = reg(p, '${n}_p2', init: 1) & p & src.last & t;
        } else if (config.writeDriveSlip < 0) {
          d = src.last & t;
        } else if (config.writeDriveSlip > 0) {
          d = reg(p & src.last, '${n}_late', init: 1);
        } else if (negedge) {
          // The same value as p & src.last, from one flop, so the falling
          // edge flop takes a flop output with no logic.
          d = reg(src.last & t, '${n}_pd', init: 1);
        } else {
          d = p & src.last;
        }
        // A falling edge flop has no reset: its D is 1 from the first cycle
        // of reset, and during reset the reset of the CLKDIV stage after it
        // sets T1 high.
        io.add(
          Ddr3KeepFlop(
            clk,
            negedge ? Const(0) : reset,
            d,
            init: 1,
            negedge: negedge,
            name: '${n}_io',
          ).q,
        );
      }

      tq(~(dqOe | dqHold), 'dq_t_$l', dqTSrc, dqT, negedge: p.alignedDqClkDiv);
      tq(~(dqsOe | dqsHold | lvl1), 'dqs_t_$l', dqsTSrc, dqsT);

      if (hp) {
        final i0 = l;
        final i1 = lanes + l;
        Logic pickW(List<Logic> v, int per, int bit) => multi
            ? mux<Logic>(wActive[0], v[i1 * per + bit], v[i0 * per + bit])
            : v[i0 * per + bit];
        odlyDqsCnt.add(pickW(odlyQ, 10, 9).named('odly_dqs_cnt_$l'));
        for (var bit = 0; bit < 8; bit++) {
          odlyDqCnt.add(pickW(odlyQ, 10, bit).named('odly_dq_cnt_$l$bit'));
        }
        odlyDmCnt.add(pickW(odlyQ, 10, 8).named('odly_dm_$l'));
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

    // Write leveling: sample every DQ of each lane a fixed time after the
    // strobe. The DRAM can give the result on any DQ of the byte, and the
    // board can swap the bits in a byte, so the result is the OR of the lane.
    final wlWait = 8 + (3 + p.tWloSlots + 3) ~/ 4;
    final wlCnt = Logic(name: 'wl_cnt', width: _bits(wlWait + 1));
    final wlValid = Logic(name: 'wl_valid_q');
    final wlResp = Logic(name: 'wl_resp_q', width: lanes);
    final wlRaw = [
      for (var l = 0; l < lanes; l++)
        [for (var b = 0; b < 8; b++) qDq[(l * 8 + b) * 8 + 7]].rconcat(),
    ];
    final wlSample = [for (final v in wlRaw) v.or()].rconcat();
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
        : harborMarkSync(
            reg(harborMarkSync(reg(clocks!.locked!, 'locked_s1')), 'locked_s2'),
          );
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
    final rdy1 = harborMarkSync(reg(rdy, 'rdy_s1'));
    final rdy2 = harborMarkSync(reg(rdy1, 'rdy_s2'));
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
      initDone < d.initStart & rdy2 & ~timeout & ~clr,
      If(rdySeen & ~rdy2, then: [rdyLost < 1]),
      If(rdy2, then: [rdySeen < 1]),
    ]);
    d.initComplete <= initDone;
    addOutput('phy_init_timeout') <= timeout;
    addOutput('phy_idelay_rdy') <= rdy2;
    addOutput('phy_rdy_lost') <= rdyLost;
    addOutput('phy_rank_fifo_err') <= fifoErr;
    // Sticky: a read started while a read delay request was pending and not
    // yet acked.
    final overlap = Logic(name: 'dly_overlap');
    Sequential(clk, reset: reset, [
      If(first.or() & isRdSel & (run | (idle & d.dlyReq)), then: [overlap < 1]),
    ]);
    addOutput('phy_dly_overlap') <= overlap;
    // Sticky: write data came between a writeLat or writeDqs request and
    // its ack.
    final wrOverlap = Logic(name: 'dly_wr_overlap');
    final wrPend =
        (idle & d.dlyReq & (lLat | lWrDqs)) | ((run | ackP) & (cLat | cWrDqs));
    Sequential(clk, reset: reset, [
      If(d.wrdataEn.or() & wrPend, then: [wrOverlap < 1]),
    ]);
    addOutput('phy_wr_dly_overlap') <= wrOverlap;
    // Debug: sticky per lane, set once a write burst drove DQ or DQS.
    Logic sticky(Logic v, String n) {
      final q = Logic(name: n, width: v.width);
      Sequential(clk, reset: reset, [q < (q | v)]);
      return q;
    }

    addOutput('phy_dq_oe_seen', width: lanes) <=
        sticky([for (final e in oeSeen) e.$1].rconcat(), 'dq_oe_seen');
    // Debug: the first write burst as the PHY got it and as it went to the
    // DQ OSERDESE2, and the raw ISERDESE2 words of the first read after that
    // write. In training that read is an array read, since the MPR reads
    // come before any write.
    final wrStep = Logic(name: 'dbg_wr_step', width: 2);
    final wrEnQ = Logic(name: 'dbg_wr_en_q', width: d.wrdataEn.width);
    final wrDataQ = [
      for (var i = 0; i < 2; i++)
        Logic(name: 'dbg_wr_data_q$i', width: d.wrdata.width),
    ];
    final dqDAll = dqD.rconcat();
    final oeAny = [for (final e in oeSeen) e.$1].reduce((a, b) => a | b);
    final oeQ = reg(oeAny, 'dbg_oe_q');
    final dqDQ = [
      for (var i = 0; i < 2; i++)
        Logic(name: 'dbg_dq_d_q$i', width: dqDAll.width),
    ];
    final dqStep = Logic(name: 'dbg_dq_step', width: 2);
    final rdArm = Logic(name: 'dbg_rd_arm');
    final rdStep = Logic(name: 'dbg_rd_step', width: 2);
    final rdQ = [
      for (var i = 0; i <= hist; i++)
        Logic(name: 'dbg_rd_q$i', width: qDq.width),
    ];
    final wrAny = d.wrdataEn.or();
    Sequential(clk, reset: reset, [
      // Write data at the seam: the first cycle with an enable and the next.
      If(
        wrStep.eq(0) & wrAny,
        then: [wrEnQ < d.wrdataEn, wrDataQ[0] < d.wrdata, wrStep < 1],
      ),
      If(wrStep.eq(1), then: [wrDataQ[1] < d.wrdata, wrStep < 2]),
      // OSERDESE2 D words: the cycle after the first drive and the next.
      If(dqStep.eq(0) & oeQ, then: [dqDQ[0] < dqDAll, dqStep < 1]),
      If(dqStep.eq(1), then: [dqDQ[1] < dqDAll, dqStep < 2, rdArm < 1]),
      // ISERDESE2 words: the history on the first valid cycle, which holds
      // every word the read data comes from, and the next word.
      If(
        rdArm & rdStep.eq(0) & enO.or(),
        then: [for (var i = 0; i < hist; i++) rdQ[i + 1] < yDq[i], rdStep < 1],
      ),
      If(rdStep.eq(1), then: [rdQ[0] < qDq, rdStep < 2]),
    ]);
    addOutput('phy_dbg_wr_en', width: wrEnQ.width) <= wrEnQ;
    addOutput('phy_dbg_wr_data', width: 2 * d.wrdata.width) <=
        wrDataQ.rconcat();
    addOutput('phy_dbg_dq_d', width: 2 * dqDAll.width) <= dqDQ.rconcat();
    if (config.deskewDump) {
      addOutput('phy_dbg_idelay_dq', width: idlyQ.length * 5) <=
          idlyQ.rconcat();
      addOutput('phy_dbg_rd_code', width: codeQ.length * shW) <=
          codeQ.rconcat();
      // The last write as the PHY got it: the enables, then the data and
      // the masks of the first cycle with an enable after an idle cycle and
      // of the next cycle.
      final lastEn = Logic(name: 'dbg_wl_en_q', width: d.wrdataEn.width);
      final lastData = [
        for (var i = 0; i < 2; i++)
          Logic(name: 'dbg_wl_data_q$i', width: d.wrdata.width),
      ];
      final lastMask = [
        for (var i = 0; i < 2; i++)
          Logic(name: 'dbg_wl_mask_q$i', width: d.wrdataMask.width),
      ];
      final anyQ = Logic(name: 'dbg_wl_any_q');
      final second = Logic(name: 'dbg_wl_second_q');
      Sequential(clk, reset: reset, [
        anyQ < wrAny,
        second < wrAny & ~anyQ,
        If(
          wrAny & ~anyQ,
          then: [
            lastEn < d.wrdataEn,
            lastData[0] < d.wrdata,
            lastMask[0] < d.wrdataMask,
          ],
        ),
        If(second, then: [lastData[1] < d.wrdata, lastMask[1] < d.wrdataMask]),
      ]);
      final wl = [lastEn, ...lastData, ...lastMask].rconcat();
      addOutput('phy_dbg_wr_last', width: wl.width) <= wl;
      addOutput('phy_dbg_flags', width: 5) <=
          [timeout, rdyLost, fifoErr, overlap, wrOverlap].rconcat();
    }
    addOutput('phy_dbg_rd_q', width: rdQ.length * qDq.width) <= rdQ.rconcat();

    addOutput('phy_dqs_oe_seen', width: lanes) <=
        sticky([for (final e in oeSeen) e.$2].rconcat(), 'dqs_oe_seen');

    final wire = _Wiring(
      cmdWords: cmdWords,
      dqD: dqD,
      dmD: dmD,
      dqsD: dqsD,
      dqT: dqT,
      dqsT: dqsT,
      dqTSrc: dqTSrc,
      dqsTSrc: dqsTSrc,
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
    addOutput('sim_dq_t_src', width: c.lanes) <= w.dqTSrc.rconcat();
    addOutput('sim_dqs_t_src', width: c.lanes) <= w.dqsTSrc.rconcat();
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
    final group = idelayCtrl ? config.iodelayGroup : HarborIdelayCtrlUser.group;
    final dqIo = addInOut('ddr3_dq', pads.dq, width: c.dataWidth);
    final dqsPIo = addInOut('ddr3_dqs_p', pads.dqsP, width: c.lanes);
    final dqsNIo = addInOut('ddr3_dqs_n', pads.dqsN, width: c.lanes);

    // With the aligned CLKDIV, DQ and DM D and T1 go through one register
    // on that clock. Its reset is the PHY reset, synchronized to it.
    final div = config.alignedDqClkDiv ? clocks.clkDiv90! : clk;
    var divRst = reset;
    var dqD = w.dqD;
    var dmD = w.dmD;
    var dqT = w.dqT;
    if (config.alignedDqClkDiv) {
      // The reset asserts at once and releases on the second CLKDIV edge.
      // Its source is a kept flop, so no logic is in front of the sync.
      final src = Ddr3KeepFlop(
        clk,
        Const(0),
        reset,
        init: 1,
        name: 'div90_rst_src',
      ).q;
      final r1 = Logic(name: 'div90_rst_1');
      final r2 = Logic(name: 'div90_rst_2');
      Sequential(
        div,
        [r1 < Const(0), r2 < r1],
        reset: src,
        asyncReset: true,
        resetValues: {r1: Const(1), r2: Const(1)},
      );
      divRst = r2;
      Logic stage(Logic v, String n) {
        final q = Logic(name: n, width: v.width);
        Sequential(div, [q < v]);
        return q;
      }

      dqD = [for (var l = 0; l < c.lanes; l++) stage(w.dqD[l], 'dq_d90_$l')];
      dmD = [for (var l = 0; l < c.lanes; l++) stage(w.dmD[l], 'dm_d90_$l')];
      dqT = [
        for (var l = 0; l < c.lanes; l++)
          Ddr3KeepFlop(
            div,
            divRst,
            w.dqT[l],
            init: 1,
            name: 'dq_t90_${l}_io',
          ).q,
      ];
    }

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
      iodelayGroup: group,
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
        iodelayGroup: group,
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
          clkdiv: div,
          d: oserdesD(
            [for (var j = 0; j < 8; j++) dqD[l][8 * j + b]].rconcat(),
          ),
          t1: dqT[l],
          dataRateTq: 'BUF',
          rst: divRst,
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
        dataRateTq: 'BUF',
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
        clkdiv: div,
        d: oserdesD(dmD[l]),
        hasTristate: false,
        rst: divRst,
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
    if (!idelayCtrl) {
      w.rdy <= addInput(HarborIdelayCtrlUser.rdyPort, Logic());
      addOutput(HarborIdelayCtrlUser.rstPort) <= w.idelayRst;
      return;
    }
    w.rdy <=
        [
          for (var b = 0; b < config.idelayBanks; b++)
            XilinxIdelayctrl(
              refclk: clocks.ref!,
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

  /// The tristate of each lane 2 cycles before it is on T1.
  final List<Logic> dqTSrc;
  final List<Logic> dqsTSrc;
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
    required this.dqTSrc,
    required this.dqsTSrc,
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
