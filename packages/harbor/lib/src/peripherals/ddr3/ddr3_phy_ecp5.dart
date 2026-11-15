/// DDR3 PHY for ECP5 DQS lanes behind the DFI seam.
library;

import 'package:rohd/rohd.dart';

import '../../blackbox/ecp5/ecp5.dart';
import '../../clock/clock_domain.dart' show Ecp5Ddr3Clocks;
import 'ddr3_bank_machine.dart' show ddr3Pick;
import 'ddr3_config.dart';
import 'ddr3_dfi.dart';
import 'ddr3_train.dart' show Ddr3TrainRam;

int _bits(int n) => n <= 2 ? 1 : (n - 1).bitLength;

bool _isPermutation(List<int> l) =>
    l.toSet().length == l.length && l.every((v) => v >= 0 && v < l.length);

/// Faults for tests that prove a part of the PHY is needed.
enum Ddr3PhyEcp5Fault {
  none,

  /// READCLKSEL stays 0, so the gate moves in steps of 2 tCK only.
  noFineGate,

  /// A gate change does not raise PAUSE.
  noPause,
}

/// Build options of [Ddr3PhyEcp5].
class Ddr3PhyEcp5Config {
  /// CK period in ps.
  final int tCkPs;

  /// Most read round trip in ps, from a command at the pins to its DQS at
  /// the pins, past RL. It sets the read latency and the RD to WR gap.
  final int maxRoundTripPs;

  /// DELAYF steps per delay value on the seam.
  final int dqStep;

  /// Controller cycles to wait for the PLL lock. Null waits tLOCK, 15 ms
  /// (FPGA-DS-02012 sysCLOCK PLL timing), at CK / 4.
  final int? pllLockTimeout;

  /// Controller cycles to wait for the DDRDLLA lock. TN-02035 and
  /// FPGA-DS-02012 give no DDRDLLA lock time, so this is a stated value.
  final int dllLockTimeout;

  /// Slots that the DQ, DM and DQS output cells take past the command
  /// cells. The PHY sends the write path that much earlier. It is the
  /// hardware knob for a cell latency that differs from this PHY's
  /// assumption, from -1 to 3.
  final int dqCellSlots;

  /// Controller cycles between DDRDLLA code updates, 0 for none. Each
  /// update asks for the bus with `dfi_phyupd_req`.
  final int updateCycles;

  /// Slots of read latency added for silicon latencies that differ from the
  /// ones this PHY assumes.
  final int readSlack;

  /// An ECLKBRIDGECS before the ECLKSYNCB, for a pin map with DQ lanes on
  /// two sides or in two banks (TN-02035 5.12.1).
  final bool eclkBridge;

  /// DM pad `l`, in DQS group `l`, carries the mask of lane
  /// `dmRemapping[l]` ([HarborDdrConfig.dmRemapping]). Null is no crossing.
  final List<int>? dmRemapping;

  const Ddr3PhyEcp5Config({
    required this.tCkPs,
    this.maxRoundTripPs = 2500,
    this.dqStep = 2,
    this.pllLockTimeout,
    this.dllLockTimeout = 4096,
    this.dqCellSlots = 0,
    this.updateCycles = 0,
    this.readSlack = 8,
    this.eclkBridge = false,
    this.dmRemapping,
  });

  /// OrangeCrab: 400 MHz, DQ lanes in banks 6 and 7, crossed DM pads, and
  /// a DDRDLLA code update every 65536 cycles (0.66 ms). TN-02035 gives no
  /// update rate, so that is a stated value.
  const Ddr3PhyEcp5Config.orangeCrab()
    : this(
        tCkPs: 2500,
        eclkBridge: true,
        dmRemapping: const [1, 0],
        updateCycles: 65536,
      );

  /// READ and READCLKSEL values: 8 quarter tCK steps per SCLK.
  static const int gateTaps = 32;

  /// DELAYF steps and their size (TN-02035 3.11).
  static const int delayfSteps = 128;
  static const int delayfPs = 25;

  /// Delay of one seam step in ps.
  int get stepPs => dqStep * delayfPs;

  /// Read delay values on the seam, from 0.
  int get readTaps => delayfSteps ~/ dqStep;

  /// PLL lock wait in controller cycles. It counts the controller clock,
  /// which is CLKOS of the same PLL and may run off frequency until LOCK.
  int get pllCycles =>
      pllLockTimeout ?? (15000000000 + 4 * tCkPs - 1) ~/ (4 * tCkPs);

  /// [maxRoundTripPs] in whole tCK, rounded up.
  int get rtMaxSlots => (maxRoundTripPs + tCkPs - 1) ~/ tCkPs;

  String get tag =>
      't${tCkPs}_m${maxRoundTripPs}_q${dqStep}_l${pllCycles}_${dllLockTimeout}'
      '_c$dqCellSlots'
      '_u${updateCycles}_k${readSlack}_b${eclkBridge ? 1 : 0}'
      '${dmRemapping == null ? '' : '_dm${dmRemapping!.join()}'}';

  void validate() {
    // DDR3 with the DLL on needs tCK up to 3.3 ns (JESD79-3F), and DQS
    // lanes on ECP5 run DDR3 up to 400 MHz (FPGA-DS-02012, fMAX_DDR3).
    if (tCkPs < 2500 || tCkPs > 3300) {
      throw ArgumentError.value(tCkPs, 'tCkPs', 'not 2500 to 3300');
    }
    if (dqStep != 1 && dqStep != 2 && dqStep != 4) {
      throw ArgumentError.value(dqStep, 'dqStep', 'not 1, 2 or 4');
    }
    if (maxRoundTripPs < 0) {
      throw ArgumentError.value(maxRoundTripPs, 'maxRoundTripPs');
    }
    // The gate opens at 1.5 + rt to 2.5 + rt tCK, in quarter tCK steps.
    final need = (4 * (maxRoundTripPs + 5 * tCkPs ~/ 2) + tCkPs - 1) ~/ tCkPs;
    if (need >= gateTaps) {
      throw ArgumentError.value(
        maxRoundTripPs,
        'maxRoundTripPs',
        'the gate reaches $gateTaps quarter tCK, the round trip needs $need',
      );
    }
    if (pllCycles < 64) {
      throw ArgumentError.value(pllLockTimeout, 'pllLockTimeout');
    }
    if (dllLockTimeout < 64) {
      throw ArgumentError.value(dllLockTimeout, 'dllLockTimeout');
    }
    if (dqCellSlots < -1 || dqCellSlots > 3) {
      throw ArgumentError.value(dqCellSlots, 'dqCellSlots', 'not -1 to 3');
    }
    if (updateCycles != 0 && updateCycles < 256) {
      throw ArgumentError.value(updateCycles, 'updateCycles', 'not 0 or 256+');
    }
    final dm = dmRemapping;
    if (dm != null && !_isPermutation(dm)) {
      throw ArgumentError.value(dm, 'dmRemapping', 'not a lane permutation');
    }
    if (readSlack < 0 || readSlack > 32) {
      throw ArgumentError.value(readSlack, 'readSlack', 'not 0 to 32');
    }
  }
}

/// Clocks of [Ddr3PhyEcp5]. The PHY clock is the controller clock, CK / 4.
class Ddr3PhyEcp5Clocks {
  /// CK from the PLL. The PHY makes ECLK and SCLK from it.
  final Logic ck;

  final double ckMhz;
  final double ctrlMhz;

  /// PLL lock.
  final Logic? locked;

  const Ddr3PhyEcp5Clocks({
    required this.ck,
    required this.ckMhz,
    required this.ctrlMhz,
    this.locked,
  });

  factory Ddr3PhyEcp5Clocks.fromTree(Ecp5Ddr3Clocks t) => Ddr3PhyEcp5Clocks(
    ck: t.ddrCk,
    ckMhz: t.ddrCkMhz,
    ctrlMhz: t.controllerClkMhz,
    locked: t.locked,
  );
}

/// Bidirectional pads of [Ddr3PhyEcp5]. DQS# is the complement pad of each
/// DQS pad with an SSTL15D IO type.
class Ddr3Ecp5Pads {
  final LogicNet dq;
  final LogicNet dqs;

  const Ddr3Ecp5Pads({required this.dq, required this.dqs});
}

/// DDR3 PHY on ECP5 x2 gearing (FPGA-TN-02035, section 6), at DFI ratio 4.
///
/// Clocks: CK from the PLL goes through ECLKSYNCB to ECLK, CLKDIVF divides
/// it by 2 to SCLK, and DDRDLLA on ECLK gives the 90 degree code to each
/// DQSBUFM. The controller clock is CK / 4 from the same PLL, with an
/// unknown edge offset to SCLK. [Ddr3Ecp5Gearbox] moves words between them
/// with no one cycle path.
///
/// Pins (TN-02035 Table 8.17, Figure 6.10): CK and CK# each on an ODDRX2F
/// with the inverse pattern, and CS# on OSHX2A,
/// each through DELAYG with DEL_MODE DQS_CMD_CLK, the other command pins and
/// RESET# on ODDRX1F, DQ and DM on ODDRX2DQA on DQSW270, DQ tristate on
/// TSHX2DQA, DQS on ODDRX2DQSB on DQSW with TSHX2DQSA, and reads through
/// DELAYF into IDDRX2DQA on DQSR90. The PHY assumes that the gearbox and an
/// output cell put a controller word on the pins [outSlots] slots after the
/// word, that a read group shows on IDDRX2DQA [iddrSlots] slots after its
/// last DQS edge, and on the controller side [inSlots] later.
/// [Ddr3PhyEcp5Config.dqCellSlots] moves the write path for DQ cells that
/// are slower than the command cells.
///
/// Delays:
/// - `readGate`: g = 8 c + f. READ0 and READ1 of the lane rise 2 c slots
///   later and READCLKSEL is f, a quarter tCK each step (TN-02035 6.2.4).
///   So the gate opens g / 4 tCK later. A change raises PAUSE 2 cycles
///   before and after it.
/// - `readDqs` and `readDq`: DELAYF of DQ bit b has `dqStep` times
///   (`readDqs` less `readDq` of b, at least 0) steps of 25 ps. DQSR90 stays
///   on the DDRDLLA code (RDLOADN low, TN-02035 8.10.1).
/// - `writeLat`: whole tCK on the lane, from -1 to 1.
/// - `writeDqs` and `writeDq`: no delay, the PHY acks and does nothing.
///
/// A read delay request moves the DELAYFs of its lane from the old values
/// to the new ones together, one MOVE pulse in 2 cycles, so `dfi_dly_ack`
/// comes up to [dlyAckMax] cycles after the request.
///
/// Reads: DATAVALID marks each group of 4 beats out of IDDRX2DQA (TN-02035
/// 6.2.3). Each lane puts its valid groups into a buffer, and the PHY gives
/// them to the seam [readLatencySlots] after `dfi_rddata_en`. When no read
/// is in flight the buffer drops what it holds. A read with no data while
/// `dfi_rdlvl_gate_en` was low sets `phy_rd_underflow`. `dfi_rdlvl_resp`
/// is BURSTDET of the lane when the lane had the data of the read. BURSTDET
/// holds until the next READ (TN-02035 6.2.4), so the response is good for
/// one read at a time, as gate training sends them.
///
/// Write data of a lane is delayed by `wrdataLead + writeLat` slots. DQ
/// drives for the slots of the burst, DQS from one slot before to one slot
/// after.
///
/// Init, step by step:
/// 1. DDRDLLA RST and the I/O reset high until the PLL locks: its output is
///    valid after tLOCK (FPGA-DS-02012 PLL timing, note 2).
/// 2. DDRDLLA RST low, wait for LOCK, which marks a valid code (TN-02035
///    Table 8.5).
/// 3. FREEZE high. It turns off the DLL clock with no glitch (FPGA-DS-02012
///    Table 2.5). No document gives this step its place: the PHY keeps it
///    so the DLL does not see ECLK stop in the next step, as DDRDLLA runs
///    on ECLK (TN-02035 6.2.2).
/// 4. STOP high. ECLKO stops after the fourth falling ECLKI edge
///    (FPGA-TN-02200 15.1).
/// 5. Release the reset of CLKDIVF, the DQSBUFMs and the I/O cells with
///    ECLK stopped, so they start on one edge: TN-02035 5.3, 5.6 and 5.9
///    call for start-up logic that tolerates the skew between STOP and that
///    reset, and CLKDIVF RST forces its output low (FPGA-TN-02200 Table
///    13.1).
/// 6. STOP low. ECLKO starts on the fourth rising ECLKI edge
///    (FPGA-TN-02200 15.1).
/// 7. FREEZE low (FPGA-DS-02012 Table 2.5).
/// 8. A code update: PAUSE high, then UDDCNTLN low and high, then PAUSE low,
///    each 2 cycles or more apart, as PAUSE must cover a UDDCNTLN change by
///    4 tCK (TN-02035 6.2.4) and UDDCNTLN low updates the code
///    (FPGA-DS-02012 Table 2.5).
/// Each step lasts 16 cycles. With no PLL lock in
/// [Ddr3PhyEcp5Config.pllCycles] cycles `phy_init_err` is 1, with no
/// DDRDLLA lock in [Ddr3PhyEcp5Config.dllLockTimeout] cycles it is 2, and
/// init never completes. `phy_pll_lost` and `phy_dll_lost` are set when a
/// lock falls after init.
///
/// Updates: with [Ddr3PhyEcp5Config.updateCycles] the PHY asks for the bus
/// with `dfi_phyupd_req` and, after the ack, loads a new DDRDLLA code with
/// UDDCNTLN low inside a PAUSE window, as UDDCNTLN must not be low during a
/// read or write (TN-02035 Table 8.5). Every wait has a bound, and a wait
/// that ends on its bound sets `phy_upd_timeout`. The PHY never acks
/// `dfi_ctrlupd_req`.
///
/// With [standIn] the primitives and the gearbox are left out: their
/// controller side goes to `sim_*` ports, so a bench can model them.
class Ddr3PhyEcp5 extends Module {
  final Ddr3DfiConfig dfiConfig;
  final Ddr3PhyEcp5Config config;
  final bool standIn;
  final Ddr3PhyEcp5Fault fault;

  /// Slots from the seam to the controller word of the command pins.
  static const int cmdSlots = 12;

  /// Assumed slots from a controller word to the pins: 10 through the
  /// gearbox and 2 through an output cell. READ goes from the gearbox into
  /// DQSBUFM with no output cell, and the PHY takes it on the same slots,
  /// as the READ pulse position is trained.
  static const int outSlots = 12;

  /// Slots the gearbox start may add to [outSlots] (10 to 14 measured).
  static const int outSpread = 4;

  /// Assumed slots from the last DQS edge of a group to its IDDRX2DQA word.
  static const int iddrSlots = 4;

  /// Slots from an IDDRX2DQA word to the controller side of the gearbox,
  /// at least (14 to 18 measured).
  static const int inSlots = 14;

  /// Slots the gearbox start may add to [inSlots].
  static const int inSpread = 4;

  /// Groups of 4 beats in the read buffer of a lane, in LUT RAM. A lane
  /// holds at most (tphyRdlat less the earliest group arrival) / 2 + 2
  /// groups, 18 for the OrangeCrab build.
  static const int fifoGroups = 32;

  /// Read data latency in slots.
  static int readLatencySlots(Ddr3PhyEcp5Config p) {
    final n =
        cmdSlots +
        outSlots +
        outSpread +
        p.rtMaxSlots +
        4 +
        iddrSlots +
        2 +
        inSlots +
        inSpread +
        4 +
        4 +
        p.readSlack;
    return (n + 3) ~/ 4 * 4;
  }

  /// Slots to add to the RD to WR spacing of CL + 7 - CWL. The device drives
  /// DQS until 4.5 tCK after RL plus the round trip, and the PHY drives DQS
  /// from one slot before the burst, on a lane with `writeLat` -1 one more.
  static int rdWrGapSlots(Ddr3PhyEcp5Config p) {
    final x = 2 * p.maxRoundTripPs - p.tCkPs;
    return x <= 0 ? 0 : (x + 2 * p.tCkPs - 1) ~/ (2 * p.tCkPs);
  }

  /// Slots to add to the WR to RD spacing of CWL + 6 - CL. The PHY drives
  /// DQS one slot past the burst, on a lane with `writeLat` 1 one more.
  static int wrRdGapSlots(Ddr3PhyEcp5Config p) => 1;

  /// Most cycles from `dfi_dly_req` to `dfi_dly_ack`.
  static int dlyAckMax(Ddr3PhyEcp5Config p) =>
      2 * (p.readTaps - 1) * p.dqStep + 10;

  /// The seam this PHY implements for [c].
  static Ddr3DfiConfig dfiFor(
    HarborDdrConfig c,
    Ddr3PhyEcp5Config p, {
    bool writeLeveling = false,
  }) => Ddr3DfiConfig.fromConfig(
    c,
    writeLeveling: writeLeveling,
    perBitRead: true,
    gateTaps: Ddr3PhyEcp5Config.gateTaps,
    tphyWrlat: 0,
    wrdataLead: 1,
    tphyRdlat: readLatencySlots(p),
    // A primitive may wait for a long DELAYF move.
    tPhyupdResp: 1024,
    rdWrGap: rdWrGapSlots(p),
    wrRdGap: wrRdGapSlots(p),
  );

  Ddr3PhyEcp5(
    Logic clk,
    Logic reset, {
    required Ddr3Dfi dfi,
    required this.config,
    Ddr3PhyEcp5Clocks? clocks,
    Ddr3Ecp5Pads? pads,
    this.standIn = false,
    this.fault = Ddr3PhyEcp5Fault.none,
    super.name = 'ddr3_phy_ecp5',
  }) : dfiConfig = dfi.config,
       super(
         definitionName: ddr3DefinitionName(
           'Ddr3PhyEcp5',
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
    if (!standIn && clocks!.locked == null) {
      throw ArgumentError('a PHY with primitives needs the PLL lock');
    }
    if (clocks != null) {
      final ckPs = 1e6 / clocks.ckMhz;
      if ((ckPs - config.tCkPs).abs() > config.tCkPs * 0.02) {
        throw ArgumentError.value(clocks.ckMhz, 'ckMhz', 'not tCK');
      }
      if ((clocks.ckMhz - 4 * clocks.ctrlMhz).abs() > clocks.ckMhz * 0.005) {
        throw ArgumentError(
          'x2 gearing gives 4 beats per SCLK (CK / 2), so DFI ratio 4 needs '
          'the controller clock at CK / 4, not ${clocks.ctrlMhz} MHz for a '
          '${clocks.ckMhz} MHz CK',
        );
      }
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    final ck = clocks == null
        ? null
        : Ddr3PhyEcp5Clocks(
            ck: addInput('ck', clocks.ck),
            ckMhz: clocks.ckMhz,
            ctrlMhz: clocks.ctrlMhz,
            locked: clocks.locked == null
                ? null
                : addInput('pll_locked', clocks.locked!),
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
        'this PHY is 4:1 only: x2 gearing gives 4 beats per SCLK and 1:8 '
            'needs 16 beats per controller cycle',
      );
    }
    final dm = config.dmRemapping;
    if (dm != null && dm.length != c.lanes) {
      throw ArgumentError.value(dm, 'dmRemapping', 'not ${c.lanes} lanes');
    }
    if (c.ranks != 1) {
      throw ArgumentError.value(
        c.ranks,
        'ranks',
        'this PHY drives one rank: it keeps one copy of each delay',
      );
    }
    if (c.writeLeveling) {
      throw ArgumentError(
        'no write leveling on this PHY: TN-02035 gives no step size or '
        'timing for DYNDELAY and QWL',
      );
    }
    if (c.hasOdelay || c.perBitWrite) {
      throw ArgumentError('this PHY has no write delay');
    }
    if (!c.perBitRead) throw ArgumentError('perBitRead must be set');
    if (c.gateTaps != Ddr3PhyEcp5Config.gateTaps) {
      throw ArgumentError.value(
        c.gateTaps,
        'gateTaps',
        'not ${Ddr3PhyEcp5Config.gateTaps}',
      );
    }
    if (c.tphyWrlat != 0 || c.wrdataLead != 1) {
      throw ArgumentError(
        'tphyWrlat must be 0 and wrdataLead 1: commands and write data '
        'share one pipeline',
      );
    }
    final lat = readLatencySlots(config);
    if (c.tphyRdlat != lat) {
      throw ArgumentError.value(c.tphyRdlat, 'tphyRdlat', 'not $lat');
    }
    if (c.delayWidth < 6 || config.readTaps > 1 << c.delayWidth) {
      throw ArgumentError.value(c.delayWidth, 'delayWidth');
    }
    if (c.rdWrGap < rdWrGapSlots(config) || c.wrRdGap < wrRdGapSlots(config)) {
      throw ArgumentError(
        'turnaround gaps below ${rdWrGapSlots(config)} RD to WR and '
        '${wrRdGapSlots(config)} WR to RD',
      );
    }
  }

  void _build(
    Logic clk,
    Logic reset,
    Ddr3Dfi d,
    Ddr3PhyEcp5Clocks? clocks,
    Ddr3Ecp5Pads? pads,
  ) {
    final c = dfiConfig;
    final p = config;
    final lanes = c.lanes;
    final dw = c.dataWidth;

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

    // Command group: three registers.
    final cmdPins = <(String, Logic, int, bool)>[
      ('reset_n', [for (var s = 0; s < 4; s++) d.resetN].rconcat(), 1, false),
      ('cke', d.cke, 1, false),
      ('cs_n', d.csN, 1, true),
      ('odt', d.odt, 1, false),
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
      final q = reg(c2, 'cmd_${n}_d', init: ones);
      cmdWords[n] = [
        for (var i = 0; i < w; i++)
          [for (var s = 0; s < 4; s++) q[s * w + i]].rconcat(),
      ];
    }

    // Init sequence, the steps of the class doc.
    const sPll = 0, sDll = 1, sFreeze = 2, sStop = 3, sRelease = 4;
    const sStart = 5, sThaw = 6, sPause = 7, sUpd = 8, sHold = 9;
    const sReady = 10, sFail = 11;
    final pllLockIn = Logic(name: 'pll_lock_in');
    final pllLock = reg(reg(pllLockIn, 'pll_lock_s1'), 'pll_lock_s2');
    final dllLockIn = Logic(name: 'dll_lock_in');
    final dllLock = reg(reg(dllLockIn, 'dll_lock_s1'), 'dll_lock_s2');
    final ist = Logic(name: 'init_st', width: 4);
    final icnt = Logic(name: 'init_cnt', width: 4);
    final tMax = p.pllCycles > p.dllLockTimeout
        ? p.pllCycles
        : p.dllLockTimeout;
    final itime = Logic(name: 'init_time', width: _bits(tMax + 1));
    final ierr = Logic(name: 'init_err', width: 2);
    final steps = [sFreeze, sStop, sRelease, sStart, sThaw, sPause, sUpd];
    Sequential(clk, reset: reset, [
      If.block([
        Iff(ist.eq(sPll), [
          itime < itime + 1,
          If(
            pllLock,
            then: [
              icnt < icnt + 1,
              If(icnt.eq(15), then: [ist < sDll, icnt < 0, itime < 0]),
            ],
            orElse: [icnt < 0],
          ),
          If(
            itime.eq(p.pllCycles) & ~(pllLock & icnt.eq(15)),
            then: [ist < sFail, ierr < 1],
          ),
        ]),
        ElseIf(ist.eq(sDll), [
          itime < itime + 1,
          If.block([
            Iff(dllLock, [ist < sFreeze, icnt < 0]),
            ElseIf(itime.eq(p.dllLockTimeout), [ist < sFail, ierr < 2]),
          ]),
        ]),
        ElseIf(
          orAll([
            for (final s in [...steps, sHold]) ist.eq(s),
          ]),
          [
            icnt < icnt + 1,
            If(icnt.eq(15), then: [ist < ist + 1, icnt < 0]),
          ],
        ),
      ]),
    ]);
    final inSt = (int lo, int hi) => ist.gte(lo) & ist.lte(hi);
    final dllRst = ist.eq(sPll).named('dll_rst');
    final ddrReset = (inSt(sPll, sStop) | ist.eq(sFail)).named('ddr_rst');
    final eclkStop = inSt(sStop, sRelease).named('eclk_stop');
    final freeze = inSt(sFreeze, sStart).named('dll_freeze');
    final initPause = inSt(sPause, sHold).named('init_pause');
    final ready = ist.eq(sReady).named('phy_ready');
    final dllLost = Logic(name: 'dll_lost');
    final pllLost = Logic(name: 'pll_lost');
    Sequential(clk, reset: reset, [
      If(ready & ~dllLock, then: [dllLost < 1]),
      If(ready & ~pllLock, then: [pllLost < 1]),
    ]);
    d.initComplete <= reg(ready & d.initStart, 'init_done');

    // Delay port.
    final updBlock = Logic(name: 'upd_block');
    final dSt = Logic(name: 'dly_st', width: 2);
    final dCnt = Logic(name: 'dly_cnt', width: 3);
    final dGate = Logic(name: 'dly_gate');
    final dRd = Logic(name: 'dly_rd');
    final take = (d.dlyReq & dSt.eq(0) & ~updBlock).named('dly_take');
    Logic selIs(Ddr3DlySel s) => d.dlySel.eq(s.index);
    final op = d.dlyOp;
    final val = d.dlyValue;

    Logic nextVal(Logic old, int w, int max) => mux<Logic>(
      op.eq(Ddr3DlyOp.load.index),
      mux<Logic>(val.gt(max), k(max, w), val.getRange(0, w)),
      mux<Logic>(
        op.eq(Ddr3DlyOp.stepUp.index),
        mux<Logic>(old.eq(max), old, old + 1),
        mux<Logic>(old.eq(0), old, old - 1),
      ),
    );

    List<Logic> shadow(
      String n,
      int perLane,
      int w,
      Logic hit,
      Logic Function(Logic old) next,
    ) {
      final regs = [
        for (var i = 0; i < lanes * perLane; i++)
          Logic(name: '${n}_$i', width: w),
      ];
      final laneHit = [for (var l = 0; l < lanes; l++) d.dlyLane.eq(l)];
      final bitHit = [for (var b = 0; b < perLane; b++) d.dlyBit.eq(b)];
      Sequential(clk, reset: reset, [
        for (var l = 0; l < lanes; l++)
          for (var b = 0; b < perLane; b++)
            If(
              take & hit & laneHit[l] & (perLane == 1 ? Const(1) : bitHit[b]),
              then: [regs[l * perLane + b] < next(regs[l * perLane + b])],
            ),
      ]);
      return regs;
    }

    final rw = _bits(p.readTaps);
    final rdDqs = shadow(
      'sh_rd_dqs',
      1,
      rw,
      selIs(Ddr3DlySel.readDqs),
      (o) => nextVal(o, rw, p.readTaps - 1),
    );
    final rdDq = shadow(
      'sh_rd_dq',
      8,
      rw,
      selIs(Ddr3DlySel.readDq),
      (o) => nextVal(o, rw, p.readTaps - 1),
    );
    final gate = shadow(
      'sh_gate',
      1,
      5,
      selIs(Ddr3DlySel.readGate),
      (o) => nextVal(o, 5, Ddr3PhyEcp5Config.gateTaps - 1),
    );
    final wrLat = shadow('sh_wr_lat', 1, 3, selIs(Ddr3DlySel.writeLat), (o) {
      // Two's complement, -1 to 1.
      final load = mux<Logic>(
        val[c.delayWidth - 1],
        k(7, 3),
        mux<Logic>(val.gt(0), k(1, 3), k(0, 3)),
      );
      return mux<Logic>(
        op.eq(Ddr3DlyOp.load.index),
        load,
        mux<Logic>(
          op.eq(Ddr3DlyOp.stepUp.index),
          mux<Logic>(o.eq(1), o, o + 1),
          mux<Logic>(o.eq(7), o, o - 1),
        ),
      );
    });

    // Read delays: a request keeps the old DELAYF values of its lane, then
    // the 8 DELAYFs of the lane step together to the new ones, one MOVE
    // pulse in 2 cycles.
    final dLane = Logic(name: 'dly_lane_q', width: c.laneWidth);
    final laneSel = mux<Logic>(dSt.eq(0), d.dlyLane, dLane).named('dly_lane');
    final selDqs = ddr3Pick(rdDqs, laneSel).named('dlyf_dqs');
    final tgt = <Logic>[];
    for (var b = 0; b < 8; b++) {
      final dq = ddr3Pick([
        for (var l = 0; l < lanes; l++) rdDq[l * 8 + b],
      ], laneSel);
      final diff = mux<Logic>(
        dq.gt(selDqs),
        k(0, rw),
        selDqs - dq,
      ).zeroExtend(7);
      tgt.add(
        (p.dqStep == 1 ? diff : diff << (p.dqStep >> 1)).named('dlyf_tgt_$b'),
      );
    }
    final old = [
      for (var b = 0; b < 8; b++) Logic(name: 'dlyf_old_$b', width: 7),
    ];
    // The target is stable from the cycle after a take. It goes through
    // one register, and the direction and the move count through another, so
    // the pick, the difference and the move count are in separate cycles.
    final tgtQ = [for (var b = 0; b < 8; b++) reg(tgt[b], 'dlyf_tgt_q_$b')];
    final dirN = [
      for (var b = 0; b < 8; b++) tgtQ[b].lt(old[b]).named('dlyf_dir_n_$b'),
    ];
    final dir = [for (var b = 0; b < 8; b++) reg(dirN[b], 'dlyf_dir_$b')];
    final delta = [
      for (var b = 0; b < 8; b++)
        reg(
          mux<Logic>(dirN[b], old[b] - tgtQ[b], tgtQ[b] - old[b]),
          'dlyf_n_$b',
        ),
    ];
    final step = Logic(name: 'dlyf_step', width: 7);
    final sp = Logic(name: 'dlyf_phase');
    final mv = Logic(name: 'dlyf_move', width: 8);
    final stepOn = Logic(name: 'dlyf_on');
    // The direction and move count are ready from the third cycle of a request.
    final dlyfReady = dCnt.gte(2);
    final moveDone = andAll([
      for (var b = 0; b < 8; b++) step.gte(delta[b]),
    ]).named('dlyf_done');
    Sequential(clk, reset: reset, [
      If.block([
        Iff(take, [
          dLane < d.dlyLane,
          for (var b = 0; b < 8; b++) old[b] < tgt[b],
          step < 0,
          sp < 0,
          mv < 0,
        ]),
        ElseIf(stepOn & ~sp, [
          mv < [for (var b = 0; b < 8; b++) step.lt(delta[b])].rconcat(),
          sp < 1,
        ]),
        ElseIf(stepOn & sp, [mv < 0, sp < 0, step < step + 1]),
      ]),
    ]);
    final dfMove = [
      for (var l = 0; l < lanes; l++)
        for (var b = 0; b < 8; b++) mv[b] & dLane.eq(l),
    ];
    final dfDir = [for (var l = 0; l < lanes; l++) ...dir];
    final dfLoadn = reg(~ddrReset, 'dlyf_loadn');

    final gateApply = Logic(name: 'gate_apply');
    Sequential(clk, reset: reset, [
      d.dlyAck < 0,
      If.block([
        Iff(take, [
          dSt < 1,
          dCnt < 0,
          dGate < selIs(Ddr3DlySel.readGate),
          dRd < selIs(Ddr3DlySel.readDqs) | selIs(Ddr3DlySel.readDq),
        ]),
        ElseIf(dSt.eq(1), [
          dCnt < mux<Logic>(dCnt.eq(7), dCnt, dCnt + 1),
          If.block([
            Iff(dGate, [
              If(dCnt.eq(5), then: [dSt < 2]),
            ]),
            ElseIf(dRd, [
              If(dlyfReady & (moveDone & ~sp | ddrReset), then: [dSt < 2]),
            ]),
            Else([dSt < 2]),
          ]),
        ]),
        ElseIf(dSt.eq(2), [dSt < 3, d.dlyAck < 1]),
        ElseIf(dSt.eq(3), [
          If(~d.dlyReq, then: [dSt < 0]),
        ]),
      ]),
    ]);
    gateApply <= dSt.eq(1) & dGate & dCnt.eq(2);
    stepOn <= dSt.eq(1) & dRd & ~ddrReset & dlyfReady;
    final dlyPause = fault == Ddr3PhyEcp5Fault.noPause
        ? Const(0)
        : (dSt.eq(1) & dGate).named('dly_pause');
    final dlyIdle = dSt.eq(0).named('dly_idle');

    // Gate per lane: coarse READ shift and READCLKSEL.
    final gateQ = [
      for (var l = 0; l < lanes; l++) Logic(name: 'gate_q_$l', width: 5),
    ];
    Sequential(clk, reset: reset, [
      for (var l = 0; l < lanes; l++) If(gateApply, then: [gateQ[l] < gate[l]]),
    ]);
    final rcsel = [
      for (var l = 0; l < lanes; l++)
        reg(
          fault == Ddr3PhyEcp5Fault.noFineGate
              ? k(0, 3)
              : gateQ[l].getRange(0, 3),
          'readclksel_$l',
        ),
    ];

    // DDRDLLA code updates.
    final updReq = Logic(name: 'upd_req');
    final updPause = Logic(name: 'upd_pause');
    final updUdd = Logic(name: 'upd_udd');
    final updTimeout = Logic(name: 'upd_timeout');
    if (p.updateCycles == 0) {
      updReq <= Const(0);
      updPause <= Const(0);
      updUdd <= Const(0);
      updBlock <= Const(0);
      updTimeout <= Const(0);
    } else {
      final top = [
        p.updateCycles,
        c.tPhyupdResp + 16,
        c.tUpdMax + 4,
        dlyAckMax(p) + 9,
      ].reduce((a, b) => a > b ? a : b);
      final ust = Logic(name: 'upd_st', width: 3);
      final ut = Logic(name: 'upd_time', width: _bits(top + 1));
      final uto = Logic(name: 'upd_to');
      Sequential(clk, reset: reset, [
        If.block([
          Iff(ust.eq(0), [
            If(
              ready,
              then: [
                ut < ut + 1,
                If(ut.eq(p.updateCycles - 1), then: [ust < 1, ut < 0]),
              ],
            ),
          ]),
          ElseIf(ust.eq(1), [
            ut < ut + 1,
            If.block([
              Iff(d.phyupdAck, [ust < 2, ut < 0]),
              ElseIf(ut.eq(c.tPhyupdResp + 15), [ust < 0, ut < 0, uto < 1]),
            ]),
          ]),
          ElseIf(ust.eq(2), [
            ut < ut + 1,
            If.block([
              Iff(dlyIdle, [ust < 3, ut < 0]),
              ElseIf(ut.eq(dlyAckMax(p) + 8), [ust < 6, ut < 0, uto < 1]),
            ]),
          ]),
          ElseIf(ust.lt(6), [
            ut < ut + 1,
            If(ut.eq(1), then: [ust < ust + 1, ut < 0]),
          ]),
          ElseIf(ust.eq(6), [
            ut < ut + 1,
            If.block([
              Iff(~d.phyupdAck, [ust < 0, ut < 0]),
              ElseIf(ut.eq(c.tUpdMax + 3), [ust < 0, ut < 0, uto < 1]),
            ]),
          ]),
        ]),
      ]);
      updReq <= ust.gte(1) & ust.lte(5);
      updBlock <= ust.gte(2) & ust.lte(5);
      updPause <= ust.gte(3) & ust.lte(5);
      updUdd <= ust.eq(4);
      updTimeout <= uto;
    }
    d.phyupdReq <= reg(updReq, 'phyupd_req_q');
    d.ctrlupdAck <= Const(0);
    final pause = reg(initPause | updPause | dlyPause, 'pause_q');
    final uddcntln = reg(~(ist.eq(sUpd) | updUdd), 'uddcntln_q', init: 1);

    // Write side: three words of history, out slot k is stream slot
    // 4 + o + k - s, s = 1 + writeLat from 0 to 2, o = dqCellSlots.
    final shiftQ = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      final sum = (k(1, 4) + wrLat[l].signExtend(4)).named('wr_shift_sum_$l');
      final s = mux<Logic>(
        sum[3],
        k(0, 2),
        mux<Logic>(sum.gt(2), k(2, 2), sum.getRange(0, 2)),
      );
      shiftQ.add(reg(s, 'wr_shift_$l'));
    }
    final en0 = d.wrdataEn;
    final en1 = reg(en0, 'w_en_1');
    final en2 = reg(en1, 'w_en_2');
    final enS = [en2, en1, en0].rconcat().named('w_en_s');
    final oeS = [
      for (var x = 0; x < 12; x++)
        enS[x] |
            (x > 0 ? enS[x - 1] : Const(0)) |
            (x < 11 ? enS[x + 1] : Const(0)),
    ].rconcat().named('w_dqs_oe_s');
    final enB = [for (var j = 0; j < 24; j++) enS[j >> 1]].rconcat();
    final dqsB = [
      for (var j = 0; j < 24; j++) j.isOdd ? enB[j] : Const(0),
    ].rconcat();

    Logic pick3(Logic s, List<Logic> v) =>
        mux<Logic>(s.eq(0), v[0], mux<Logic>(s.eq(1), v[1], v[2]));
    // dqCellSlots o moves the window o slots on: base slot 4 + o.
    final base = 4 + p.dqCellSlots;
    Logic winSlots(Logic stream, Logic s, int per) => pick3(s, [
      for (var sh = 0; sh < 3; sh++)
        stream.getRange((base - sh) * per, (base + 4 - sh) * per),
    ]);
    Logic winBeats(Logic stream, Logic s, int per) => pick3(s, [
      for (var sh = 0; sh < 3; sh++)
        stream.getRange(
          (2 * base - 2 * sh) * per,
          (2 * base + 8 - 2 * sh) * per,
        ),
    ]);

    final dqD = <Logic>[];
    final dmD = <Logic>[];
    final dqsD = <Logic>[];
    final dqT = <Logic>[];
    final dqsT = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      final dqBeats = [
        for (var j = 0; j < 8; j++)
          d.wrdata.getRange(
            (j >> 1) * 2 * dw + (j & 1) * dw + l * 8,
            (j >> 1) * 2 * dw + (j & 1) * dw + l * 8 + 8,
          ),
      ].rconcat();
      final dmBeats = [
        for (var j = 0; j < 8; j++)
          d.wrdataMask[(j >> 1) * 2 * lanes + (j & 1) * lanes + l],
      ].rconcat();
      final q1 = reg(dqBeats, 'w_dq_1_$l');
      final q2 = reg(q1, 'w_dq_2_$l');
      final m1 = reg(dmBeats, 'w_dm_1_$l');
      final m2 = reg(m1, 'w_dm_2_$l');
      final s = shiftQ[l];
      final dqW = winBeats([q2, q1, dqBeats].rconcat(), s, 8);
      final dmW = winBeats([m2, m1, dmBeats].rconcat(), s, 1);
      final enW = winSlots(enS, s, 1).named('w_en_win_$l');
      final enBW = winBeats(enB, s, 1);
      final oeW = winSlots(oeS, s, 1);
      final dqsW = winBeats(dqsB, s, 1);
      dqD.add(reg(reg(dqW, 'dq_w_$l'), 'dq_d_$l'));
      dmD.add(reg(reg(dmW & enBW, 'dm_w_$l'), 'dm_d_$l'));
      dqsD.add(reg(reg(dqsW, 'dqs_w_$l'), 'dqs_d_$l'));
      dqT.add(reg(reg(~enW, 'dq_tw_$l', init: 15), 'dq_t_$l', init: 15));
      dqsT.add(reg(reg(~oeW, 'dqs_tw_$l', init: 15), 'dqs_t_$l', init: 15));
    }

    // READ per lane: the read enable stream, 2 c slots later.
    final r0 = d.rddataEn;
    final r1 = reg(r0, 'r_en_1');
    final r2 = reg(r1, 'r_en_2');
    final rS = [r2, r1, r0].rconcat().named('r_en_s');
    final readW = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      final cc = gateQ[l].getRange(3, 5);
      Logic at(int c2) => rS.getRange(8 - 2 * c2, 12 - 2 * c2);
      readW.add(
        reg(
          mux<Logic>(
            cc[1],
            mux<Logic>(cc[0], at(3), at(2)),
            mux<Logic>(cc[0], at(1), at(0)),
          ),
          'read_$l',
        ),
      );
    }

    // Read data: a ring of 4 beat groups per lane, read in beat pairs.
    final lat = readLatencySlots(p) ~/ 4;
    final enLine = <Logic>[r0];
    for (var i = 1; i < lat; i++) {
      enLine.add(reg(enLine.last, 'rd_en_d$i'));
    }
    final popEn = enLine.last;
    // Reads sent with gate training on may find no data.
    final gateLine = <Logic>[d.rdlvlGateEn];
    for (var i = 1; i < lat; i++) {
      gateLine.add(reg(gateLine.last, 'rd_gate_d$i'));
    }
    final inflight = orAll([for (final e in enLine) e.or()]).named('rd_busy');
    final qDq = Logic(name: 'q_dq', width: dw * 8);
    final qDv = Logic(name: 'q_dv', width: lanes * 2);
    final burstIn = Logic(name: 'q_burstdet', width: lanes);
    final burst = reg(reg(burstIn, 'burstdet_s1'), 'burstdet_s2');
    const ng = fifoGroups;
    final gw = _bits(ng);
    final fifoErr = Logic(name: 'rd_fifo_err');
    final idx = <Logic>[k(0, 3)];
    for (var q = 0; q < 4; q++) {
      idx.add(idx.last + popEn[q].zeroExtend(3));
    }
    final npop = idx[4];
    final outPairs = List.generate(4, (_) => <Logic>[]);
    final laneOk = <Logic>[];
    final under = Logic(name: 'rd_underflow');
    final errs = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      // Group g of the lane: beat j in bits 8 j to 8 j + 7.
      Logic group(int g) => [
        for (var j = 0; j < 4; j++)
          [
            for (var b = 0; b < 8; b++) qDq[(l * 8 + b) * 8 + 4 * g + j],
          ].rconcat(),
      ].rconcat();
      final dv0 = qDv[2 * l];
      final dv1 = qDv[2 * l + 1];
      final first = mux<Logic>(dv0, group(0), group(1));
      final npush = mux<Logic>(
        dv0 & dv1,
        k(2, 2),
        mux<Logic>(dv0 | dv1, k(1, 2), k(0, 2)),
      ).named('rd_push_$l');
      // wp counts groups, rp counts pairs, each with a wrap bit.
      final wp = Logic(name: 'rd_wp_$l', width: gw + 1);
      final rp = Logic(name: 'rd_rp_$l', width: gw + 2);
      final avail = ((wp.zeroExtend(gw + 2) << 1) - rp).named('rd_avail_$l');
      final got = mux<Logic>(
        npop.zeroExtend(gw + 2).gt(avail),
        avail,
        npop.zeroExtend(gw + 2),
      );
      final wpN = (wp + npush.zeroExtend(gw + 1)).named('rd_wp_next_$l');
      final err = Logic(name: 'rd_err_$l');
      Sequential(clk, reset: reset, [
        wp < wpN,
        // With no read in flight the ring drops what it holds.
        rp < mux<Logic>(inflight, rp + got, wpN.zeroExtend(gw + 2) << 1),
        If(
          (avail + (npush.zeroExtend(gw + 2) << 1)).gt(2 * ng),
          then: [err < 1],
        ),
      ]);
      errs.add(err);
      // LUT RAM in two banks by group parity, so the two groups of a cycle
      // go to two write ports. Each bank has two copies for two reads: the
      // three groups from the read pointer hold the next 4 pairs, rg and
      // rg + 2 in the bank of rg, rg + 1 in the other.
      final rg = rp.getRange(1, gw + 1).named('rd_g_$l');
      final even = ~rg[0];
      final banks = <List<Logic>>[];
      for (var bank = 0; bank < 2; bank++) {
        // Group wp takes the first group, wp + 1 the second.
        final firstHere = (wp[0].eq(bank) & npush.gt(0)).named(
          'rd_w1_${l}_$bank',
        );
        final secondHere = (wp[0].eq(1 - bank) & npush.eq(2)).named(
          'rd_w2_${l}_$bank',
        );
        final wa = mux<Logic>(
          firstHere,
          wp.getRange(1, gw),
          (wp + 1).getRange(1, gw),
        );
        final wd = mux<Logic>(firstHere, first, group(1));
        // The first group from rg in this bank.
        final ga = (rg + mux<Logic>(rg[0].eq(bank), k(0, gw), k(1, gw))).named(
          'rd_ga_${l}_$bank',
        );
        banks.add([
          for (var cp = 0; cp < 2; cp++)
            Ddr3TrainRam(
              clk,
              width: 32,
              depth: ng ~/ 2,
              wrEn: firstHere | secondHere,
              wrAddr: wa,
              wrData: wd,
              rdAddr: (ga.getRange(1, gw) + cp).named('rd_ra_${l}_${bank}_$cp'),
              name: 'rd_ram_${l}_${bank}_$cp',
            ).rdData,
        ]);
      }
      final win = [
        mux<Logic>(even, banks[0][0], banks[1][0]),
        mux<Logic>(even, banks[1][0], banks[0][0]),
        mux<Logic>(even, banks[0][1], banks[1][1]),
      ];
      final pairs = [
        for (final g in win) ...[g.getRange(0, 16), g.getRange(16, 32)],
      ];
      Logic ok = Const(1);
      for (var q = 0; q < 4; q++) {
        final has = idx[q].zeroExtend(gw + 2).lt(avail);
        final at = (idx[q] + rp[0].zeroExtend(3)).named('rd_at_${l}_$q');
        final e = ddr3Pick(pairs.sublist(0, q + 2), at);
        outPairs[q].add(mux<Logic>(popEn[q] & has, e, k(0, 16)));
        ok = ok & (~popEn[q] | has);
      }
      laneOk.add(ok);
    }
    Sequential(clk, reset: reset, [
      If(~andAll(laneOk) & ~gateLine.last, then: [under < 1]),
    ]);
    fifoErr <= orAll(errs);
    final rdOut = [
      for (var q = 0; q < 4; q++)
        [
          [for (final pr in outPairs[q]) pr.getRange(0, 8)].rconcat(),
          [for (final pr in outPairs[q]) pr.getRange(8, 16)].rconcat(),
        ].rconcat(),
    ];
    d.rddata <= reg(rdOut.rconcat(), 'rd_data_q');
    d.rddataValid <= reg(popEn, 'rd_valid_q');
    d.rdlvlResp <=
        reg(
          [for (var l = 0; l < lanes; l++) burst[l] & laneOk[l]].rconcat(),
          'rd_resp_q',
        );
    d.wrlvlResp <= Const(0, width: lanes);
    d.wrlvlRespValid <= Const(0);

    addOutput('phy_init_err', width: 2) <= ierr;
    addOutput('phy_dll_lock') <= dllLock;
    addOutput('phy_dll_lost') <= dllLost;
    addOutput('phy_pll_lost') <= pllLost;
    addOutput('phy_rd_underflow') <= under;
    addOutput('phy_upd_timeout') <= updTimeout;
    addOutput('phy_rd_fifo_err') <= fifoErr;

    final w = _Wiring(
      cmdWords: cmdWords,
      dqD: dqD,
      dmD: [for (var l = 0; l < lanes; l++) dmD[p.dmRemapping?[l] ?? l]],
      dqsD: dqsD,
      dqT: dqT,
      dqsT: dqsT,
      read: readW,
      rcsel: rcsel,
      pause: pause,
      uddcntln: uddcntln,
      freeze: reg(freeze, 'freeze_q'),
      stop: reg(eclkStop, 'stop_q'),
      ddrReset: reg(ddrReset, 'ddr_reset_q', init: 1),
      dllRst: reg(dllRst, 'dll_rst_q', init: 1),
      dfLoadn: dfLoadn,
      dfMove: dfMove,
      dfDir: dfDir,
      qDq: qDq,
      qDv: qDv,
      burst: burstIn,
      dllLock: dllLockIn,
      pllLock: pllLockIn,
    );
    if (standIn) {
      _standInPorts(w);
    } else {
      _primitives(clk, reset, w, clocks!, pads!);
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
    addOutput('sim_dq_t', width: c.lanes * 4) <= w.dqT.rconcat();
    addOutput('sim_dqs_t', width: c.lanes * 4) <= w.dqsT.rconcat();
    addOutput('sim_read', width: c.lanes * 4) <= w.read.rconcat();
    addOutput('sim_readclksel', width: c.lanes * 3) <= w.rcsel.rconcat();
    addOutput('sim_pause') <= w.pause;
    addOutput('sim_uddcntln') <= w.uddcntln;
    addOutput('sim_freeze') <= w.freeze;
    addOutput('sim_stop') <= w.stop;
    addOutput('sim_ddr_reset') <= w.ddrReset;
    addOutput('sim_dll_rst') <= w.dllRst;
    addOutput('sim_delayf_loadn') <= w.dfLoadn;
    addOutput('sim_delayf_move', width: c.dataWidth) <= w.dfMove.rconcat();
    addOutput('sim_delayf_dir', width: c.dataWidth) <= w.dfDir.rconcat();
    w.qDq <=
        addInput(
          'sim_rd_q',
          Logic(width: c.dataWidth * 8),
          width: c.dataWidth * 8,
        );
    w.qDv <=
        addInput('sim_rd_dv', Logic(width: c.lanes * 2), width: c.lanes * 2);
    w.burst <= addInput('sim_burstdet', Logic(width: c.lanes), width: c.lanes);
    w.dllLock <= addInput('sim_dll_lock', Logic());
    w.pllLock <= addInput('sim_pll_locked', Logic());
  }

  void _primitives(
    Logic clk,
    Logic reset,
    _Wiring w,
    Ddr3PhyEcp5Clocks clocks,
    Ddr3Ecp5Pads pads,
  ) {
    final c = dfiConfig;
    final dw = c.dataWidth;
    final lanes = c.lanes;
    final dqIo = addInOut('ddr3_dq', pads.dq, width: dw);
    final dqsIo = addInOut('ddr3_dqs', pads.dqs, width: lanes);

    final src = config.eclkBridge
        ? Ecp5Eclkbridgecs(
            clk0: clocks.ck,
            clk1: clocks.ck,
            sel: Const(0),
            name: 'eclkbridge',
          ).ecsout
        : clocks.ck;
    final eclk = Ecp5Eclksyncb(
      eclki: src,
      stop: w.stop,
      name: 'eclksync',
    ).eclko;
    final sclk = Ecp5Clkdivf(
      clki: eclk,
      rst: w.ddrReset,
      alignwd: Const(0),
      name: 'clkdiv',
    ).cdivx;
    final dll = Ecp5Ddrdlla(
      clk: eclk,
      rst: w.dllRst,
      uddcntln: w.uddcntln,
      freeze: w.freeze,
      name: 'ddrdll',
    );
    w.dllLock <= dll.lock;
    w.pllLock <= clocks.locked!;
    final rst = w.ddrReset;

    // Controller words to the gearbox: the first half of each word goes out
    // in the first SCLK.
    final half0 = <Logic>[];
    final half1 = <Logic>[];
    final slices = <String, (int, int)>{};
    void put(String n, Logic word) {
      final h = word.width ~/ 2;
      final at = half0.fold(0, (a, b) => a + b.width);
      half0.add(word.getRange(0, h));
      half1.add(word.getRange(h));
      slices[n] = (at, h);
    }

    for (final e in w.cmdWords.entries) {
      for (var i = 0; i < e.value.length; i++) {
        put('${e.key}_$i', e.value[i]);
      }
    }
    for (var l = 0; l < lanes; l++) {
      for (var b = 0; b < 8; b++) {
        put(
          'dq_${l}_$b',
          [for (var j = 0; j < 8; j++) w.dqD[l][8 * j + b]].rconcat(),
        );
      }
      put('dm_$l', w.dmD[l]);
      put('dqs_$l', w.dqsD[l]);
      put('dqt_$l', w.dqT[l]);
      put('dqst_$l', w.dqsT[l]);
      put('read_$l', w.read[l]);
    }
    // The pins idle with no command selected and the tristates off.
    var idle = BigInt.zero;
    for (final e in slices.entries) {
      final n = e.key;
      if (n.startsWith('cs_n_') ||
          n.startsWith('ras_n_') ||
          n.startsWith('cas_n_') ||
          n.startsWith('we_n_') ||
          n.startsWith('dqt_') ||
          n.startsWith('dqst_')) {
        final (at, h) = e.value;
        idle |= ((BigInt.one << h) - BigInt.one) << at;
      }
    }
    // Read groups: per lane DATAVALID, then Q0 to Q3 of each DQ.
    final inPins = Logic(name: 'iddr_q', width: lanes * 33);
    final gear = Ddr3Ecp5Gearbox(
      clk,
      sclk,
      reset,
      rst,
      outWide: [half0.rconcat(), half1.rconcat()].rconcat(),
      inNarrow: inPins,
      outIdle: idle,
    );
    Logic out(String n) {
      final (at, h) = slices[n]!;
      return gear.outNarrow.getRange(at, at + h);
    }

    final ckQ = Ecp5Oddrx2f(
      d0: Const(0),
      d1: Const(1),
      d2: Const(0),
      d3: Const(1),
      sclk: sclk,
      eclk: eclk,
      rst: rst,
      name: 'ck_oddr',
    ).q;
    // CK# is its own ODDRX2F with the inverse pattern and its own DELAYG, so
    // both pads see the same cell delays.
    final ckNQ = Ecp5Oddrx2f(
      d0: Const(1),
      d1: Const(0),
      d2: Const(1),
      d3: Const(0),
      sclk: sclk,
      eclk: eclk,
      rst: rst,
      name: 'ckn_oddr',
    ).q;
    // CK and CS# go out through DELAYG in DQS_CMD_CLK mode (TN-02035
    // Figure 6.10, Table 8.4).
    Logic cmdDelay(Logic a, String n) =>
        Ecp5Delayg(a: a, delMode: 'DQS_CMD_CLK', name: n).z;
    addOutput('ddr3_ck') <= cmdDelay(ckQ, 'ck_delayg');
    addOutput('ddr3_ck_n') <= cmdDelay(ckNQ, 'ckn_delayg');

    for (final e in w.cmdWords.entries) {
      final outs = <Logic>[];
      for (var i = 0; i < e.value.length; i++) {
        final s = out('${e.key}_$i');
        outs.add(
          e.key == 'cs_n'
              ? cmdDelay(
                  Ecp5Oshx2a(
                    d0: s[0],
                    d1: s[1],
                    sclk: sclk,
                    eclk: eclk,
                    rst: rst,
                    name: 'cs_n_oshx2a_$i',
                  ).q,
                  'cs_n_delayg_$i',
                )
              : Ecp5Oddrx1f(
                  sclk: sclk,
                  rst: rst,
                  d0: s[0],
                  d1: s[1],
                  name: '${e.key}_oddr_$i',
                ).q,
        );
      }
      addOutput('ddr3_${e.key}', width: outs.length) <= outs.rconcat();
    }

    final groups = <Logic>[];
    final dm = <Logic>[];
    final bursts = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      final dqsBb = Logic(name: 'dqs_in_$l');
      final read = out('read_$l');
      final buf = Ecp5Dqsbufm(
        dqsi: dqsBb,
        read0: read[0],
        read1: read[1],
        readclksel: w.rcsel[l],
        ddrdel: dll.ddrdel,
        eclk: eclk,
        sclk: sclk,
        rst: rst,
        rdloadn: Const(0),
        rdmove: Const(0),
        rddirection: Const(0),
        wrloadn: Const(0),
        wrmove: Const(0),
        wrdirection: Const(0),
        pause: w.pause,
        name: 'dqsbufm_$l',
      );
      final q = <Logic>[];
      for (var b = 0; b < 8; b++) {
        final pin = l * 8 + b;
        final dq = out('dq_${l}_$b');
        final o = Ecp5Oddrx2dqa(
          d0: dq[0],
          d1: dq[1],
          d2: dq[2],
          d3: dq[3],
          dqsw270: buf.dqsw270,
          sclk: sclk,
          eclk: eclk,
          rst: rst,
          name: 'dq_oddr_$pin',
        );
        final t = out('dqt_$l');
        final tsh = Ecp5Tshx2dqa(
          t0: t[0],
          t1: t[1],
          dqsw270: buf.dqsw270,
          sclk: sclk,
          eclk: eclk,
          rst: rst,
          name: 'dq_tsh_$pin',
        );
        final bb = Ecp5Bb(i: o.q, t: tsh.q, b: dqIo[pin], name: 'dq_bb_$pin');
        final dly = Ecp5Delayf(
          a: bb.o,
          loadn: w.dfLoadn,
          move: w.dfMove[pin],
          direction: w.dfDir[pin],
          name: 'dq_delayf_$pin',
        );
        final id = Ecp5Iddrx2dqa(
          d: dly.z,
          dqsr90: buf.dqsr90,
          rdpntr: buf.rdpntr,
          wrpntr: buf.wrpntr,
          eclk: eclk,
          sclk: sclk,
          rst: rst,
          name: 'dq_iddr_$pin',
        );
        q.add([id.q0, id.q1, id.q2, id.q3].rconcat());
      }
      groups.add([buf.datavalid, ...q].rconcat());
      final dqs = out('dqs_$l');
      final dqsO = Ecp5Oddrx2dqsb(
        d0: dqs[0],
        d1: dqs[1],
        d2: dqs[2],
        d3: dqs[3],
        dqsw: buf.dqsw,
        sclk: sclk,
        eclk: eclk,
        rst: rst,
        name: 'dqs_oddr_$l',
      );
      final dqsTq = out('dqst_$l');
      final dqsTsh = Ecp5Tshx2dqsa(
        t0: dqsTq[0],
        t1: dqsTq[1],
        dqsw: buf.dqsw,
        sclk: sclk,
        eclk: eclk,
        rst: rst,
        name: 'dqs_tsh_$l',
      );
      dqsBb <= Ecp5Bb(i: dqsO.q, t: dqsTsh.q, b: dqsIo[l], name: 'dqs_bb_$l').o;
      final dmS = out('dm_$l');
      dm.add(
        Ecp5Oddrx2dqa(
          d0: dmS[0],
          d1: dmS[1],
          d2: dmS[2],
          d3: dmS[3],
          dqsw270: buf.dqsw270,
          sclk: sclk,
          eclk: eclk,
          rst: rst,
          name: 'dm_oddr_$l',
        ).q,
      );
      bursts.add(buf.burstdet);
    }
    addOutput('ddr3_dm', width: lanes) <= dm.rconcat();
    inPins <= groups.rconcat();
    // Gearbox words: 33 bits per lane, older SCLK word low.
    final wide = gear.inWide;
    final qBits = <Logic>[];
    final dvBits = <Logic>[];
    for (var l = 0; l < lanes; l++) {
      for (var g = 0; g < 2; g++) {
        dvBits.add(wide[g * lanes * 33 + l * 33]);
      }
    }
    for (var l = 0; l < lanes; l++) {
      for (var b = 0; b < 8; b++) {
        for (var g = 0; g < 2; g++) {
          for (var j = 0; j < 4; j++) {
            qBits.add(wide[g * lanes * 33 + l * 33 + 1 + 4 * b + j]);
          }
        }
      }
    }
    w.qDq <= qBits.rconcat();
    w.qDv <= dvBits.rconcat();
    w.burst <= bursts.rconcat();
  }
}

/// SCLK side of [Ddr3PhyEcp5]. A controller word of [outWide] goes out in
/// two SCLK cycles, low half first. Two SCLK words of [inNarrow] come back
/// as one controller word, the older low.
///
/// SCLK (ECLKSYNCB and CLKDIVF) and the controller clock (PLL) have one
/// rate ratio but an unknown edge offset, so no path goes from one clock
/// to the other in one cycle. Each direction has a RAM of [depth] words,
/// written on the writer clock and read with no clock at a reader pointer
/// into a reader register. The writer sends its word count as a Gray code
/// through two flops. The reader starts on the newest word that count
/// shows, then reads one word per controller cycle, as fast as the writer
/// writes. So a word is read at least 1.5 controller cycles after it is
/// written, and written again more than 12 cycles after the read.
///
/// The SCLK side has an asynchronous reset, as SCLK has no edges while
/// [sreset] is high in the PHY init. The narrow output takes [outIdle] in
/// that reset, so the pins show the idle command. The RAM cells have no
/// reset.
class Ddr3Ecp5Gearbox extends Module {
  Logic get outNarrow => output('out_narrow');
  Logic get inWide => output('in_wide');

  /// Words of storage in each direction.
  static const int depth = 16;

  Ddr3Ecp5Gearbox(
    Logic clk,
    Logic sclk,
    Logic reset,
    Logic sreset, {
    required Logic outWide,
    required Logic inNarrow,
    required BigInt outIdle,
    super.name = 'ddr3_ecp5_gearbox',
  }) : super(
         definitionName: ddr3DefinitionName(
           'Ddr3Ecp5Gearbox',
           'o${outWide.width}_i${inNarrow.width}_z${outIdle.toRadixString(16)}',
         ),
       ) {
    clk = addInput('clk', clk);
    sclk = addInput('sclk', sclk);
    reset = addInput('reset', reset);
    sreset = addInput('sreset', sreset);
    outWide = addInput('out_wide', outWide, width: outWide.width);
    inNarrow = addInput('in_narrow', inNarrow, width: inNarrow.width);
    final cr = (reset | sreset).named('ctrl_reset');
    final ow = outWide.width;
    final h = ow ~/ 2;
    final iw = inNarrow.width;
    const aw = 4;
    const pw = aw + 1;
    Logic gray(Logic b) => b ^ (b >>> 1);
    Logic bin(Logic g) {
      final bits = <Logic>[];
      var acc = g[pw - 1];
      bits.add(acc);
      for (var i = pw - 2; i >= 0; i--) {
        acc = acc ^ g[i];
        bits.add(acc);
      }
      return bits.reversed.toList().rconcat();
    }

    // Out: the controller writes, SCLK reads.
    final wp = Logic(name: 'o_wp', width: pw);
    final wg = Logic(name: 'o_wg', width: pw);
    Sequential(clk, reset: cr, [wp < wp + 1, wg < gray(wp + 1)]);
    final s1 = Logic(name: 'o_sync1', width: pw);
    final s2 = Logic(name: 'o_sync2', width: pw);
    final run = Logic(name: 'o_run');
    final rp = Logic(name: 'o_rp', width: aw);
    final half = Logic(name: 'o_half');
    final o = Logic(name: 'o', width: h);
    final oram = Ddr3TrainRam(
      clk,
      width: ow,
      depth: depth,
      wrEn: ~cr,
      wrAddr: wp.getRange(0, aw),
      wrData: outWide,
      rdAddr: rp,
      name: 'out_ram',
    );
    final cur = oram.rdData;
    Sequential(
      sclk,
      reset: sreset,
      asyncReset: true,
      resetValues: {o: Const(outIdle, width: h)},
      [
        s1 < wg,
        s2 < s1,
        If.block([
          Iff(~run & s2.neq(0), [
            run < 1,
            rp < (bin(s2) - 1).getRange(0, aw),
            half < 0,
          ]),
          ElseIf(run, [
            o < mux<Logic>(half, cur.getRange(h), cur.getRange(0, h)),
            half < ~half,
            If(half, then: [rp < rp + 1]),
          ]),
        ]),
      ],
    );
    addOutput('out_narrow', width: h) <= o;

    // In: SCLK writes, the controller reads.
    final lo = Logic(name: 'i_lo', width: iw);
    final hh = Logic(name: 'i_half');
    final iwp = Logic(name: 'i_wp', width: pw);
    final iwg = Logic(name: 'i_wg', width: pw);
    Sequential(sclk, reset: sreset, asyncReset: true, [
      hh < ~hh,
      If(
        ~hh,
        then: [lo < inNarrow],
        orElse: [iwp < iwp + 1, iwg < gray(iwp + 1)],
      ),
    ]);
    final c1 = Logic(name: 'i_sync1', width: pw);
    final c2 = Logic(name: 'i_sync2', width: pw);
    final irun = Logic(name: 'i_run');
    final irp = Logic(name: 'i_rp', width: aw);
    final q = Logic(name: 'q', width: 2 * iw);
    final iram = Ddr3TrainRam(
      sclk,
      width: 2 * iw,
      depth: depth,
      wrEn: hh,
      wrAddr: iwp.getRange(0, aw),
      wrData: [lo, inNarrow].rconcat(),
      rdAddr: irp,
      name: 'in_ram',
    );
    Sequential(clk, reset: cr, [
      c1 < iwg,
      c2 < c1,
      If.block([
        Iff(~irun & c2.neq(0), [irun < 1, irp < (bin(c2) - 1).getRange(0, aw)]),
        ElseIf(irun, [q < iram.rdData, irp < irp + 1]),
      ]),
    ]);
    addOutput('in_wide', width: q.width) <= q;
  }
}

class _Wiring {
  final Map<String, List<Logic>> cmdWords;
  final List<Logic> dqD;
  final List<Logic> dmD;
  final List<Logic> dqsD;
  final List<Logic> dqT;
  final List<Logic> dqsT;
  final List<Logic> read;
  final List<Logic> rcsel;
  final Logic pause;
  final Logic uddcntln;
  final Logic freeze;
  final Logic stop;
  final Logic ddrReset;
  final Logic dllRst;
  final Logic dfLoadn;
  final List<Logic> dfMove;
  final List<Logic> dfDir;
  final Logic qDq;
  final Logic qDv;
  final Logic burst;
  final Logic dllLock;
  final Logic pllLock;

  _Wiring({
    required this.cmdWords,
    required this.dqD,
    required this.dmD,
    required this.dqsD,
    required this.dqT,
    required this.dqsT,
    required this.read,
    required this.rcsel,
    required this.pause,
    required this.uddcntln,
    required this.freeze,
    required this.stop,
    required this.ddrReset,
    required this.dllRst,
    required this.dfLoadn,
    required this.dfMove,
    required this.dfDir,
    required this.qDq,
    required this.qDv,
    required this.burst,
    required this.dllLock,
    required this.pllLock,
  });
}
