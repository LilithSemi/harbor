/// DDR3 read and write training on the DFI seam.
library;

import 'package:rohd/rohd.dart';

import '../../bus/port/reg_fifo.dart';
import '../../bus/port/register_waist.dart';
import 'ddr3_bank_machine.dart';
import 'ddr3_dfi.dart';
import 'ddr3_jedec.dart';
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

  /// Write DQ delay above the leveled DQS delay before write centering, in
  /// taps. A quarter tCK puts DQ near the middle of the DQS window.
  final int quarterTaps;

  /// Builds the register window.
  final bool runtimeTrainable;

  /// Hardware training waits for a window command. Needs
  /// [runtimeTrainable].
  final bool firmwareStart;

  /// Most cycles from `dfi_dly_req` to `dfi_dly_ack`.
  final int dlyTimeout;

  /// Most cycles from a RD to its last data, or from a leveling strobe to
  /// `dfi_wrlvl_resp_valid`. It must cover RL plus tphyRdlat.
  final int respTimeout;

  const Ddr3TrainConfig({
    this.taps = 32,
    this.minEye = 3,
    this.maxAttempts = 2,
    this.quarterTaps = 8,
    this.runtimeTrainable = false,
    this.firmwareStart = false,
    this.dlyTimeout = 64,
    this.respTimeout = 64,
  });

  String get tag =>
      't${taps}_e${minEye}_a${maxAttempts}_q${quarterTaps}'
      '_w${runtimeTrainable ? 1 : 0}_f${firmwareStart ? 1 : 0}'
      '_d${dlyTimeout}_r$respTimeout';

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
    if (quarterTaps < 0 || quarterTaps >= 1 << dfi.delayWidth) {
      throw ArgumentError.value(quarterTaps, 'quarterTaps');
    }
    if (firmwareStart && !runtimeTrainable) {
      throw ArgumentError('firmwareStart needs runtimeTrainable');
    }
    if (runtimeTrainable && dfi.delayWidth > 8) {
      throw ArgumentError.value(dfi.delayWidth, 'delayWidth', 'above 8');
    }
    if (dfi.writeLeveling && !dfi.hasOdelay) {
      throw ArgumentError('write leveling needs a write delay');
    }
    if (dlyTimeout < 1 || respTimeout < 8) {
      throw ArgumentError('timeouts too short');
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
  /// `dfi_rdlvl_gate_en` is high for the read.
  mprRead,

  /// ACT, one BL8 write of the training pattern to bank 0, row 0, column 0,
  /// PRE.
  patWrite,

  /// ACT, one BL8 read of bank 0, row 0, column 0, PRE. The result compares
  /// the data with the training pattern.
  patRead,

  /// MR1 write leveling on, one DQS strobe, MR1 write leveling off.
  wrlvl,

  /// Starts the hardware training sequence.
  runHw,

  /// Pays the refresh debt and gives the bus to the scheduler.
  release,
}

/// Values on `cal_state`.
enum Ddr3CalState {
  idle,
  wrlvl,
  wrInit,
  gate,
  patInit,
  deskew,
  center,
  wcenter,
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

  /// The lane or bit write passed on fewer than `minEye` taps in a row.
  writeNoEye,

  /// No `dfi_dly_ack` in time.
  dlyTimeout,

  /// No read data in time.
  readTimeout,

  /// No `dfi_wrlvl_resp_valid` in time.
  wrlvlTimeout,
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
}

/// Training engine. It owns the DFI from `start` (init done) until it
/// releases the bus, and refreshes every rank that `geo_ranks` enables while
/// it runs.
///
/// One primitive engine runs the [Ddr3TrainCmd] primitives. The hardware
/// sequence and the register window share it through a mux. Between two
/// primitives the engine sends the REF that are due, to all ranks that owe
/// one, so debt stays at 1 or less. It answers `dfi_phyupd_req` between
/// primitives too. Every wait has a cycle limit and a fail code.
///
/// Hardware sequence, for each rank below `geo_ranks`:
/// 1. `wrlvl` (fly-by PHY): sweep the DQS write delay of each lane and find
///    the first 0 to 1 step of the CK sample, seen on two taps.
/// 2. `wrInit` (PHY with a write delay): DQ write delay to DQS plus
///    [Ddr3TrainConfig.quarterTaps].
/// 3. `gate` (PHY with a gate delay): sweep the gate delay with MPR reads,
///    pass is `dfi_rdlvl_resp`, take the middle of the longest pass run.
/// 4. `patInit`: write the pattern once.
/// 5. `deskew` (PHY with per bit read delays): sweep each DQ read delay with
///    pattern reads, then line up the first passing taps of each lane.
/// 6. `center`: sweep the DQS read delay of each lane with pattern reads,
///    take the middle of the longest run where all bits pass.
/// 7. `wcenter` (PHY with a write delay): sweep the DQ write delay above DQS
///    with a pattern write and read per tap, take the middle.
///
/// The pattern goes to bank 0, row 0, column 0 of each rank, so training
/// changes that one burst.
///
/// A step fails a lane when its run is shorter than
/// [Ddr3TrainConfig.minEye]. A failed run starts again from rank 0, up to
/// [Ddr3TrainConfig.maxAttempts] runs, then `cal_failed` sets. Done or
/// failed, the engine releases the bus.
///
/// Register window, 32-bit words at byte offset 4 x [Ddr3TrainReg] index:
/// - `cmd` (0x00): write [3:0] [Ddr3TrainCmd], [4] gate enable, [7:5] sel,
///   [9:8] op, [13:10] bit, [19:14] lane, [20] rank, [31:24] value. It sets
///   `reject` when a command waits, the hardware sequence runs, or the bus
///   is released. A read gives the last command.
/// - `status` (0x04): [0] busy, [1] released, [2] `cal_done`, [3]
///   `cal_failed`, [4] reject, [11:8] [Ddr3CalFail] of the last window
///   command, [15:12] `cal_state`, [19:16] `cal_attempts`, [23:20]
///   `cal_fail_code`, [26:24] `cal_fail_lane`, [27] `cal_fail_rank`.
/// - `resp` (0x08): lane response of the last primitive, the gate response
///   over the whole read or the leveling sample.
/// - `pass0` and `pass1` (0x0C, 0x10): pass per DQ bit of the last read,
///   bits 31:0 and 63:32.
/// - `resultSel` (0x14): [2:0] lane, [8] rank for `result` and `taps`.
/// - `result` (0x18): [3:0] fail code, [4] pass.
/// - `taps` (0x1C): [7:0] write DQS, [15:8] gate, [23:16] read DQS,
///   [31:24] write DQ delay.
/// - `debt` (0x20): refresh debt, 4 bits per rank.
///
/// Other addresses answer with ERR.
class Ddr3Train extends Module {
  final Ddr3DfiConfig dfi;
  final Ddr3TrainConfig train;

  Logic get csN => output('cs_n');
  Logic get rasN => output('ras_n');
  Logic get casN => output('cas_n');
  Logic get weN => output('we_n');
  Logic get bank => output('bank');
  Logic get address => output('address');
  Logic get odt => output('odt');
  Logic get released => output('released');

  static int get stateWidth => _bits(Ddr3CalState.values.length);
  static int get failWidth => _bits(Ddr3CalFail.values.length);
  static int get cmdWidth => 4;

  /// Bits of one lane result on `lane_taps`: write DQS, gate, read DQS and
  /// write DQ delays, low first.
  int get tapsBits => 4 * dfi.delayWidth;

  /// Steps in order for this PHY.
  List<Ddr3CalState> get steps => [
    if (dfi.writeLeveling) Ddr3CalState.wrlvl,
    if (dfi.hasOdelay) Ddr3CalState.wrInit,
    if (dfi.gateTaps > 0) Ddr3CalState.gate,
    Ddr3CalState.patInit,
    if (dfi.perBitRead) Ddr3CalState.deskew,
    Ddr3CalState.center,
    if (dfi.hasOdelay) Ddr3CalState.wcenter,
  ];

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
    HarborRegisterWaist? window,
    required this.dfi,
    this.train = const Ddr3TrainConfig(),
    Ddr3Drive drive = Ddr3Drive.rzq6,
    Ddr3Rtt rttNom = Ddr3Rtt.off,
    bool odtWrite = false,
    super.name = 'ddr3_train',
  }) : super(
         definitionName:
             'Ddr3Train_${dfi.tag}_${train.tag}_d${drive.bits}'
             '_n${rttNom.bits}_o${odtWrite ? 1 : 0}',
       ) {
    dfi.validate();
    train.validate(dfi);
    if (train.runtimeTrainable != (window != null)) {
      throw ArgumentError('runtimeTrainable and window go together');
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
    rddata = addInput('rddata', rddata, width: 2 * c.dataWidth * c.ratio);
    rddataValid = addInput('rddata_valid', rddataValid, width: c.ratio);
    wrlvlResp = addInput('wrlvl_resp', wrlvlResp, width: c.lanes);
    wrlvlRespValid = addInput('wrlvl_resp_valid', wrlvlRespValid);
    rdlvlResp = addInput('rdlvl_resp', rdlvlResp, width: c.lanes);
    dlyAck = addInput('dly_ack', dlyAck);
    phyupdReq = addInput('phyupd_req', phyupdReq);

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

    // Whole controller cycles for a tCK count, at least 1, less 1.
    Logic wait(Logic ck) {
      final w = ck.zeroExtend(cw);
      final cycles = (w + k0(ratio - 1, cw)) >>> shift;
      return mux<Logic>(cycles.eq(0), k0(0, cw), cycles - k0(1, cw));
    }

    final waitMod = wait(tMod).named('wait_mod');
    final waitRcd = wait(tRcd).named('wait_rcd');
    final waitRp = wait(tRp).named('wait_rp');
    final waitRas = wait(tRas).named('wait_ras');
    final waitRfc = wait(tRfc).named('wait_rfc');
    final waitWlmrd = wait(tWlmrd).named('wait_wlmrd');
    final wrRecover = cwl.zeroExtend(cw) + tWr.zeroExtend(cw) + k0(4, cw);
    final waitWrPre = wait(
      ddr3Max(wrRecover, tRas.zeroExtend(cw)),
    ).named('wait_wr_pre');

    // Ranks that training may touch.
    final rankEn = ranks == 1
        ? Const(1)
        : [Const(1), geoRanks.gt(1)].rconcat().named('rank_en');

    // Primitive engine.
    final eSt = Logic(name: 'eng_state', width: 5);
    Const es(_E s) => k0(s.index, 5);
    Logic isE(_E s) => eSt.eq(es(s));
    final cnt = Logic(name: 'eng_count', width: cw);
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
      winCmd.getRange(24, 24 + dlw),
    ).named('cmd_value');

    final idleNow = isE(_E.idle) & active;
    final accept = (idleNow & ~owed & ~phyupdReq & inValid).named('accept');

    Logic cmdIs(Logic code, Ddr3TrainCmd x) => code.eq(k0(x.index, cmdWidth));
    final mr1 = encodeMr1(drive: drive, rttNom: rttNom);
    final mr1Wl = mr1 | 1 << 7;
    final mprOn = encodeMr3(mprEnable: true);
    final mprOff = encodeMr3();
    final odtWl = rttNom != Ddr3Rtt.off;

    Logic rankCs(Logic r) =>
        ranks == 1 ? Const(0) : mux<Logic>(r, k0(1, 2), k0(2, 2));
    Logic rankBit(Logic r) => ranks == 1 ? Const(1) : rankCs(r) ^ k0(3, 2);
    final allCs = k0((1 << ranks) - 1, ranks);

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
    // BL8 on the fly (A12 high), column 0, no auto precharge.
    List<Conditional> casCmd(Logic r, {required bool write}) => [
      csQ < rankCs(r),
      rasQ < 1,
      casQ < 0,
      weQ < (write ? 0 : 1),
      bankQ < 0,
      addrQ < k0(1 << 12, aw),
    ];

    // Write data and read enables from a slot count: y is 4 past the slots
    // from the command slot to the first data slot. A phase p is in the
    // burst when p < y <= p + 4.
    const yw = 6;
    final wrY = Logic(name: 'wr_y', width: yw);
    final rdY = Logic(name: 'rd_y', width: yw);
    final wrYInit = (cwl.zeroExtend(yw) + k0(c.tphyWrlat + 4, yw)).named(
      'wr_y_init',
    );
    final rdYInit = (cl.zeroExtend(yw) + k0(4, yw)).named('rd_y_init');
    Logic yNext(Logic y) =>
        mux<Logic>(y.gt(ratio), y - k0(ratio, yw), k0(0, yw));

    final patPairs = [
      for (var k = 0; k < 4; k++)
        Const(
          patternWord(2 * k, dw) | patternWord(2 * k + 1, dw) << dw,
          width: 2 * dw,
        ),
    ];
    final ones = (BigInt.one << dw) - BigInt.one;
    final mprPair = Const(ones << dw, width: 2 * dw);
    final enPh = <Logic>[];
    final dataPh = <Logic>[];
    final renPh = <Logic>[];
    final rcsPh = <Logic>[];
    for (var p = 0; p < ratio; p++) {
      final wIn = (wrY.gt(p) & wrY.lte(p + 4)).named('wr_in$p');
      final wk = (k0(p + 4, yw) - wrY).getRange(0, 2);
      enPh.add(wIn);
      dataPh.add(
        harborBitMux(wIn, ddr3Pick(patPairs, wk), Const(0, width: 2 * dw)),
      );
      final rIn = (rdY.gt(p) & rdY.lte(p + 4)).named('rd_in$p');
      renPh.add(rIn);
      rcsPh.add(mux<Logic>(rIn, eRank, k0(0, rw)));
    }

    // Read data: pairs in order, compared with the pattern or MPR data.
    final rdOn = Logic(name: 'rd_collect');
    final rdPos = Logic(name: 'rd_pos', width: 3);
    final mism = Logic(name: 'rd_mismatch', width: dw);
    final gAnd = Logic(name: 'rd_gate_and', width: lanes);
    final mprMode = cmdIs(eCmd, Ddr3TrainCmd.mprRead).named('mpr_mode');
    var pos = rdPos;
    var mm = mism;
    var ga = gAnd;
    for (var p = 0; p < ratio; p++) {
      final vp = (rdOn & rddataValid[p] & pos.lt(4)).named('rd_take$p');
      final xp = rddata.getRange(p * 2 * dw, (p + 1) * 2 * dw);
      final want = harborBitMux(
        mprMode,
        mprPair,
        ddr3Pick(patPairs, pos.getRange(0, 2)),
      );
      final x = xp ^ want;
      mm = harborBitMux(vp, mm | x.getRange(0, dw) | x.getRange(dw), mm);
      ga = mux<Logic>(vp, ga & rdlvlResp, ga);
      pos = mux<Logic>(vp, pos + 1, pos);
    }
    final rdPosN = pos.named('rd_pos_next');
    final mismN = mm.named('rd_mismatch_next');
    final gAndN = ga.named('rd_gate_and_next');
    final rdAll = (rdOn & rdPosN.eq(4)).named('rd_all');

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
      cnt < k0(train.respTimeout - 1, cw),
    ];

    Sequential(clk, [
      If(
        reset,
        then: [
          eSt < es(_E.idle),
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
          refDone < 0,
          wrY < 0,
          rdY < 0,
          rdOn < 0,
          rdPos < 0,
          mism < 0,
          gAnd < 0,
        ],
        orElse: [
          ...nop(),
          pdone < 0,
          refDone < 0,
          strobeQ < 0,
          wrY < yNext(wrY),
          rdY < yNext(rdY),
          rdPos < rdPosN,
          mism < mismN,
          gAnd < gAndN,
          Case(eSt, [
            CaseItem(es(_E.idle), [
              If.block([
                Iff(active & owed, [
                  csQ < ~want,
                  rasQ < 0,
                  casQ < 0,
                  weQ < 1,
                  refDone < want,
                  cnt < waitRfc,
                  eSt < es(_E.ref),
                ]),
                ElseIf(active & phyupdReq, [
                  updAckQ < 1,
                  cnt < 0,
                  eSt < es(_E.upd),
                ]),
                ElseIf(active & relReq, [relQ < 1]),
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
                  If.block([
                    Iff(cmdIs(inCmd, Ddr3TrainCmd.dly), [
                      dlyReqQ < 1,
                      cnt < k0(train.dlyTimeout - 1, cw),
                      eSt < es(_E.dly),
                    ]),
                    ElseIf(cmdIs(inCmd, Ddr3TrainCmd.mprRead), [
                      ...mrs(inRank, 3, mprOn),
                      gateEnQ < inGate,
                      cnt < waitMod,
                      eSt < es(_E.mrsWait),
                    ]),
                    ElseIf(
                      cmdIs(inCmd, Ddr3TrainCmd.patWrite) |
                          cmdIs(inCmd, Ddr3TrainCmd.patRead),
                      [
                        ...rowCmd(inRank, act: true),
                        cnt < waitRcd,
                        eSt < es(_E.actWait),
                      ],
                    ),
                    ElseIf(cmdIs(inCmd, Ddr3TrainCmd.wrlvl), [
                      ...mrs(inRank, 1, mr1Wl),
                      wlEnQ < 1,
                      if (odtWl) odtQ < rankBit(inRank),
                      cnt < waitWlmrd,
                      eSt < es(_E.wlWait),
                    ]),
                    Else([eSt < es(_E.finish)]),
                  ]),
                ]),
              ]),
            ]),
            CaseItem(es(_E.ref), [
              after([eSt < es(_E.idle)]),
            ]),
            CaseItem(es(_E.upd), [
              If(
                ~phyupdReq | cnt.gte(c.tUpdMax - 1),
                then: [updAckQ < 0, eSt < es(_E.idle)],
                orElse: [cnt < cnt + 1],
              ),
            ]),
            CaseItem(es(_E.dly), [
              If.block([
                Iff(dlyAck, [dlyReqQ < 0, eSt < es(_E.finish)]),
                ElseIf(zero, [
                  dlyReqQ < 0,
                  eErr < k0(Ddr3CalFail.dlyTimeout.index, fw),
                  eSt < es(_E.finish),
                ]),
                Else([dec()]),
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
                Iff(rdAll | zero, [
                  rdOn < 0,
                  pass < ~mismN,
                  laneResp < gAndN,
                  If(
                    ~rdAll,
                    then: [eErr < k0(Ddr3CalFail.readTimeout.index, fw)],
                  ),
                  If(
                    mprMode,
                    then: [eSt < es(_E.mprOff)],
                    orElse: [cnt < waitRas, eSt < es(_E.casWait)],
                  ),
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
              after([eSt < es(_E.finish)]),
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
                Iff(wrlvlRespValid | zero, [
                  laneResp < wrlvlResp,
                  If(
                    ~wrlvlRespValid,
                    then: [
                      eErr < k0(Ddr3CalFail.wrlvlTimeout.index, fw),
                      laneResp < 0,
                    ],
                  ),
                  ...mrs(eRank, 1, mr1),
                  wlEnQ < 0,
                  odtQ < 0,
                  cnt < waitMod,
                  eSt < es(_E.offWait),
                ]),
                Else([dec()]),
              ]),
            ]),
            CaseItem(es(_E.actWait), [
              after([
                If(
                  cmdIs(eCmd, Ddr3TrainCmd.patWrite),
                  then: [
                    ...casCmd(eRank, write: true),
                    wrY < wrYInit,
                    if (odtWrite) odtQ < rankBit(eRank),
                    cnt < waitWrPre,
                    eSt < es(_E.casWait),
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
            CaseItem(es(_E.preWait), [
              after([eSt < es(_E.finish)]),
            ]),
            CaseItem(es(_E.finish), [pdone < 1, eSt < es(_E.idle)]),
          ]),
        ],
      ),
    ]);

    // Hardware sequence.
    final maxBpl = c.hasOdelay && c.perBitWrite
        ? 9
        : c.perBitRead
        ? 8
        : 1;
    final nt = lanes * maxBpl;
    final nMax = train.taps > c.gateTaps ? train.taps : c.gateTaps;
    final kw = nMax.bitLength;
    final tw = kw;
    final sw = stateWidth;
    Const ss(Ddr3CalState s) => k0(s.index, sw);
    final step = Logic(name: 'hw_step', width: sw);
    final sub = Logic(name: 'hw_sub', width: 3);
    Const hs(_H h) => k0(h.index, 3);
    Logic isH(_H h) => sub.eq(hs(h));
    Logic isS(Ddr3CalState s) => step.eq(ss(s));
    final rank = Logic(name: 'hw_rank_q', width: rw);
    final k = Logic(name: 'hw_tap', width: kw);
    final li = Logic(name: 'hw_lane_q', width: lw);
    final bi = Logic(name: 'hw_bit_q', width: 4);
    final hwWait = Logic(name: 'hw_wait');
    final attempts = Logic(name: 'cal_attempts_q', width: 4);
    final calDone = Logic(name: 'cal_done_q');
    final calFailed = Logic(name: 'cal_failed_q');
    final failCode = Logic(name: 'cal_fail_code_q', width: fw);
    final failLane = Logic(name: 'cal_fail_lane_q', width: lw);
    final failRank = Logic(name: 'cal_fail_rank_q', width: rw);
    final hwStart = Logic(name: 'hw_start');
    final winRelease = Logic(name: 'win_release');

    final lo = [for (var i = 0; i < nt; i++) Logic(name: 'w_lo$i', width: tw)];
    final len = [
      for (var i = 0; i < nt; i++) Logic(name: 'w_len$i', width: tw),
    ];
    final curLo = [
      for (var i = 0; i < nt; i++) Logic(name: 'w_cur_lo$i', width: tw),
    ];
    final curLen = [
      for (var i = 0; i < nt; i++) Logic(name: 'w_cur_len$i', width: tw),
    ];
    final seen0 = [for (var l = 0; l < lanes; l++) Logic(name: 'wl_seen0_$l')];
    final onesQ = [for (var l = 0; l < lanes; l++) Logic(name: 'wl_ones_$l')];
    final cand = [
      for (var l = 0; l < lanes; l++) Logic(name: 'wl_cand_$l', width: tw),
    ];
    final found = [for (var l = 0; l < lanes; l++) Logic(name: 'wl_found_$l')];

    // Per rank and lane results.
    final nrl = ranks * lanes;
    final rCode = [
      for (var i = 0; i < nrl; i++) Logic(name: 'res_code$i', width: fw),
    ];
    final rWl = [
      for (var i = 0; i < nrl; i++) Logic(name: 'res_wl$i', width: dlw),
    ];
    final rGate = [
      for (var i = 0; i < nrl; i++) Logic(name: 'res_gate$i', width: dlw),
    ];
    final rRd = [
      for (var i = 0; i < nrl; i++) Logic(name: 'res_rd$i', width: dlw),
    ];
    final rWr = [
      for (var i = 0; i < nrl; i++) Logic(name: 'res_wr$i', width: dlw),
    ];
    Logic rankIs(int r) => ranks == 1 ? Const(1) : rank.eq(k0(r, rw));
    Logic forRank(List<Logic> v, int l) =>
        ranks == 1 ? v[l] : mux<Logic>(rank[0], v[lanes + l], v[l]);
    final dqs = [
      for (var l = 0; l < lanes; l++)
        (c.writeLeveling ? forRank(rWl, l) : k0(0, dlw)).named('dqs_tap$l'),
    ];

    Logic sat(Logic v) {
      final top = k0((1 << dlw) - 1, dlw + 2);
      final x = v.zeroExtend(dlw + 2);
      return mux<Logic>(x.gt(top), top, x).getRange(0, dlw);
    }

    Logic center(int i) =>
        (lo[i].zeroExtend(dlw + 1) + (len[i] >>> 1).zeroExtend(dlw + 1));

    // Bits per lane of each step.
    int bplOf(Ddr3CalState s) => switch (s) {
      Ddr3CalState.deskew => 8,
      Ddr3CalState.wrInit || Ddr3CalState.wcenter => c.perBitWrite ? 9 : 1,
      _ => 1,
    };
    int stepN(Ddr3CalState s) =>
        s == Ddr3CalState.gate ? c.gateTaps : train.taps;
    Logic byStep(Logic Function(Ddr3CalState s) f, Logic dflt) {
      var r = dflt;
      for (final s in steps.reversed) {
        r = mux<Logic>(isS(s), f(s), r);
      }
      return r;
    }

    final bplM1 = byStep(
      (s) => k0(bplOf(s) - 1, 4),
      k0(0, 4),
    ).named('hw_bpl_m1');
    final nM1 = byStep((s) => k0(stepN(s) - 1, kw), k0(0, kw)).named('hw_n_m1');
    final lastTarget = (li.eq(k0(lanes - 1, lw)) & bi.eq(bplM1)).named(
      'hw_last_target',
    );
    final idx = (li.zeroExtend(8) * k0(maxBpl, 8) + bi.zeroExtend(8)).named(
      'hw_index',
    );

    // Lowest first passing tap per lane, for deskew.
    final minLo = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      var m = lo[l * maxBpl];
      for (var b = 1; b < (maxBpl < 8 ? maxBpl : 8); b++) {
        m = mux<Logic>(lo[l * maxBpl + b].lt(m), lo[l * maxBpl + b], m);
      }
      minLo.add(m.named('min_lo$l'));
    }

    final pickLo = ddr3Pick(lo, idx).named('pick_lo');
    final pickLen = ddr3Pick(len, idx).named('pick_len');
    final pickCand = ddr3Pick(cand, li).named('pick_cand');
    final pickDqs = ddr3Pick(dqs, li).named('pick_dqs');
    final pickMin = ddr3Pick(minLo, li).named('pick_min_lo');
    final pickCenter =
        (pickLo.zeroExtend(dlw + 1) + (pickLen >>> 1).zeroExtend(dlw + 1))
            .named('pick_center');
    final finVal = byStep(
      (s) => switch (s) {
        Ddr3CalState.wrlvl => sat(pickCand),
        Ddr3CalState.wrInit => sat(
          pickDqs.zeroExtend(dlw + 1) + k0(train.quarterTaps, dlw + 1),
        ),
        Ddr3CalState.deskew => sat(pickLo - pickMin),
        Ddr3CalState.wcenter => sat(
          pickDqs.zeroExtend(dlw + 2) + pickCenter.zeroExtend(dlw + 2),
        ),
        _ => sat(pickCenter),
      },
      k0(0, dlw),
    ).named('hw_final');
    final sweepVal = sat(
      mux<Logic>(
            isS(Ddr3CalState.wcenter),
            pickDqs,
            k0(0, dlw),
          ).zeroExtend(dlw + 1) +
          k.zeroExtend(dlw + 1),
    ).named('hw_sweep_value');

    final selOf = byStep(
      (s) => k0(
        switch (s) {
          Ddr3CalState.wrlvl => Ddr3DlySel.writeDqs,
          Ddr3CalState.wrInit || Ddr3CalState.wcenter => Ddr3DlySel.writeDq,
          Ddr3CalState.gate => Ddr3DlySel.readGate,
          Ddr3CalState.deskew => Ddr3DlySel.readDq,
          _ => Ddr3DlySel.readDqs,
        }.index,
        3,
      ),
      k0(0, 3),
    ).named('hw_sel_step');
    final dqsBit = isS(Ddr3CalState.wrlvl) | isS(Ddr3CalState.center);
    final hwBitV = mux<Logic>(
      dqsBit,
      k0(ddr3DlyBitDqs, 4),
      mux<Logic>(bplM1.eq(0), k0(0, 4), bi),
    ).named('hw_bit_step');
    final testCmd = byStep(
      (s) => k0(
        switch (s) {
          Ddr3CalState.wrlvl => Ddr3TrainCmd.wrlvl,
          Ddr3CalState.gate => Ddr3TrainCmd.mprRead,
          Ddr3CalState.patInit || Ddr3CalState.wcenter => Ddr3TrainCmd.patWrite,
          _ => Ddr3TrainCmd.patRead,
        }.index,
        cmdWidth,
      ),
      k0(0, cmdWidth),
    ).named('hw_test_cmd');

    hwValid <=
        (isH(_H.load) | isH(_H.test) | isH(_H.test2) | isH(_H.fin)) & ~hwWait;
    hwCmd <=
        mux<Logic>(
          isH(_H.test),
          testCmd,
          mux<Logic>(
            isH(_H.test2),
            k0(Ddr3TrainCmd.patRead.index, cmdWidth),
            k0(Ddr3TrainCmd.dly.index, cmdWidth),
          ),
        );
    hwRank <= rank;
    hwLane <= li;
    hwBit <= hwBitV;
    hwSel <= selOf;
    hwVal <= mux<Logic>(isH(_H.fin), finVal, sweepVal);
    hwGate <= isS(Ddr3CalState.gate);

    // Pass of each target in the last test.
    final laneAll = [
      for (var l = 0; l < lanes; l++)
        pass.getRange(8 * l, 8 * l + 8).and().named('lane_all$l'),
    ];
    final tPass = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      for (var b = 0; b < maxBpl; b++) {
        final bitPass = b < 8 ? pass[8 * l + b] : laneAll[l];
        tPass.add(
          byStep(
            (s) => switch (s) {
              Ddr3CalState.gate => laneResp[l],
              Ddr3CalState.deskew => bitPass,
              Ddr3CalState.wcenter => c.perBitWrite ? bitPass : laneAll[l],
              _ => laneAll[l],
            },
            Const(0),
          ).named('t_pass${l}_$b'),
        );
      }
    }

    // Lanes that fail the step at eval.
    final short = k0(train.minEye, tw);
    final laneFail = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      Logic winFail(int bpl) => [
        for (var b = 0; b < bpl; b++) len[l * maxBpl + b].lt(short),
      ].reduce((a, b) => a | b);
      laneFail.add(
        byStep(
          (s) => switch (s) {
            Ddr3CalState.wrlvl => ~found[l],
            _ => winFail(bplOf(s)),
          },
          Const(0),
        ).named('lane_fail$l'),
      );
    }
    final anyFail = laneFail.reduce((a, b) => a | b).named('any_lane_fail');
    final firstFail = ddr3AndOr(ddr3Lowest(laneFail), [
      for (var l = 0; l < lanes; l++) k0(l, lw),
    ]).named('first_fail_lane');
    final stepCode = byStep(
      (s) => k0(
        switch (s) {
          Ddr3CalState.wrlvl => Ddr3CalFail.wrlvlNoEdge,
          Ddr3CalState.gate => Ddr3CalFail.gateNoWindow,
          Ddr3CalState.deskew => Ddr3CalFail.deskewNoEye,
          Ddr3CalState.wcenter => Ddr3CalFail.writeNoEye,
          _ => Ddr3CalFail.readNoEye,
        }.index,
        fw,
      ),
      k0(0, fw),
    ).named('step_code');

    List<Conditional> clearWindows() => [
      for (var i = 0; i < nt; i++) ...[
        lo[i] < 0,
        len[i] < 0,
        curLo[i] < 0,
        curLen[i] < 0,
      ],
      for (var l = 0; l < lanes; l++) ...[
        seen0[l] < 0,
        onesQ[l] < 0,
        cand[l] < 0,
        found[l] < 0,
      ],
    ];
    List<Conditional> enter(Ddr3CalState s) => [
      step < ss(s),
      li < 0,
      bi < 0,
      k < 0,
      switch (s) {
        Ddr3CalState.wrInit => sub < hs(_H.fin),
        Ddr3CalState.patInit => sub < hs(_H.test),
        _ => sub < hs(_H.load),
      },
      if (s != Ddr3CalState.wrInit && s != Ddr3CalState.patInit)
        ...clearWindows(),
    ];
    final first = steps.first;
    List<Conditional> startRun() => [
      rank < 0,
      hwWait < 0,
      for (final x in rCode) x < 0,
      ...enter(first),
    ];
    List<Conditional> finishHw(bool ok) => [
      sub < hs(_H.idle),
      step < ss(ok ? Ddr3CalState.done : Ddr3CalState.failed),
      hwOn < 0,
      if (ok) calDone < 1 else calFailed < 1,
    ];
    List<Conditional> failRun(Logic code, Logic lane) => [
      failCode < code,
      failLane < lane,
      failRank < rank,
      If(
        attempts.lt(train.maxAttempts),
        then: [attempts < attempts + 1, ...startRun()],
        orElse: finishHw(false),
      ),
    ];
    final nextRank = ranks == 1
        ? Const(0)
        : (rank.zeroExtend(2) + k0(1, 2))
              .lt(geoRanks.zeroExtend(2))
              .named('hw_more_ranks');
    Conditional advance() => Case(step, [
      for (var i = 0; i < steps.length; i++)
        CaseItem(
          ss(steps[i]),
          i + 1 < steps.length
              ? enter(steps[i + 1])
              : [
                  If(
                    nextRank,
                    then: [rank < rank + 1, ...enter(first)],
                    orElse: finishHw(true),
                  ),
                ],
        ),
    ]);
    final engErr = eErr.or().named('eng_failed');

    List<Conditional> recordResults() => [
      for (var r = 0; r < ranks; r++)
        for (var l = 0; l < lanes; l++) ...[
          If(rankIs(r) & laneFail[l], then: [rCode[r * lanes + l] < stepCode]),
          If(
            rankIs(r),
            then: [
              If(
                isS(Ddr3CalState.wrlvl),
                then: [rWl[r * lanes + l] < sat(cand[l])],
              ),
              If(
                isS(Ddr3CalState.gate),
                then: [rGate[r * lanes + l] < sat(center(l * maxBpl))],
              ),
              If(
                isS(Ddr3CalState.center),
                then: [rRd[r * lanes + l] < sat(center(l * maxBpl))],
              ),
              If(
                isS(Ddr3CalState.wcenter),
                then: [
                  rWr[r * lanes + l] <
                      sat(
                        dqs[l].zeroExtend(dlw + 2) +
                            center(
                              l * maxBpl + (c.perBitWrite ? 8 : 0),
                            ).zeroExtend(dlw + 2),
                      ),
                ],
              ),
            ],
          ),
        ],
    ];

    Sequential(clk, [
      If(
        reset,
        then: [
          step < ss(Ddr3CalState.idle),
          sub < hs(_H.idle),
          rank < 0,
          k < 0,
          li < 0,
          bi < 0,
          hwWait < 0,
          hwOn < 0,
          attempts < 0,
          calDone < 0,
          calFailed < 0,
          failCode < 0,
          failLane < 0,
          failRank < 0,
          relReq < 0,
          ...clearWindows(),
          for (final x in [...rCode, ...rWl, ...rGate, ...rRd, ...rWr]) x < 0,
        ],
        orElse: [
          If(calDone | calFailed | winRelease, then: [relReq < 1]),
          If(winRelease, then: [calDone < 1, step < ss(Ddr3CalState.done)]),
          If(
            hwStart |
                start &
                    ~hwOn &
                    isH(_H.idle) &
                    isS(Ddr3CalState.idle) &
                    Const(train.firmwareStart ? 0 : 1),
            then: [hwOn < 1, attempts < 1, ...startRun()],
          ),
          If(hwOn & accept, then: [hwWait < 1]),
          If(
            hwOn & hwWait & pdone,
            then: [
              hwWait < 0,
              If.block([
                Iff(engErr, [
                  for (var l = 0; l < lanes; l++)
                    for (var r = 0; r < ranks; r++)
                      If(
                        rankIs(r) & li.eq(k0(l, lw)),
                        then: [rCode[r * lanes + l] < eErr],
                      ),
                  ...failRun(eErr, li),
                ]),
                ElseIf(isH(_H.load) | isH(_H.fin), [
                  If.block([
                    Iff(lastTarget, [
                      li < 0,
                      bi < 0,
                      If(
                        isH(_H.load),
                        then: [sub < hs(_H.test)],
                        orElse: [advance()],
                      ),
                    ]),
                    ElseIf(bi.eq(bplM1), [bi < 0, li < li + 1]),
                    Else([bi < bi + 1]),
                  ]),
                ]),
                ElseIf(isH(_H.test), [
                  If.block([
                    Iff(isS(Ddr3CalState.patInit), [advance()]),
                    ElseIf(isS(Ddr3CalState.wcenter), [sub < hs(_H.test2)]),
                    Else([sub < hs(_H.upd)]),
                  ]),
                ]),
                ElseIf(isH(_H.test2), [sub < hs(_H.upd)]),
              ]),
            ],
          ),
          If(
            hwOn & isH(_H.upd),
            then: [
              for (var i = 0; i < nt; i++)
                If(
                  tPass[i],
                  then: [
                    curLen[i] < curLen[i] + 1,
                    If(curLen[i].eq(0), then: [curLo[i] < k]),
                    If(
                      (curLen[i] + 1).gt(len[i]),
                      then: [
                        len[i] < curLen[i] + 1,
                        lo[i] < mux<Logic>(curLen[i].eq(0), k, curLo[i]),
                      ],
                    ),
                  ],
                  orElse: [curLen[i] < 0],
                ),
              for (var l = 0; l < lanes; l++)
                If(
                  isS(Ddr3CalState.wrlvl) & ~found[l],
                  then: [
                    If(
                      ~laneResp[l],
                      then: [seen0[l] < 1, onesQ[l] < 0],
                      orElse: [
                        If(
                          seen0[l] & ~onesQ[l],
                          then: [onesQ[l] < 1, cand[l] < k],
                        ),
                        If(seen0[l] & onesQ[l], then: [found[l] < 1]),
                      ],
                    ),
                  ],
                ),
              If(
                k.eq(nM1),
                then: [sub < hs(_H.eval)],
                orElse: [k < k + 1, sub < hs(_H.load)],
              ),
            ],
          ),
          If(
            hwOn & isH(_H.eval),
            then: [
              ...recordResults(),
              If(
                anyFail,
                then: failRun(stepCode, firstFail),
                orElse: [li < 0, bi < 0, sub < hs(_H.fin)],
              ),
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
    } else {
      final ackQ = Logic(name: 'win_ack_q');
      final errQ = Logic(name: 'win_err_q');
      final rdQ = Logic(name: 'win_rdata_q', width: 32);
      final rejQ = Logic(name: 'win_reject');
      final lastErr = Logic(name: 'win_last_err', width: fw);
      final resSel = Logic(name: 'win_result_sel', width: 9);
      final winPendQ = Logic(name: 'win_pending_q');
      final winCmdQ = Logic(name: 'win_cmd_q', width: 32);
      final startQ = Logic(name: 'win_start_q');
      final relWin = Logic(name: 'win_release_q');
      final word = (win.addr >>> 2).getRange(0, 4).named('win_word');
      Logic at(Ddr3TrainReg r) => word.eq(k0(r.index, 4));
      final take = (win.stb & ~ackQ).named('win_take');
      final wr = (take & win.we).named('win_write');
      final known = word.lte(k0(Ddr3TrainReg.debt.index, 4));
      final newCmd = win.wdata.getRange(0, 4);
      // A command waits in the window while the engine refreshes.
      final canCmd = (start & ~relQ & ~relReq & ~hwOn & ~winPendQ).named(
        'win_can_cmd',
      );
      final cmdW = (wr & at(Ddr3TrainReg.cmd)).named('win_cmd_write');
      final isPrim =
          newCmd.gte(Ddr3TrainCmd.dly.index) &
          newCmd.lte(Ddr3TrainCmd.wrlvl.index);
      final isRun = newCmd.eq(Ddr3TrainCmd.runHw.index);
      final isRel = newCmd.eq(Ddr3TrainCmd.release.index);
      final selIdx = ranks == 1
          ? resSel.getRange(0, lw)
          : (resSel[8].zeroExtend(4) * k0(lanes, 4) +
                    resSel.getRange(0, lw).zeroExtend(4))
                .named('win_sel_index');
      final selCode = ddr3Pick(rCode, selIdx);
      final selTaps = [
        ddr3Pick(rWl, selIdx),
        ddr3Pick(rGate, selIdx),
        ddr3Pick(rRd, selIdx),
        ddr3Pick(rWr, selIdx),
      ];
      final status = [
        engBusy | winPendQ,
        relQ,
        calDone,
        calFailed,
        rejQ,
        Const(0, width: 3),
        lastErr.zeroExtend(4),
        calState.zeroExtend(4),
        attempts,
        failCode.zeroExtend(4),
        failLane.zeroExtend(3),
        failRank.zeroExtend(1),
      ].rconcat().zeroExtend(32);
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
          selCode.eq(0) & (calDone | calFailed),
        ].rconcat().zeroExtend(32),
        [for (final v in selTaps) v.zeroExtend(8)].rconcat(),
        refresh.debt.zeroExtend(32),
      ];
      final rsel = ddr3Pick(rdata, word).named('win_read');
      Sequential(clk, [
        If(
          reset,
          then: [
            ackQ < 0,
            errQ < 0,
            rdQ < 0,
            rejQ < 0,
            lastErr < 0,
            resSel < 0,
            winPendQ < 0,
            winCmdQ < 0,
            startQ < 0,
            relWin < 0,
          ],
          orElse: [
            ackQ < take,
            errQ < take & ~known,
            rdQ < rsel,
            startQ < 0,
            relWin < 0,
            If(accept & ~hwOn, then: [winPendQ < 0]),
            If(pdone & ~hwOn, then: [lastErr < eErr]),
            If(
              wr & at(Ddr3TrainReg.resultSel),
              then: [resSel < win.wdata.getRange(0, 9)],
            ),
            If(
              cmdW,
              then: [
                If(
                  canCmd & (isPrim | isRun | isRel),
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
    addOutput('wrdata_mask', width: 2 * lanes * ratio) <=
        Const(0, width: 2 * lanes * ratio);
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
    addOutput('cal_done') <= calDone;
    addOutput('cal_failed') <= calFailed;
    addOutput('cal_state', width: sw) <= calState;
    addOutput('cal_attempts', width: 4) <= attempts;
    addOutput('cal_fail_code', width: fw) <= failCode;
    addOutput('cal_fail_lane', width: lw) <= failLane;
    addOutput('cal_fail_rank', width: rw) <= failRank;
    addOutput('cal_lane_code', width: nrl * fw) <= rCode.rconcat();
    addOutput('cal_lane_pass', width: nrl) <=
        [for (final x in rCode) x.eq(0) & (calDone | calFailed)].rconcat();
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
  upd,
  dly,
  mrsWait,
  data,
  mprOff,
  offWait,
  wlWait,
  wlResp,
  actWait,
  casWait,
  preWait,
  finish,
}

enum _H { idle, load, test, test2, upd, eval, fin }
