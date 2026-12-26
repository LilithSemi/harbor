/// A [Ddr3Controller] behind native fabric ports, on the DFI device bench,
/// with a traffic driver that checks every read against a reference memory.
library;

import 'dart:collection';
import 'dart:math';

import 'package:harbor/src/bus/axi4/axi4_exclusive.dart';
import 'package:harbor/src/bus/axi4/axi4_interface.dart';
import 'package:harbor/src/bus/axi4/axi4_memory_port.dart';
import 'package:harbor/src/bus/port/fabric_kind.dart';
import 'package:harbor/src/bus/port/memory_waist.dart';
import 'package:harbor/src/bus/port/register_waist.dart';
import 'package:harbor/src/bus/tilelink/tilelink_interface.dart';
import 'package:harbor/src/bus/tilelink/tilelink_memory_port.dart';
import 'package:harbor/src/bus/wishbone/wishbone_interface.dart';
import 'package:harbor/src/bus/wishbone/wishbone_memory_port.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_compact.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_controller.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_front.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_read_check.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_scheduler.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import 'ddr3_device_core.dart';
import 'ddr3_dfi_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_phy_ecp5_bench.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_waist_driver.dart';
import 'i2c_spd_model.dart';

/// One bench setup.
class Ddr3CoreSetup {
  final String name;
  final HarborDdrConfig config;
  final HarborFabricKind kind;

  /// The waists of the controller are the `up*` ports, with no native port
  /// in front, so a test can send requests that a port would not pass.
  final bool rawWaist;
  final int ratio;
  final int waistBits;
  final int idWidth;
  final int outstanding;
  final int readChannels;
  final int? sizeBytes;
  final bool exclusive;
  final bool mirror;
  final Ddr3Rtt rttNom;
  final Ddr3RttWr rttWr;

  /// tREFI in ps for the run, short so refresh runs often.
  final int tRefiPs;
  final Ddr3SchedConfig sched;
  final Ddr3FrontConfig front;

  /// The request path of the controller.
  final HarborDdr3Scheduler scheduler;
  final Set<int> phyupdAt;
  final bool phyupdStuck;
  final bool phyupdToggle;

  /// Run time geometry at reset. Null uses [config] and [size].
  final Ddr3Geometry? geometry;

  /// Device geometry of the model. Null uses [config].
  final Ddr3DeviceGeometry? device;

  /// Loads as (index, value) on the controller load port before `start`.
  /// Null leaves the controller with no load port.
  final List<(int, int)>? geoLoad;

  /// DFI cycles from `dfi_phyupd_req` to the latest `dfi_phyupd_ack`.
  final int tPhyupdResp;

  /// SPD image of the module on the I2C bus. When set, the controller reads
  /// it at [spdClockHz] before init. Null builds no SPD reader.
  final List<int>? spdImage;
  final int spdClockHz;
  final bool spdRequired;
  final bool fastInit;

  /// The controller sees SCL high whatever the bus does.
  final bool sclStuckHigh;
  final I2cSpdMode spdMode;

  /// Timings and geometry the device model uses when the SPD loads values
  /// other than the build ones. Null uses the build values.
  final Ddr3Timings? deviceTimings;
  final int? deviceRanks;

  /// Training options, or null for a build with no training.
  final Ddr3TrainConfig? train;

  /// PHY abilities on the DFI.
  final bool writeLeveling;
  final bool hasOdelay;
  final bool perBitRead;
  final bool perBitWrite;
  final int gateTaps;
  final int delayWidth;

  /// Pad timing, or null for ideal pads.
  final Ddr3PadParams? pads;

  /// Training steps to leave out, through [Ddr3SkipController].
  final Set<Ddr3CalState> trainSkip;

  /// A read check after calibration.
  final Ddr3ReadCheckConfig? readCheck;

  /// ZQCS period in ms, null for the controller default.
  final int? zqPeriodMs;

  /// The write data lead check of the trainer, off only to show a PHY with
  /// no lead fails.
  final bool trainLeadCheck;

  /// Write data lead on the DFI. Null uses the default.
  final int? wrdataLead;

  /// A 7-series PHY stand-in between the controller and the pads, or null
  /// for the DFI bench.
  final Ddr3PhyXilinxConfig? xilinx;
  final Ddr3PhyXilinxFault phyFault;

  /// True to cap the lane read round trips of the 7-series pad model at
  /// the maxRoundTripPs of [xilinx]. False keeps its wide spread.
  final bool capPads;

  /// An ECP5 PHY stand-in between the controller and the pads, or null.
  final Ddr3PhyEcp5Config? ecp5;
  final Ddr3PhyEcp5Fault ecp5Fault;

  /// Read round trip of every lane in tCK on the ECP5 pads, or null for a
  /// seeded one per lane.
  final double? ecp5RtTck;

  /// Seam spacing for the DFI bench: rank change and turnarounds.
  final int rankGap;
  final int rdWrGap;
  final int wrRdGap;

  /// Controller cycles to wait for the PHY at init.
  final int initReadyTimeout;

  const Ddr3CoreSetup(
    this.name, {
    required this.config,
    this.kind = HarborFabricKind.axi4,
    this.rawWaist = false,
    this.ratio = 4,
    this.waistBits = 32,
    this.idWidth = 1,
    this.outstanding = 4,
    this.readChannels = 1,
    this.sizeBytes,
    this.exclusive = false,
    this.mirror = false,
    this.rttNom = Ddr3Rtt.off,
    this.rttWr = Ddr3RttWr.off,
    this.tRefiPs = 1600000,
    this.sched = const Ddr3SchedConfig(),
    this.front = const Ddr3FrontConfig(),
    this.scheduler = HarborDdr3Scheduler.full,
    this.phyupdAt = const {},
    this.phyupdStuck = false,
    this.phyupdToggle = false,
    this.geometry,
    this.device,
    this.geoLoad,
    this.tPhyupdResp = 256,
    this.spdImage,
    this.spdClockHz = 200000,
    this.spdRequired = false,
    this.fastInit = true,
    this.sclStuckHigh = false,
    this.spdMode = I2cSpdMode.good,
    this.deviceTimings,
    this.deviceRanks,
    this.train,
    this.writeLeveling = false,
    this.hasOdelay = false,
    this.perBitRead = false,
    this.perBitWrite = false,
    this.gateTaps = 0,
    this.delayWidth = 8,
    this.pads,
    this.trainSkip = const {},
    this.readCheck,
    this.zqPeriodMs,
    this.trainLeadCheck = true,
    this.wrdataLead,
    this.xilinx,
    this.phyFault = Ddr3PhyXilinxFault.none,
    this.capPads = false,
    this.ecp5,
    this.ecp5Fault = Ddr3PhyEcp5Fault.none,
    this.ecp5RtTck,
    this.rankGap = 6,
    this.rdWrGap = 0,
    this.wrRdGap = 0,
    this.initReadyTimeout = 1 << 24,
  });

  bool get window => train?.runtimeTrainable ?? false;

  int get size =>
      geometry != null ? geometry!.sizeMb << 20 : sizeBytes ?? config.size;

  Ddr3Geometry get geo =>
      geometry ??
      Ddr3Geometry(
        colWidth: config.colWidth,
        rowWidth: config.rowWidth,
        ranks: config.ranks,
        sizeMb: size >> 20,
      );

  Ddr3Timings get timings => config.timings.copyWith(tRefi: tRefiPs);

  Ddr3DfiConfig get dfi => ecp5 != null
      ? Ddr3PhyEcp5.dfiFor(config, ecp5!)
      : xilinx != null
      ? _phyDfi(
          Ddr3PhyXilinx.dfiFor(
            config,
            xilinx!,
            writeLeveling: writeLeveling,
            wrdataLead: wrdataLead,
          ),
        )
      : Ddr3DfiConfig.fromConfig(
          config,
          ratio: ratio,
          tPhyupdResp: tPhyupdResp,
          writeLeveling: writeLeveling,
          hasOdelay: hasOdelay,
          perBitRead: perBitRead,
          perBitWrite: perBitWrite,
          gateTaps: gateTaps,
          delayWidth: delayWidth,
          wrdataLead: wrdataLead,
          rankGap: rankGap,
          rdWrGap: rdWrGap,
          wrRdGap: wrRdGap,
        );

  /// [c], with no turnaround gaps for the PHY fault that takes that.
  Ddr3DfiConfig _phyDfi(Ddr3DfiConfig c) =>
      phyFault != Ddr3PhyXilinxFault.noTurnaroundGap
      ? c
      : Ddr3DfiConfig(
          ratio: c.ratio,
          ranks: c.ranks,
          banks: c.banks,
          rowWidth: c.rowWidth,
          colWidth: c.colWidth,
          dataWidth: c.dataWidth,
          writeLeveling: c.writeLeveling,
          hasOdelay: c.hasOdelay,
          writePhase: c.writePhase,
          writePhaseTaps: c.writePhaseTaps,
          perBitRead: c.perBitRead,
          perBitWrite: c.perBitWrite,
          gateTaps: c.gateTaps,
          tphyWrlat: c.tphyWrlat,
          wrdataLead: c.wrdataLead,
          tphyRdlat: c.tphyRdlat,
          delayWidth: c.delayWidth,
          tUpdMax: c.tUpdMax,
          tPhyupdResp: c.tPhyupdResp,
          rankGap: c.rankGap,
          dlyAckMax: c.dlyAckMax,
        );

  HarborMemoryWaistConfig get waist => HarborMemoryWaistConfig(
    addressWidth: size.bitLength,
    dataWidth: waistBits,
    idWidth: idWidth,
    outstanding: kind == HarborFabricKind.wishbone ? 1 : outstanding,
  );
}

/// Native master and slave ports of the setup kind per waist, the master
/// waists on ports `up<k>_*`, and the controller on a DFI.
class Ddr3CoreTop extends BridgeModule {
  late final Ddr3Controller ctrl;

  Ddr3CoreTop(Ddr3CoreSetup t, Ddr3Dfi dfi)
    : super('Ddr3CoreTop_${t.name}', name: 'top') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('start', PortDirection.input);
    createPort('mirror', PortDirection.input);
    createPort('age_cap', PortDirection.input, width: t.sched.ageWidth);
    if (t.geoLoad != null) {
      createPort('load', PortDirection.input);
      createPort(
        'load_index',
        PortDirection.input,
        width: Ddr3Timers.indexWidth,
      );
      createPort(
        'load_value',
        PortDirection.input,
        width: Ddr3Timers.valueWidth,
      );
    }
    final clk = input('clk');
    final reset = input('reset');
    if (t.spdImage != null) {
      createPort('scl_pull', PortDirection.input);
      createPort('scl_force', PortDirection.input);
      createPort('sda_pull', PortDirection.input);
    }
    final cfg = t.waist;
    final excl = t.exclusive
        ? HarborAxi4Exclusive([(0, 1 << cfg.idWidth)], granuleBytes: 16)
        : null;
    final downs = <HarborMemoryWaist>[];
    for (var k = 0; k < t.readChannels; k++) {
      final up = HarborMemoryWaist(cfg);
      final down = HarborMemoryWaist(cfg);
      if (t.rawWaist) {
        exposeWaist(this, down, 'up$k', PairRole.consumer);
        downs.add(down);
        continue;
      }
      switch (t.kind) {
        case HarborFabricKind.axi4:
          final link = Axi4Interface(
            addressWidth: cfg.addressWidth,
            dataWidth: cfg.dataWidth,
            idWidth: cfg.idWidth,
          );
          HarborAxi4MemoryMaster(clk: clk, reset: reset, waist: up, axi: link);
          HarborAxi4MemorySlave(
            clk: clk,
            reset: reset,
            axi: link,
            waist: down,
            exclusive: k == 0 ? excl : null,
          );
        case HarborFabricKind.tilelink:
          final link = TileLinkInterface(harborTileLinkMemoryConfig(cfg));
          HarborTileLinkMemoryMaster(
            clk: clk,
            reset: reset,
            waist: up,
            tl: link,
          );
          HarborTileLinkMemorySlave(
            clk: clk,
            reset: reset,
            tl: link,
            waist: down,
          );
        case HarborFabricKind.wishbone:
          final link = WishboneInterface(harborWishboneMemoryConfig(cfg));
          HarborWishboneMemoryMaster(
            clk: clk,
            reset: reset,
            waist: up,
            wb: link,
          );
          HarborWishboneMemorySlave(
            clk: clk,
            reset: reset,
            wb: link,
            waist: down,
          );
      }
      exposeWaist(this, up, 'up$k', PairRole.consumer);
      downs.add(down);
    }
    final Ddr3Dfi d;
    Module? xPhy;
    if (t.ecp5 != null) {
      d = Ddr3Dfi(dfi.config);
      final phy = Ddr3PhyEcp5(
        clk,
        reset,
        dfi: d,
        config: t.ecp5!,
        standIn: true,
        fault: t.ecp5Fault,
      );
      _simPorts(phy);
    } else if (t.xilinx == null) {
      d = dfi.clone()
        ..connectIO(
          this,
          dfi,
          inputTags: {PairDirection.fromProvider},
          outputTags: {PairDirection.fromConsumer},
        );
    } else {
      d = Ddr3Dfi(dfi.config);
      final phy = Ddr3PhyXilinx(
        clk,
        reset,
        dfi: d,
        config: t.xilinx!,
        standIn: true,
        fault: t.phyFault,
      );
      _simPorts(phy);
      xPhy = phy;
    }
    HarborRegisterWaist? win;
    if (t.window) {
      win = HarborRegisterWaist(addressWidth: 6, dataWidth: 32);
      createPort('win_addr', PortDirection.input, width: 6);
      createPort('win_wdata', PortDirection.input, width: 32);
      createPort('win_stb', PortDirection.input);
      createPort('win_we', PortDirection.input);
      createPort('win_sel', PortDirection.input, width: 4);
      win.addr <= input('win_addr');
      win.wdata <= input('win_wdata');
      win.stb <= input('win_stb');
      win.we <= input('win_we');
      win.sel <= input('win_sel');
    }
    final busScl = Logic(name: 'bus_scl');
    final busSda = Logic(name: 'bus_sda');
    ctrl =
        (t.trainSkip.isEmpty && t.trainLeadCheck
        ? Ddr3Controller.new
        : _skip(t.trainSkip, t.trainLeadCheck))(
          clk,
          reset,
          start: input('start'),
          mirror: input('mirror'),
          ageCap: input('age_cap'),
          dfi: d,
          waists: downs,
          preset: t.timings.clocks(),
          tCkPs: t.config.tCkPs,
          geometry: t.geo,
          fastInit: t.fastInit,
          rttNom: t.rttNom,
          rttWr: t.rttWr,
          sched: t.sched,
          frontConfig: t.front,
          kind: t.scheduler,
          load: t.geoLoad == null ? null : input('load'),
          loadIndex: t.geoLoad == null ? null : input('load_index'),
          loadValue: t.geoLoad == null ? null : input('load_value'),
          spd: t.spdImage == null ? null : t.config.spd,
          spdSimClockHz: t.spdImage == null ? null : t.spdClockHz,
          spdRequired: t.spdRequired,
          sclIn: t.spdImage == null ? null : busScl | input('scl_force'),
          sdaIn: t.spdImage == null ? null : busSda,
          train: t.train,
          trainWindow: win,
          initReadyTimeout: t.initReadyTimeout,
          phyInitTimeout: xPhy?.output('phy_init_timeout'),
          phyIdelayRdy: xPhy?.output('phy_idelay_rdy'),
          readCheck: t.readCheck,
          zqPeriodMs: t.zqPeriodMs,
        );
    for (final e in ctrl.outputs.entries) {
      if (e.key.startsWith('rdchk_') ||
          e.key == 'cal_desk_eye' ||
          e.key == 'cal_desk_beat' ||
          e.key == 'cal_stress_pass') {
        addOutput(e.key, width: e.value.width) <= e.value;
      }
    }
    if (win != null) {
      addOutput('win_rdata', width: 32) <= win.rdata;
      addOutput('win_ack') <= win.ack;
      addOutput('win_err') <= win.err;
    }
    if (t.train != null) {
      for (final n in [
        'cal_done',
        'cal_failed',
        'cal_state',
        'cal_attempts',
        'cal_phyupd_ignored',
        'cal_fail_code',
        'cal_fail_lane',
        'cal_fail_rank',
        'cal_lane_pass',
        'cal_lane_done',
        'cal_lane_code',
        'cal_lane_wlat',
        'cal_lane_taps',
        'cal_lane_deskew_pass',
        'cal_lane_wphase_both',
        'cal_wlane_lo',
        'cal_wlane_len',
        'cal_wlane_bits',
        'cal_wlane_word',
        'cal_rd_valid_count',
        'cal_wlane_rd_count',
        'train_refresh_debt',
      ]) {
        addOutput(n, width: ctrl.output(n).width) <= ctrl.output(n);
      }
    }
    if (t.spdImage != null) {
      busScl <= ~(ctrl.output('i2c_scl_oe') | input('scl_pull'));
      busSda <= ~(ctrl.output('i2c_sda_oe') | input('sda_pull'));
      for (final n in [
        'spd_done',
        'spd_status',
        'spd_bus_err',
        'mux_reset_n',
      ]) {
        addOutput(n, width: ctrl.output(n).width) <= ctrl.output(n);
      }
      addOutput('bus_scl') <= busScl;
      addOutput('bus_sda') <= busSda;
    }
    for (final n in [
      'init_done',
      'init_failed',
      'geo_ok',
      'load_err',
      'refresh_debt',
      'queue_count',
      'sched_err',
      'sched_err_cause',
      'mode_write',
      'urgent',
      'mr0',
      'mr1',
      'mr2',
      'mr3',
      'rd_cmd_count',
      'wr_cmd_count',
      'dbg_first_act',
      'dbg_first_rd',
      'dbg_cas_no_row',
    ]) {
      addOutput(n, width: ctrl.output(n).width) <= ctrl.output(n);
    }
  }
}

extension on Ddr3CoreTop {
  /// The `sim_*` and `phy_*` ports of a stand-in [phy] on this top.
  void _simPorts(Module phy) {
    for (final i in phy.inputs.values) {
      if (!i.name.startsWith('sim_')) continue;
      createPort(i.name, PortDirection.input, width: i.width);
      i.srcConnection! <= input(i.name);
    }
    for (final o in phy.outputs.values) {
      if (!o.name.startsWith('sim_') && !o.name.startsWith('phy_')) {
        continue;
      }
      addOutput(o.name, width: o.width) <= o;
    }
  }
}

/// [Ddr3SkipController.new] with [skip] bound.
Ddr3Controller Function(
  Logic clk,
  Logic reset, {
  required Logic start,
  required Logic mirror,
  required Logic ageCap,
  required Ddr3Dfi dfi,
  required List<HarborMemoryWaist> waists,
  required Ddr3Clocks preset,
  required int tCkPs,
  required Ddr3Geometry geometry,
  bool fastInit,
  Ddr3Rtt rttNom,
  Ddr3RttWr rttWr,
  Ddr3SchedConfig sched,
  Ddr3FrontConfig frontConfig,
  HarborDdr3Scheduler kind,
  Logic? load,
  Logic? loadIndex,
  Logic? loadValue,
  Ddr3SpdSource? spd,
  int? spdSimClockHz,
  Logic? sclIn,
  Logic? sdaIn,
  bool spdRequired,
  Ddr3TrainConfig? train,
  HarborRegisterWaist? trainWindow,
  int initReadyTimeout,
  Logic? phyInitTimeout,
  Logic? phyIdelayRdy,
  Ddr3ReadCheckConfig? readCheck,
  int? zqPeriodMs,
})
_skip(Set<Ddr3CalState> skip, bool leadCheck) =>
    (
      clk,
      reset, {
      required start,
      required mirror,
      required ageCap,
      required dfi,
      required waists,
      required preset,
      required tCkPs,
      required geometry,
      fastInit = false,
      rttNom = Ddr3Rtt.off,
      rttWr = Ddr3RttWr.off,
      sched = const Ddr3SchedConfig(),
      frontConfig = const Ddr3FrontConfig(),
      kind = HarborDdr3Scheduler.full,
      load,
      loadIndex,
      loadValue,
      spd,
      spdSimClockHz,
      sclIn,
      sdaIn,
      spdRequired = false,
      train,
      trainWindow,
      initReadyTimeout = 1 << 24,
      phyInitTimeout,
      phyIdelayRdy,
      readCheck,
      zqPeriodMs,
    }) => Ddr3SkipController(
      clk,
      reset,
      skip: skip,
      leadCheck: leadCheck,
      start: start,
      mirror: mirror,
      ageCap: ageCap,
      dfi: dfi,
      waists: waists,
      preset: preset,
      tCkPs: tCkPs,
      geometry: geometry,
      fastInit: fastInit,
      rttNom: rttNom,
      rttWr: rttWr,
      sched: sched,
      frontConfig: frontConfig,
      kind: kind,
      load: load,
      loadIndex: loadIndex,
      loadValue: loadValue,
      spd: spd,
      spdSimClockHz: spdSimClockHz,
      sclIn: sclIn,
      sdaIn: sdaIn,
      spdRequired: spdRequired,
      train: train,
      trainWindow: trainWindow,
      initReadyTimeout: initReadyTimeout,
      phyInitTimeout: phyInitTimeout,
      phyIdelayRdy: phyIdelayRdy,
      readCheck: readCheck,
      zqPeriodMs: zqPeriodMs,
    );

/// A controller whose training leaves out [skip], for tests that prove a
/// step is needed.
class Ddr3SkipController extends Ddr3Controller {
  final Set<Ddr3CalState> skip;
  final bool leadCheck;

  Ddr3SkipController(
    super.clk,
    super.reset, {
    required this.skip,
    this.leadCheck = true,
    required super.start,
    required super.mirror,
    required super.ageCap,
    required super.dfi,
    required super.waists,
    required super.preset,
    required super.tCkPs,
    required super.geometry,
    super.fastInit,
    super.rttNom,
    super.rttWr,
    super.sched,
    super.frontConfig,
    super.kind,
    super.load,
    super.loadIndex,
    super.loadValue,
    super.spd,
    super.spdSimClockHz,
    super.sclIn,
    super.sdaIn,
    super.spdRequired,
    super.train,
    super.trainWindow,
    super.initReadyTimeout,
    super.phyInitTimeout,
    super.phyIdelayRdy,
    super.readCheck,
    super.zqPeriodMs,
  });

  @override
  Set<Ddr3CalState> get trainSkip => skip;

  @override
  bool get trainLeadCheck => leadCheck;
}

/// A running bench.
class Ddr3CoreRun {
  final Ddr3CoreSetup t;
  final Sim s;
  final Ddr3BenchView bench;

  /// The DFI bench of a run without a PHY.
  Ddr3DfiDeviceBench get dfiBench => bench as Ddr3DfiDeviceBench;
  final Ddr3DeviceCore device;
  final Random rng;
  final List<String> errors = [];
  late final List<WaistRequester> req;

  /// The I2C bus model, when the setup has an SPD image.
  I2cSpdModel? spdModel;

  /// Reference memory by bus word, 0 by default like the device.
  final Map<int, int> golden = {};

  int maxDebt = 0;

  /// Largest training refresh debt seen.
  int maxTrainDebt = 0;

  /// Pad timing, when the setup has one.
  Ddr3PadModel? pads;

  /// Cycles the bank queues took to drain at [finish].
  int lastDrain = 0;

  /// Read beats checked, and those with a value other than 0.
  int checkedBeats = 0;
  int liveBeats = 0;
  int initCycle = 0;

  /// Cycles from init done to the end of training.
  int trainCycles = 0;

  Ddr3CoreRun._(this.t, this.s, this.bench, this.device, this.rng);

  int get busBytes => t.waistBits ~/ 8;

  static Future<Ddr3CoreRun> start(
    Ddr3CoreSetup t, {
    int seed = 1,
    int ageCap = 255,
    double idle = 0.1,
    double stall = 0.3,
    bool waitInit = true,
    int initLimit = 20000,
    void Function(Ddr3CoreRun r)? setup,
  }) async {
    final dfi = Ddr3Dfi(t.dfi);
    final top = Ddr3CoreTop(t, dfi);
    final clk = SimpleClockGenerator(10).clk;
    final s = Sim(top, clk: clk);
    final device = Ddr3DeviceCore(
      t.device ?? Ddr3DeviceGeometry.fromConfig(t.config),
      t.deviceTimings ?? t.timings,
      ranks: t.deviceRanks ?? t.config.ranks,
      powerUpResetCycles: 64,
      resetToCkeCycles: 64,
      sharedZq: true,
      wlJitterPs: t.pads?.wlJitterPs ?? 0,
      wlSeed: seed,
    )..mirrorOddRanks = t.mirror;
    final xilinx = t.xilinx;
    final ecp5 = t.ecp5;
    final Ddr3BenchView bench = ecp5 != null
        ? Ddr3Ecp5PinBench(clk, top, t.dfi, ecp5, device)
        : xilinx == null
        ? Ddr3DfiDeviceBench(
            clk,
            dfi,
            device,
            phyupdAt: t.phyupdAt,
            phyupdStuck: t.phyupdStuck,
            phyupdToggle: t.phyupdToggle,
          )
        : Ddr3XilinxPinBench(clk, top, t.dfi, xilinx, device);
    final run = Ddr3CoreRun._(t, s, bench, device, Random(seed));
    if (bench is Ddr3Ecp5PinBench) {
      final pads = Ddr3Ecp5PadModel(
        t.dfi,
        tCkPs: t.config.tCkPs,
        p: t.pads ?? const Ddr3PadParams(),
        seed: seed,
        rtTck: t.ecp5RtTck,
      )..bindDevice(device);
      bench.pads = pads;
      run.pads = pads;
    } else if (bench is Ddr3XilinxPinBench) {
      final pads = Ddr3XilinxPadModel(
        t.dfi,
        tCkPs: t.config.tCkPs,
        p: t.pads ?? const Ddr3PadParams(),
        taps: t.train?.taps ?? 32,
        seed: seed,
        roundTripCapPs: t.capPads ? t.xilinx!.maxRoundTripPs : null,
      )..bindDevice(device);
      bench.pads = pads;
      run.pads = pads;
    } else if (t.pads != null) {
      run.pads = Ddr3PadModel(
        t.dfi,
        tCkPs: t.config.tCkPs,
        p: t.pads!,
        taps: t.train?.taps ?? 32,
        seed: seed,
      )..attach(bench as Ddr3DfiDeviceBench, device);
    }
    setup?.call(run);
    if (t.spdImage != null) {
      final spd = t.config.spd!;
      final model = I2cSpdModel(
        scl: top.output('bus_scl'),
        sda: top.output('bus_sda'),
        muxResetN: top.output('mux_reset_n'),
        image: t.spdImage!,
        muxAddr: spd.muxAddr!,
        spdAddr: spd.i2cAddr,
        muxChannel: spd.muxChannel!,
        mode: t.spdMode,
        aborted: t.sclStuckHigh
            ? () => top.output('spd_bus_err').value == LogicValue.one
            : null,
        nsPerUnit: 1000000000 ~/ t.spdClockHz ~/ 10,
      );
      top.input('sda_pull').srcConnection! <= model.sdaLow;
      top.input('scl_pull').srcConnection! <= model.sclLow;
      run.spdModel = model;
    }
    run.req = [
      for (var k = 0; k < t.readChannels; k++)
        WaistRequester(
          s,
          'up$k',
          run.rng,
          errors: run.errors,
          idle: idle,
          stall: stall,
        ),
    ];
    final loads = t.geoLoad;
    var falls = 0;
    s.onFall(() {
      if (loads != null) {
        final n = falls++;
        final ld = n < loads.length;
        s.set('load', ld ? 1 : 0);
        s.set('load_index', ld ? loads[n].$1 : 0);
        s.set('load_value', ld ? loads[n].$2 : 0);
      }
      s.set('start', loads == null || falls > loads.length ? 1 : 0);
      s.set('mirror', t.mirror ? 1 : 0);
      if (t.sclStuckHigh) s.set('scl_force', 1);
      s.set('age_cap', ageCap);
      if (t.train != null) {
        final td = top.output('train_refresh_debt').value;
        if (td.isValid) {
          for (var r = 0; r < t.config.ranks; r++) {
            final v = td.getRange(4 * r, 4 * r + 4).toInt();
            if (v > run.maxTrainDebt) run.maxTrainDebt = v;
          }
        }
      }
      final debt = top.output('refresh_debt').value;
      if (debt.isValid) {
        for (var r = 0; r < t.config.ranks; r++) {
          maxOf(run, debt.getRange(4 * r, 4 * r + 4).toInt());
        }
      }
    });
    await s.start();
    Simulator.setMaxSimTime(1 << 40);
    if (!waitInit) return run;
    await waitUntil(s, () => run.high('init_done'), limit: initLimit);
    run.initCycle = bench.cycle;
    return run;
  }

  static void maxOf(Ddr3CoreRun r, int v) {
    if (v > r.maxDebt) r.maxDebt = v;
  }

  bool high(String port) => s.dut.output(port).value == LogicValue.one;

  int out(String port) => s.dut.output(port).value.toInt();

  /// Words a burst touches.
  Set<int> words(Burst b) => {
    for (final a in beatAddrs(b.addr, b.len, b.size, b.burst)) a ~/ busBytes,
  };

  int _read(int word) => golden[word] ?? 0;

  void _write(int word, int data, int strb) {
    var v = _read(word);
    for (var i = 0; i < busBytes; i++) {
      if (strb >> i & 1 == 1) {
        final m = 0xff << (8 * i);
        v = (v & ~m) | (data & m);
      }
    }
    golden[word] = busBytes == 8 ? v : v & ((1 << (8 * busBytes)) - 1);
  }

  /// Sends [items] as (waist, burst) and checks each read beat. A burst
  /// waits while it touches a word that an earlier burst in flight writes,
  /// or a word an earlier read in flight reads when it writes. At most
  /// [inFlight] bursts are in flight per waist.
  Future<void> drive(
    Iterable<(int, Burst)> items, {
    int inFlight = 8,
    int limit = 30000,
  }) async {
    final pending = Queue.of(items);
    // Only waists with items here are tracked, so a test may drive other
    // waists by hand at the same time.
    final mine = {for (final (k, _) in pending) k};
    final wrWords = <int, int>{};
    final rdWords = <int, int>{};
    final live = <(int, Burst, bool, int)>[];
    final wrQ = [for (final _ in req) <int, Queue<int>>{}];
    final seenB = [for (final q in req) q.writeResp.length];
    final startB = List.of(seenB);
    final want = [for (final _ in req) <int, List<(int, int, int, int)>>{}];
    var cycles = 0;

    void add(Map<int, int> m, Set<int> ws, int d) {
      for (final w in ws) {
        final v = (m[w] ?? 0) + d;
        if (v == 0) {
          m.remove(w);
        } else {
          m[w] = v;
        }
      }
    }

    bool doneOf((int, Burst, bool, int) e) {
      final (k, b, _, idx) = e;
      if (!b.write) {
        final r = req[k].readResp[idx];
        return r.isNotEmpty && r.last.$4 == 1;
      }
      return idx < 0;
    }

    while (pending.isNotEmpty || live.isNotEmpty) {
      if (++cycles > limit) {
        errors.add('traffic did not finish in $limit cycles');
        return;
      }
      await s.cycles(1);
      if (bench.violation != null) return;
      for (final k in mine) {
        while (seenB[k] < req[k].writeResp.length) {
          final id = req[k].writeResp[seenB[k]].$1;
          seenB[k]++;
          final q = wrQ[k][id];
          if (q == null || q.isEmpty) {
            errors.add('WRESP for id $id with no write');
            continue;
          }
          final i = q.removeFirst();
          final j = live.indexWhere((e) => e.$4 == i && e.$2.write);
          if (j >= 0) live[j] = (live[j].$1, live[j].$2, live[j].$3, -1);
        }
      }
      live.removeWhere((e) {
        if (!doneOf(e)) return false;
        final ws = e.$3 ? <int>{} : words(e.$2);
        add(e.$2.write ? wrWords : rdWords, ws, -1);
        return true;
      });
      if (pending.isEmpty) continue;
      final (k, b) = pending.first;
      if (live.where((e) => e.$1 == k).length >= inFlight) continue;
      final err = b.addr >= t.size;
      final ws = err ? <int>{} : words(b);
      if (ws.any(wrWords.containsKey) ||
          (b.write && ws.any(rdWords.containsKey))) {
        continue;
      }
      pending.removeFirst();
      final addrs = beatAddrs(b.addr, b.len, b.size, b.burst);
      if (b.write) {
        if (!err) {
          for (var i = 0; i < b.beats; i++) {
            _write(addrs[i] ~/ busBytes, b.data[i], b.strb[i]);
          }
        }
        final i = req[k].writes.length;
        wrQ[k].putIfAbsent(b.id, Queue.new).add(i);
        want[k][-1 - i] = [(b.id, err ? 1 : 0, 0, 0)];
        live.add((k, b, err, i));
      } else {
        final i = req[k].reads.length;
        want[k][i] = [
          for (var j = 0; j < b.beats; j++)
            (
              b.id,
              err ? 0 : _read(addrs[j] ~/ busBytes),
              err ? 1 : 0,
              j == b.len ? 1 : 0,
            ),
        ];
        live.add((k, b, err, i));
      }
      add(b.write ? wrWords : rdWords, ws, 1);
      req[k].send(b);
    }
    for (final k in mine) {
      final r = req[k];
      for (var i = 0; i < r.reads.length; i++) {
        final w = want[k][i];
        if (w == null) continue;
        checkedBeats += w.length;
        liveBeats += w.where((e) => e.$2 != 0).length;
        if (r.readResp[i].toString() != w.toString()) {
          errors.add(
            'waist $k ${r.reads[i]}: got ${_hex(r.readResp[i])} '
            'want ${_hex(w)}',
          );
          if (errors.length > 5) return;
        }
      }
      final wantB = [
        for (var i = 0; i < r.writes.length; i++)
          if (want[k][-1 - i] case final w?) (w[0].$1, w[0].$2),
      ];
      final gotB = r.writeResp.sublist(startB[k]);
      // Per ID order: compare each ID's sequence.
      for (final id in {...wantB.map((e) => e.$1)}) {
        final a = wantB.where((e) => e.$1 == id).toList().toString();
        final g = gotB.where((e) => e.$1 == id).toList().toString();
        if (a != g) errors.add('WRESP id $id: got $g want $a');
      }
    }
  }

  static String _hex(List<(int, int, int, int)> l) => [
    for (final e in l) '(${e.$1},${e.$2.toRadixString(16)},${e.$3},${e.$4})',
  ].join(' ');

  /// Byte address of burst [rank], [bank], [row], [col].
  int at(int rank, int bank, int row, int col) => Ddr3AddressMap(
    t.dfi,
    colWidth: t.geo.colWidth,
    rowWidth: t.geo.rowWidth,
    ranks: t.geo.ranks,
  ).encode(rank, bank, row, col);

  /// Commands after init, by op.
  Map<Ddr3Op, int> opCounts() {
    final m = <Ddr3Op, int>{};
    for (final (slot, c) in bench.commands) {
      if (slot < initCycle * t.ratio) continue;
      m[c.op] = (m[c.op] ?? 0) + 1;
    }
    return m;
  }

  /// Ends the run: checks the model and stops the simulation.
  Future<void> finish() async {
    var n = 0;
    while (out('queue_count') != 0) {
      if (++n == 4000) {
        errors.add('bank queues did not drain');
        break;
      }
      await s.cycles(1);
    }
    lastDrain = n;
    await s.cycles(64);
    bench.finish();
    await s.stop();
    final v = bench.violation;
    if (v != null) {
      errors.add('$v');
      errors.add(
        bench.commands
            .where((e) => (e.$1 - v.cycle).abs() < 48)
            .map((e) => '${e.$1}: ${e.$2}')
            .join('\n'),
      );
    }
  }
}
