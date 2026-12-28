/// Board options of [HarborDdr3]: the PHY, training and termination.
library;

import 'ddr3_compact.dart';
import 'ddr3_config.dart';
import 'ddr3_front.dart';
import 'ddr3_jedec.dart';
import 'ddr3_phy_ecp5.dart';
import 'ddr3_phy_xilinx.dart';
import 'ddr3_read_check.dart';
import 'ddr3_scheduler.dart';
import 'ddr3_train.dart';

/// What a board adds to the memory part in [HarborDdrConfig]: the PHY build
/// options, the training options and the termination.
///
/// Exactly one of [xilinx] and [ecp5] is set. [HarborDdr3Board.generic] gives
/// a board for a part with no preset.
class HarborDdr3Board {
  /// Board name.
  final String name;

  /// The memory part.
  final HarborDdrConfig config;

  /// 7-series PHY options, or null for an ECP5 board.
  final Ddr3PhyXilinxConfig? xilinx;

  /// ECP5 PHY options, or null for a 7-series board.
  final Ddr3PhyEcp5Config? ecp5;

  /// Training options.
  final Ddr3TrainConfig train;

  /// Bank queue and scheduler options.
  final Ddr3SchedConfig sched;

  /// Read reorder and write slot depths of the front end.
  final Ddr3FrontConfig front;

  /// The request path. [sched] and [front] apply only to
  /// [HarborDdr3Scheduler.full].
  final HarborDdr3Scheduler scheduler;

  /// MR1 Rtt_Nom, MR2 Rtt_WR and the output drive.
  final Ddr3Rtt rttNom;
  final Ddr3RttWr rttWr;
  final Ddr3Drive drive = Ddr3Drive.rzq6;

  /// For bring-up only: a read check after calibration, see
  /// [Ddr3ReadCheck]. The bus opens when it is done.
  final Ddr3ReadCheckConfig? readCheck;

  /// ZQCS period in ms, 0 for no ZQCS, null for the default of 128 ms.
  final int? zqPeriodMs;

  const HarborDdr3Board._({
    required this.name,
    required this.config,
    this.xilinx,
    this.ecp5,
    this.train = const Ddr3TrainConfig(),
    this.sched = const Ddr3SchedConfig(),
    this.front = const Ddr3FrontConfig(),
    this.scheduler = HarborDdr3Scheduler.full,
    this.rttNom = Ddr3Rtt.off,
    this.rttWr = Ddr3RttWr.off,
    this.readCheck,
    this.zqPeriodMs,
  }) : assert((xilinx == null) != (ecp5 == null));

  /// A board with the given options. Give [xilinx] or [ecp5], not both.
  factory HarborDdr3Board.custom({
    required String name,
    required HarborDdrConfig config,
    Ddr3PhyXilinxConfig? xilinx,
    Ddr3PhyEcp5Config? ecp5,
    Ddr3TrainConfig train = const Ddr3TrainConfig(),
    Ddr3SchedConfig sched = const Ddr3SchedConfig(),
    Ddr3FrontConfig front = const Ddr3FrontConfig(),
    HarborDdr3Scheduler scheduler = HarborDdr3Scheduler.full,
    Ddr3Rtt rttNom = Ddr3Rtt.off,
    Ddr3RttWr rttWr = Ddr3RttWr.off,
  }) {
    if ((xilinx == null) == (ecp5 == null)) {
      throw ArgumentError('give a 7-series or an ECP5 PHY');
    }
    return HarborDdr3Board._(
      name: name,
      config: config,
      xilinx: xilinx,
      ecp5: ecp5,
      train: train,
      sched: sched,
      front: front,
      scheduler: scheduler,
      rttNom: rttNom,
      rttWr: rttWr,
    );
  }

  /// CK period in ps.
  int get tCkPs => (xilinx?.tCkPs ?? ecp5!.tCkPs);

  /// A board for [config] with default PHY options. [ecp5] picks the
  /// ECP5 PHY, else the 7-series HR PHY. With [tCkPs] null the CK period of
  /// [config] is used.
  factory HarborDdr3Board.generic(
    HarborDdrConfig config, {
    bool ecp5 = false,
    int? tCkPs,
    bool runtimeTrain = false,
  }) {
    final t = tCkPs ?? config.tCkPs;
    if (ecp5) {
      final p = Ddr3PhyEcp5Config(tCkPs: t, dmRemapping: config.dmRemapping);
      return HarborDdr3Board._(
        name: 'generic-ecp5',
        config: config,
        ecp5: p,
        train: _ecp5Train(p, runtimeTrain),
      );
    }
    return HarborDdr3Board._(
      name: 'generic-xilinx',
      config: config,
      xilinx: Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hr, tCkPs: t),
      train: _xilinxTrain(runtimeTrain),
    );
  }

  /// Arty S7-50: one x16 part on an HR bank, bank 34 of the xc7s50. CK is
  /// 333.33 MHz: DS189 Table 16 gives 667 Mb/s for DDR3L at speed grade -1.
  /// With [runtimeTrain] the training register window is built and the hardware
  /// sequence waits for firmware. The xc7s50 is small, so the default
  /// [scheduler] is [HarborDdr3Scheduler.compact]. With [writePhase] the PHY
  /// has a write phase, so training levels each lane write in half tCK
  /// steps in both train modes, from -1 to +1.5 tCK. That costs 594 LUT on
  /// the Arty hw build, most of it the write shift of each lane in the PHY.
  /// [forceDmLow] is for bring-up only: DM stays 0, so partial writes
  /// break ([Ddr3PhyXilinxConfig.forceDmLow]). [writeDriveSlip] and
  /// [writeDriveWiden] move or widen the DQ and DQS write drive window for
  /// bring-up ([Ddr3PhyXilinxConfig.writeDriveSlip]). [dqsBeatSlip] moves the
  /// write DQS by one tCK against DQ ([Ddr3PhyXilinxConfig.dqsBeatSlip]).
  /// [forceWritePattern] makes training write all ones
  /// ([Ddr3TrainConfig.forceWritePattern]). [alignedDqClkDiv] (default true) clocks the
  /// DQ and DM OSERDESE2s with an aligned CLKDIV
  /// ([Ddr3PhyXilinxConfig.alignedDqClkDiv]). [deskewDump] adds the read
  /// deskew status of every DQ ([Ddr3TrainConfig.deskewDump],
  /// [Ddr3PhyXilinxConfig.deskewDump]), [maskedFill] sets the DQ data of
  /// masked bytes ([Ddr3MaskedFill]), [zqPeriodMs] sets the ZQCS period, and
  /// [readCheck] runs a [Ddr3ReadCheck] before the bus opens. [odt] sets MR1
  /// Rtt_Nom,
  /// and then the controller drives the ODT pin high for each write burst
  /// and low for reads. The FPGA pins have no termination: a write has
  /// termination only from the DRAM, and a read has none, since Rtt_Nom is
  /// off for reads. The default is 60 ohm (RZQ/4): 40 ohm gave DQ write
  /// errors on the board.
  factory HarborDdr3Board.artyS7({
    int tCkPs = 3000,
    bool runtimeTrain = false,
    HarborDdrConfig config = const HarborDdrConfig.artyS7(),
    HarborDdr3Scheduler scheduler = HarborDdr3Scheduler.compact,
    Ddr3Rtt odt = Ddr3Rtt.rzq4,
    bool writePhase = true,
    bool forceDmLow = false,
    int writeDriveSlip = 0,
    bool writeDriveWiden = false,
    int dqsBeatSlip = 0,
    bool forceWritePattern = false,
    bool alignedDqClkDiv = true,
    bool deskewDump = false,
    Ddr3ReadCheckConfig? readCheck,
    Ddr3MaskedFill maskedFill = Ddr3MaskedFill.zero,
    int? zqPeriodMs,
  }) => HarborDdr3Board._(
    name: runtimeTrain ? 'arty-s7-runtime' : 'arty-s7',
    config: config,
    xilinx: Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: tCkPs,
      maxRoundTripPs: 2000,
      idelayLocs: const ['IDELAYCTRL_X1Y0'],
      fixedWriteShift: !writePhase && !runtimeTrain,
      writePhase: writePhase,
      forceDmLow: forceDmLow,
      writeDriveSlip: writeDriveSlip,
      writeDriveWiden: writeDriveWiden,
      dqsBeatSlip: dqsBeatSlip,
      alignedDqClkDiv: alignedDqClkDiv,
      deskewDump: deskewDump,
    ),
    train: _xilinxTrain(
      runtimeTrain,
      forceWritePattern: forceWritePattern,
      deskewDump: deskewDump,
    ),
    readCheck: readCheck,
    front: Ddr3FrontConfig(maskedFill: maskedFill),
    zqPeriodMs: zqPeriodMs,
    sched: _sched,
    scheduler: scheduler,
    rttNom: odt,
  );

  /// AX7203: two x16 parts on a 32-bit HR bus, bank 35 of the xc7a200t.
  factory HarborDdr3Board.ax7203({int tCkPs = 2500}) => HarborDdr3Board._(
    name: 'ax7203',
    config: const HarborDdrConfig.ax7203(),
    xilinx: Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: tCkPs,
      maxRoundTripPs: 2500,
      idelayLocs: const ['IDELAYCTRL_X1Y3'],
      fixedWriteShift: true,
    ),
    sched: _sched,
  );

  /// Nexys Video: one x16 part on an HR bank, bank 35 of the xc7a200t at
  /// speed grade -1. CK is 333.33 MHz like the Arty S7, and a [tCkPs] of 2500
  /// gives 400 MHz. The part has no chip select pin. The xc7a200t is large,
  /// so the scheduler is [HarborDdr3Scheduler.full]. The PHY has a write
  /// phase, so training levels each lane write in both train modes.
  factory HarborDdr3Board.nexysVideo({
    int tCkPs = 3000,
    bool runtimeTrain = false,
  }) => HarborDdr3Board._(
    name: runtimeTrain ? 'nexys-video-runtime' : 'nexys-video',
    config: const HarborDdrConfig.nexysVideo(),
    xilinx: Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: tCkPs,
      maxRoundTripPs: 2000,
      idelayLocs: const ['IDELAYCTRL_X1Y3'],
      writePhase: true,
    ),
    train: _xilinxTrain(runtimeTrain),
    sched: _sched,
    rttNom: Ddr3Rtt.rzq4,
  );

  /// KC705: a 64-bit SODIMM with two ranks on HP banks 32 and 34 of the
  /// xc7k325t, with fly-by CK routing. The SPD is on I2C mux channel 6.
  /// CK is 333.33 MHz, the CK of `XilinxDdr3TreeSpec.kc705`, so the
  /// controller clock is 83.33 MHz. A [tCkPs] of 2500 gives 400 MHz.
  /// [alignedDqClkDiv] (default true) clocks the DQ and DM OSERDESE2s with
  /// an aligned CLKDIV ([Ddr3PhyXilinxConfig.alignedDqClkDiv]). Training
  /// searches the capture beat of each DQ and reads stress bursts
  /// ([Ddr3TrainConfig.readBeatSearch], [Ddr3TrainConfig.stressReads]), as
  /// the eyes of some lanes on the board are cut by IDELAYE2 count 0. The
  /// stress pass writes back to back, and the write latency of each lane
  /// must fit the fly-by order ([Ddr3TrainConfig.flyByLatCheck]). Four
  /// attempts give the chain of write latencies the offsets 0, 0, +1 and
  /// -1.
  /// [deskewDump] (default true) adds the read deskew state of every DQ, on
  /// the diagnostic read port of `HarborDdr3`.
  /// [ranks] (default 2) is 1 for a one rank module such as the
  /// MT8JTF12864HZ-1G6G1. Other values throw an [ArgumentError].
  factory HarborDdr3Board.kc705({
    int tCkPs = 3000,
    bool runtimeTrain = false,
    bool alignedDqClkDiv = true,
    bool deskewDump = true,
    int ranks = 2,
  }) => HarborDdr3Board._(
    name: 'kc705',
    config: _kc705Config(ranks),
    xilinx: Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hp,
      tCkPs: tCkPs,
      maxRoundTripPs: 3500,
      // One IDELAYCTRL with no LOC. nextpnr-xilinx takes one and copies it
      // into every clock region with delay cells, and Vivado does the same
      // for an IDELAYCTRL with an IODELAY_GROUP and no LOC.
      idelayBanks: 1,
      alignedDqClkDiv: alignedDqClkDiv,
      deskewDump: deskewDump,
      readBeat: true,
    ),
    train: _xilinxTrain(
      runtimeTrain,
      deskewDump: deskewDump,
      readBeatSearch: true,
      stressReads: kc705StressReads,
      flyByLatCheck: true,
      maxAttempts: 4,
    ),
    sched: _sched,
    rttNom: Ddr3Rtt.rzq4,
    rttWr: Ddr3RttWr.rzq2,
  );

  /// OrangeCrab r0.2: one x16 part on ECP5 DQS lanes, with crossed DM pads.
  factory HarborDdr3Board.orangeCrab({
    int tCkPs = 2500,
    bool runtimeTrain = false,
  }) {
    final p = Ddr3PhyEcp5Config(
      tCkPs: tCkPs,
      eclkBridge: true,
      dmRemapping: const [1, 0],
      updateCycles: const Ddr3PhyEcp5Config.orangeCrab().updateCycles,
    );
    return HarborDdr3Board._(
      name: 'orangecrab',
      config: const HarborDdrConfig.orangeCrab(),
      ecp5: p,
      train: _ecp5Train(p, runtimeTrain),
      sched: _sched,
    );
  }

  static HarborDdrConfig _kc705Config(int ranks) {
    if (ranks != 1 && ranks != 2) {
      throw ArgumentError.value(ranks, 'ranks', 'must be 1 or 2');
    }
    return ranks == 2
        ? const HarborDdrConfig.kc705()
        : HarborDdrConfig.kc705(ranks: ranks);
  }

  /// Two entries in each bank queue. A deeper queue gave the same cycles on
  /// random and streaming traffic. Each extra entry costs about 110 LUT for
  /// each bank in the whole design. The bank machine alone grows by about 159.
  static const Ddr3SchedConfig _sched = Ddr3SchedConfig(queueDepth: 2);

  /// Stress reads of each column in the KC705 read training: each stress
  /// burst once.
  static const int kc705StressReads = Ddr3Train.stressBursts;

  /// A window build waits for firmware to start training.
  static Ddr3TrainConfig _xilinxTrain(
    bool runtime, {
    bool forceWritePattern = false,
    bool deskewDump = false,
    bool readBeatSearch = false,
    int stressReads = 0,
    bool flyByLatCheck = false,
    int maxAttempts = 2,
  }) => Ddr3TrainConfig(
    runtimeTrainable: runtime,
    firmwareStart: runtime,
    forceWritePattern: forceWritePattern,
    deskewDump: deskewDump,
    readBeatSearch: readBeatSearch,
    stressReads: stressReads,
    flyByLatCheck: flyByLatCheck,
    maxAttempts: maxAttempts,
  );

  /// One training step is [Ddr3PhyEcp5Config.dqStep] DELAYF steps, and a
  /// delay request may wait for a long DELAYF move.
  static Ddr3TrainConfig _ecp5Train(Ddr3PhyEcp5Config p, bool runtime) =>
      Ddr3TrainConfig(
        taps: p.readTaps,
        tapPs: p.stepPs,
        dlyTimeout: Ddr3PhyEcp5.dlyAckMax(p) + 8,
        runtimeTrainable: runtime,
        firmwareStart: runtime,
      );

  /// Short text with every field, for definition names.
  String get tag =>
      '${xilinx?.tag ?? ecp5!.tag}_${train.tag}_${sched.tag}_${front.tag}'
      '_n${rttNom.bits}'
      '_r${rttWr.bits}_d${drive.bits}'
      '${readCheck == null ? '' : '_${readCheck!.tag}'}'
      '${zqPeriodMs == null ? '' : '_zqms$zqPeriodMs'}';
}
