/// DDR3 read and write training on the DFI seam.
library;

import 'dart:async';

import 'package:rohd/rohd.dart';

import '../../bus/port/reg_fifo.dart';
import '../../bus/port/register_waist.dart';
import 'ddr3_bank_machine.dart';
import 'ddr3_dfi.dart';
import 'ddr3_jedec.dart';
import 'ddr3_phy_xilinx.dart' show Ddr3KeepFlop;
import 'ddr3_refresh.dart';
import 'ddr3_timers.dart';

int _bits(int n) => n <= 2 ? 1 : (n - 1).bitLength;

/// Build options of [Ddr3Train].
class Ddr3TrainConfig {
  /// Delay taps a sweep steps through, from 0. The read gate uses
  /// [Ddr3DfiConfig.gateTaps].
  final int taps;

  /// Fewest passing taps in a row that make an eye.
  final int minEye;

  /// Training runs before `cal_failed`.
  final int maxAttempts;

  /// Delay of one tap in ps. It sets the write DQ start of a quarter tCK
  /// above DQS.
  final int tapPs;

  /// Samples in a row that write leveling needs on each side of the CK
  /// edge. Use more than the jitter band over the tap size.
  final int wlConfirm;

  /// A lane with no write eye tries one tCK more write latency, then one
  /// tCK less.
  final bool writeLatSearch;

  /// Builds the register window.
  final bool runtimeTrainable;

  /// Hardware training waits for a window command. Memory requests wait
  /// with no error until the bus is released. Needs [runtimeTrainable].
  final bool firmwareStart;

  /// Most cycles from `dfi_dly_req` to `dfi_dly_ack`.
  final int dlyTimeout;

  /// Most cycles from a RD to its last data, or from a leveling strobe to
  /// `dfi_wrlvl_resp_valid`.
  final int respTimeout;

  /// Lets the leveling sweep be shorter than one tCK plus the confirm taps
  /// when the PHY has fewer delay steps. A lane whose CK edge falls in the
  /// part of the tCK that the sweep does not reach then fails
  /// `wrlvlNoEdge` at run time.
  final bool allowShortLeveling;

  /// Cycles the hardware sequence may run before it stops with
  /// [Ddr3CalFail.watchdog]. Null uses a bound from the worst run.
  final int? watchdogCycles;

  /// For bring-up only: the pattern write and read use all ones on every
  /// beat. The deskew and write steps then have no edge to find.
  final bool forceWritePattern;

  /// Adds `cal_desk_eye`: the read deskew eye of every DQ. With
  /// [readBeatSearch] it also adds `cal_desk_beat`: the capture beat of
  /// every DQ, 1 for the second fixed beat.
  final bool deskewDump;

  /// The deskew step sweeps each DQ at the two fixed capture beats of the
  /// PHY (`readDqBeat`) and keeps the longest eye. A DQ whose eye at one
  /// beat is cut by tap 0 or the top tap then gets its full eye at the
  /// other. Each DQ takes the middle of its own eye. Needs a PHY with
  /// [Ddr3DfiConfig.readBeat] and 32 taps or less.
  final bool readBeatSearch;

  /// Reads at each tap of the stress pass, 0 for no stress pass, else 8
  /// for each wave of [Ddr3Train.stressWaves] it uses, from the first, up
  /// to [Ddr3Train.stressBursts] for all of them. After the write steps,
  /// `patInit` writes those stress bursts at the trained write delays, and
  /// `deskew` and `center` run again on them. Each tap reads the bursts in
  /// turn, and a DQ passes only when all of them are right. Needs a PHY
  /// with write delays.
  final int stressReads;

  /// After `wlane`, the write latency of each lane must put its DQS
  /// (leveling taps plus latency in tCK) less than half a tCK from the
  /// lane before it, as the fly-by delay grows in small steps along a
  /// module. A lane that jumps takes the step that removes the jump and
  /// runs `wlane` again, and a lane that then fails, or a chain that needs
  /// a latency outside -1 to 1, fails with [Ddr3CalFail.wlatStep]. The
  /// chain starts from the `wlane` latency of lane 0, which can itself be a
  /// whole tCK off. So after an attempt that fails in a step after
  /// `wlane`, the next attempt runs the chain at the same offset, then the
  /// whole chain moves by +1, then by -1. A chain that needs a latency
  /// outside -1 to 1 moves to +1 at once, then a fail there moves to -1, so
  /// +1 gets one attempt. All ranks share the offset.
  /// The read back of `wlane` alone can pass at the wrong latency. Needs
  /// write leveling and a PHY with write delays.
  final bool flyByLatCheck;

  const Ddr3TrainConfig({
    this.taps = 32,
    this.minEye = 3,
    this.maxAttempts = 2,
    this.tapPs = 78,
    this.wlConfirm = 2,
    this.writeLatSearch = true,
    this.runtimeTrainable = false,
    this.firmwareStart = false,
    this.dlyTimeout = 40,
    this.respTimeout = 48,
    this.allowShortLeveling = false,
    this.watchdogCycles,
    this.forceWritePattern = false,
    this.deskewDump = false,
    this.readBeatSearch = false,
    this.stressReads = 0,
    this.flyByLatCheck = false,
  });

  /// Write DQ start above DQS in taps: a quarter of [tCkPs].
  int quarterTaps(int tCkPs) => ((tCkPs ~/ 4) + tapPs ~/ 2) ~/ tapPs;

  String get tag =>
      't${taps}_e${minEye}_a${maxAttempts}_p${tapPs}_c${wlConfirm}'
      '_l${writeLatSearch ? 1 : 0}_w${runtimeTrainable ? 1 : 0}'
      '_f${firmwareStart ? 1 : 0}_d${dlyTimeout}_r$respTimeout'
      '_s${allowShortLeveling ? 1 : 0}_g${watchdogCycles ?? 0}'
      '${forceWritePattern ? '_k1' : ''}${deskewDump ? '_dd' : ''}'
      '${readBeatSearch ? '_rb' : ''}'
      '${stressReads > 0 ? '_sr$stressReads' : ''}'
      '${flyByLatCheck ? '_fl' : ''}';

  void validate(Ddr3DfiConfig dfi) {
    if (taps < 2 || taps > 1 << dfi.delayWidth) {
      throw ArgumentError.value(taps, 'taps', 'not 2 to 2^delayWidth');
    }
    if (dfi.gateTaps > 1 << dfi.delayWidth) {
      throw ArgumentError.value(dfi.gateTaps, 'gateTaps');
    }
    if (minEye < 1 || minEye > taps) {
      throw ArgumentError.value(minEye, 'minEye');
    }
    if (maxAttempts < 1 || maxAttempts > 15) {
      throw ArgumentError.value(maxAttempts, 'maxAttempts', 'not 1 to 15');
    }
    if (tapPs < 1) throw ArgumentError.value(tapPs, 'tapPs');
    if (wlConfirm < 1 || wlConfirm > 7) {
      throw ArgumentError.value(wlConfirm, 'wlConfirm', 'not 1 to 7');
    }
    if (firmwareStart && !runtimeTrainable) {
      throw ArgumentError('firmwareStart needs runtimeTrainable');
    }
    if (runtimeTrainable && dfi.delayWidth > 8) {
      throw ArgumentError.value(dfi.delayWidth, 'delayWidth', 'above 8');
    }
    if (watchdogCycles != null && watchdogCycles! < 1) {
      throw ArgumentError.value(watchdogCycles, 'watchdogCycles');
    }
    if (dfi.writeLeveling && !dfi.hasOdelay) {
      throw ArgumentError('write leveling needs a write delay');
    }
    if (dlyTimeout < 1 || respTimeout < 8) {
      throw ArgumentError('timeouts too short');
    }
    if (readBeatSearch &&
        (!dfi.readBeat || !dfi.perBitRead || taps > 32 || dfi.delayWidth < 7)) {
      throw ArgumentError(
        'readBeatSearch needs a PHY with readBeat and per bit read delays, '
        '32 taps or less and a delay width of 7 or more',
      );
    }
    if (stressReads < 0 ||
        stressReads > Ddr3Train.stressBursts ||
        stressReads % 8 != 0) {
      throw ArgumentError.value(
        stressReads,
        'stressReads',
        'not a multiple of 8 from 0 to ${Ddr3Train.stressBursts}',
      );
    }
    if (flyByLatCheck &&
        (!dfi.writeLeveling || !dfi.hasOdelay || !writeLatSearch)) {
      throw ArgumentError(
        'flyByLatCheck needs write leveling, write delays and writeLatSearch',
      );
    }
    if (stressReads > 0 &&
        (!dfi.hasOdelay || dfi.delayWidth < 8 || dfi.colWidth < 10)) {
      throw ArgumentError(
        'stressReads needs a PHY with write delays, a delay width of 8 or '
        'more and 10 column bits',
      );
    }
  }
}

/// Training primitives. The window CMD register takes these codes.
enum Ddr3TrainCmd {
  nop,

  /// One delay port request with the given rank, lane, bit, sel, op and
  /// value.
  dly,

  /// MR3 MPR on, one BL8 read, MPR off. With gate enable set,
  /// `dfi_rdlvl_gate_en` is high for the read. The pass mask is valid on
  /// the prime DQ only, bit 0 of each lane, as a part may drive 0 on the
  /// other DQ (JESD79-3F 4.10.1).
  mprRead,

  /// ACT, one BL8 write of the training pattern to bank 0, row 0, column
  /// 8 x value, PRE.
  patWrite,

  /// ACT, one BL8 read of bank 0, row 0, column 8 x value, PRE. The result
  /// compares the data with the training pattern.
  patRead,

  /// Write leveling of one rank: the other rank to Qoff, MR1 A7 on, ODT
  /// after tMOD, DQS after tWLDQSEN, one strobe after tWLMRD, then DQS and
  /// ODT off, ODTLoff plus tAOF, MR1 A7 off, the other rank back on.
  wrlvl,

  /// Starts the hardware training sequence.
  runHw,

  /// Pays the refresh debt and gives the bus to the scheduler.
  release,

  /// As patWrite, with the inverse pattern and beats 1, 2, 4 and 7 masked.
  /// After a patWrite, the column holds the pattern on those beats and the
  /// inverse on the others when DM works. A patRead with gate enable expects
  /// that.
  patMask,
}

/// Values on `cal_state`.
enum Ddr3CalState {
  idle,

  /// Every delay of every enabled rank to 0.
  base,
  wrlvl,
  wrInit,
  gate,

  /// Read DQS sweep with MPR reads on the prime DQ.
  mprCenter,

  /// Lane write DQ sweep with pattern writes, pass on the prime DQ. A lane
  /// with no eye tries one tCK more write latency, then one tCK less.
  wlane,
  patInit,
  deskew,
  center,
  wcenter,

  /// A pattern write, a masked write of the inverse pattern, and a read
  /// that must give the pattern.
  dmCheck,
  done,
  failed,

  /// Waiting for window commands.
  firmware,
}

/// Fail codes, per lane and on `cal_fail_code`.
enum Ddr3CalFail {
  none,

  /// Write leveling saw no 0 to 1 step of the CK sample.
  wrlvlNoEdge,

  /// The read gate passed on fewer than `minEye` taps in a row.
  gateNoWindow,

  /// A DQ bit read passed on fewer than `minEye` taps in a row.
  deskewNoEye,

  /// The lane read passed on fewer than `minEye` taps in a row.
  readNoEye,

  /// The lane or bit write passed on fewer than `minEye` taps in a row,
  /// also after the write latency steps.
  writeNoEye,

  /// No `dfi_dly_ack` in time.
  dlyTimeout,

  /// No read data in time.
  readTimeout,

  /// No `dfi_wrlvl_resp_valid` in time.
  wrlvlTimeout,

  /// A masked write changed the column, so DM is outside its eye.
  dmNoEye,

  /// The hardware sequence ran past its cycle bound.
  watchdog,

  /// A DQ or lane read passed on fewer than `minEye` taps in a row in the
  /// stress pass ([Ddr3TrainConfig.stressReads]).
  stressNoEye,

  /// The write latency of a lane does not fit the fly-by order of its
  /// neighbours ([Ddr3TrainConfig.flyByLatCheck]).
  wlatStep,
}

/// Window registers, by word offset.
enum Ddr3TrainReg {
  cmd,
  status,
  resp,
  pass0,
  pass1,
  resultSel,
  result,
  taps,
  debt,
  deskew,
}

/// A RAM with one write port and an asynchronous read, for LUT RAM.
class Ddr3TrainRam extends Module with SystemVerilog {
  final int width;
  final int depth;
  final int addrWidth;

  Logic get rdData => output('rd_data');

  Ddr3TrainRam(
    Logic clk, {
    required this.width,
    required this.depth,
    required Logic wrEn,
    required Logic wrAddr,
    required Logic wrData,
    required Logic rdAddr,
    super.name = 'ddr3_train_ram',
  }) : addrWidth = _bits(depth),
       super(
         definitionName: 'Ddr3TrainRam_${width}x$depth',
         reserveDefinitionName: true,
       ) {
    clk = addInput('clk', clk);
    wrEn = addInput('wr_en', wrEn);
    wrAddr = addInput('wr_addr', wrAddr, width: addrWidth);
    wrData = addInput('wr_data', wrData, width: width);
    rdAddr = addInput('rd_addr', rdAddr, width: addrWidth);
    final out = Logic(name: 'rd_out', width: width);
    addOutput('rd_data', width: width) <= out;

    final unknown = LogicValue.filled(width, LogicValue.x);
    final cells = List<LogicValue>.filled(depth, unknown);
    void read() {
      final a = rdAddr.value;
      out.put(a.isValid && a.toInt() < depth ? cells[a.toInt()] : unknown);
    }

    read();
    rdAddr.glitch.listen((_) => read());
    clk.glitch.listen((event) {
      if (event.previousValue != LogicValue.zero ||
          event.newValue != LogicValue.one) {
        return;
      }
      final we = wrEn.value;
      if (!we.isValid) {
        // An X enable can write any entry, so all of them become X.
        cells.fillRange(0, depth, unknown);
        unawaited(Simulator.clkStable.first.then((_) => read()));
      } else if (we.toBool()) {
        final wa = wrAddr.value;
        if (!wa.isValid) throw StateError('$name: write address not valid');
        if (wa.toInt() < depth) cells[wa.toInt()] = wrData.value;
        unawaited(Simulator.clkStable.first.then((_) => read()));
      }
    });
  }

  @override
  String? definitionVerilog(String definitionType) =>
      '''
module $definitionType (
  input logic clk,
  input logic wr_en,
  input logic [${addrWidth - 1}:0] wr_addr,
  input logic [${width - 1}:0] wr_data,
  input logic [${addrWidth - 1}:0] rd_addr,
  output logic [${width - 1}:0] rd_data
);
  logic [${width - 1}:0] mem [0:${depth - 1}];
  always_ff @(posedge clk) begin
    if (wr_en) mem[wr_addr] <= wr_data;
  end
  assign rd_data = mem[rd_addr];
endmodule''';
}

/// Step classes of [Ddr3TrainAlu], by the math of the step result.
enum Ddr3TrainAluClass {
  /// Middle of the run.
  mid,

  /// Middle of the run with the edge rule, less the lowest middle.
  desk,

  /// Write DQS plus the middle.
  wr,

  /// Write DQS plus a quarter tCK.
  wri,

  /// The leveling candidate.
  lvl,

  /// The pattern column write delay.
  pat,
}

/// The one adder of the hardware sequence. The micro-step `us` is one-hot
/// and runs each cycle. It writes the register X. All sums have the width of
/// the window math, so a negative value is a two's complement number.
/// Micro-steps:
/// - 0: X = lo + len
/// - 1: for [Ddr3TrainAluClass.desk], a run that starts on tap 0 and has
///   X != [n] takes X = X - (laneMax >> 1). Any other run takes
///   X = lo + (len >> 1). The flags `lo == 0` and `X == n` are kept.
/// - 2: for [Ddr3TrainAluClass.desk], a run with X == [n] that does not start
///   on tap 0 takes X = lo + (laneMax >> 1).
///
///   While the `own_eye` input is high every run takes X = lo + (len >> 1)
///   in step 1, and step 2 does nothing.
/// - 3: by class, X = X - minC, R + X, R + quarter, R or the pattern column
///   delay of `col`. R is the picked write delay or leveling candidate. A
///   negative result of X - minC or of the pattern step down reads as 0.
/// - 4: the calc sub-state holds X, and `sat_x` is the result.
///
/// `sat_x` is X limited to the delay range.
class Ddr3TrainAlu extends Module {
  final int tw;
  final int dlw;
  final int quarter;
  final int patStep;

  /// Taps of the deskew sweep.
  final int n;

  /// With an `own_eye` input: while it is high, the deskew middle is the
  /// middle of the run with no edge rule.
  final bool ownEye;

  /// Width of the window math: wide enough for the sum of a delay and a
  /// window position.
  int get width => (tw > dlw ? tw : dlw) + 2;

  Logic get x => output('x');
  Logic get satX => output('sat_x');

  Ddr3TrainAlu(
    Logic clk,
    Logic reset, {
    required Logic us,
    required Logic cls,
    required Logic col,
    required Logic lo,
    required Logic len,
    required Logic laneMax,
    required Logic minC,
    required Logic r,
    required this.n,
    required this.tw,
    required this.dlw,
    required this.quarter,
    required this.patStep,
    Logic? ownEye,
    super.name = 'ddr3_train_alu',
  }) : ownEye = ownEye != null,
       super(
         definitionName:
             'Ddr3TrainAlu_t${tw}_d${dlw}_q${quarter}_p${patStep}_n$n'
             '${ownEye != null ? '_o' : ''}',
         reserveDefinitionName: true,
       ) {
    final w = width;
    if (minC.width != w || r.width != w) {
      throw ArgumentError(
        'minC and r are ${minC.width} and ${r.width} bits, not $w for tw $tw '
        'and dlw $dlw',
      );
    }
    if (n >= 1 << tw) {
      throw ArgumentError.value(n, 'n', 'does not fit in tw $tw');
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    us = addInput('us', us, width: 5);
    cls = addInput('cls', cls, width: 3);
    col = addInput('col', col, width: 2);
    lo = addInput('lo', lo, width: tw);
    len = addInput('len', len, width: tw);
    laneMax = addInput('lane_max', laneMax, width: tw);
    minC = addInput('min_c', minC, width: w);
    r = addInput('r', r, width: w);
    final own = ownEye == null ? null : addInput('own_eye', ownEye);

    final xq = Logic(name: 'alu_x', width: w);
    final atLo = Logic(name: 'alu_at_lo');
    final atHi = Logic(name: 'alu_at_hi');
    Logic isCls(Ddr3TrainAluClass c) => cls.eq(Const(c.index, width: 3));
    final u0 = us[0];
    final u1 = us[1];
    final u2 = us[2];
    final u3 = us[3];
    final desk = isCls(Ddr3TrainAluClass.desk);
    final wrC = isCls(Ddr3TrainAluClass.wr);
    final wriC = isCls(Ddr3TrainAluClass.wri);
    final lvlC = isCls(Ddr3TrainAluClass.lvl);
    final patC = isCls(Ddr3TrainAluClass.pat);
    final loZero = lo.eq(0);
    final xAtN = xq.eq(Const(n, width: w));
    final edgeLo =
        (own == null
                ? u1 & desk & loZero & ~xAtN
                : u1 & desk & loZero & ~xAtN & ~own)
            .named('alu_edge_lo');
    final edgeHi =
        (own == null
                ? u2 & desk & atHi & ~atLo
                : u2 & desk & atHi & ~atLo & ~own)
            .named('alu_edge_hi');
    final colStep = (col.eq(0) | col.eq(2)).named('alu_col_step');
    final patDown = (u3 & patC & col.eq(0)).named('alu_pat_down');
    final clamp = ((u3 & desk) | patDown).named('alu_clamp');
    final sub = (edgeLo | clamp).named('alu_sub');
    final u3r = (u3 & (wrC | wriC | lvlC | patC)).named('alu_u3_r');
    final u3z = (u3 & (lvlC | patC & ~colStep)).named('alu_u3_zero');

    // Operand A: lo, X or R.
    final a = mux<Logic>(
      u3r,
      r,
      mux<Logic>(edgeLo | (u3 & desk), xq, lo.zeroExtend(w)),
    );
    // Operand B: 0 len / 2, 1 len, 2 laneMax / 2, 3 minC, 4 constant (the
    // quarter, or the pattern step), 6 X, 7 zero.
    final b2 = (u3 & ~desk).named('alu_b2');
    final b1 = (edgeLo | u2 | (u3 & desk) | (u3 & wrC) | u3z).named('alu_b1');
    final b0 = (u0 | (u3 & desk) | u3z).named('alu_b0');
    final b = mux<Logic>(
      b2,
      mux<Logic>(
        b1,
        mux<Logic>(b0, Const(0, width: w), xq),
        mux<Logic>(wriC, Const(quarter, width: w), Const(patStep, width: w)),
      ),
      mux<Logic>(
        b1,
        mux<Logic>(b0, minC, (laneMax >>> 1).zeroExtend(w)),
        mux<Logic>(b0, len.zeroExtend(w), (len >>> 1).zeroExtend(w)),
      ),
    );
    // One adder: {a, 1} + {b ^ sub, sub} carries sub into the sum.
    final full = ([a, Const(1)].concat() + [b ^ sub.replicate(w), sub].concat())
        .named('alu_full');
    final res = full.getRange(1, w + 1).named('alu_res');
    final wx = (u0 | u1 | edgeHi | (u3 & (desk | wrC | wriC | lvlC | patC)))
        .named('alu_write_x');
    Sequential(clk, [
      If(
        reset,
        then: [xq < 0, atLo < 0, atHi < 0],
        orElse: [
          If(u1, then: [atLo < loZero, atHi < xAtN]),
          If(
            wx,
            then: [
              xq < mux<Logic>(clamp & res[w - 1], Const(0, width: w), res),
            ],
          ),
        ],
      ),
    ]);
    final top = (1 << dlw) - 1;
    addOutput('x', width: w) <= xq;
    addOutput('sat_x', width: dlw) <=
        mux<Logic>(
          xq.gt(Const(top, width: w)),
          Const(top, width: dlw),
          xq.getRange(0, dlw),
        );
  }
}

/// Training engine. It owns the DFI from `start` (init done) until it
/// releases the bus, and refreshes every rank that `geo_ranks` enables while
/// it runs.
///
/// One primitive engine runs the [Ddr3TrainCmd] primitives. The hardware
/// sequence and the register window share it through a mux. Between two
/// primitives the engine answers `dfi_phyupd_req`, then sends the REF that
/// are due to all ranks that owe one. A due REF waits for at most one
/// update window, and a request still high at the end of its window is not
/// answered again until it falls, so debt stays at 1 or less.
/// Every wait has a cycle limit and a fail code. After a timeout the engine
/// waits one more limit, so a late ack or late read data does not reach the
/// next primitive. Before it releases the bus it sends one more REF to the
/// enabled ranks. A tREFI that ends in that REF is paid before the release.
///
/// Delay semantics: the read DQS delay moves the capture point later and
/// the read DQ delay moves the data later, so the sample point in a bit
/// moves with DQS minus DQ. `writeLat` adds whole tCK to a lane write, a
/// two's complement value, so -1 is one tCK earlier.
///
/// Hardware sequence, after `base` sets every delay of every enabled rank
/// to 0, for each rank below `geo_ranks`:
/// 1. `wrlvl` (fly-by PHY): sweep the DQS write delay of each lane over
///    [wlTaps] taps from 0 and find the first 1 after
///    [Ddr3TrainConfig.wlConfirm] 0s, held for as many 1s. A lane whose CK
///    edge is less than that many taps after tap 0 levels on the next edge,
///    one tCK late, and `wlane` takes that tCK back with write latency -1.
/// 2. `wrInit` (PHY with a write delay): DQ write delay to DQS plus a
///    quarter tCK.
/// 3. `gate` (PHY with a gate delay): sweep the gate delay with MPR reads,
///    pass is `dfi_rdlvl_resp`, take the middle of the longest pass run.
/// 4. `mprCenter`: sweep the read DQS delay with MPR reads, pass on the
///    prime DQ, take the middle. Reads are good before the first write.
/// 5. `wlane` (PHY with a write delay): sweep the lane write DQ delay above
///    DQS, a pattern write and read per tap, pass on the prime DQ. A lane
///    with no eye gets write latency +1, then -1, and the sweep runs again.
///    With [Ddr3TrainConfig.flyByLatCheck], a lane whose latency does not
///    fit the lane before it takes the latency that fits, and the sweep
///    runs once more.
///    A PHY with a write phase and no write delay sweeps the lane write
///    DQS over [Ddr3TrainConfig.taps] taps in the same way. At 3000 ps that
///    is the phases 0 and 1 (32 taps, less than 2 x 19), and the write
///    latency retry adds whole tCK, so a lane can move -1 to +1.5 tCK in
///    half tCK steps. When both phases pass, the middle of the run gives
///    phase 0, and `result` [8] and `cal_lane_wphase_both` are set: the
///    lane then has the least margin, near the tDQSS limit in both.
/// 6. `patInit`: write the pattern to [patCols] columns, at the lane write
///    delay less [patStep], at it, and above it, then load the lane delay
///    again. Each bit then has a good copy before write centering.
/// 7. `deskew` (PHY with per bit read delays): read DQS to the top tap,
///    sweep each DQ read delay with pattern reads of all columns, a bit
///    passes when one column reads right. Then set each bit to its
///    eye middle less the lowest middle of the lane. A run that touches tap
///    0 or the top tap takes its middle from its open edge and the longest
///    run of the lane. With [Ddr3TrainConfig.readBeatSearch] the sweep
///    runs at the two fixed capture beats, each bit keeps its longest run
///    and its beat, and takes the middle of that run.
/// 8. `center`: sweep the read DQS delay with pattern reads of all columns,
///    pass when all bits of the lane pass, take the middle.

/// 9. `wcenter` (PHY with a write delay): sweep the write DQ delay above
///    DQS, per bit and DM when the PHY has per bit write delays. DM, which
///    no read shows, takes the window of the prime DQ.
/// 10. `dmCheck` (PHY with a write delay):
///    write the pattern to column 24, write the inverse pattern there with
///    beats 1, 2, 4 and 7 masked, and read back. A lane whose masked beats
///    changed or other beats did not fails with `dmNoEye`.
///
/// With [Ddr3TrainConfig.stressReads] a stress pass follows: `patInit`
/// writes the training pattern to column 0 and the stress bursts
/// ([stressByte]) of `stressReads` at the delays of `wcenter`, with no delay
/// loads,
/// then `deskew` and `center` run again on them. Each tap reads the stress
/// bursts in turn, and a bit passes only when every read is right. A tap
/// stops its reads when every DQ has failed one. The stress writes go out back
/// to back: the inverse, the data, then the inverse to a spare column,
/// so a DQS a whole tCK off fails the pass. With
/// [Ddr3TrainConfig.readBeatSearch] the beat search and the own eye middle
/// are for this pass only. The rank ends with the `center` of the stress
/// pass, and a fail in this pass has the code [Ddr3CalFail.stressNoEye].
/// `cal_stress_pass` and status bit 6 are high while the pass runs.
///
/// A watchdog stops the hardware sequence with [Ddr3CalFail.watchdog]
/// after [watchdogBound] cycles, or [Ddr3TrainConfig.watchdogCycles]. It
/// then ignores phyupd requests, so the bus is released.
///
/// A write sweep stops at the top tap. A step fails a lane when its run is
/// shorter than [Ddr3TrainConfig.minEye]. A failed run starts again from
/// `base`, up to [Ddr3TrainConfig.maxAttempts] runs, then `cal_failed` sets.
/// Done or failed, the engine releases the bus. A lane passes when it has no
/// fail code and its rank ended the last step. After `cal_failed` the bus is
/// released and stays failed until reset.
///
/// The pattern goes to bank 0, row 0, columns 0, 8 and 16 of each rank, the
/// dmCheck write to column 24, and with [Ddr3TrainConfig.stressReads] the
/// stress bursts to columns 32 to 8 x (stress bursts + 3) and a spare burst
/// to column 504, so training changes those bursts.
///
/// Register window, 32-bit words at byte offset 4 x [Ddr3TrainReg] index:
/// - `cmd` (0x00): write [3:0] [Ddr3TrainCmd], [4] gate enable (on patRead:
///   expect the patMask data), [7:5] sel,
///   [9:8] op, [13:10] bit, [19:14] lane, [20] rank, [31:24] value. Only a
///   full word write starts a command. It sets reject when SEL is not all
///   ones, a command waits, the hardware sequence runs, the bus is
///   released, or a command other than dly names a rank at or above
///   `geo_ranks`. For patWrite and patRead, value bits 1:0 select column
///   8 x value. With [Ddr3TrainConfig.stressReads], value bits 7:2 (p)
///   above 0 select stress burst p - 1 ([stressByte]) at column
///   8 x (p + 3) in place of the training pattern. A p above
///   [stressBursts], or a patMask with p above 0, sets reject. A read gives
///   the last command.
/// - `status` (0x04): [0] busy, [1] released, [2] `cal_done`, [3]
///   `cal_failed`, [4] reject, [5] a phyupd request was held past its
///   window (sticky, also on `cal_phyupd_ignored`), [6] the stress pass
///   runs (`cal_stress_pass`), [11:8] [Ddr3CalFail]
///   of the last window command, [15:12] `cal_state`, [19:16]
///   `cal_attempts`, [23:20] `cal_fail_code`, [26:24] `cal_fail_lane`, [27]
///   `cal_fail_rank`, [28] `init_done`, [29] `init_failed`, [30]
///   `phy_init_timeout`, [31] `phy_idelay_rdy`. The PHY bits read 0 when
///   the PHY has no such signal.
/// - `resp` (0x08): lane response of the last primitive, the gate response
///   over the whole read or the leveling sample.
/// - `pass0` and `pass1` (0x0C, 0x10): pass per DQ bit of the last read,
///   bits 31:0 and 63:32.
/// - `resultSel` (0x14): [2:0] lane, [8] rank for `result`, `taps` and
///   `deskew`, [14:12] DQ bit for `deskew`. Only a full word write sets it.
/// - `result` (0x18): [3:0] fail code, [4] pass, [5] done, [7:6] write
///   latency added, two's complement, [8] on a write phase build: the
///   lane write passed in both phases of its sweep, so it has the least
///   tDQSS margin.
/// - `taps` (0x1C): [7:0] write DQS, [15:8] gate, [23:16] read DQS,
///   [31:24] write DQ delay.
/// - `debt` (0x20): refresh debt, 4 bits per rank.
/// - `deskew` (0x24): [7:0] the DQ bits of the selected lane whose deskew
///   eye was at least [Ddr3TrainConfig.minEye], [15:8] and [23:16] the
///   first and last tap of the eye of the selected bit, both 0 when it had
///   none. With [Ddr3TrainConfig.readBeatSearch], [24] is the beat of the
///   eye, 1 for the second fixed beat. Values of the last deskew run,
///   cleared when a run starts.
///   `cal_lane_deskew_pass` has the bits of every lane.
///
/// A read has no side effects. An address outside 0x00 to 0x24 or not on a
/// word answers with ERR.
class Ddr3Train extends Module {
  final Ddr3DfiConfig dfi;
  final Ddr3TrainConfig train;
  final int tCkPs;

  Logic get csN => output('cs_n');
  Logic get rasN => output('ras_n');
  Logic get casN => output('cas_n');
  Logic get weN => output('we_n');
  Logic get bank => output('bank');
  Logic get address => output('address');
  Logic get odt => output('odt');
  Logic get released => output('released');

  /// The same value as [released], from its own flop.
  Logic get releasedWr => output('released_wr');

  static int get stateWidth => _bits(Ddr3CalState.values.length);
  static int get failWidth => _bits(Ddr3CalFail.values.length);
  static int get cmdWidth => 4;

  /// Width of the read DQS tap result.
  int get tapWidth => _bits(train.taps);

  /// Width of the gate result.
  int get gateWidth => _bits(dfi.gateTaps < 2 ? 2 : dfi.gateTaps);

  /// Bits of one lane result on `cal_lane_taps`: write DQS (delayWidth),
  /// gate ([gateWidth]), read DQS ([tapWidth]) and write DQ (delayWidth),
  /// low first.
  int get tapsBits => tapWidth + gateWidth + 2 * dfi.delayWidth;

  /// Steps the hardware sequence leaves out. Only tests set it, through a
  /// [Ddr3Controller] subclass.
  final Set<Ddr3CalState> skip;

  /// Columns of the pattern: with a write delay, three writes at the lane
  /// write delay less, at and above [patStep] taps.
  int get patCols => dfi.hasOdelay ? 3 : 1;

  /// Write delay step between the pattern columns: 3/8 of a quarter tCK.
  int get patStep {
    final q = train.quarterTaps(tCkPs) * 3 ~/ 8;
    return q < 1 ? 1 : q;
  }

  /// Taps of the leveling sweep: one tCK plus [Ddr3TrainConfig.wlConfirm]
  /// taps on each side and one more, so every CK phase has an edge with
  /// its 0s and 1s in the sweep. A PHY with fewer delay steps sweeps all of
  /// them, and a lane with CK just past tap 0 may then not level.
  int get wlTaps {
    final range = 1 << dfi.delayWidth;
    return wlTapsWanted < range ? wlTapsWanted : range;
  }

  /// [wlTaps] before the delay range limit.
  int get wlTapsWanted =>
      (tCkPs + train.tapPs - 1) ~/ train.tapPs + 2 * train.wlConfirm + 1;

  /// Steps of one rank in order for this PHY.
  List<Ddr3CalState> get steps => [
    for (final s in [
      if (dfi.writeLeveling) Ddr3CalState.wrlvl,
      if (dfi.hasOdelay) Ddr3CalState.wrInit,
      if (dfi.gateTaps > 0) Ddr3CalState.gate,
      Ddr3CalState.mprCenter,
      if (dfi.hasOdelay || dfi.writePhase) Ddr3CalState.wlane,
      Ddr3CalState.patInit,
      if (dfi.perBitRead) Ddr3CalState.deskew,
      Ddr3CalState.center,
      if (dfi.hasOdelay) Ddr3CalState.wcenter,
      if (dfi.hasOdelay) Ddr3CalState.dmCheck,
    ])
      if (!skip.contains(s)) s,
  ];

  /// Beats that patMask masks: 1, 2, 4 and 7. The set has no 2-beat
  /// period, so a DM a whole tCK early or late shows.
  static bool _dmMasked(int beat) => const {1, 2, 4, 7}.contains(beat);

  /// Training pattern byte of beat [beat] on [lane]. Beats 2k and 2k + 1
  /// are inverses, so every bit toggles inside each pair.
  static int patternByte(int beat, int lane) {
    const p = [0xA5, 0x5A, 0xF0, 0x0F, 0xCC, 0x33, 0xFF, 0x00];
    final s = lane % 8;
    final v = p[beat];
    return ((v << s) | (v >> (8 - s))) & 0xFF;
  }

  /// Training pattern word of beat [beat] for a [dataWidth] bus.
  static BigInt patternWord(int beat, int dataWidth) {
    var w = BigInt.zero;
    for (var l = 0; l < dataWidth ~/ 8; l++) {
      w |= BigInt.from(patternByte(beat, l)) << (8 * l);
    }
    return w;
  }

  /// Victim beats of the stress bursts, beat 0 first: a lone 1 at beat 4
  /// after 4 beats of 0 and at beat 5 after 5, lone 1s at beats 1, 3 and 6
  /// and a lone 0 at beat 2, and the inverse of each.
  static const List<List<int>> stressWaves = [
    [0, 0, 0, 0, 1, 0, 0, 0],
    [1, 1, 1, 1, 0, 1, 1, 1],
    [0, 0, 0, 0, 0, 1, 0, 0],
    [1, 1, 1, 1, 1, 0, 1, 1],
    [0, 1, 0, 1, 0, 0, 1, 0],
    [1, 0, 1, 0, 1, 1, 0, 1],
  ];

  /// Stress bursts of [Ddr3TrainConfig.stressReads]: each wave on each of
  /// the 8 bits of a lane.
  static const int stressBursts = 48;

  /// Stress burst [s] byte of beat [beat] on [lane]. Bit (s + lane) % 8 of
  /// the lane is the victim with wave s ~/ 8 of [stressWaves]. The other 7
  /// bits have the inverse, so all of them change the other way into each
  /// pulse of the victim.
  static int stressByte(int s, int beat, int lane) {
    final x = stressWaves[s ~/ 8][beat];
    final v = (s + lane) % 8;
    return x == 1 ? 1 << v : 0xFF & ~(1 << v);
  }

  /// Stress burst [s] word of beat [beat] for a [dataWidth] bus.
  static BigInt stressWord(int s, int beat, int dataWidth) {
    var w = BigInt.zero;
    for (var l = 0; l < dataWidth ~/ 8; l++) {
      w |= BigInt.from(stressByte(s, beat, l)) << (8 * l);
    }
    return w;
  }

  /// Cycles of the longest primitive or REF with the timings of [c], plus
  /// the timeouts and their drain. The build checks the preset timings only.
  /// Timings loaded from the SPD at run time are not checked.
  static int worstPrimitive(
    Ddr3DfiConfig dfi,
    Ddr3TrainConfig t,
    Ddr3Clocks c,
  ) {
    final ck =
        4 * c.tMod +
        c.tWldqsen +
        c.tWlmrd +
        dfi.tphyWrlat +
        c.cwl +
        c.tRcd +
        c.tRas +
        c.tRp +
        c.tWr +
        8;
    final to = t.respTimeout > t.dlyTimeout ? t.respTimeout : t.dlyTimeout;
    final prim = (ck + dfi.ratio - 1) ~/ dfi.ratio + 2 * to + 16;
    // A REF, also the one before the release, holds the bus for tRFC.
    final ref = (c.tRfc + dfi.ratio - 1) ~/ dfi.ratio + 4;
    return prim > ref ? prim : ref;
  }

  /// Operands the wait sequencer adds, one a cycle.
  static const int waitOperands = 10;

  /// Cycles from the rise of `start` until the wait registers are final:
  /// the rise, one cycle per operand, and the last write.
  static const int waitCycles = waitOperands + 2;

  /// Taps one sweep of [s] steps through.
  int sweepTaps(Ddr3CalState s) => switch (s) {
    Ddr3CalState.gate => dfi.gateTaps,
    Ddr3CalState.wrlvl => wlTaps,
    _ => train.taps,
  };

  /// The class of the ALU math that gives the result of [s].
  Ddr3TrainAluClass aluClassOf(Ddr3CalState s) => switch (s) {
    Ddr3CalState.deskew => Ddr3TrainAluClass.desk,
    Ddr3CalState.wlane || Ddr3CalState.wcenter => Ddr3TrainAluClass.wr,
    Ddr3CalState.wrInit => Ddr3TrainAluClass.wri,
    Ddr3CalState.wrlvl => Ddr3TrainAluClass.lvl,
    Ddr3CalState.patInit => Ddr3TrainAluClass.pat,
    _ => Ddr3TrainAluClass.mid,
  };

  /// Targets of [s] in one sweep: lanes times bits a lane.
  int _targets(Ddr3CalState s) {
    final pbw = dfi.hasOdelay && dfi.perBitWrite;
    return dfi.lanes *
        switch (s) {
          Ddr3CalState.deskew => 8,
          Ddr3CalState.wrInit ||
          Ddr3CalState.wlane ||
          Ddr3CalState.patInit ||
          Ddr3CalState.wcenter => pbw ? 9 : 1,
          _ => 1,
        };
  }

  /// Targets of one rank in one attempt, by the sub-state that runs the ALU
  /// for them: result loads (`calc`), evals (`evalA`) and deskew evals
  /// (`evalB`). A write latency retry sweeps the lane write step again, so
  /// [wlaneSweeps] is 1 plus the retries.
  ({int fin, int evalA, int evalB}) aluTargets({int wlaneSweeps = 1}) {
    var fin = 0;
    var evalA = 0;
    var evalB = 0;
    for (final s in steps) {
      final n = _targets(s);
      switch (s) {
        case Ddr3CalState.dmCheck:
          break;
        case Ddr3CalState.patInit:
          // One load for each column and one for the lane delay again.
          if (dfi.hasOdelay) fin += (patCols + 1) * n;
        case Ddr3CalState.wrInit:
          fin += n;
        case Ddr3CalState.wlane:
          fin += n;
          evalA += wlaneSweeps * n;
        case Ddr3CalState.deskew:
          fin += n;
          evalA += n;
          evalB += n;
        default:
          fin += n;
          evalA += n;
      }
    }
    return (fin: fin, evalA: evalA, evalB: evalB);
  }

  /// Cycles the ALU micro-steps add for one rank in one attempt: 5 for each
  /// result load, 1 for each eval and 3 for each deskew eval. It counts the
  /// most write latency retries.
  int get aluCycles {
    final t = aluTargets(
      wlaneSweeps:
          1 + (train.writeLatSearch ? 2 : 0) + (train.flyByLatCheck ? 1 : 0),
    );
    return 5 * t.fin + t.evalA + 3 * t.evalB;
  }

  /// Cycles of a run that times out on every primitive and waits a REF
  /// before each, for every attempt, with timings [preset].
  int watchdogBound(Ddr3Clocks? preset) =>
      watchdogBase(preset) + train.maxAttempts * dfi.ranks * aluCycles;

  /// [watchdogBound] without the ALU micro-step cycles.
  int watchdogBase(Ddr3Clocks? preset) {
    final c = dfi;
    final t = train;
    // A read takes 2 more cycles for the read pipeline.
    final w = preset == null
        ? 2 * (t.respTimeout > t.dlyTimeout ? t.respTimeout : t.dlyTimeout) +
              258
        : worstPrimitive(c, t, preset) +
              (preset.tRfc + c.ratio - 1) ~/ c.ratio +
              10;
    final l = c.lanes;
    final pbw = c.hasOdelay && c.perBitWrite;
    final wb = pbw ? 9 : 1;
    final rb = c.perBitRead ? 8 : 1;
    final od = c.hasOdelay;
    // Deskew sweeps of each pass, and the stress pass: its writes and its
    // deskew and center with stressReads reads a tap.
    final stressOn = t.stressReads > 0;
    final bs = t.readBeatSearch ? 2 : 1;
    final bs1 = stressOn ? 1 : bs;
    final stressPass = !stressOn
        ? 0
        : t.stressReads +
              1 +
              (l + bs * t.taps * (l * 8 + t.stressReads) + l * 8) +
              t.taps * (l + t.stressReads) +
              l;
    final base = c.ranks * l * (od ? 3 + wb : 0) + c.ranks * l * (2 + rb);
    final rank =
        (c.writeLeveling ? wlTaps * (l + 1) : 0) +
        (od ? l * wb : 0) +
        (c.gateTaps > 0 ? c.gateTaps * (l + 1) : 0) +
        t.taps * (l + 1) +
        (od ? (t.flyByLatCheck ? 4 : 3) * t.taps * (l * wb + 2) + 2 * l : 0) +
        (od ? 4 * (l * wb + 1) : 1) +
        (c.perBitRead ? l + bs1 * t.taps * (l * 8 + 3) + l * 8 : 0) +
        t.taps * (l + 3) +
        stressPass +
        l +
        (od ? t.taps * (l * wb + 2) + l * wb + 3 : 0);
    // The sequencer steps one target a cycle three times per tap.
    final steps =
        8 *
        (wlTaps > t.taps ? wlTaps : t.taps) *
        l *
        wb *
        3 *
        (bs1 + (stressOn ? bs : 0));
    // A write latency retry waits one cycle per lane for the registered pick.
    final latWait = t.writeLatSearch ? (t.flyByLatCheck ? 3 : 2) * (l + 1) : 0;
    return t.maxAttempts *
            ((base + c.ranks * rank) * w + c.ranks * (steps + latWait)) +
        waitCycles +
        1024;
  }

  Ddr3Train(
    Logic clk,
    Logic reset, {
    required Logic start,
    required Logic geoRanks,
    required Ddr3Timers timers,
    required Logic rddata,
    required Logic rddataValid,
    required Logic wrlvlResp,
    required Logic wrlvlRespValid,
    required Logic rdlvlResp,
    required Logic dlyAck,
    required Logic phyupdReq,
    Logic? initFailed,
    Logic? phyInitTimeout,
    Logic? phyIdelayRdy,
    required this.tCkPs,
    Ddr3Clocks? preset,
    HarborRegisterWaist? window,
    required this.dfi,
    this.train = const Ddr3TrainConfig(),
    Ddr3Drive drive = Ddr3Drive.rzq6,
    Ddr3Rtt rttNom = Ddr3Rtt.off,
    bool odtWrite = false,
    this.skip = const {},
    bool leadCheck = true,
    super.name = 'ddr3_train',
  }) : super(
         definitionName: ddr3DefinitionName(
           'Ddr3Train',
           '${dfi.tag}_${train.tag}_k${tCkPs}_d${drive.bits}'
               '_n${rttNom.bits}_o${odtWrite ? 1 : 0}'
               '${timers.fixed ? '_${Ddr3Timers.presetTag(timers.preset)}' : '_ld'}'
               '${skip.isEmpty ? '' : '_s${skip.map((s) => s.index).join('_')}'}'
               '${window == null ? '' : '_wa${window.addressWidth}_wd${window.dataWidth}'}',
         ),
       ) {
    dfi.validate();
    train.validate(dfi);
    if (train.dlyTimeout < dfi.dlyAckMax + 8) {
      throw ArgumentError.value(
        train.dlyTimeout,
        'dlyTimeout',
        'below ${dfi.dlyAckMax + 8}: the PHY takes up to ${dfi.dlyAckMax} '
            'cycles to ack a delay request',
      );
    }
    // Write latency -1 needs the write data lead (see [Ddr3DfiConfig]).
    // Only a test turns the check off, to show what fails without it.
    if (leadCheck &&
        dfi.writeLeveling &&
        train.writeLatSearch &&
        dfi.wrdataLead != 1) {
      throw ArgumentError.value(
        dfi.wrdataLead,
        'wrdataLead',
        'not 1 with write leveling and writeLatSearch',
      );
    }
    if (train.runtimeTrainable != (window != null)) {
      throw ArgumentError('runtimeTrainable and window go together');
    }
    if (window != null && (window.dataWidth != 32 || window.addressWidth < 6)) {
      throw ArgumentError(
        'the window needs 32-bit data and at least 6 address bits',
      );
    }
    // Leveling with outputs on allows only these Rtt_Nom (JESD79-3F Table 9).
    if (dfi.writeLeveling &&
        !const [
          Ddr3Rtt.off,
          Ddr3Rtt.rzq2,
          Ddr3Rtt.rzq4,
          Ddr3Rtt.rzq6,
        ].contains(rttNom)) {
      throw ArgumentError.value(rttNom, 'rttNom', 'not allowed in leveling');
    }
    if (preset != null) {
      final worst = worstPrimitive(dfi, train, preset);
      if (worst >= dfi.tPhyupdResp) {
        throw ArgumentError(
          'a primitive takes up to $worst cycles, not below tPhyupdResp '
          '${dfi.tPhyupdResp}',
        );
      }
      final rl = (preset.cl + dfi.tphyRdlat + dfi.ratio - 1) ~/ dfi.ratio + 4;
      // The read pipeline adds 2 cycles to the data.
      if (train.respTimeout < rl + 2) {
        throw ArgumentError.value(
          train.respTimeout,
          'respTimeout',
          'below RL + 2',
        );
      }
    }
    if (dfi.writeLeveling &&
        wlTapsWanted > 1 << dfi.delayWidth &&
        !train.allowShortLeveling) {
      throw ArgumentError.value(
        dfi.delayWidth,
        'delayWidth',
        'leveling needs $wlTapsWanted taps, set allowShortLeveling to '
            'sweep fewer',
      );
    }
    final quarter = train.quarterTaps(tCkPs);
    if (quarter >= 1 << dfi.delayWidth) {
      throw ArgumentError('a quarter tCK is past the delay range');
    }
    final c = dfi;
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    start = addInput('start', start);
    geoRanks = addInput('geo_ranks', geoRanks, width: geoRanks.width);
    Logic t(Ddr3TimerField f) =>
        addInput(f.portName, timers.field(f), width: f.width);
    final cl = t(Ddr3TimerField.cl);
    final cwl = t(Ddr3TimerField.cwl);
    final tRcd = t(Ddr3TimerField.tRcd);
    final tRp = t(Ddr3TimerField.tRp);
    final tRas = t(Ddr3TimerField.tRas);
    final tWr = t(Ddr3TimerField.tWr);
    final tRfc = t(Ddr3TimerField.tRfc);
    final tRefi = t(Ddr3TimerField.tRefi);
    final tMod = t(Ddr3TimerField.tMod);
    final tWlmrd = t(Ddr3TimerField.tWlmrd);
    final tWldqsen = t(Ddr3TimerField.tWldqsen);
    rddata = addInput('rddata', rddata, width: 2 * c.dataWidth * c.ratio);
    rddataValid = addInput('rddata_valid', rddataValid, width: c.ratio);
    wrlvlResp = addInput('wrlvl_resp', wrlvlResp, width: c.lanes);
    wrlvlRespValid = addInput('wrlvl_resp_valid', wrlvlRespValid);
    rdlvlResp = addInput('rdlvl_resp', rdlvlResp, width: c.lanes);
    dlyAck = addInput('dly_ack', dlyAck);
    phyupdReq = addInput('phyupd_req', phyupdReq);
    Logic diag(String n, Logic? v) => v == null ? Const(0) : addInput(n, v);
    final initFailedIn = diag('init_failed', initFailed);
    final phyTimeoutIn = diag('phy_init_timeout', phyInitTimeout);
    final phyRdyIn = diag('phy_idelay_rdy', phyIdelayRdy);

    final ranks = c.ranks;
    final lanes = c.lanes;
    final dw = c.dataWidth;
    final aw = c.addressWidth;
    final bw = c.bankWidth;
    final rw = c.rankWidth;
    final lw = c.laneWidth;
    final dlw = c.delayWidth;
    final ratio = c.ratio;
    final shift = c.ratioShift;
    final fw = failWidth;
    const cw = 16;
    Const k0(int v, int w) => Const(v, width: w);
    final top = (1 << dlw) - 1;

    // Wait counts in whole controller cycles, less 1. A small sequencer
    // fills them with one adder, see the block before the engine.
    final ww = Ddr3TimerField.tRfc.width;
    final fixedWait = timers.fixed;
    int waitOf(int ck) => ck == 0 ? 0 : ((ck + ratio - 1) >> shift) - 1;
    final pre = timers.preset;
    Logic waitReg(String n, int fixedValue) =>
        fixedWait ? k0(fixedValue, ww) : Logic(name: '${n}_q', width: ww);
    final waitModQ = waitReg('wait_mod', waitOf(pre.tMod));
    final waitRcdQ = waitReg('wait_rcd', waitOf(pre.tRcd));
    final waitRpQ = waitReg('wait_rp', waitOf(pre.tRp));
    final waitRasQ = waitReg('wait_ras', waitOf(pre.tRas));
    final waitRfcQ = waitReg('wait_rfc', waitOf(pre.tRfc));
    final waitDqsEnQ = waitReg('wait_wldqsen', waitOf(pre.tWldqsen));
    final waitStrobeQ = waitReg(
      'wait_strobe',
      waitOf(pre.tWlmrd + c.tphyWrlat) + 1,
    );
    final waitOdtOffQ = waitReg('wait_odt_off', waitOf(pre.cwl - 1));
    final waitWrPreQ = waitReg(
      'wait_wr_pre',
      waitOf(
        pre.cwl + pre.tWr + 4 > pre.tRas ? pre.cwl + pre.tWr + 4 : pre.tRas,
      ),
    );
    final waitMod = waitModQ.zeroExtend(cw);
    final waitRcd = waitRcdQ.zeroExtend(cw);
    final waitRp = waitRpQ.zeroExtend(cw);
    final waitRas = waitRasQ.zeroExtend(cw);
    final waitRfc = waitRfcQ.zeroExtend(cw);
    final waitDqsEn = waitDqsEnQ.zeroExtend(cw);
    final waitStrobe = waitStrobeQ.zeroExtend(cw);
    final waitOdtOff = waitOdtOffQ.zeroExtend(cw);
    final waitWrPre = waitWrPreQ.zeroExtend(cw);
    final waitSum = Logic(name: 'wait_sum', width: cw);
    final waitIdx = Logic(name: 'wait_idx', width: 4);
    final waitBusy = Logic(name: 'wait_busy');
    final waitOk = Logic(name: 'wait_ok');
    final startQ = Logic(name: 'wait_start_q');
    // Fixed timers have no sequencer, so nothing reads the start edge.
    final waitRise = fixedWait
        ? Const(0)
        : (start & ~startQ).named('wait_rise');
    // High when every wait register holds its value.
    final waitsReady = fixedWait
        ? Const(1)
        : (waitOk & ~waitRise).named('waits_ready');

    // Ranks that training may touch.
    final twoRanks = ranks == 1 ? Const(0) : geoRanks.gt(1).named('two_ranks');
    final rankEn = ranks == 1
        ? Const(1)
        : [Const(1), twoRanks].rconcat().named('rank_en');

    // Primitive engine.
    final eSt = Logic(name: 'eng_state', width: 5);
    final eNext = Logic(name: 'eng_next', width: 5);
    Const es(_E s) => k0(s.index, 5);
    Logic isE(_E s) => eSt.eq(es(s));
    final cnt = Logic(name: 'eng_count', width: cw);
    // High in the cycle that the engine is in its finish state.
    final engFinQ = Logic(name: 'eng_fin_q');
    final eCmd = Logic(name: 'eng_cmd', width: cmdWidth);
    final eRank = Logic(name: 'eng_rank', width: rw);
    final eLane = Logic(name: 'eng_lane', width: lw);
    final eBit = Logic(name: 'eng_bit', width: 4);
    final eSel = Logic(name: 'eng_sel', width: 3);
    final eOp = Logic(name: 'eng_op', width: 2);
    final eVal = Logic(name: 'eng_value', width: dlw);
    final eGate = Logic(name: 'eng_gate', width: 1);
    final eErr = Logic(name: 'eng_err', width: fw);
    final pass = Logic(name: 'eng_pass', width: dw);
    final laneResp = Logic(name: 'eng_lane_resp', width: lanes);
    final pdone = Logic(name: 'eng_done');
    final relQ = Logic(name: 'released_q');
    final relReq = Logic(name: 'release_req');

    final csQ = Logic(name: 'cs_n_q', width: ranks);
    final rasQ = Logic(name: 'ras_n_q');
    final casQ = Logic(name: 'cas_n_q');
    final weQ = Logic(name: 'we_n_q');
    final bankQ = Logic(name: 'bank_q', width: bw);
    final addrQ = Logic(name: 'address_q', width: aw);
    final odtQ = Logic(name: 'odt_q', width: ranks);
    final dlyReqQ = Logic(name: 'dly_req_q');
    final wlEnQ = Logic(name: 'wrlvl_en_q');
    final strobeQ = Logic(name: 'wrlvl_strobe_q');
    final gateEnQ = Logic(name: 'rdlvl_gate_en_q');
    final updAckQ = Logic(name: 'phyupd_ack_q');
    // Set when the PHY held its request past tUpdMax: the request is not
    // answered again until it falls.
    final phyIgnore = Logic(name: 'phyupd_ignore');
    // An update window ended since the last REF.
    final updServed = Logic(name: 'phyupd_served');
    // Sticky: a request was held past its window.
    final phyIgnSeen = Logic(name: 'phyupd_ignored');
    // The watchdog ended training: updates wait for the scheduler.
    final quit = Logic(name: 'train_quit');
    final refDone = Logic(name: 'ref_done', width: ranks);

    final active = (start & ~relQ).named('train_active');
    final refresh = Ddr3Refresh(
      clk,
      reset,
      enable: active,
      tRefi: tRefi,
      refDone: refDone,
      zqDone: Const(0, width: ranks),
      rankEn: rankEn,
      ranks: ranks,
      ratio: ratio,
    );
    final want = (refresh.refWant & rankEn).named('ref_owed');
    final owed = want.or().named('ref_any');

    // Command source mux: the hardware sequence or the window.
    final hwOn = Logic(name: 'hw_on');
    final hwValid = Logic(name: 'hw_valid');
    final hwCmd = Logic(name: 'hw_cmd', width: cmdWidth);
    final hwRank = Logic(name: 'hw_rank', width: rw);
    final hwLane = Logic(name: 'hw_lane', width: lw);
    final hwBit = Logic(name: 'hw_bit', width: 4);
    final hwSel = Logic(name: 'hw_sel', width: 3);
    final hwVal = Logic(name: 'hw_value', width: dlw);
    final hwGate = Logic(name: 'hw_gate');
    final winPend = Logic(name: 'win_pending');
    final winCmd = Logic(name: 'win_cmd', width: 32);
    final src = mux<Logic>;
    final inValid = (hwOn & hwValid | ~hwOn & winPend).named('cmd_valid');
    final inCmd = src(hwOn, hwCmd, winCmd.getRange(0, 4)).named('cmd_code');
    final inGate = src(hwOn, hwGate, winCmd[4]).named('cmd_gate');
    final inSel = src(hwOn, hwSel, winCmd.getRange(5, 8)).named('cmd_sel');
    final inOp = src(
      hwOn,
      k0(Ddr3DlyOp.load.index, 2),
      winCmd.getRange(8, 10),
    ).named('cmd_op');
    final inBit = src(hwOn, hwBit, winCmd.getRange(10, 14)).named('cmd_bit');
    final inLane = src(
      hwOn,
      hwLane,
      winCmd.getRange(14, 14 + lw),
    ).named('cmd_lane');
    final inRank = src(
      hwOn,
      hwRank,
      ranks == 1 ? Const(0) : winCmd.getRange(20, 21),
    ).named('cmd_rank');
    final inVal = src(
      hwOn,
      hwVal,
      // The window CMD word holds 8 value bits.
      dlw <= 8
          ? winCmd.getRange(24, 24 + dlw)
          : winCmd.getRange(24, 32).zeroExtend(dlw),
    ).named('cmd_value');

    final idleNow = isE(_E.idle) & active;
    // One update window may go before a REF that is due, never two.
    final updWant = (phyupdReq & ~phyIgnore & ~quit).named('phyupd_want');
    // A release waiting goes before updates, so firmware can end training
    // while the PHY keeps asking.
    final updGo =
        (updWant & ~(owed & updServed) & ~refresh.refForce.or() & ~relReq)
            .named('phyupd_go');
    final accept = (idleNow & ~owed & ~updWant & ~relReq & inValid & waitsReady)
        .named('accept');

    Logic cmdIs(Logic code, Ddr3TrainCmd x) => code.eq(k0(x.index, cmdWidth));
    final mr1 = encodeMr1(drive: drive, rttNom: rttNom);
    final mr1Wl = mr1 | 1 << 7;
    final mr1Qoff = mr1 | 1 << 12;
    final mprOn = encodeMr3(mprEnable: true);
    final mprOff = encodeMr3();
    final odtWl = rttNom != Ddr3Rtt.off;

    Logic rankCs(Logic r) =>
        ranks == 1 ? Const(0) : mux<Logic>(r, k0(1, 2), k0(2, 2));
    Logic rankBit(Logic r) => ranks == 1 ? Const(1) : rankCs(r) ^ k0(3, 2);
    final allCs = k0((1 << ranks) - 1, ranks);
    final other = ranks == 1 ? Const(0) : ~eRank;

    List<Conditional> mrs(Logic r, int mr, int v) => [
      csQ < rankCs(r),
      rasQ < 0,
      casQ < 0,
      weQ < 0,
      bankQ < k0(mr, bw),
      addrQ < k0(v, aw),
    ];
    List<Conditional> rowCmd(Logic r, {required bool act}) => [
      csQ < rankCs(r),
      rasQ < 0,
      casQ < 1,
      weQ < (act ? 1 : 0),
      bankQ < 0,
      addrQ < 0,
    ];
    // BL8 on the fly (A12 high), no auto precharge. The column is 8 x the
    // low two bits of the command value. With stress bursts, a pattern p in
    // value bits 7:2 above 0 takes column 8 x (p + 3).
    final stress = train.stressReads > 0;
    final patP = stress ? eVal.getRange(2, 8).named('pat_p') : null;
    final patOn = stress ? patP!.or().named('pat_stress') : null;
    final colAddr = [
      Const(0, width: 3),
      if (stress) ...[
        mux<Logic>(
          patOn!,
          patP!.zeroExtend(7) + k0(3, 7),
          eVal.getRange(0, 2).zeroExtend(7),
        ),
        Const(0, width: 2),
      ] else ...[
        eVal.getRange(0, 2),
        Const(0, width: 7),
      ],
      Const(1),
      if (aw > 13) Const(0, width: aw - 13),
    ].rconcat().named('pat_column');
    // The writes of the stress pass go out back to back, one cycle (tCCD)
    // apart: the inverse data to the pattern column, the data to the
    // pattern column, then the inverse to a spare column (8 x 63, which no
    // pattern uses). The burst that is read has a burst on each side and
    // replaces the inverse, so a lane whose DQS is a whole tCK off fails.
    final streamOn = stress && c.ratio == 4;
    final spareCol = streamOn
        ? [
            colAddr.getRange(0, 3),
            k0(63, 7),
            colAddr.getRange(10),
          ].rconcat().named('pat_spare_column')
        : null;
    List<Conditional> casCmd(
      Logic r, {
      required bool write,
      bool spare = false,
    }) => [
      csQ < rankCs(r),
      rasQ < 1,
      casQ < 0,
      weQ < (write ? 0 : 1),
      bankQ < 0,
      addrQ < (spare ? spareCol! : colAddr),
    ];
    final streamWr = streamOn ? Logic(name: 'eng_stream_wr') : Const(0);

    // Write data and read enables from a slot count: y is 4 past the slots
    // from the command slot to the first data slot. A phase p is in the
    // burst when p < y <= p + 4.
    // The write count runs one cycle ahead in `wr_y_lead`, so
    // `dfi_wrdata_en` comes from flops. `Ddr3DfiConfig.validate` keeps the
    // first data phase after the cycle of the WR for a CWL of 5 or more, and
    // `Ddr3Timers` refuses a lower CWL. So the lead count loads one cycle of
    // slots less.
    const yw = 6;
    final wrYL = Logic(name: 'wr_y_lead', width: yw);
    final wrY = Logic(name: 'wr_y', width: yw);
    final rdY = Logic(name: 'rd_y', width: yw);
    final wrYInit =
        (cwl.zeroExtend(yw) + k0(c.tphyWrlat - c.wrdataLead + 4, yw)).named(
          'wr_y_init',
        );
    final wrYLInit = (wrYInit - k0(ratio, yw)).named('wr_y_lead_init');
    final wrStrL = streamOn ? Logic(name: 'wr_stream_lead') : Const(0);
    final wrStr = streamOn ? Logic(name: 'wr_stream') : Const(0);
    final wrEnQ = [for (var p = 0; p < ratio; p++) Logic(name: 'wr_en_q$p')];
    Logic wrInOf(Logic y, Logic str, int p) =>
        y.gt(p) &
        (streamOn
            ? mux<Logic>(str, y.lte(p + 12), y.lte(p + 4))
            : y.lte(p + 4));
    final rdYInit = (cl.zeroExtend(yw) + k0(4, yw)).named('rd_y_init');
    Logic yNext(Logic y) =>
        mux<Logic>(y.gt(ratio), y - k0(ratio, yw), k0(0, yw));

    final ones = (BigInt.one << dw) - BigInt.one;
    final patPairs = [
      for (var k = 0; k < 4; k++)
        Const(
          train.forceWritePattern
              ? ones | ones << dw
              : patternWord(2 * k, dw) | patternWord(2 * k + 1, dw) << dw,
          width: 2 * dw,
        ),
    ];
    Logic patPair(Logic k) => ddr3Pick(patPairs, k);
    // Stress data in flops from the command value: per lane a stress flag,
    // per DQ the inverse flag (all but the victim), and the wave. A data bit
    // is then the wave bit of its beat, inverted for the 7 other bits.
    Logic Function(Logic pair, Logic k) stressMix = (pair, k) => pair;
    if (stress) {
      final pm1 = (patP! - k0(1, 6)).named('pat_s');
      final stQ = [
        for (var l = 0; l < lanes; l++) Logic(name: 'pat_stress_q$l'),
      ];
      final invQ = [
        for (var l = 0; l < lanes; l++) Logic(name: 'pat_inv_q$l', width: 8),
      ];
      final waveQ = Logic(name: 'pat_wave_q', width: 3);
      Sequential(clk, [
        for (var l = 0; l < lanes; l++) ...[
          stQ[l] < patOn!,
          invQ[l] <
              mux<Logic>(
                patOn,
                ~ddr3Decode((pm1.getRange(0, 3) + k0(l & 7, 3)), 8).rconcat(),
                k0(0, 8),
              ),
        ],
        waveQ < pm1.getRange(3, 6),
      ]);
      // Wave bits of the two beats of burst position k.
      Logic waveBits(Logic k) => ddr3Pick([
        for (final w in stressWaves)
          for (var kk = 0; kk < 4; kk++) k0(w[2 * kk] | w[2 * kk + 1] << 1, 2),
      ], [k, waveQ].rconcat());
      stressMix = (Logic pair, Logic k) {
        final wb = waveBits(k);
        final st = [
          for (var h = 0; h < 2; h++)
            [
              for (var l = 0; l < lanes; l++) wb[h].replicate(8) ^ invQ[l],
            ].rconcat(),
        ].rconcat();
        final m = [
          for (var h = 0; h < 2; h++)
            [for (var l = 0; l < lanes; l++) stQ[l].replicate(8)].rconcat(),
        ].rconcat();
        return (st & m) | (pair & ~m);
      };
    }
    final mprPair = Const(ones << dw, width: 2 * dw);
    final enPh = <Logic>[];
    final dataPh = <Logic>[];
    final maskPh = <Logic>[];
    final laneOnes = (1 << lanes) - 1;
    final dmMaskPairs = [
      for (var k = 0; k < 4; k++)
        Const(
          (_dmMasked(2 * k) ? laneOnes : 0) |
              (_dmMasked(2 * k + 1) ? laneOnes << lanes : 0),
          width: 2 * lanes,
        ),
    ];
    final maskMode = cmdIs(eCmd, Ddr3TrainCmd.patMask).named('mask_mode');
    final renPh = <Logic>[];
    final rcsPh = <Logic>[];
    for (var p = 0; p < ratio; p++) {
      final wIn = wrEnQ[p];
      // The first and third bursts of a stream carry the inverse.
      final inv = streamOn
          ? (wrStr & (wrY.gt(p + 8) | wrY.lte(p + 4))).named('wr_inv$p')
          : Const(0);
      final wk = (k0(p + 4, yw) - wrY).getRange(0, 2);
      enPh.add(wIn);
      dataPh.add(
        harborBitMux(
          wIn,
          stressMix(patPair(wk), wk) ^ (maskMode | inv).replicate(2 * dw),
          Const(0, width: 2 * dw),
        ),
      );
      // Odd beats masked, so DM toggles in the burst.
      maskPh.add(
        harborBitMux(
          wIn & maskMode,
          ddr3Pick(dmMaskPairs, wk),
          Const(0, width: 2 * lanes),
        ),
      );
      final rIn = (rdY.gt(p) & rdY.lte(p + 4)).named('rd_in$p');
      renPh.add(rIn);
      rcsPh.add(mux<Logic>(rIn, eRank, k0(0, rw)));
    }

    // Read data: pairs in order, compared with the pattern or MPR data in
    // three stages. Stage 0 registers the data. Stage 1 finds the burst
    // position of each phase and the mismatch of this cycle. Stage 2 adds
    // it to the totals.
    final rdOn = Logic(name: 'rd_collect');
    final rdPos = Logic(name: 'rd_pos', width: 3);
    final mism = Logic(name: 'rd_mismatch', width: dw);
    final gAnd = Logic(name: 'rd_gate_and', width: lanes);
    final rdData0 = Logic(name: 'rd_data_q', width: rddata.width);
    final rdValid0 = Logic(name: 'rd_valid_q', width: ratio);
    final rdResp0 = Logic(name: 'rd_resp_q', width: lanes);
    final rdMism1 = Logic(name: 'rd_mism_q', width: dw);
    final rdGate1 = Logic(name: 'rd_gate_q', width: lanes);
    final rdFin1 = Logic(name: 'rd_fin_q');
    final mprMode = cmdIs(eCmd, Ddr3TrainCmd.mprRead).named('mpr_mode');
    // A patRead with gate enable expects the even beats inverted, as a
    // patMask leaves them.
    final dmRead = (cmdIs(eCmd, Ddr3TrainCmd.patRead) & eGate).named('dm_read');
    // Unmasked beats hold the inverse pattern.
    final dmInvPairs = [
      for (var k = 0; k < 4; k++)
        Const(
          (_dmMasked(2 * k) ? BigInt.zero : ones) |
              (_dmMasked(2 * k + 1) ? BigInt.zero : ones << dw),
          width: 2 * dw,
        ),
    ];
    // Phase p holds the burst position rdPos plus the valid phases below it.
    Logic below = Const(0, width: 4);
    Logic mismNow = Const(0, width: dw);
    Logic anyTake = Const(0);
    // Debug: beats 0 to 3 of each lane in the last wlane pattern read.
    final capOn = Logic(name: 'wl_cap_on');
    final capB = [
      for (var l = 0; l < lanes; l++)
        [for (var j = 0; j < 4; j++) Logic(name: 'wl_rd_b${l}_$j', width: 8)],
    ];
    final capWr = <Conditional>[];
    // Debug: read data beats (valid slots) of every training read, and of
    // the wlane pattern reads only.
    Logic validNow = Const(0, width: 16);
    Logic capNow = Const(0, width: 16);
    for (var p = 0; p < ratio; p++) {
      final pos = (rdPos.zeroExtend(4) + below).named('rd_pos$p');
      final take = (rdValid0[p] & pos.lt(4)).named('rd_take$p');
      final xp = rdData0.getRange(p * 2 * dw, (p + 1) * 2 * dw);
      final expect = harborBitMux(
        mprMode,
        mprPair,
        stressMix(
          patPair(pos.getRange(0, 2)) ^
              harborBitMux(
                dmRead,
                ddr3Pick(dmInvPairs, pos.getRange(0, 2)),
                Const(0, width: 2 * dw),
              ),
          pos.getRange(0, 2),
        ),
      );
      final x = xp ^ expect;
      for (var l = 0; l < lanes; l++) {
        for (var j = 0; j < 4; j++) {
          capWr.add(
            If(
              capOn & take & pos.eq(j >> 1),
              then: [
                capB[l][j] <
                    xp.getRange((j & 1) * dw + 8 * l, (j & 1) * dw + 8 * l + 8),
              ],
            ),
          );
        }
      }
      mismNow = harborBitMux(
        take,
        mismNow | x.getRange(0, dw) | x.getRange(dw),
        mismNow,
      );
      anyTake = anyTake | take;
      below = below + rdValid0[p].zeroExtend(4);
      validNow = validNow + rdValid0[p].zeroExtend(16);
      capNow = capNow + (capOn & take).zeroExtend(16);
    }
    final rdValidCnt = Logic(name: 'dbg_rd_valid_count', width: 16);
    final wlRdCnt = Logic(name: 'dbg_wlane_rd_count', width: 16);
    Sequential(clk, [
      If(
        reset,
        then: [
          for (final b in capB) ...[for (final x in b) x < 0],
          rdValidCnt < 0,
          wlRdCnt < 0,
        ],
        orElse: [
          ...capWr,
          rdValidCnt < rdValidCnt + validNow,
          wlRdCnt < wlRdCnt + capNow,
        ],
      ),
    ]);
    final rdSum = (rdPos.zeroExtend(4) + below).named('rd_pos_sum');
    final rdPosN = mux<Logic>(
      rdSum.gte(4),
      k0(4, 3),
      rdSum.getRange(0, 3),
    ).named('rd_pos_next');
    final mismN = (mism | rdMism1).named('rd_mismatch_next');
    final gAndN = (gAnd & rdGate1).named('rd_gate_and_next');
    final rdAll = rdFin1.named('rd_all');

    final zero = cnt.eq(0);
    Conditional dec() => cnt < cnt - 1;
    Conditional after(List<Conditional> then) =>
        If(zero, then: then, orElse: [dec()]);
    List<Conditional> nop() => [csQ < allCs, rasQ < 1, casQ < 1, weQ < 1];
    List<Conditional> readStart() => [
      rdY < rdYInit,
      rdOn < 1,
      rdPos < 0,
      mism < 0,
      gAnd < k0((1 << lanes) - 1, lanes),
      cnt < k0(train.respTimeout + 1, cw),
    ];
    final drainCount = k0(train.respTimeout - 1, cw);

    // Wait register sequencer. One adder makes a sum a cycle: ck - 1 for a
    // tCK count ck, so a count of 0 gives all ones. The next cycle turns the
    // sum into whole controller cycles less 1. A wait register is final
    // after `waitCycles` cycles from the rise of start. The engine takes no
    // command and no REF until then.
    if (!fixedWait) {
      final waitA = ddr3Pick([
        for (final x in [
          tMod,
          tRcd,
          tRp,
          tRas,
          tRfc,
          tWldqsen,
          tWlmrd,
          cwl,
          tWr,
        ])
          x.zeroExtend(cw),
        waitSum,
      ], waitIdx);
      final waitB = ddr3Pick([
        for (var i = 0; i < 6; i++) k0(0xffff, cw),
        k0(c.tphyWrlat - 1 + ratio, cw),
        k0(0xfffe, cw),
        k0(3, cw),
        cwl.zeroExtend(cw),
      ], waitIdx);
      final waitAdd = (waitA + waitB).named('wait_add');
      final waitLast = waitIdx.eq(waitOperands).named('wait_last');
      final waitQuot = waitSum >> shift;
      // A sum of all ones is a count of 0, and the strobe count is 1 at least.
      final waitCmpX = mux<Logic>(waitLast, waitQuot, waitSum);
      final waitCmpY = mux<Logic>(waitLast, waitRas, k0(0xfffe, cw));
      final waitBig = waitCmpX.gt(waitCmpY).named('wait_big');
      final waitNorm = mux<Logic>(waitBig, k0(0, cw), waitQuot);
      final waitStrobeV =
          waitQuot | mux<Logic>(waitQuot.eq(0), k0(1, cw), k0(0, cw));
      final waitWrPreV = mux<Logic>(waitBig, waitQuot, waitRas);
      final relEnter = (idleNow & ~updGo & ~owed & relReq & waitsReady).named(
        'wait_rel_enter',
      );
      final waitGo = (waitRise | relEnter).named('wait_go');
      Conditional waitSet(Logic r, int idx, Logic v) =>
          If(waitBusy & waitIdx.eq(idx), then: [r < v.getRange(0, ww)]);
      Sequential(clk, [
        If(
          reset,
          then: [
            startQ < 0,
            waitIdx < 0,
            waitBusy < 0,
            waitOk < 0,
            waitSum < 0,
            for (final r in [
              waitModQ,
              waitRcdQ,
              waitRpQ,
              waitRasQ,
              waitRfcQ,
              waitDqsEnQ,
              waitStrobeQ,
              waitOdtOffQ,
              waitWrPreQ,
            ])
              r < 0,
          ],
          orElse: [
            startQ < start,
            If(
              waitBusy,
              then: [
                waitSum < waitAdd,
                waitIdx < waitIdx + 1,
                If(waitLast, then: [waitBusy < 0, waitOk < 1]),
              ],
            ),
            waitSet(waitModQ, 1, waitNorm),
            waitSet(waitRcdQ, 2, waitNorm),
            waitSet(waitRpQ, 3, waitNorm),
            waitSet(waitRasQ, 4, waitNorm),
            waitSet(waitRfcQ, 5, waitNorm),
            waitSet(waitDqsEnQ, 6, waitNorm),
            waitSet(waitStrobeQ, 7, waitStrobeV),
            waitSet(waitOdtOffQ, 8, waitNorm),
            waitSet(waitWrPreQ, waitOperands, waitWrPreV),
            If(
              waitGo,
              then: [
                waitBusy < 1,
                waitIdx < 0,
                If(waitRise, then: [waitOk < 0]),
              ],
            ),
          ],
        ),
      ]);
    }

    Sequential(clk, [
      If(
        reset,
        then: [
          engFinQ < 0,
          eSt < es(_E.idle),
          eNext < es(_E.idle),
          cnt < 0,
          eCmd < 0,
          eRank < 0,
          eLane < 0,
          eBit < 0,
          eSel < 0,
          eOp < 0,
          eVal < 0,
          eGate < 0,
          eErr < 0,
          pass < 0,
          laneResp < 0,
          pdone < 0,
          relQ < 0,
          ...nop(),
          bankQ < 0,
          addrQ < 0,
          odtQ < 0,
          dlyReqQ < 0,
          wlEnQ < 0,
          strobeQ < 0,
          gateEnQ < 0,
          updAckQ < 0,
          phyIgnore < 0,
          updServed < 0,
          phyIgnSeen < 0,
          refDone < 0,
          wrYL < 0,
          wrY < 0,
          for (final q in wrEnQ) q < 0,
          if (streamOn) ...[wrStrL < 0, wrStr < 0],
          rdY < 0,
          rdOn < 0,
          rdPos < 0,
          mism < 0,
          gAnd < 0,
          rdData0 < 0,
          rdValid0 < 0,
          rdResp0 < 0,
          rdMism1 < 0,
          rdGate1 < 0,
          rdFin1 < 0,
        ],
        orElse: [
          ...nop(),
          engFinQ < 0,
          pdone < 0,
          refDone < 0,
          strobeQ < 0,
          If(~phyupdReq, then: [phyIgnore < 0]),
          wrYL < yNext(wrYL),
          wrY < wrYL,
          for (var p = 0; p < ratio; p++) wrEnQ[p] < wrInOf(wrYL, wrStrL, p),
          if (streamOn) wrStr < wrStrL,
          rdY < yNext(rdY),
          rdData0 < rddata,
          rdValid0 < mux<Logic>(rdOn, rddataValid, k0(0, ratio)),
          rdResp0 < rdlvlResp,
          rdMism1 < mismNow,
          rdGate1 < mux<Logic>(anyTake, rdResp0, k0((1 << lanes) - 1, lanes)),
          rdFin1 < (anyTake & rdPosN.eq(4)),
          rdPos < rdPosN,
          mism < mismN,
          gAnd < gAndN,
          Case(eSt, [
            CaseItem(es(_E.idle), [
              If.block([
                Iff(active & updGo, [updAckQ < 1, cnt < 0, eSt < es(_E.upd)]),
                ElseIf(active & owed & waitsReady, [
                  csQ < ~want,
                  rasQ < 0,
                  casQ < 0,
                  weQ < 1,
                  refDone < want,
                  updServed < 0,
                  cnt < waitRfc,
                  eSt < es(_E.ref),
                ]),
                // One more REF before the release.
                ElseIf(active & relReq & waitsReady, [
                  csQ < ~rankEn,
                  rasQ < 0,
                  casQ < 0,
                  weQ < 1,
                  cnt < waitRfc,
                  eSt < es(_E.relRef),
                ]),
                ElseIf(accept, [
                  eCmd < inCmd,
                  eRank < inRank,
                  eLane < inLane,
                  eBit < inBit,
                  eSel < inSel,
                  eOp < inOp,
                  eVal < inVal,
                  eGate < inGate,
                  eErr < 0,
                  eSt < es(_E.issue),
                ]),
              ]),
            ]),
            // The command decodes from the engine registers, one cycle after
            // the accept, so no source mux is in front of the decode.
            CaseItem(es(_E.issue), [
              If.block([
                Iff(cmdIs(eCmd, Ddr3TrainCmd.dly), [
                  dlyReqQ < 1,
                  cnt < k0(train.dlyTimeout - 1, cw),
                  eSt < es(_E.dly),
                ]),
                ElseIf(cmdIs(eCmd, Ddr3TrainCmd.mprRead), [
                  ...mrs(eRank, 3, mprOn),
                  gateEnQ < eGate,
                  cnt < waitMod,
                  eSt < es(_E.mrsWait),
                ]),
                ElseIf(
                  cmdIs(eCmd, Ddr3TrainCmd.patWrite) |
                      cmdIs(eCmd, Ddr3TrainCmd.patMask) |
                      cmdIs(eCmd, Ddr3TrainCmd.patRead),
                  [
                    ...rowCmd(eRank, act: true),
                    cnt < waitRcd,
                    eSt < es(_E.actWait),
                  ],
                ),
                ElseIf(cmdIs(eCmd, Ddr3TrainCmd.wrlvl), [
                  If(
                    twoRanks,
                    then: [
                      ...mrs(other, 1, mr1Qoff),
                      cnt < waitMod,
                      eSt < es(_E.qoffWait),
                    ],
                    orElse: [
                      ...mrs(eRank, 1, mr1Wl),
                      cnt < waitMod,
                      eSt < es(_E.wlMod),
                    ],
                  ),
                ]),
                Else([engFinQ < 1, eSt < es(_E.finish)]),
              ]),
            ]),
            CaseItem(es(_E.ref), [
              after([eSt < es(_E.idle)]),
            ]),
            // A tREFI that ended in the REF is paid before the release.
            CaseItem(es(_E.relRef), [
              after([
                If(~owed, then: [relQ < 1]),
                eSt < es(_E.idle),
              ]),
            ]),
            CaseItem(es(_E.upd), [
              If(
                ~phyupdReq | cnt.gte(c.tUpdMax - 1),
                then: [
                  updAckQ < 0,
                  updServed < 1,
                  If(phyupdReq, then: [phyIgnore < 1, phyIgnSeen < 1]),
                  eSt < es(_E.idle),
                ],
                orElse: [cnt < cnt + 1],
              ),
            ]),
            CaseItem(es(_E.dly), [
              If.block([
                Iff(dlyAck, [dlyReqQ < 0, engFinQ < 1, eSt < es(_E.finish)]),
                ElseIf(zero, [
                  dlyReqQ < 0,
                  eErr < k0(Ddr3CalFail.dlyTimeout.index, fw),
                  cnt < k0(train.dlyTimeout - 1, cw),
                  eNext < es(_E.finish),
                  eSt < es(_E.drain),
                ]),
                Else([dec()]),
              ]),
            ]),
            CaseItem(es(_E.drain), [
              after([
                cnt < waitRas,
                engFinQ < eNext.eq(es(_E.finish)),
                eSt < eNext,
              ]),
            ]),
            CaseItem(es(_E.mrsWait), [
              after([
                ...casCmd(eRank, write: false),
                ...readStart(),
                eSt < es(_E.data),
              ]),
            ]),
            CaseItem(es(_E.data), [
              If.block([
                Iff(rdAll, [
                  rdOn < 0,
                  pass < ~mismN,
                  laneResp < gAndN,
                  If(
                    mprMode,
                    then: [eSt < es(_E.mprOff)],
                    orElse: [cnt < waitRas, eSt < es(_E.casWait)],
                  ),
                ]),
                ElseIf(zero, [
                  rdOn < 0,
                  pass < 0,
                  laneResp < 0,
                  eErr < k0(Ddr3CalFail.readTimeout.index, fw),
                  cnt < drainCount,
                  eNext < mux<Logic>(mprMode, es(_E.mprOff), es(_E.casWait)),
                  eSt < es(_E.drain),
                ]),
                Else([dec()]),
              ]),
            ]),
            // tMPRR is one tCK, met by this cycle.
            CaseItem(es(_E.mprOff), [
              ...mrs(eRank, 3, mprOff),
              gateEnQ < 0,
              cnt < waitMod,
              eSt < es(_E.offWait),
            ]),
            CaseItem(es(_E.offWait), [
              after([engFinQ < 1, eSt < es(_E.finish)]),
            ]),
            CaseItem(es(_E.qoffWait), [
              after([
                ...mrs(eRank, 1, mr1Wl),
                cnt < waitMod,
                eSt < es(_E.wlMod),
              ]),
            ]),
            CaseItem(es(_E.wlMod), [
              after([
                if (odtWl) odtQ < rankBit(eRank),
                cnt < waitDqsEn,
                eSt < es(_E.wlDqs),
              ]),
            ]),
            CaseItem(es(_E.wlDqs), [
              after([wlEnQ < 1, cnt < waitStrobe, eSt < es(_E.wlWait)]),
            ]),
            CaseItem(es(_E.wlWait), [
              after([
                strobeQ < 1,
                cnt < k0(train.respTimeout - 1, cw),
                eSt < es(_E.wlResp),
              ]),
            ]),
            CaseItem(es(_E.wlResp), [
              If.block([
                Iff(wrlvlRespValid, [
                  laneResp < wrlvlResp,
                  wlEnQ < 0,
                  odtQ < 0,
                  cnt < waitOdtOff,
                  eSt < es(_E.wlOff),
                ]),
                // The drain waits in wl_off too.
                ElseIf(zero, [
                  laneResp < 0,
                  eErr < k0(Ddr3CalFail.wrlvlTimeout.index, fw),
                  wlEnQ < 0,
                  odtQ < 0,
                  cnt < waitOdtOff + drainCount,
                  eSt < es(_E.wlOff),
                ]),
                Else([dec()]),
              ]),
            ]),
            CaseItem(es(_E.wlOff), [
              after([
                ...mrs(eRank, 1, mr1),
                cnt < waitMod,
                eSt < mux<Logic>(twoRanks, es(_E.qoffBack), es(_E.offWait)),
              ]),
            ]),
            CaseItem(es(_E.qoffBack), [
              after([
                ...mrs(other, 1, mr1),
                cnt < waitMod,
                eSt < es(_E.offWait),
              ]),
            ]),
            CaseItem(es(_E.actWait), [
              after([
                If(
                  cmdIs(eCmd, Ddr3TrainCmd.patWrite) | maskMode,
                  then: [
                    ...casCmd(eRank, write: true),
                    wrYL < wrYLInit,
                    if (odtWrite) odtQ < rankBit(eRank),
                    cnt < waitWrPre,
                    eSt < es(_E.casWait),
                    if (streamOn) wrStrL < streamWr,
                    if (streamOn)
                      If(
                        streamWr,
                        then: [wrYL < wrYLInit + k0(8, yw), eSt < es(_E.cas2)],
                      ),
                  ],
                  orElse: [
                    ...casCmd(eRank, write: false),
                    ...readStart(),
                    eSt < es(_E.data),
                  ],
                ),
              ]),
            ]),
            CaseItem(es(_E.casWait), [
              after([
                ...rowCmd(eRank, act: false),
                odtQ < 0,
                cnt < waitRp,
                eSt < es(_E.preWait),
              ]),
            ]),
            if (streamOn)
              CaseItem(es(_E.cas2), [
                ...casCmd(eRank, write: true),
                eSt < es(_E.cas3),
              ]),
            if (streamOn)
              CaseItem(es(_E.cas3), [
                ...casCmd(eRank, write: true, spare: true),
                eSt < es(_E.casWait),
              ]),
            CaseItem(es(_E.preWait), [
              after([engFinQ < 1, eSt < es(_E.finish)]),
            ]),
            CaseItem(es(_E.finish), [pdone < 1, eSt < es(_E.idle)]),
          ]),
        ],
      ),
    ]);

    // Hardware sequence.
    final pbw = c.hasOdelay && c.perBitWrite;
    final maxBpl = pbw
        ? 9
        : c.perBitRead
        ? 8
        : 1;
    final nt = lanes * maxBpl;
    final wlN = wlTaps;
    final sweepMax = c.writeLeveling ? wlN : train.taps;
    final nMax = sweepMax > c.gateTaps ? sweepMax : c.gateTaps;
    final kw = _bits(nMax);
    final tw = nMax.bitLength;
    final sw = stateWidth;
    final tf = tapWidth;
    final gf = gateWidth;
    Const ss(Ddr3CalState s) => k0(s.index, sw);
    final step = Logic(name: 'hw_step', width: sw);
    final sub = Logic(name: 'hw_sub', width: 4);
    // Micro-step of the sub-states that run the ALU.
    final us = Logic(name: 'hw_us', width: 5);
    Const hs(_H h) => k0(h.index, 4);
    Logic isH(_H h) => sub.eq(hs(h));
    Logic isS(Ddr3CalState s) => step.eq(ss(s));
    capOn <=
        (hwOn & isS(Ddr3CalState.wlane) & cmdIs(eCmd, Ddr3TrainCmd.patRead))
            .named('wl_cap_en');
    final rank = Logic(name: 'hw_rank_q', width: rw);
    final k = Logic(name: 'hw_tap', width: kw);
    final li = Logic(name: 'hw_lane_q', width: lw);
    final bi = Logic(name: 'hw_bit_q', width: 4);
    final si = Logic(name: 'hw_base_sel', width: 3);
    final hwWait = Logic(name: 'hw_wait');
    // Next values of the sequencer registers, see the control block below.
    final subN = Logic(name: 'hw_sub_next', width: 4);
    final stepN = Logic(name: 'hw_step_next', width: sw);
    final siN = Logic(name: 'hw_base_sel_next', width: 3);
    final rankN = Logic(name: 'hw_rank_next', width: rw);
    final kN = Logic(name: 'hw_tap_next', width: kw);
    final colN = Logic(name: 'hw_col_next', width: 2);
    final wlRetryN = Logic(name: 'hw_lat_retry_next', width: 2);
    final attempts = Logic(name: 'cal_attempts_q', width: 4);
    final calDone = Logic(name: 'cal_done_q');
    final calFailed = Logic(name: 'cal_failed_q');
    final failCode = Logic(name: 'cal_fail_code_q', width: fw);
    final failLane = Logic(name: 'cal_fail_lane_q', width: lw);
    final failRank = Logic(name: 'cal_fail_rank_q', width: rw);
    final hwStart = Logic(name: 'hw_start');
    final winRelease = Logic(name: 'win_release');
    final latTries = train.writeLatSearch ? 2 : 0;
    final wlRetry = Logic(name: 'hw_lat_retry', width: 2);
    // Pattern column of the next pattern command, and the pass of the
    // reads of one test, OR over the columns.
    final col = Logic(name: 'hw_col', width: 2);
    final passAcc = Logic(name: 'hw_pass_acc', width: dw);
    // Stress builds: the pattern write or read in a column, and the pass of
    // the reads of the column so far, AND over the reads.
    final rr = Logic(name: 'hw_rep', width: 6);
    final rrN = Logic(name: 'hw_rep_next', width: 6);
    final colAcc = Logic(name: 'hw_col_acc', width: dw);
    // The stress pass of the rank, after the write steps.
    final sp = Logic(name: 'hw_stress_pass');
    final spN = Logic(name: 'hw_stress_pass_next');
    // Beat search builds: the deskew sweep at the second fixed beat.
    final beatSearch = train.readBeatSearch;
    final bp = Logic(name: 'hw_beat_pass');
    final bpN = Logic(name: 'hw_beat_pass_next');

    // Lane state: write leveling counters, the longest run and the lowest
    // middle. It lives in a RAM, one entry a lane. laneFail stays in flops.
    final zw = _bits(train.wlConfirm + 1);
    final cw2 = (tw > dlw ? tw : dlw) + 2;
    final laneFail = [
      for (var l = 0; l < lanes; l++) Logic(name: 'lane_fail_q$l'),
    ];

    // Per rank and lane results.
    final nrl = ranks * lanes;
    List<Logic> regs(String n, int w) => [
      for (var i = 0; i < nrl; i++) Logic(name: '$n$i', width: w),
    ];
    final rCode = regs('res_code', fw);
    final rDone = regs('res_done', 1);
    final rWl = regs('res_wl', dlw);
    final rGate = regs('res_gate', gf);
    final rRd = regs('res_rd', tf);
    final rWr = regs('res_wr', dlw);
    final rLat = regs('res_lat', 2);
    // Write phase builds: the wlane run of the lane passed in both half tCK
    // phases of the sweep. Its DQS then sits near the tDQSS limit in both,
    // so the lane has the least margin, and phase 0 is no better than 1.
    final rBoth = regs('res_wp_both', 1);
    // Debug of the lane write sweep: the pass run start and length of each
    // write latency try (0, +1, -1), wide enough for the taps of a sweep,
    // and the DQ pass bits of the lane at the last tap of the last try.
    // The sweep after a fly-by fix writes slot 2, over a -1 try if one ran.
    final wlw = train.taps.bitLength;
    final wlLo = [
      for (var i = 0; i < nrl * 3; i++) Logic(name: 'wl_dbg_lo$i', width: wlw),
    ];
    final wlLen = [
      for (var i = 0; i < nrl * 3; i++) Logic(name: 'wl_dbg_len$i', width: wlw),
    ];
    final wlBits = regs('wl_dbg_bits', 8);
    // Deskew result of each DQ bit: an eye of at least minEye, kept in
    // flops, and the eye start and length in a LUT RAM.
    final dPass = [
      for (var i = 0; i < nrl * 8; i++) Logic(name: 'desk_pass$i'),
    ];
    Logic rankIs(int r) => ranks == 1 ? Const(1) : rank.eq(k0(r, rw));
    Logic forRank(List<Logic> v, int l) =>
        ranks == 1 ? v[l] : mux<Logic>(rank[0], v[lanes + l], v[l]);
    final dqs = [
      for (var l = 0; l < lanes; l++)
        (c.writeLeveling ? forRank(rWl, l) : k0(0, dlw)).named('dqs_tap$l'),
    ];
    final lats = [
      for (var l = 0; l < lanes; l++) forRank(rLat, l).named('lat$l'),
    ];
    // Lane write delay from wlane, later from wcenter.
    final wrs = [
      for (var l = 0; l < lanes; l++) forRank(rWr, l).named('wr_tap$l'),
    ];

    // Base step: every swept delay of a rank to 0.
    final baseSels = <(Ddr3DlySel, int, bool)>[
      // (sel, bit, per bit)
      if (c.hasOdelay || c.writePhase)
        (Ddr3DlySel.writeDqs, ddr3DlyBitDqs, false),
      if (c.hasOdelay) (Ddr3DlySel.writeDq, 0, pbw),
      if (c.hasOdelay || c.writePhase) (Ddr3DlySel.writeLat, 0, false),
      if (c.gateTaps > 0) (Ddr3DlySel.readGate, 0, false),
      (Ddr3DlySel.readDqs, ddr3DlyBitDqs, false),
      (beatSearch ? Ddr3DlySel.readDqBeat : Ddr3DlySel.readDq, 0, c.perBitRead),
    ];
    Logic bySiOf(Logic at, Logic Function((Ddr3DlySel, int, bool) e) f) {
      var r = f(baseSels.last);
      for (var i = baseSels.length - 2; i >= 0; i--) {
        r = mux<Logic>(at.eq(k0(i, 3)), f(baseSels[i]), r);
      }
      return r;
    }

    Logic bySi(Logic Function((Ddr3DlySel, int, bool) e) f) => bySiOf(si, f);

    final baseSel = bySi((e) => k0(e.$1.index, 3)).named('base_sel');
    Logic baseBplOf(Logic at) => bySiOf(
      at,
      (e) => k0(
        e.$3
            ? e.$1 == Ddr3DlySel.writeDq
                  ? 8
                  : 7
            : 0,
        4,
      ),
    );
    final baseBit = bySi((e) => e.$3 ? bi : k0(e.$2, 4)).named('base_bit');
    final lastSi = si.eq(k0(baseSels.length - 1, 3));

    // Step ROM: the constants of the step, a function of the step alone.
    int bplOf(Ddr3CalState s) => switch (s) {
      Ddr3CalState.deskew => 8,
      Ddr3CalState.wrInit ||
      Ddr3CalState.wlane ||
      Ddr3CalState.patInit ||
      Ddr3CalState.wcenter => pbw ? 9 : 1,
      _ => 1,
    };
    // With a write phase and no write delay, wlane sweeps the lane write
    // DQS, which moves the whole lane write.
    final phaseLane = c.writePhase && !c.hasOdelay;
    bool dqsBitOf(Ddr3CalState s) =>
        s == Ddr3CalState.wrlvl ||
        s == Ddr3CalState.mprCenter ||
        s == Ddr3CalState.center ||
        (phaseLane && s == Ddr3CalState.wlane);
    final stepIs = ddr3Decode(step, 1 << sw);
    Logic rom(String name, int w, int Function(Ddr3CalState s) f) => ddr3AndOr(
      [for (final s in steps) stepIs[s.index]],
      [for (final s in steps) k0(f(s), w)],
    ).named(name);
    final stSel = rom(
      'st_sel',
      3,
      (s) => switch (s) {
        Ddr3CalState.wrlvl => Ddr3DlySel.writeDqs,
        Ddr3CalState.wlane when phaseLane => Ddr3DlySel.writeDqs,
        Ddr3CalState.wrInit ||
        Ddr3CalState.wlane ||
        Ddr3CalState.patInit ||
        Ddr3CalState.wcenter => Ddr3DlySel.writeDq,
        Ddr3CalState.gate => Ddr3DlySel.readGate,
        Ddr3CalState.deskew =>
          beatSearch ? Ddr3DlySel.readDqBeat : Ddr3DlySel.readDq,
        _ => Ddr3DlySel.readDqs,
      }.index,
    );
    final stBitDqs = rom('st_bit_dqs', 1, (s) => dqsBitOf(s) ? 1 : 0);
    final stBitBi = rom(
      'st_bit_bi',
      1,
      (s) => !dqsBitOf(s) && bplOf(s) > 1 ? 1 : 0,
    );
    final stCmd = rom(
      'st_cmd',
      cmdWidth,
      (s) => switch (s) {
        Ddr3CalState.wrlvl => Ddr3TrainCmd.wrlvl,
        Ddr3CalState.gate || Ddr3CalState.mprCenter => Ddr3TrainCmd.mprRead,
        Ddr3CalState.patInit ||
        Ddr3CalState.wlane ||
        Ddr3CalState.wcenter => Ddr3TrainCmd.patWrite,
        _ => Ddr3TrainCmd.patRead,
      }.index,
    );
    final stCodeNow = rom(
      'st_code',
      fw,
      (s) => switch (s) {
        Ddr3CalState.wrlvl => Ddr3CalFail.wrlvlNoEdge,
        Ddr3CalState.gate => Ddr3CalFail.gateNoWindow,
        Ddr3CalState.deskew => Ddr3CalFail.deskewNoEye,
        Ddr3CalState.wlane || Ddr3CalState.wcenter => Ddr3CalFail.writeNoEye,
        Ddr3CalState.dmCheck => Ddr3CalFail.dmNoEye,
        _ => Ddr3CalFail.readNoEye,
      }.index,
    );
    final stNM1Now = rom('st_n_m1', kw, (s) => sweepTaps(s) - 1);
    final stGate = rom(
      'st_gate',
      1,
      (s) => s == Ddr3CalState.gate || s == Ddr3CalState.dmCheck ? 1 : 0,
    );
    final stClsNow = rom('st_cls', 3, (s) => aluClassOf(s).index);
    // Pass source: 0 all bits of the lane, 1 gate response, 2 prime DQ,
    // 3 the bit, 4 the bit or, past bit 7, the prime DQ.
    final stPassNow = rom(
      'st_pass',
      3,
      (s) => switch (s) {
        Ddr3CalState.gate => 1,
        Ddr3CalState.mprCenter || Ddr3CalState.wlane => 2,
        Ddr3CalState.deskew => 3,
        Ddr3CalState.wcenter => pbw ? 4 : 0,
        _ => 0,
      },
    );
    // These four are used from the second cycle after the step starts at
    // the earliest (the ALU reads the class from micro-step 1), so a register
    // keeps the ROM decode out of their paths. In the first cycle they
    // hold the values of the step before.
    final stCode = Logic(name: 'st_code_q', width: fw);
    final stNM1 = Logic(name: 'st_n_m1_q', width: kw);
    final stCls = Logic(name: 'st_cls_q', width: 3);
    final stPass = Logic(name: 'st_pass_q', width: 3);
    Sequential(clk, [
      If(
        reset,
        then: [stCode < 0, stNM1 < 0, stCls < 0, stPass < 0],
        orElse: [
          stCode < stCodeNow,
          stNM1 < stNM1Now,
          stCls < stClsNow,
          stPass < stPassNow,
        ],
      ),
    ]);
    // The last target of a sweep: the last lane and the last bit of the lane.
    // The bits per lane of the sequencer state and the last lane flag are
    // flops, so the next state does not feed a compare into a flop.
    final bplQ = Logic(name: 'hw_bpl_q', width: 4);
    final liLastQ = Logic(name: 'hw_lane_last_q');
    final bitLastQ = bi.eq(bplQ).named('hw_bit_last');
    final lastTarget = (liLastQ & bitLastQ).named('hw_last_target');
    final stepNIs = ddr3Decode(stepN, 1 << sw);
    final bplM1N = mux<Logic>(
      subN.eq(hs(_H.base)),
      baseBplOf(siN),
      mux<Logic>(
        subN.eq(hs(_H.pre)) | subN.eq(hs(_H.lat)),
        k0(0, 4),
        ddr3AndOr(
          [for (final s in steps) stepNIs[s.index]],
          [for (final s in steps) k0(bplOf(s) - 1, 4)],
        ),
      ),
    ).named('hw_bpl_next');
    // Dense target index, in step with li and bi. The next value addresses
    // the RAM reads, so the read register holds the target of the cycle.
    final idxW = _bits(nt);
    final idx = Logic(name: 'hw_index', width: idxW);
    final idxN = Logic(name: 'hw_index_next', width: idxW);
    final liN = Logic(name: 'hw_lane_next', width: lw);
    final biN = Logic(name: 'hw_bit_next', width: 4);

    // Window state of each target in a RAM: lo, len and the current run, and
    // with beat search the beat of the longest run.
    final bsw = beatSearch ? 1 : 0;
    final ramW = 3 * tw + bsw;
    final ramWe = Logic(name: 'ram_we');
    final ramWd = Logic(name: 'ram_wd', width: ramW);
    // The write goes through registers, one cycle late, so the target logic
    // does not reach the RAM write pins in the same cycle.
    final ramWeQ = Logic(name: 'ram_we_q');
    final ramWaQ = Logic(name: 'ram_wa_q', width: idxW);
    final ramWdQ = Logic(name: 'ram_wd_q', width: ramW);
    final ram = Ddr3TrainRam(
      clk,
      width: ramW,
      depth: nt,
      wrEn: ramWeQ,
      wrAddr: ramWaQ,
      wrData: ramWdQ,
      rdAddr: idxN,
    );
    final eReg = Logic(name: 'e_q', width: ramW);
    final eLo = eReg.getRange(0, tw).named('e_lo');
    final eLen = eReg.getRange(tw, 2 * tw).named('e_len');
    final eBeat = beatSearch ? eReg[3 * tw].named('e_beat') : Const(0);

    // Lane state RAM: zeros, ones, cand, found, longest run, lowest middle.
    final laneW = 2 * zw + tw + 1 + tw + cw2;
    final laneAw = _bits(lanes);
    Logic laneAddr(Logic l) => l.width == laneAw ? l : l.getRange(0, laneAw);
    final laneWe = Logic(name: 'lane_ram_we');
    final laneWd = Logic(name: 'lane_ram_wd', width: laneW);
    final laneRam = Ddr3TrainRam(
      clk,
      width: laneW,
      depth: lanes,
      wrEn: laneWe,
      wrAddr: laneAddr(li),
      wrData: laneWd,
      rdAddr: laneAddr(liN),
      name: 'ddr3_lane_ram',
    );
    final laneE = Logic(name: 'lane_e_q', width: laneW);
    var lo = 0;
    Logic laneField(int w) {
      final f = laneE.getRange(lo, lo + w);
      lo += w;
      return f;
    }

    final pickMinC = laneField(cw2).named('pick_min_c');
    final pickMax = laneField(tw).named('pick_max');
    final laneFound = laneField(1).named('lane_found');
    final pickCand = laneField(tw).named('pick_cand');
    final wlOnes = laneField(zw).named('lane_ones');
    final wlZeros = laneField(zw).named('lane_zeros');

    // Pass of the current target in the last test.
    final laneSel = ddr3Decode(li, lanes);
    final laneAllV = [
      for (var l = 0; l < lanes; l++) passAcc.getRange(8 * l, 8 * l + 8).and(),
    ];
    final laneAll = ddr3AndOr(laneSel, laneAllV).named('lane_all');
    final prime = ddr3AndOr(laneSel, [
      for (var l = 0; l < lanes; l++) passAcc[8 * l],
    ]).named('lane_prime');
    final bitPass = ddr3Pick([
      for (var b = 0; b < 8; b++)
        ddr3AndOr(laneSel, [
          for (var l = 0; l < lanes; l++) passAcc[8 * l + b],
        ]),
    ], bi.getRange(0, 3)).named('bit_pass');
    final respL = ddr3AndOr(laneSel, [
      for (var l = 0; l < lanes; l++) laneResp[l],
    ]).named('lane_resp');
    final pickDqs = ddr3Pick(dqs, li).named('pick_dqs');
    final pickLat = ddr3Pick(lats, li).named('pick_lat');
    final pickWr = ddr3Pick(wrs, li).named('pick_wr');
    final writeStep = isS(Ddr3CalState.wlane) | isS(Ddr3CalState.wcenter);
    final sweepBase = mux<Logic>(writeStep, pickDqs, k0(0, dlw));
    final sweepSum = (sweepBase.zeroExtend(dlw + 2) + k.zeroExtend(dlw + 2))
        .named('sweep_sum');
    final sweepOver = sweepSum.gt(k0(top, dlw + 2)).named('sweep_over_top');
    final inRange = ~sweepOver;
    final tPass =
        (ddr3Pick([
                  laneAll,
                  respL,
                  prime,
                  bitPass,
                  mux<Logic>(bi.lt(8), bitPass, prime),
                ], stPass) &
                inRange)
            .named('t_pass');
    // The entry after a test step: lo, len and cur of the run, or 0 to
    // clear. A clear in the second beat sweep keeps the longest run and its
    // beat, and only ends the current run.
    Logic entryOf(Logic pass, Logic e, Logic kx, Logic clear, Logic beat) {
      final lo = e.getRange(0, tw);
      final len = e.getRange(tw, 2 * tw);
      final cur = e.getRange(2 * tw, 3 * tw);
      final cur1 = cur + 1;
      final longer = pass & cur1.gt(len);
      final best = beatSearch ? e[3 * tw] : null;
      return mux<Logic>(
        clear,
        beatSearch
            ? mux<Logic>(
                beat,
                [lo, len, k0(0, tw), best!].rconcat(),
                k0(0, ramW),
              )
            : k0(0, ramW),
        [
          mux<Logic>(longer, kx - cur, lo),
          mux<Logic>(longer, cur1, len),
          mux<Logic>(pass, cur1, k0(0, tw)),
          if (beatSearch) mux<Logic>(longer, beat, best!),
        ].rconcat(),
      );
    }

    ramWe <= hwOn & (isH(_H.upd) | isH(_H.clear));
    // With more than one lane the pass, the entry and the step go through a
    // stage register first, so the pass pick does not reach the RAM write
    // data in the same cycle. The write is then one cycle later.
    final staged = lanes > 1;
    final sWe = Logic(name: 'upd_s_we');
    final sWa = Logic(name: 'upd_s_wa', width: idxW);
    final sClear = Logic(name: 'upd_s_clear');
    final sPass = Logic(name: 'upd_s_pass');
    final sE = Logic(name: 'upd_s_e', width: ramW);
    final sK = Logic(name: 'upd_s_k', width: tw);
    final sBp = Logic(name: 'upd_s_beat');
    if (staged) {
      Sequential(clk, [
        If(reset, then: [sWe < 0], orElse: [sWe < ramWe]),
        sWa < idx,
        sClear < isH(_H.clear),
        sPass < tPass,
        sE < eReg,
        sK < k.zeroExtend(tw),
        if (beatSearch) sBp < bp,
      ]);
      ramWd <=
          entryOf(
            sPass,
            sE,
            sK,
            sClear,
            beatSearch ? sBp : Const(0),
          ).named('upd_entry');
    } else {
      ramWd <=
          entryOf(
            tPass,
            eReg,
            k.zeroExtend(tw),
            isH(_H.clear),
            beatSearch ? bp : Const(0),
          ).named('upd_entry');
    }

    // The window math runs on one adder, see [Ddr3TrainAlu]. R is the
    // picked write delay or leveling candidate, loaded while the sub-state
    // is calc.
    final rQ = Logic(name: 'alu_r_q', width: cw2);
    final alu = Ddr3TrainAlu(
      clk,
      reset,
      us: us,
      cls: stCls,
      col: col,
      lo: eLo,
      len: eLen,
      laneMax: pickMax,
      minC: pickMinC,
      r: rQ,
      n: train.taps,
      tw: tw,
      dlw: dlw,
      quarter: quarter,
      patStep: patStep,
      ownEye: beatSearch ? (stress ? sp : Const(1)) : null,
    );
    final aluX = alu.x;
    // Signed compare as unsigned with the sign bit flipped.
    final signBit = Const(1 << (cw2 - 1), width: cw2);
    Logic sLt(Logic a, Logic b) => (a ^ signBit).lt(b ^ signBit);

    // The hardware command: registers, loaded each cycle from the state of
    // the cycle before. The sequencer moves one cycle before the engine is
    // ready for the next command, and `hw_valid` follows the state by one
    // cycle, so a command is valid only when its fields are final.
    final calcLast = (isH(_H.calc) & us[4]).named('calc_last');
    final evalALast = (isH(_H.evalA) & us[1]).named('eval_a_last');
    final evalBLast = (isH(_H.evalB) & us[3]).named('eval_b_last');
    // The write latency of the target, registered from the lane. A lat
    // command waits one cycle for it after each lane change.
    final latQ = Logic(name: 'hw_lat_q', width: 2);
    final latOk = Logic(name: 'hw_lat_ok');
    final issueNow =
        isH(_H.base) |
        isH(_H.pre) |
        isH(_H.load) |
        isH(_H.test) |
        isH(_H.test2) |
        isH(_H.fin) |
        (isH(_H.lat) & latOk);
    final validQ = Logic(name: 'hw_valid_q');
    hwValid <= (validQ & ~hwWait).named('hw_valid_now');
    hwRank <= rank;
    hwLane <= li;
    final dmCmd = mux<Logic>(
      k.eq(0),
      k0(Ddr3TrainCmd.patWrite.index, cmdWidth),
      mux<Logic>(
        k.eq(1),
        k0(Ddr3TrainCmd.patMask.index, cmdWidth),
        k0(Ddr3TrainCmd.patRead.index, cmdWidth),
      ),
    );
    final testCmd = mux<Logic>(
      isS(Ddr3CalState.dmCheck),
      dmCmd,
      stCmd,
    ).named('hw_test_cmd');
    final cmdNext = mux<Logic>(
      isH(_H.test),
      testCmd,
      mux<Logic>(
        isH(_H.test2),
        k0(Ddr3TrainCmd.patRead.index, cmdWidth),
        k0(Ddr3TrainCmd.dly.index, cmdWidth),
      ),
    );
    final bitNext = mux<Logic>(
      isH(_H.base),
      baseBit,
      mux<Logic>(
        isH(_H.pre) | stBitDqs,
        k0(ddr3DlyBitDqs, 4),
        mux<Logic>(isH(_H.lat), k0(0, 4), mux<Logic>(stBitBi, bi, k0(0, 4))),
      ),
    );
    final selNext = mux<Logic>(
      isH(_H.base),
      baseSel,
      mux<Logic>(
        isH(_H.pre),
        k0(Ddr3DlySel.readDqs.index, 3),
        mux<Logic>(isH(_H.lat), k0(Ddr3DlySel.writeLat.index, 3), stSel),
      ),
    );
    // The result of the calc sub-state stays in the value until the command
    // is done. A deskew value of a beat search build has the beat code in
    // bits 6:5: 1 for the first fixed beat, 2 for the second.
    final deskBeat = beatSearch
        ? (isS(Ddr3CalState.deskew) & (stress ? sp : Const(1))).named(
            'desk_beat_on',
          )
        : Const(0);
    Logic withBeat(Logic v, Logic second) => beatSearch
        ? mux<Logic>(
            deskBeat,
            [v.getRange(0, 5), ~second, second, k0(0, dlw - 7)].rconcat(),
            v,
          )
        : v;
    final patStepNow = Logic(name: 'hw_step_pat_q');
    if (streamOn) streamWr <= (hwOn & sp & patStepNow).named('hw_stream_wr');
    final readStep = (isS(Ddr3CalState.deskew) | isS(Ddr3CalState.center))
        .named('hw_read_step');
    final stressRead = stress
        ? (readStep & sp).named('hw_stress_read')
        : Const(0);
    // Pattern of a test: the stress burst of a stress read, or of the write
    // in patInit, else the training pattern.
    final patOfTest = stress
        ? mux<Logic>(
            patStepNow,
            rr,
            mux<Logic>(stressRead & isH(_H.test), rr + k0(1, 6), k0(0, 6)),
          )
        : null;
    final colVal = patOfTest == null
        ? col.zeroExtend(dlw)
        : [col, patOfTest].rconcat().zeroExtend(dlw);
    final valNext = mux<Logic>(
      isH(_H.base),
      k0(0, dlw),
      mux<Logic>(
        isH(_H.load),
        withBeat(
          mux<Logic>(sweepOver, k0(top, dlw), sweepSum.getRange(0, dlw)),
          bp,
        ),
        mux<Logic>(
          isH(_H.pre),
          k0(train.taps - 1, dlw),
          mux<Logic>(
            isH(_H.lat),
            latQ.signExtend(dlw),
            mux<Logic>(
              isH(_H.calc),
              mux<Logic>(calcLast, withBeat(alu.satX, eBeat), hwVal),
              mux<Logic>(isH(_H.fin), hwVal, colVal),
            ),
          ),
        ),
      ),
    );
    final aluPickR = mux<Logic>(
      stCls.eq(k0(Ddr3TrainAluClass.lvl.index, 3)),
      pickCand.zeroExtend(cw2),
      mux<Logic>(
        stCls.eq(k0(Ddr3TrainAluClass.pat.index, 3)),
        pickWr.zeroExtend(cw2),
        pickDqs.zeroExtend(cw2),
      ),
    );
    // Flags of the eval of a target, set a cycle before the lane RAM write.
    final primEndQ = Logic(name: 'hw_prim_end_q');
    final failQ = Logic(name: 'eval_fail_q');
    final gtQ = Logic(name: 'eval_gt_q');
    final usRun = isH(_H.calc) | isH(_H.evalA) | isH(_H.evalB);
    final usLast = calcLast | evalALast | evalBLast;
    Sequential(clk, [
      If(
        reset,
        then: [
          hwCmd < 0,
          hwSel < 0,
          hwBit < 0,
          hwVal < 0,
          hwGate < 0,
          validQ < 0,
          us < 1,
          rQ < 0,
          failQ < 0,
          gtQ < 0,
        ],
        orElse: [
          hwCmd < cmdNext,
          hwSel < selNext,
          hwBit < bitNext,
          hwVal < valNext,
          hwGate < stGate,
          validQ < (issueNow | calcLast),
          us < mux<Logic>(usRun & ~usLast, us << 1, k0(1, 5)),
          rQ < aluPickR,
          failQ <
              mux<Logic>(
                isS(Ddr3CalState.wrlvl),
                ~laneFound,
                eLen.lt(train.minEye),
              ),
          gtQ < eLen.gt(pickMax),
        ],
      ),
    ]);

    // High while any lane fail flag is high, as a flop beside them.
    final anyFail = Logic(name: 'any_lane_fail_q');
    final firstFail = ddr3AndOr(ddr3Lowest(laneFail), [
      for (var l = 0; l < lanes; l++) k0(l, lw),
    ]).named('first_fail_lane');
    // The done bits set at the eval of the last step.
    if (steps.last == Ddr3CalState.wrInit ||
        steps.last == Ddr3CalState.patInit) {
      // dmCheck sets them in its own decide.
      throw ArgumentError('the last step must sweep');
    }

    final first = steps.first;
    // A read step of the stress pass fails with its own code.
    final stCodeRead = stress
        ? mux<Logic>(
            sp & readStep,
            k0(Ddr3CalFail.stressNoEye.index, fw),
            stCode,
          ).named('hw_fail_code')
        : stCode;
    // A wlane fail after a fly-by fix, or a jump the fix cannot take.
    final latFixedQ = train.flyByLatCheck
        ? Logic(name: 'hw_lat_code')
        : Const(0);
    final stCodeFail = train.flyByLatCheck
        ? mux<Logic>(
            latFixedQ,
            k0(Ddr3CalFail.wlatStep.index, fw),
            stCodeRead,
          ).named('hw_fail_code_lat')
        : stCodeRead;
    final nextRank = ranks == 1
        ? Const(0)
        : (rank.zeroExtend(2) + k0(1, 2))
              .lt(geoRanks.zeroExtend(2))
              .named('hw_more_ranks');
    final engErr = eErr.or().named('eng_failed');
    final dlyCmd = cmdIs(eCmd, Ddr3TrainCmd.dly);

    // Target counters. An event moves them: a reset to the first target,
    // or a step to the next one, wrapping after the last. The sequencer
    // reacts to a primitive when the engine is in its last state, one cycle
    // before `eng_done`, so the next command is ready when the engine takes
    // it.
    final atts = attempts.lt(train.maxAttempts);
    final primEnd = (hwOn & hwWait & engFinQ).named('hw_prim_end');
    final goEv = (primEnd & ~engErr).named('hw_go');
    final startGo =
        hwStart |
        start &
            ~hwOn &
            isH(_H.idle) &
            isS(Ddr3CalState.idle) &
            Const(train.firmwareStart ? 0 : 1);
    // Decide and the patInit test start with li and bi at 0, so they need no
    // reset event.
    final tgtReset = (startGo | (primEnd & engErr & atts)).named(
      'target_reset',
    );
    final tgtStep =
        ((goEv &
                    (isH(_H.base) |
                        isH(_H.pre) |
                        isH(_H.lat) |
                        isH(_H.load) |
                        isH(_H.fin))) |
                (hwOn & (isH(_H.clear) | isH(_H.upd) | evalALast | evalBLast)))
            .named('target_step');
    final wrapNow = lastTarget;
    final bitLast = bitLastQ;
    liN <=
        mux<Logic>(
          tgtReset,
          k0(0, lw),
          mux<Logic>(
            tgtStep,
            mux<Logic>(wrapNow, k0(0, lw), mux<Logic>(bitLast, li + 1, li)),
            li,
          ),
        );
    biN <=
        mux<Logic>(
          tgtReset,
          k0(0, 4),
          mux<Logic>(
            tgtStep,
            mux<Logic>(wrapNow | bitLast, k0(0, 4), bi + 1),
            bi,
          ),
        );
    idxN <=
        mux<Logic>(
          tgtReset,
          k0(0, idxW),
          mux<Logic>(tgtStep, mux<Logic>(wrapNow, k0(0, idxW), idx + 1), idx),
        );
    // The lane of the next cycle is this lane. A lane RAM write and a target
    // reset never fall in one cycle.
    final laneKeep = lanes == 1
        ? Const(1)
        : (~tgtReset & ~(tgtStep & (bitLast | wrapNow))).named('lane_keep');
    // A write to the entry that is read next shows in the register. The
    // registered write is not in the RAM until the end of the cycle.
    final ramRd = mux<Logic>(
      ramWeQ & ramWaQ.eq(idxN),
      ramWdQ,
      ram.rdData,
    ).named('ram_rd_fwd');
    // The stage holds a newer write than the RAM write registers.
    final ramRdS = staged
        ? mux<Logic>(sWe & sWa.eq(idxN), ramWd, ramRd).named('ram_rd_fwd_s')
        : ramRd;
    Sequential(clk, [ramWaQ < (staged ? sWa : idx), ramWdQ < ramWd]);
    Sequential(clk, [
      If(
        reset,
        then: [li < 0, bi < 0, idx < 0, eReg < 0, laneE < 0, ramWeQ < 0],
        orElse: [
          li < liN,
          bi < biN,
          idx < idxN,
          ramWeQ < (staged ? sWe : ramWe),
          eReg <
              (lanes == 1
                  ? mux<Logic>(ramWe & idxN.eq(idx), ramWd, ramRd)
                  : ramRdS),
          laneE < mux<Logic>(laneWe & laneKeep, laneWd, laneRam.rdData),
        ],
      ),
    ]);

    // Lane RAM write: init at clear, wrlvl counters at upd, the longest run
    // at the end of evalA and the lowest middle at the end of evalB.
    final wc = train.wlConfirm;
    final respOn = respL;
    final wlOpen = isS(Ddr3CalState.wrlvl) & ~laneFound;
    final zerosU = mux<Logic>(
      ~respOn,
      mux<Logic>(wlZeros.lt(wc), wlZeros + 1, wlZeros),
      wlZeros,
    );
    final onesU = mux<Logic>(
      ~respOn,
      k0(0, zw),
      mux<Logic>(wlZeros.gte(wc), wlOnes + 1, wlOnes),
    );
    final candU = mux<Logic>(
      respOn & wlZeros.gte(wc) & wlOnes.eq(0),
      k.zeroExtend(tw),
      pickCand,
    );
    final foundU = laneFound | respOn & wlZeros.gte(wc) & (wlOnes + 1).gte(wc);
    final isUpd = isH(_H.upd) & wlOpen;
    final isClr = isH(_H.clear);
    final minInit = k0((1 << (cw2 - 1)) - 1, cw2);
    laneWe <= hwOn & (isClr | isUpd | evalALast | evalBLast);
    // Zeros first, so the reversed list puts minC at bit 0.
    laneWd <=
        [
          mux<Logic>(isClr, k0(0, zw), mux<Logic>(isUpd, zerosU, wlZeros)),
          mux<Logic>(isClr, k0(0, zw), mux<Logic>(isUpd, onesU, wlOnes)),
          mux<Logic>(isClr, k0(0, tw), mux<Logic>(isUpd, candU, pickCand)),
          mux<Logic>(isClr, Const(0), mux<Logic>(isUpd, foundU, laneFound)),
          mux<Logic>(
            isClr,
            k0(0, tw),
            mux<Logic>(isH(_H.evalA) & gtQ, eLen, pickMax),
          ),
          mux<Logic>(
            isClr,
            minInit,
            mux<Logic>(isH(_H.evalB) & sLt(aluX, pickMinC), aluX, pickMinC),
          ),
        ].reversed.toList().rconcat();

    // The pass of a tap accumulates over the reads of the test, a write
    // leaves it as it was. It clears when the last delay load of the tap
    // ends. Both edges are shared by every bit.
    final passClr = (primEnd & ~engErr & isH(_H.load) & lastTarget).named(
      'pass_clr',
    );
    final passOr =
        (primEnd &
                ~engErr &
                ((isH(_H.test) & ~writeStep & ~isS(Ddr3CalState.patInit)) |
                    isH(_H.test2)))
            .named('pass_or');
    // A stress build ANDs the reads of a column first, and the last read of
    // the column adds the result to the OR. The reads of a tap stop when
    // every DQ has failed one, as no later read can pass them.
    final anyLeft = Logic(name: 'hw_col_any_q');
    final rrLastRd = stress
        ? (~stressRead | rr.eq(train.stressReads - 1) | ~anyLeft).named(
            'hw_rep_last_rd',
          )
        : Const(1);
    if (stress) {
      final colPass = (colAcc & pass).named('hw_col_pass');
      // pass is final some cycles before the primitive ends, and colAcc
      // moves only at the end, so this flop holds the AND of the tap.
      Sequential(clk, [anyLeft < colPass.or()]);
      final allOnes = Const(ones, width: dw);
      Sequential(clk, [
        If(
          reset,
          then: [passAcc < 0, colAcc < allOnes],
          orElse: [
            passAcc <
                mux<Logic>(
                  passClr,
                  k0(0, dw),
                  mux<Logic>(passOr & rrLastRd, passAcc | colPass, passAcc),
                ),
            colAcc <
                mux<Logic>(
                  passClr | (passOr & rrLastRd),
                  allOnes,
                  mux<Logic>(passOr, colPass, colAcc),
                ),
          ],
        ),
      ]);
    } else {
      Sequential(clk, [
        If(
          reset,
          then: [passAcc < 0],
          orElse: [
            passAcc <
                mux<Logic>(
                  passClr,
                  k0(0, dw),
                  mux<Logic>(passOr, passAcc | pass, passAcc),
                ),
          ],
        ),
      ]);
    }
    // A lane fail flag clears in the clear sub-state, which every sweep
    // passes. It sets at the end of the eval of a target of the lane, or
    // takes the read of the last dmCheck test.
    final failClr = (hwOn & isH(_H.clear)).named('lane_fail_clr');
    final failDm =
        (primEnd &
                ~engErr &
                isH(_H.test) &
                isS(Ddr3CalState.dmCheck) &
                ~k.lt(2))
            .named('lane_fail_dm');
    Sequential(clk, [
      If(
        reset,
        then: [anyFail < 0],
        orElse: [
          anyFail <
              mux<Logic>(
                failClr,
                Const(0),
                mux<Logic>(
                  failDm,
                  [
                    for (var l = 0; l < lanes; l++)
                      ~pass.getRange(8 * l, 8 * l + 8).and(),
                  ].reduce((a, b) => a | b),
                  anyFail | (hwOn & evalALast & failQ),
                ),
              ),
        ],
      ),
    ]);
    for (var l = 0; l < lanes; l++) {
      Sequential(clk, [
        If(
          reset,
          then: [laneFail[l] < 0],
          orElse: [
            laneFail[l] <
                mux<Logic>(
                  failClr,
                  Const(0),
                  mux<Logic>(
                    failDm,
                    ~pass.getRange(8 * l, 8 * l + 8).and(),
                    laneFail[l] | (hwOn & evalALast & li.eq(k0(l, lw)) & failQ),
                  ),
                ),
          ],
        ),
      ]);
    }

    // Results of the lane at fin: the target that stands for the lane.
    final repBit = mux<Logic>(
      writeStep & Const(pbw ? 1 : 0),
      k0(8, 4),
      k0(0, 4),
    );
    // One write port for the lane values: the enable decodes from the rank
    // and lane registers, the data is the value register.
    List<Conditional> recordFin() => [
      for (var r = 0; r < ranks; r++)
        for (var l = 0; l < lanes; l++)
          If(
            rankIs(r) & li.eq(k0(l, lw)) & bi.eq(repBit),
            then: [
              If(isS(Ddr3CalState.wrlvl), then: [rWl[r * lanes + l] < hwVal]),
              If(
                isS(Ddr3CalState.gate),
                then: [rGate[r * lanes + l] < hwVal.getRange(0, gf)],
              ),
              If(
                isS(Ddr3CalState.center),
                then: [rRd[r * lanes + l] < hwVal.getRange(0, tf)],
              ),
              If(writeStep, then: [rWr[r * lanes + l] < hwVal]),
            ],
          ),
    ];
    final lastStep = Logic(name: 'hw_step_last_q');

    // Watchdog: a bound on the whole run, from the primitive count of a run
    // that times out on every primitive, for every attempt. The hit is a flop
    // that sets one cycle before the count reaches the bound.
    final wdBound = train.watchdogCycles ?? watchdogBound(preset);
    final wd = Logic(name: 'hw_watchdog', width: wdBound.bitLength);
    final wdHitQ = Logic(name: 'hw_watchdog_hit_q');
    final wdHit = (wdHitQ & hwOn).named('hw_watchdog_hit');
    final wdNear = wdBound < 2
        ? startGo
        : hwOn & wd.eq(Const(wdBound - 2, width: wd.width));

    // The step ends: the last target of the last load, the patInit test of a
    // PHY with no write delay, or the dmCheck decide. One Case moves to the
    // next step for all three.
    // Step flags, registered from the next step.
    final dmStep = Logic(name: 'hw_step_dm_q');
    final patMore = (patStepNow & col.lt(patCols)).named('hw_pat_more');
    final rrLastPat = stress
        ? (~sp | rr.eq(train.stressReads)).named('hw_rep_last_pat')
        : Const(1);
    final advGo =
        ((goEv &
                    ((isH(_H.fin) & lastTarget & ~patMore) |
                        (isH(_H.test) &
                            ~dmStep &
                            patStepNow &
                            (stress
                                ? rrLastPat & sp
                                : Const(c.hasOdelay ? 0 : 1))))) |
                (isH(_H.decide) & ~anyFail & dmStep))
            .named('step_advance');
    final failEv = (primEnd & engErr).named('hw_prim_fail');
    // Fly-by check: the latency each lane wants from the lane before it.
    // Lane 0 keeps its wlane latency plus the chain offset of the attempt.
    // A DQS more than half a tCK below the one before is one tCK more, more
    // than half a tCK above is one tCK less.
    final latFixed = Logic(name: 'hw_lat_fixed');
    final latFixedN = Logic(name: 'hw_lat_fixed_next');
    // Chain tries: 0 and 1 run at offset 0, 2 at +1 and 3 at -1. A try ends
    // with an attempt that fails on the chain or in a step after wlane of
    // its rank. A chain that cannot be fixed goes to try 2 at once, as
    // offset 0 gives the same chain again. A wlane fail after a fix is an
    // eye fault and ends a try as usual. All ranks share the offset.
    final chainTry = Logic(name: 'hw_chain_try', width: 2);
    final chainOff = mux<Logic>(
      chainTry[1],
      mux<Logic>(chainTry[0], k0(7, 3), k0(1, 3)),
      k0(0, 3),
    ).named('hw_chain_off');
    final wlDone = Logic(name: 'hw_wl_done');
    final chainLane = Logic(name: 'hw_chain_lane_q', width: lw);
    Logic latFixGo = Const(0);
    Logic chainFail = Const(0);
    final wantLat = <Logic>[];
    if (train.flyByLatCheck) {
      final ht = ((tCkPs ~/ 2) + train.tapPs ~/ 2) ~/ train.tapPs;
      final ew = dlw + 2;
      var wants = <Logic>[
        lats[0].signExtend(3) + mux<Logic>(latFixed, k0(0, 3), chainOff),
      ];
      for (var l = 1; l < lanes; l++) {
        final a = dqs[l].zeroExtend(ew);
        final b = dqs[l - 1].zeroExtend(ew);
        final up = (a + k0(ht, ew)).lt(b);
        final down = a.gt(b + k0(ht, ew));
        wants.add(
          mux<Logic>(up, k0(1, 3), mux<Logic>(down, k0(7, 3), k0(0, 3))),
        );
      }
      // Lane l wants the sum of the steps up to l, in a prefix tree of
      // log2(lanes) adders.
      for (var dist = 1; dist < lanes; dist *= 2) {
        final w = wants;
        wants = [
          for (var l = 0; l < lanes; l++) l >= dist ? w[l] + w[l - dist] : w[l],
        ];
      }
      Logic mis = Const(0);
      Logic bad = Const(0);
      // The first lane that breaks the chain, for cal_fail_lane.
      Logic first = k0(lanes - 1, lw);
      for (var l = lanes - 1; l >= 0; l--) {
        final ok = wants[l].eq(0) | wants[l].eq(1) | wants[l].eq(7);
        final off = ~ok | wants[l].getRange(0, 2).neq(lats[l]);
        bad = bad | ~ok;
        mis = mis | (ok & wants[l].getRange(0, 2).neq(lats[l]));
        first = mux<Logic>(off, k0(l, lw), first);
      }
      // The lane results are final long before the decide, so the chain
      // is in flops.
      final misQ = Logic(name: 'hw_lat_mis_q');
      final badQ = Logic(name: 'hw_lat_bad_q');
      wantLat.addAll([
        for (var l = 0; l < lanes; l++) Logic(name: 'hw_want_lat$l', width: 2),
      ]);
      Sequential(clk, [
        misQ < mis,
        badQ < bad,
        chainLane < first,
        for (var l = 0; l < lanes; l++) wantLat[l] < wants[l].getRange(0, 2),
      ]);
      final wlDecide = (isH(_H.decide) & ~anyFail & isS(Ddr3CalState.wlane))
          .named('hw_wl_decide_ok');
      latFixGo = (wlDecide & misQ & ~badQ & ~latFixed).named('hw_lat_fix_go');
      chainFail = (wlDecide & (badQ | (misQ & latFixed))).named(
        'hw_lat_chain_fail',
      );
      latFixedQ <=
          chainFail |
              (latFixed & isS(Ddr3CalState.wlane) & isH(_H.decide) & anyFail);
    }
    final latRetry =
        (isH(_H.decide) &
                anyFail &
                isS(Ddr3CalState.wlane) &
                wlRetry.lt(latTries) &
                (train.flyByLatCheck ? ~latFixed : Const(1)))
            .named('hw_lat_retry_go');
    final decideFail = ((isH(_H.decide) & anyFail & ~latRetry) | chainFail)
        .named('hw_decide_fail');
    final decideOk = (isH(_H.decide) & ~anyFail & ~latFixGo & ~chainFail).named(
      'hw_decide_ok',
    );
    final failAny = (failEv | decideFail).named('hw_fail_any');
    final finOk = (advGo & lastStep & ~nextRank).named('hw_finish_ok');

    List<Conditional> enter(Ddr3CalState s) => [
      stepN < ss(s),
      kN < 0,
      if (s == Ddr3CalState.wlane) wlRetryN < 0,
      if (s == Ddr3CalState.wlane && train.flyByLatCheck) latFixedN < 0,
      colN < (s == Ddr3CalState.dmCheck ? 3 : 0),
      if (stress) rrN < 0,
      if (beatSearch) bpN < 0,
      if (s == Ddr3CalState.wrInit ||
          (s == Ddr3CalState.patInit && c.hasOdelay))
        subN < hs(_H.calc)
      else if (s == Ddr3CalState.patInit || s == Ddr3CalState.dmCheck)
        subN < hs(_H.test)
      else if (s == Ddr3CalState.deskew)
        subN < hs(_H.pre)
      else
        subN < hs(_H.clear),
    ];
    List<Conditional> startRun() => [
      rankN < 0,
      stepN < ss(Ddr3CalState.base),
      subN < hs(_H.base),
      siN < 0,
      if (stress) spN < 0,
    ];
    List<Conditional> finishHw(bool ok) => [
      subN < hs(_H.idle),
      stepN < ss(ok ? Ddr3CalState.done : Ddr3CalState.failed),
    ];
    List<Conditional> failRun() => [
      If(atts, then: startRun(), orElse: finishHw(false)),
    ];
    List<Conditional> rankEnd() => [
      If(
        nextRank,
        then: [rankN < rank + 1, if (stress) spN < 0, ...enter(first)],
        orElse: finishHw(true),
      ),
    ];
    // The stress pass writes column 0 with no delay loads.
    List<Conditional> stressStart() => [
      ...enter(Ddr3CalState.patInit),
      subN < hs(_H.test),
      spN < 1,
    ];
    Conditional advance() => Case(step, [
      for (var i = 0; i < steps.length; i++)
        CaseItem(
          ss(steps[i]),
          stress && i + 1 == steps.length
              ? steps[i] == Ddr3CalState.center
                    ? [If(sp, then: rankEnd(), orElse: stressStart())]
                    : stressStart()
              : stress && steps[i] == Ddr3CalState.center
              ? [If(sp, then: rankEnd(), orElse: enter(steps[i + 1]))]
              : i + 1 < steps.length
              ? enter(steps[i + 1])
              : rankEnd(),
        ),
    ]);

    // Next state of the sequencer. One Case on the sub-state holds the
    // actions of every sub-state. The target counters move in their own
    // block, see target_reset.
    Combinational([
      subN < sub,
      stepN < step,
      siN < si,
      rankN < rank,
      kN < k,
      colN < col,
      if (stress) ...[rrN < rr, spN < sp],
      if (beatSearch) bpN < bp,
      wlRetryN < wlRetry,
      if (train.flyByLatCheck) latFixedN < latFixed,
      If(winRelease, then: [stepN < ss(Ddr3CalState.done)]),
      If(failEv, then: failRun()),
      Case(sub, [
        // A start only comes while the sequencer is idle.
        CaseItem(hs(_H.idle), [If(startGo, then: startRun())]),
        CaseItem(hs(_H.base), [
          If(
            goEv & lastTarget,
            then: [
              If.block([
                Iff(~lastSi, [siN < si + 1]),
                ElseIf(nextRank, [siN < 0, rankN < rank + 1]),
                Else([rankN < 0, ...enter(first)]),
              ]),
            ],
          ),
        ]),
        CaseItem(hs(_H.pre), [
          If(goEv & lastTarget, then: [subN < hs(_H.clear)]),
        ]),
        CaseItem(hs(_H.lat), [
          If(goEv & lastTarget, then: [kN < 0, subN < hs(_H.clear)]),
        ]),
        CaseItem(hs(_H.load), [
          If(goEv & lastTarget, then: [subN < hs(_H.test), colN < 0]),
        ]),
        CaseItem(hs(_H.fin), [
          If(
            goEv,
            then: [
              If(
                lastTarget,
                then: [
                  // patInit loads a column delay, writes, and at the end
                  // loads the lane delay again.
                  If(patMore, then: [subN < hs(_H.test)]),
                ],
                orElse: [subN < hs(_H.calc)],
              ),
            ],
          ),
        ]),
        CaseItem(hs(_H.test), [
          If(
            goEv,
            then: [
              If.block([
                Iff(dmStep, [
                  If(
                    k.lt(2),
                    then: [kN < k + 1],
                    orElse: [subN < hs(_H.decide)],
                  ),
                ]),
                ElseIf(patStepNow, [
                  if (stress)
                    If(
                      rrLastPat,
                      then: [
                        rrN < 0,
                        colN < col + 1,
                        If(~sp, then: [subN < hs(_H.calc)]),
                      ],
                      orElse: [rrN < rr + 1],
                    )
                  else ...[
                    colN < col + 1,
                    if (c.hasOdelay) subN < hs(_H.calc),
                  ],
                ]),
                ElseIf(writeStep, [subN < hs(_H.test2)]),
                if (stress) ElseIf(~rrLastRd, [rrN < rr + 1]),
                ElseIf(
                  (stress ? readStep & ~stressRead : readStep) &
                      col.lt(patCols - 1),
                  [if (stress) rrN < 0, colN < col + 1],
                ),
                Else([if (stress) rrN < 0, subN < hs(_H.upd)]),
              ]),
            ],
          ),
        ]),
        CaseItem(hs(_H.test2), [
          If(goEv, then: [subN < hs(_H.upd)]),
        ]),
        CaseItem(hs(_H.clear), [
          If(lastTarget, then: [subN < hs(_H.load)]),
        ]),
        CaseItem(hs(_H.upd), [
          If(
            lastTarget,
            then: [
              If(
                k.eq(stNM1),
                then: [
                  // A beat search sweeps the deskew taps again at the
                  // second beat.
                  if (beatSearch)
                    If(
                      deskBeat & ~bp,
                      then: [bpN < 1, kN < 0, subN < hs(_H.clear)],
                      orElse: [subN < hs(_H.evalA)],
                    )
                  else
                    subN < hs(_H.evalA),
                ],
                orElse: [kN < k + 1, subN < hs(_H.load)],
              ),
            ],
          ),
        ]),
        CaseItem(hs(_H.calc), [
          If(us[4], then: [subN < hs(_H.fin)]),
        ]),
        CaseItem(hs(_H.evalA), [
          If(
            us[1] & lastTarget,
            then: [
              subN <
                  mux<Logic>(
                    isS(Ddr3CalState.deskew),
                    hs(_H.evalB),
                    hs(_H.decide),
                  ),
            ],
          ),
        ]),
        CaseItem(hs(_H.evalB), [
          If(us[3] & lastTarget, then: [subN < hs(_H.decide)]),
        ]),
        CaseItem(hs(_H.decide), [
          If.block([
            // Write latency 0, then +1, then -1.
            Iff(latRetry, [wlRetryN < wlRetry + 1, subN < hs(_H.lat)]),
            ElseIf(anyFail | chainFail, failRun()),
            if (train.flyByLatCheck)
              ElseIf(latFixGo, [latFixedN < 1, subN < hs(_H.lat)]),
            Else([
              If(~dmStep, then: [subN < hs(_H.calc)]),
            ]),
          ]),
        ]),
      ]),
      If(advGo, then: [advance()]),
      If(wdHit, then: finishHw(false)),
    ]);

    List<Conditional> clearRun() => [
      for (final x in [
        ...rCode,
        ...rDone,
        ...rLat,
        ...dPass,
        ...rBoth,
        ...wlLo,
        ...wlLen,
        ...wlBits,
      ])
        x < 0,
    ];
    final wlEval = (hwOn & evalALast & isS(Ddr3CalState.wlane)).named(
      'wl_dbg_eval',
    );
    // Taps of half a tCK, the write phase step of the PHY.
    final phaseTaps = c.writePhaseTaps;
    final wpEval =
        (hwOn & evalALast & isS(Ddr3CalState.wlane) & Const(phaseLane ? 1 : 0))
            .named('wp_eval');
    final wpBoth =
        (eLo.zeroExtend(tw + 1).lt(k0(phaseTaps, tw + 1)) &
                (eLo.zeroExtend(tw + 1) + eLen.zeroExtend(tw + 1)).gt(
                  k0(phaseTaps, tw + 1),
                ))
            .named('wp_both_now');
    final deskEval = (hwOn & evalALast & isS(Ddr3CalState.deskew)).named(
      'desk_eval',
    );
    final deskIdx = [
      bi.getRange(0, 3),
      li,
      if (ranks > 1) rank,
    ].rconcat().named('desk_idx');
    final deskW = 3 + lw + (ranks > 1 ? rw : 0);
    final deskRdIdx = Logic(name: 'desk_rd_idx', width: deskW);
    final deskRam = Ddr3TrainRam(
      clk,
      width: 2 * tw + bsw,
      depth: 1 << deskW,
      wrEn: deskEval,
      wrAddr: deskIdx,
      wrData: [eLo, eLen, if (beatSearch) eBeat].rconcat(),
      rdAddr: deskRdIdx,
      name: 'desk_eye_ram',
    );
    // The eye of each DQ, for train.deskewDump: first tap and length, and
    // with beat search the beat.
    final deskBeatQ = [
      if (train.deskewDump && beatSearch)
        for (var i = 0; i < nrl * 8; i++) Logic(name: 'desk_eye_beat_$i'),
    ];
    final deskEye = [
      if (train.deskewDump)
        for (var i = 0; i < nrl * 8; i++)
          (
            Logic(name: 'desk_eye_lo_$i', width: tw),
            Logic(name: 'desk_eye_len_$i', width: tw),
          ),
    ];
    final deskRec = <Conditional>[
      for (var r = 0; r < ranks; r++)
        for (var l = 0; l < lanes; l++) ...[
          for (var t = 0; t < 3; t++)
            If(
              wlEval &
                  rankIs(r) &
                  li.eq(k0(l, lw)) &
                  (train.flyByLatCheck
                      ? mux<Logic>(latFixed, k0(2, 2), wlRetry).eq(k0(t, 2))
                      : wlRetry.eq(k0(t, 2))),
              then: [
                wlLo[(r * lanes + l) * 3 + t] < eLo.getRange(0, wlw),
                wlLen[(r * lanes + l) * 3 + t] < eLen.getRange(0, wlw),
              ],
            ),
          If(
            wlEval & rankIs(r) & li.eq(k0(l, lw)),
            then: [wlBits[r * lanes + l] < passAcc.getRange(8 * l, 8 * l + 8)],
          ),
        ],
      for (var r = 0; r < ranks; r++)
        for (var l = 0; l < lanes; l++)
          If(
            wpEval & rankIs(r) & li.eq(k0(l, lw)),
            then: [rBoth[r * lanes + l] < wpBoth],
          ),
      for (var i = 0; i < nrl * 8; i++)
        If(
          deskEval &
              deskIdx.eq(
                k0(
                  (i % 8) |
                      (i ~/ 8 % lanes) << 3 |
                      (i ~/ (8 * lanes)) << (3 + lw),
                  deskW,
                ),
              ),
          then: [
            dPass[i] < ~failQ,
            if (train.deskewDump) ...[
              deskEye[i].$1 < eLo,
              deskEye[i].$2 < eLen,
            ],
            if (deskBeatQ.isNotEmpty) deskBeatQ[i] < eBeat,
          ],
        ),
    ];
    Sequential(clk, [
      If(
        reset,
        then: [
          primEndQ < 0,
          step < ss(Ddr3CalState.idle),
          sub < hs(_H.idle),
          rank < 0,
          k < 0,
          si < 0,
          hwWait < 0,
          hwOn < 0,
          attempts < 0,
          calDone < 0,
          calFailed < 0,
          failCode < 0,
          failLane < 0,
          failRank < 0,
          relReq < 0,
          wd < 0,
          wdHitQ < 0,
          quit < 0,
          wlRetry < 0,
          if (train.flyByLatCheck) ...[latFixed < 0, chainTry < 0, wlDone < 0],
          col < 0,
          if (stress) ...[rr < 0, sp < 0],
          if (beatSearch) bp < 0,
          dmStep < 0,
          patStepNow < 0,
          lastStep < 0,
          liLastQ < (lanes == 1 ? 1 : 0),
          bplQ < 0,
          latQ < 0,
          latOk < 0,
          for (final x in [
            ...rCode,
            ...rDone,
            ...rWl,
            ...rGate,
            ...rRd,
            ...rWr,
            ...rLat,
          ])
            x < 0,
        ],
        orElse: [
          primEndQ < primEnd,
          step < stepN,
          sub < subN,
          rank < rankN,
          k < kN,
          si < siN,
          col < colN,
          if (stress) ...[rr < rrN, sp < spN],
          if (beatSearch) bp < bpN,
          wlRetry < wlRetryN,
          if (train.flyByLatCheck) latFixed < latFixedN,
          dmStep < stepN.eq(ss(Ddr3CalState.dmCheck)),
          patStepNow < stepN.eq(ss(Ddr3CalState.patInit)),
          lastStep <
              (stress
                  ? stepN.eq(ss(Ddr3CalState.center)) & spN
                  : stepN.eq(ss(steps.last))),
          liLastQ < liN.eq(k0(lanes - 1, lw)),
          bplQ < bplM1N,
          latQ < pickLat,
          latOk < (isH(_H.lat) & ~tgtStep & ~tgtReset),
          If(calDone | calFailed | winRelease, then: [relReq < 1]),
          If(winRelease, then: [calDone < 1]),
          If(
            startGo,
            then: [
              hwOn < 1,
              hwWait < 0,
              attempts < 1,
              wd < 0,
              if (train.flyByLatCheck) ...[chainTry < 0, wlDone < 0],
              ...clearRun(),
            ],
          ),
          If(hwOn & accept, then: [hwWait < 1]),
          If(hwOn & hwWait & pdone, then: [hwWait < 0]),
          // An engine error marks the lane of a delay load, else the rank.
          If(
            failEv,
            then: [
              for (var r = 0; r < ranks; r++)
                for (var l = 0; l < lanes; l++)
                  If(
                    rankIs(r) & (~dlyCmd | eLane.eq(k0(l, lw))),
                    then: [rCode[r * lanes + l] < eErr],
                  ),
            ],
          ),
          If(
            decideFail,
            then: [
              for (var r = 0; r < ranks; r++)
                for (var l = 0; l < lanes; l++)
                  If(
                    rankIs(r) & laneFail[l],
                    then: [rCode[r * lanes + l] < stCodeFail],
                  ),
            ],
          ),
          If(
            failAny,
            then: [
              failCode < mux<Logic>(failEv, eErr, stCodeFail),
              failLane <
                  mux<Logic>(
                    failEv,
                    mux<Logic>(dlyCmd, eLane, k0(0, lw)),
                    train.flyByLatCheck
                        ? mux<Logic>(chainFail, chainLane, firstFail)
                        : firstFail,
                  ),
              failRank < rank,
            ],
          ),
          If(
            failAny & atts,
            then: [
              attempts < attempts + 1,
              if (train.flyByLatCheck)
                If(
                  latFixedQ | wlDone,
                  then: [
                    chainTry <
                        mux<Logic>(
                          chainFail & ~chainTry[1],
                          k0(2, 2),
                          chainTry + 1,
                        ),
                  ],
                ),
              if (train.flyByLatCheck) wlDone < 0,
              ...clearRun(),
            ],
          ),
          If(failAny & ~atts, then: [hwOn < 0, calFailed < 1]),
          If(goEv & isH(_H.fin), then: recordFin()),
          ...deskRec,
          if (train.flyByLatCheck) ...[
            If(decideOk & isS(Ddr3CalState.wlane), then: [wlDone < 1]),
            // Each rank sets it again in its own wlane.
            If(isS(steps.first), then: [wlDone < 0]),
          ],
          if (train.flyByLatCheck)
            If(
              latFixGo,
              then: [
                for (var r = 0; r < ranks; r++)
                  for (var l = 0; l < lanes; l++)
                    If(rankIs(r), then: [rLat[r * lanes + l] < wantLat[l]]),
              ],
            ),
          If(
            latRetry,
            then: [
              for (var r = 0; r < ranks; r++)
                for (var l = 0; l < lanes; l++)
                  If(
                    rankIs(r) & laneFail[l],
                    then: [
                      rLat[r * lanes + l] <
                          mux<Logic>(
                            rLat[r * lanes + l].eq(0),
                            k0(1, 2),
                            k0(3, 2),
                          ),
                    ],
                  ),
            ],
          ),
          If(
            decideOk & lastStep,
            then: [
              for (var r = 0; r < ranks; r++)
                for (var l = 0; l < lanes; l++)
                  If(rankIs(r), then: [rDone[r * lanes + l] < 1]),
            ],
          ),
          If(finOk, then: [hwOn < 0, calDone < 1]),
          If(hwOn, then: [wd < wd + 1]),
          wdHitQ < wdNear,
          If(
            wdHit,
            then: [
              failCode < k0(Ddr3CalFail.watchdog.index, fw),
              for (final x in rCode) x < k0(Ddr3CalFail.watchdog.index, fw),
              failLane < 0,
              failRank < rank,
              quit < 1,
              hwOn < 0,
              calFailed < 1,
            ],
          ),
        ],
      ),
    ]);

    // Register window.
    final win = window == null
        ? null
        : (window.clone()..connectIO(
            this,
            window,
            inputTags: {PairDirection.fromProvider},
            outputTags: {PairDirection.fromConsumer},
            uniquify: (n) => 'win_$n',
          ));
    final engBusy = (~isE(_E.idle)).named('eng_busy');
    final calState = mux<Logic>(
      hwOn | calDone | calFailed,
      step,
      mux<Logic>(
        start & Const(train.firmwareStart ? 1 : 0),
        ss(Ddr3CalState.firmware),
        ss(Ddr3CalState.idle),
      ),
    ).named('cal_state_now');
    final debtW = ranks * Ddr3Refresh.debtWidth;
    if (win == null) {
      winPend <= Const(0);
      winCmd <= Const(0, width: 32);
      hwStart <= Const(0);
      winRelease <= Const(0);
      deskRdIdx <= Const(0, width: deskRdIdx.width);
    } else {
      final ackQ = Logic(name: 'win_ack_q');
      final errQ = Logic(name: 'win_err_q');
      final rdQ = Logic(name: 'win_rdata_q', width: 32);
      final rejQ = Logic(name: 'win_reject');
      final selQ = <(Logic, Logic)>[];
      final lastErr = Logic(name: 'win_last_err', width: fw);
      final resSel = Logic(name: 'win_result_sel', width: 15);
      final winPendQ = Logic(name: 'win_pending_q');
      final winCmdQ = Logic(name: 'win_cmd_q', width: 32);
      final startQ = Logic(name: 'win_start_q');
      final relWin = Logic(name: 'win_release_q');
      final aWidth = win.addr.width;
      final word = win.addr.getRange(2, 6).named('win_word');
      final known =
          (win.addr.lte(k0(4 * Ddr3TrainReg.deskew.index, aWidth)) &
                  win.addr.getRange(0, 2).eq(0))
              .named('win_known');
      Logic at(Ddr3TrainReg r) => known & word.eq(k0(r.index, 4));
      // A read takes one more cycle than a write: the selected result is
      // registered first.
      final rdPend = Logic(name: 'win_read_pending');
      final take = (win.stb & ~ackQ & (ranks > 1 ? ~rdPend : Const(1))).named(
        'win_take',
      );
      final wr = (take & win.we).named('win_write');
      final reply = (ranks > 1 ? wr | rdPend : take).named('win_reply');
      // With one rank the select is plain bits of resSel, so the read keeps
      // its one cycle ack and the pick is not registered.
      final staged = ranks > 1;
      final newCmd = win.wdata.getRange(0, 4);
      final newRank = ranks == 1 ? Const(0) : win.wdata[20];
      // A command waits in the window while the engine refreshes.
      final canCmd = (start & ~relQ & ~relReq & ~hwOn & ~winPendQ).named(
        'win_can_cmd',
      );
      final cmdW = (wr & at(Ddr3TrainReg.cmd)).named('win_cmd_write');
      final full = win.sel.and().named('win_full_word');
      final isDly = newCmd.eq(Ddr3TrainCmd.dly.index);
      final isPrim =
          newCmd.gte(Ddr3TrainCmd.dly.index) &
              newCmd.lte(Ddr3TrainCmd.wrlvl.index) |
          newCmd.eq(Ddr3TrainCmd.patMask.index);
      final isRun = newCmd.eq(Ddr3TrainCmd.runHw.index);
      final isRel = newCmd.eq(Ddr3TrainCmd.release.index);
      final rankOk = (isDly | ~newRank | twoRanks).named('win_rank_ok');
      // A pattern command may only name a pattern that exists.
      final patOk = stress
          ? (~(newCmd.eq(Ddr3TrainCmd.patWrite.index) |
                        newCmd.eq(Ddr3TrainCmd.patRead.index) |
                        newCmd.eq(Ddr3TrainCmd.patMask.index)) |
                    win.wdata.getRange(26, 32).lte(stressBursts) &
                        ~(newCmd.eq(Ddr3TrainCmd.patMask.index) &
                            win.wdata.getRange(26, 32).or()))
                .named('win_pat_ok')
          : Const(1);
      // The rank bit sits above the lane bits, so the index is a concat. A
      // lane past the last one reads as zero.
      final selIdx = ranks == 1
          ? resSel.getRange(0, lw)
          : [resSel[8], resSel.getRange(0, lw)].concat().named('win_sel_index');
      List<Logic> padded(List<Logic> v) => ranks == 1
          ? v
          : [
              for (var r = 0; r < ranks; r++)
                for (var l = 0; l < 1 << lw; l++)
                  l < lanes ? v[r * lanes + l] : Const(0, width: v[0].width),
            ];
      Logic pickSel(List<Logic> v, String n) {
        final d = ddr3Pick(padded(v), selIdx);
        if (!staged) return d;
        final q = Logic(name: n, width: v[0].width);
        selQ.add((q, d));
        return q;
      }

      final selCode = pickSel(rCode, 'win_sel_code_q');
      final selDesk = pickSel([
        for (var i = 0; i < nrl; i++) dPass.sublist(8 * i, 8 * i + 8).rconcat(),
      ], 'win_sel_desk_q');
      deskRdIdx <=
          [
            resSel.getRange(12, 15),
            resSel.getRange(0, lw),
            if (ranks > 1) resSel.getRange(8, 8 + rw),
          ].rconcat();
      // A lane past the last one reads 0, as the mask does.
      final laneOk = lanes == 1 << lw
          ? Const(1)
          : resSel.getRange(0, lw).lt(lanes);
      final eye = deskRam.rdData;
      final deskLen = eye.getRange(tw, 2 * tw);
      final deskLo = mux<Logic>(laneOk, eye.getRange(0, tw), k0(0, tw));
      final deskHi = mux<Logic>(
        deskLen.eq(0) | ~laneOk,
        k0(0, tw),
        eye.getRange(0, tw) + deskLen - k0(1, tw),
      );
      final selBoth = pickSel(rBoth, 'win_sel_both_q');
      final selDone = pickSel(rDone, 'win_sel_done_q');
      final selLat = pickSel(rLat, 'win_sel_lat_q');
      final selTaps = [
        pickSel(rWl, 'win_sel_wl_q'),
        pickSel(rGate, 'win_sel_gate_q'),
        pickSel(rRd, 'win_sel_rd_q'),
        pickSel(rWr, 'win_sel_wr_q'),
      ];
      // Busy holds through `eng_done`, the cycle before the last error loads.
      final status = [
        engBusy | winPendQ | pdone,
        relQ,
        calDone,
        calFailed,
        rejQ,
        phyIgnSeen,
        if (stress) ...[sp, Const(0)] else Const(0, width: 2),
        lastErr.zeroExtend(4),
        calState.zeroExtend(4),
        attempts,
        failCode.zeroExtend(4),
        failLane.zeroExtend(3),
        failRank.zeroExtend(1),
        start,
        initFailedIn,
        phyTimeoutIn,
        phyRdyIn,
      ].rconcat();
      Logic word32(Logic v) =>
          v.width >= 32 ? v.getRange(0, 32) : v.zeroExtend(32);
      final rdata = [
        winCmdQ,
        status,
        word32(laneResp),
        word32(pass),
        dw > 32 ? word32(pass.getRange(32)) : Const(0, width: 32),
        resSel.zeroExtend(32),
        [
          selCode.zeroExtend(4),
          selCode.eq(0) & selDone,
          selDone,
          selLat,
          selBoth,
        ].rconcat().zeroExtend(32),
        [for (final v in selTaps) v.zeroExtend(8)].rconcat(),
        refresh.debt.zeroExtend(32),
        [
          selDesk,
          deskLo.zeroExtend(8),
          deskHi.zeroExtend(8),
          if (beatSearch) eye[2 * tw] & laneOk,
        ].rconcat().zeroExtend(32),
      ];
      final rsel = harborBitMux(
        known,
        ddr3Pick(rdata, word),
        Const(0, width: 32),
      ).named('win_read');
      Sequential(clk, [
        If(
          reset,
          then: [
            ackQ < 0,
            errQ < 0,
            rdQ < 0,
            rdPend < 0,
            for (final (q, _) in selQ) q < 0,
            rejQ < 0,
            lastErr < 0,
            resSel < 0,
            winPendQ < 0,
            winCmdQ < 0,
            startQ < 0,
            relWin < 0,
          ],
          orElse: [
            ackQ < reply,
            errQ < reply & ~known,
            rdPend < (staged ? take & ~win.we : Const(0)),
            for (final (q, d) in selQ) q < d,
            rdQ < rsel,
            startQ < 0,
            relWin < 0,
            If(accept & ~hwOn, then: [winPendQ < 0]),
            If(pdone & ~hwOn & ~primEndQ, then: [lastErr < eErr]),
            If(
              wr & full & at(Ddr3TrainReg.resultSel),
              then: [resSel < win.wdata.getRange(0, 15)],
            ),
            If(
              cmdW,
              then: [
                If(
                  full & canCmd & rankOk & patOk & (isPrim | isRun | isRel),
                  then: [
                    winCmdQ < win.wdata,
                    rejQ < 0,
                    If(isPrim, then: [winPendQ < 1]),
                    If(isRun, then: [startQ < 1]),
                    If(isRel, then: [relWin < 1]),
                  ],
                  orElse: [rejQ < 1],
                ),
              ],
            ),
          ],
        ),
      ]);
      winPend <= winPendQ;
      winCmd <= winCmdQ;
      hwStart <= startQ;
      winRelease <= relWin;
      win.rdata <= rdQ;
      win.ack <= ackQ;
      win.err <= errQ;
    }

    addOutput('cs_n', width: ranks) <= csQ;
    addOutput('ras_n') <= rasQ;
    addOutput('cas_n') <= casQ;
    addOutput('we_n') <= weQ;
    addOutput('bank', width: bw) <= bankQ;
    addOutput('address', width: aw) <= addrQ;
    addOutput('odt', width: ranks) <= odtQ;
    addOutput('wrdata_en', width: ratio) <= enPh.rconcat();
    addOutput('wrdata', width: 2 * dw * ratio) <= dataPh.rconcat();
    addOutput('wrdata_mask', width: 2 * lanes * ratio) <= maskPh.rconcat();
    addOutput('rddata_en', width: ratio) <= renPh.rconcat();
    addOutput('rddata_cs', width: rw * ratio) <= rcsPh.rconcat();
    addOutput('wrlvl_en') <= wlEnQ;
    addOutput('wrlvl_strobe') <= strobeQ;
    addOutput('rdlvl_gate_en') <= gateEnQ;
    addOutput('dly_req') <= dlyReqQ;
    addOutput('dly_rank', width: rw) <= eRank;
    addOutput('dly_lane', width: lw) <= eLane;
    addOutput('dly_bit', width: 4) <= eBit;
    addOutput('dly_sel', width: 3) <= eSel;
    addOutput('dly_op', width: 2) <= eOp;
    addOutput('dly_value', width: dlw) <= eVal;
    addOutput('phyupd_ack') <= updAckQ;
    addOutput('released') <= relQ;
    // A kept copy of `released_q` for the write enable select of the
    // controller, so that path does not share the fanout of the bus select.
    // `released_q` only sets in relRef, and only reset clears it.
    addOutput('released_wr') <=
        Ddr3KeepFlop(
          clk,
          reset,
          relQ | (eSt.eq(es(_E.relRef)) & zero & ~owed),
          name: 'released_wr_q',
        ).q;
    addOutput('cal_done') <= calDone;
    addOutput('cal_failed') <= calFailed;
    addOutput('cal_state', width: sw) <= calState;
    addOutput('cal_attempts', width: 4) <= attempts;
    addOutput('cal_phyupd_ignored') <= phyIgnSeen;
    addOutput('cal_fail_code', width: fw) <= failCode;
    addOutput('cal_fail_lane', width: lw) <= failLane;
    addOutput('cal_fail_rank', width: rw) <= failRank;
    addOutput('cal_lane_code', width: nrl * fw) <= rCode.rconcat();
    addOutput('cal_lane_done', width: nrl) <= rDone.rconcat();
    addOutput('cal_lane_pass', width: nrl) <=
        [for (var i = 0; i < nrl; i++) rCode[i].eq(0) & rDone[i]].rconcat();
    addOutput('cal_lane_wlat', width: nrl * 2) <= rLat.rconcat();
    addOutput('cal_lane_deskew_pass', width: nrl * 8) <= dPass.rconcat();
    if (train.deskewDump) {
      addOutput('cal_desk_eye', width: deskEye.length * 2 * tw) <=
          [
            for (final (lo, len) in deskEye) ...[
              lo,
              mux<Logic>(len.eq(0), k0(0, tw), lo + len - k0(1, tw)),
            ],
          ].rconcat();
    }
    if (deskBeatQ.isNotEmpty) {
      addOutput('cal_desk_beat', width: nrl * 8) <= deskBeatQ.rconcat();
    }
    if (stress) addOutput('cal_stress_pass') <= sp;
    addOutput('cal_lane_wphase_both', width: nrl) <= rBoth.rconcat();
    addOutput('cal_wlane_lo', width: nrl * 3 * wlw) <= wlLo.rconcat();
    addOutput('cal_wlane_len', width: nrl * 3 * wlw) <= wlLen.rconcat();
    addOutput('cal_wlane_bits', width: nrl * 8) <= wlBits.rconcat();
    addOutput('cal_rd_valid_count', width: 16) <= rdValidCnt;
    addOutput('cal_wlane_rd_count', width: 16) <= wlRdCnt;
    addOutput('cal_wlane_word', width: lanes * 32) <=
        [for (final b in capB) b.rconcat()].rconcat();
    addOutput('cal_lane_taps', width: nrl * tapsBits) <=
        [
          for (var i = 0; i < nrl; i++)
            [rWl[i], rGate[i], rRd[i], rWr[i]].rconcat(),
        ].rconcat();
    addOutput('refresh_debt', width: debtW) <= refresh.debt;
  }
}

enum _E {
  idle,
  ref,
  relRef,
  upd,
  dly,
  drain,
  mrsWait,
  data,
  mprOff,
  offWait,
  qoffWait,
  wlMod,
  wlDqs,
  wlWait,
  wlResp,
  wlOff,
  qoffBack,
  actWait,
  casWait,
  cas2,
  cas3,
  preWait,
  finish,
  issue,
}

enum _H {
  idle,
  base,
  pre,
  clear,
  load,
  test,
  test2,
  upd,
  evalA,
  evalB,
  decide,
  lat,
  fin,
  calc,
}
