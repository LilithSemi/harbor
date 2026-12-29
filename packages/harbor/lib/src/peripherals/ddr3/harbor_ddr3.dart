/// SoC wrapper for the DDR3 controller: native memory slave ports, the
/// controller, a board PHY and the pads.
library;

import 'package:meta/meta.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../../arith/fpu_config.dart' show harborStableDefinitionName;
import '../../bus/bus_exports.dart';
import '../../soc/acpi.dart';
import '../../soc/board_zon.dart'
    show HarborMemoryFormFactor, HarborMemoryInfo, HarborMemoryKind;
import '../../soc/device_tree.dart';
import '../../soc/idelay_ctrl.dart';
import '../../soc/svd.dart';
import '../../soc/target.dart';
import '../ddr3_performance_monitor.dart';
import '../memory_waist_beats.dart';
import '../sim_dram.dart';
import 'ddr3_compact.dart';
import 'ddr3_config.dart';
import 'ddr3_controller.dart';
import 'ddr3_debug_mux.dart';
import 'ddr3_dram_store.dart';
import 'ddr3_dfi.dart';
import 'ddr3_jedec.dart';
import 'ddr3_phy_ecp5.dart';
import 'ddr3_phy_xilinx.dart';
import 'ddr3_sim_device.dart';
import 'ddr3_spd_info.dart' show Ddr3SpdInfo;
import 'ddr3_timers.dart';
import 'harbor_ddr3_board.dart';

export 'ddr3_compact.dart' show HarborDdr3Scheduler;
export 'ddr3_debug_mux.dart' show HarborDdr3DebugEntry;
export 'ddr3_front.dart' show Ddr3MaskedFill;
export 'ddr3_read_check.dart' show Ddr3ReadCheck, Ddr3ReadCheckConfig;
export 'harbor_ddr3_board.dart';

/// SoC wrapper for the DDR3 controller.
///
///   bus (clk, memory slave port of [protocol], [outstanding] in flight)
///     -> port layer crossing to `ddr_clk`
///     -> [Ddr3Controller] -> board PHY -> `sdram_*` pads
///
/// The controller runs on `ddr_clk`, CK / 4, with `ddr_reset`. The native
/// ports run on `clk` and `reset`, the fabric clock. A port layer crossing
/// joins the two, so a SoC may drive both from one clock. `ddr_reset` may
/// come from another clock domain: the device side goes into reset at once
/// and leaves it on the second `ddr_clk` rising edge after `ddr_reset`
/// falls. With [sameClock]
/// on a hardware target the module has no `ddr_clk` and no `ddr_reset`: the
/// controller, the PHY control logic and the training window run on `clk`
/// and `reset`, and no crossing is built. Then `clk` must be the controller
/// clock of the DDR3 clock tree, and `reset` must be synchronous to it.
///
/// Writes are not posted: a write response comes when the WR command and
/// the write data of every burst of the write are on the DFI. Each port
/// answers in acceptance order per direction. The ports are `bus`, and
/// `bus_r1` and up with [readChannels] over 1. Those are read only AXI4
/// ports, and a write to one ends with an error response.
///
/// The Arty S7 board defaults to the compact in-order scheduler
/// ([HarborDdr3Scheduler.compact]): one burst at the DRAM at a time, with
/// less bandwidth. `scheduler: HarborDdr3Scheduler.full` gives the full path.
///
/// The PHY comes from [board]. A 7-series board has the inputs
/// `ddr_ck_fast`, `ddr_ck90_fast` and `ddr_idelay_ref`, from
/// [buildXilinxDdr3ClockTree]. With [Ddr3PhyXilinxConfig.alignedDqClkDiv] it
/// also has `ddr_clkdiv90_fast`, which [HarborSoC] connects to
/// [XilinxDdr3Clocks.ddrClkDiv90]. An ECP5 board has `ddr_ck_fast` and
/// `ddr_locked`, from [buildEcp5Ddr3ClockTree]. The pads are `sdram_ck`,
/// `sdram_ck_n`, `sdram_cke`, `sdram_cs_n`, `sdram_ras_n`, `sdram_cas_n`,
/// `sdram_we_n`, `sdram_ba`, `sdram_addr`, `sdram_dm`, `sdram_dq`,
/// `sdram_dqs`, `sdram_odt` and `sdram_reset_n`, and on a 7-series board
/// `sdram_dqs_n`. On ECP5 `sdram_ck_n` has its own ODDRX2F cell with the
/// inverse pattern, and `sdram_dqs` is a differential pad. `sdram_ck`,
/// `sdram_cke`, `sdram_cs_n` and `sdram_odt` have one bit per rank. A
/// [HarborDdrConfig] with no [HarborDdrConfig.chipSelect] has no `sdram_cs_n`.
///
/// On a [HarborSimTarget] the controller and PHY are replaced by a
/// [HarborSimDram] on the bus, or by the `mem_*` ports with [simExternalMem].
/// That build has the ports `clk`, `reset`, `ddr_clk` and `ddr_reset` (the
/// last two unused) and the status outputs `bus_error`, `init_done` (1),
/// `init_failed` (0), `cal_done` (1) and `cal_failed` (0).
///
/// With [fastSim] a [Ddr3SimDevice] takes the place of the PHY and the pads.
/// The wrapper then has no clock tree inputs and no pads, trains nothing and
/// reports `cal_done`. With [phyStandIn] the PHY has no primitives. The
/// wrapper then has the `sim_*` ports of the PHY in place of the pads, for a
/// bench that models the primitives.
///
/// A 7-series PHY with primitives and [idelayCtrl] false builds no
/// IDELAYCTRL and has no `ddr_idelay_ref`. It gives
/// [HarborIdelayCtrlUser.rstPort] and takes [HarborIdelayCtrlUser.rdyPort],
/// and [HarborSoC] connects them to its IDELAYCTRL.
///
/// When [HarborDdrConfig.spd] is set and [useSpd] is true the controller
/// reads the module SPD over the I2C lines `i2c_scl_in`, `i2c_sda_in`,
/// `i2c_scl_oe`, `i2c_sda_oe` (open drain, high pulls low) and `mux_reset_n`.
///
/// With [Ddr3TrainConfig.runtimeTrainable] in the board the training
/// register window is the bus slave `train`, at [trainBase]. A build that
/// reads the SPD has the bus slave `spd_info` at [spdInfoBase], with the SPD
/// results for firmware ([Ddr3SpdInfo]). With either slave the DRAM loses
/// its last [trainReserve] bytes: [usableSize] is the DRAM size less those
/// bytes. [HarborSoC.addPeripheral] maps both slaves.
///
/// Status outputs are the ones of [Ddr3Controller], and the PHY ones:
/// `phy_idelay_rdy`, `phy_rdy_lost`, `phy_init_timeout`,
/// `phy_rank_fifo_err`, `phy_dly_overlap` and `phy_wr_dly_overlap` on a
/// 7-series board, `phy_init_err`, `phy_dll_lock`,
/// `phy_dll_lost`, `phy_pll_lost`, `phy_upd_timeout`, `phy_rd_fifo_err` and
/// `phy_rd_underflow` on an ECP5 board. `bus_error` is sticky.
///
/// A Wishbone build also has the sticky `bus_write_error`: a master left a
/// write burst early and its error response had no beat to end with ERR.
/// That response also sets `bus_error`.
///
/// A trained build with [Ddr3TrainConfig.deskewDump] or
/// [Ddr3PhyXilinxConfig.deskewDump] has a diagnostic read port in place of
/// the wide diagnostics in [debugMap]: the input `dbg_sel` ([debugSelWidth]
/// bits), a word index, and the output `dbg_data` (32 bits), a flop. Both
/// are on the controller clock (`ddr_clk`, or `clk` with [sameClock]).
/// `dbg_sel` goes through two flops, so it can come from another clock if it
/// is stable for [debugLatency] controller clocks before the read.
/// [HarborSoC] ties a `dbg_sel` that nothing drives to 0 at build.
/// `dbg_data` shows the word of `dbg_sel` [debugLatency] controller clocks
/// after `dbg_sel` changes, and holds it while `dbg_sel` and the source do
/// not change. One word is from one clock, but the words of one signal are
/// not: a signal that changes between two word reads gives a torn value.
/// Training changes the taps and eyes, and each write burst changes
/// `phy_dbg_wr_last`.
class HarborDdr3 extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborSystemMemoryProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborBusErrorSource,
        HarborSimModelProvider,
        HarborSecondarySlaveProvider
    implements HarborIdelayCtrlUser {
  /// The memory part.
  final HarborDdrConfig config;

  /// PHY, training and termination options.
  final HarborDdr3Board board;

  /// Base address in the SoC memory map.
  final int baseAddress;

  /// Controller clock in Hz, for the device tree. The controller clock
  /// itself is `ddr_clk`. When the SoC knows the real rate of that clock, it
  /// must be that rate rounded to a whole number of Hz.
  final int clockHz;

  /// Build target. A [HarborSimTarget] builds the host simulation memory.
  final HarborDeviceTarget? target;

  /// CK period in ps. The JEDEC times convert to clocks at this period.
  final int ckPeriodPs;

  /// The CK rate in MHz that the clock tree realises, or null. When set,
  /// [ckPeriodPs] is its period rounded down, since a tree may give a CK
  /// a little above the request.
  final double? ddrCkMhz;

  /// Fabric kind of the bus ports.
  final HarborFabricKind protocol;

  /// Bus address width.
  final int busAddressWidth;

  /// Bus data width.
  final int busDataWidth;

  /// Request ID width of the bus ports.
  final int idWidth;

  /// The IDs of the AXI4 exclusive monitor on `bus`, or null for no monitor.
  final HarborAxi4Exclusive? exclusive;

  /// The request path of the controller. It comes from [board] when not
  /// given.
  final HarborDdr3Scheduler scheduler;

  /// Requests each bus port keeps in flight. A Wishbone port has one.
  final int outstanding;

  /// The largest Wishbone burst block the SoC fabric plans for.
  final int wishboneBurstBeats;

  /// Bus ports with reads: `bus` and [readChannels] less 1 read only ports.
  final int readChannels;

  /// Entries in each FIFO of the port crossings, or null for the default of
  /// the port layer.
  final int? cdcDepth;

  /// The controller runs on `clk`, with no crossing. A [HarborSimTarget]
  /// build ignores it.
  final bool sameClock;

  /// The device model in place of the PHY and pads.
  final bool fastSim;

  /// A PHY with no primitives and `sim_*` ports.
  final bool phyStandIn;

  /// A 7-series PHY with primitives builds its own IDELAYCTRL.
  final bool idelayCtrl;

  /// Read the SPD when the memory part has an SPD source.
  final bool useSpd;

  /// With a [HarborSimTarget]: the memory beats leave on `mem_stb`, `mem_we`,
  /// `mem_adr`, `mem_dat_w` and `mem_sel` and come back on `mem_ack` and
  /// `mem_dat_r`, for a host memory model. Otherwise a [HarborSimDram] holds
  /// the memory.
  final bool simExternalMem;

  /// How the memory is fitted to the board, for the board zon file.
  HarborMemoryFormFactor get memoryFormFactor => config.socketed
      ? HarborMemoryFormFactor.sodimm
      : HarborMemoryFormFactor.chip;

  /// Builds a [Ddr3PerformanceMonitor] on the controller clock. It needs
  /// [sameClock], an AXI4 or TileLink port, the full [scheduler] and no
  /// [HarborSimTarget]. The `perf_<event>` outputs and `perf_clk` carry the
  /// events, see [performanceEvents].
  ///
  /// Per waist, the monitor counts requests, beats, stalls and read waits. A
  /// controller event is a burst request of the front end to the scheduler
  /// (`controller_accept` when the scheduler takes it, `controller_stall`
  /// when it waits) or a read burst return. Read latency runs from a read
  /// burst accept to its return, per waist, in controller clocks.
  final bool performanceMonitor;

  /// Skips the power-up waits of the DRAM init. For simulation only. A
  /// [fastSim] build always does.
  final bool fastInit;

  /// A test fault of the 7-series PHY.
  @visibleForTesting
  final Ddr3PhyXilinxFault xilinxFault;

  /// A test fault of the ECP5 PHY.
  @visibleForTesting
  final Ddr3PhyEcp5Fault ecp5Fault;

  /// Bytes at the top of the DRAM that a training window build takes out.
  static const int trainReserve = 4096;

  /// Bytes of the training register window.
  static const int trainWindowSize = 64;

  /// The longest CK period, 333.33 MHz. A slower CK is refused.
  static const int maxCkPeriodPs = 3000;

  /// Memory slave port `bus`.
  late final HarborMemorySlavePort bus;

  /// The read only ports `bus_r1` and up.
  late final List<HarborMemorySlavePort> readPorts;

  /// The controller.
  late final Ddr3Controller controller;

  /// The monitor events by name, each an output `perf_<name>`. Empty without
  /// [performanceMonitor].
  final Map<String, Logic> performanceEvents = {};

  /// The clock of [performanceEvents], or null without [performanceMonitor].
  Logic? performanceClock;

  /// The device model of a [fastSim] build, or null.
  Ddr3SimDevice? simDevice;

  /// The PHY, or null with [fastSim].
  Module? phyModule;

  /// The words of the diagnostic read port, in `dbg_sel` order. Empty when
  /// the build has no port.
  List<HarborDdr3DebugEntry> get debugMap => _debugMap;
  List<HarborDdr3DebugEntry> _debugMap = const [];

  /// Width of `dbg_sel`, 0 when the build has no port.
  int get debugSelWidth {
    if (debugMap.isEmpty) return 0;
    final last = debugMap.last;
    return (last.firstWord + last.words - 1).bitLength.clamp(1, 32);
  }

  /// Controller clocks from a `dbg_sel` change to its word on `dbg_data`:
  /// two `dbg_sel` flops, the [Ddr3DebugMux.latency] stages of each source
  /// and `dbg_data`.
  static const int debugLatency = 3 + Ddr3DebugMux.latency;

  /// The status outputs that go to the diagnostic read port, when the build
  /// has one.
  static const List<String> debugSignals = [
    ...debugControllerSignals,
    ...debugPhySignals,
  ];

  /// The [debugSignals] of the controller.
  static const List<String> debugControllerSignals = [
    'cal_lane_taps',
    'cal_desk_eye',
    'cal_desk_beat',
  ];

  /// The [debugSignals] of the PHY.
  static const List<String> debugPhySignals = [
    'phy_dbg_idelay_dq',
    'phy_dbg_wr_last',
    'phy_dbg_flags',
  ];

  @override
  Logic get busError => output('bus_error');

  @override
  Logic? get busWriteError => tryOutput('bus_write_error');

  bool get _xilinxCells => board.xilinx != null && !fastSim && !phyStandIn;

  @override
  int? get idelayRefMhz =>
      _xilinxCells && !idelayCtrl ? board.xilinx!.refClkMhz : null;

  @override
  bool get ownIdelayCtrl => _xilinxCells && idelayCtrl;

  @override
  String? get idelayLoc =>
      idelayRefMhz == null ? null : board.xilinx!.idelayLocs.firstOrNull;

  HarborDdr3({
    HarborDdrConfig? config,
    HarborDdr3Board? board,
    required this.baseAddress,
    required this.clockHz,
    this.target,
    int? ckPeriodPs,
    this.ddrCkMhz,
    this.protocol = HarborFabricKind.wishbone,
    int? busAddressWidth,
    this.busDataWidth = 32,
    this.idWidth = 1,
    this.exclusive,
    HarborDdr3Scheduler? scheduler,
    int? outstanding,
    this.wishboneBurstBeats = 8,
    this.readChannels = 1,
    this.cdcDepth,
    this.sameClock = false,
    bool fastSim = false,
    this.phyStandIn = false,
    this.idelayCtrl = true,
    this.useSpd = true,
    bool fastInit = false,
    this.simExternalMem = false,
    this.performanceMonitor = false,
    this.xilinxFault = Ddr3PhyXilinxFault.none,
    this.ecp5Fault = Ddr3PhyEcp5Fault.none,
    super.name = 'ddr3',
  }) : config = _config(config, board),
       ckPeriodPs =
           _period(ckPeriodPs, ddrCkMhz) ??
           _board(
             config,
             board,
             target,
             null,
             lenient: fastSim || phyStandIn,
           ).tCkPs,
       board = _board(
         config,
         board,
         target,
         _period(ckPeriodPs, ddrCkMhz),
         lenient: fastSim || phyStandIn,
       ),
       busAddressWidth = busAddressWidth ?? 32,
       scheduler =
           scheduler ??
           _board(
             config,
             board,
             target,
             _period(ckPeriodPs, ddrCkMhz),
             lenient: fastSim || phyStandIn,
           ).scheduler,
       outstanding =
           outstanding ?? (protocol == HarborFabricKind.wishbone ? 1 : 8),
       fastSim = fastSim,
       fastInit = fastInit || fastSim,
       super(
         _definitionName(
           config: _config(config, board),
           board: _board(
             config,
             board,
             target,
             _period(ckPeriodPs, ddrCkMhz),
             lenient: fastSim || phyStandIn,
           ),
           target: target,
           ckPeriodPs: _period(ckPeriodPs, ddrCkMhz),
           protocol: protocol,
           busAddressWidth: busAddressWidth ?? 32,
           busDataWidth: busDataWidth,
           idWidth: idWidth,
           outstanding:
               outstanding ?? (protocol == HarborFabricKind.wishbone ? 1 : 8),
           wishboneBurstBeats: wishboneBurstBeats,
           readChannels: readChannels,
           cdcDepth: cdcDepth,
           sameClock: sameClock,
           fastSim: fastSim,
           hostSim: target is HarborSimTarget,
           simExternalMem: simExternalMem,
           performanceMonitor: performanceMonitor,
           phyStandIn: phyStandIn,
           idelayCtrl: idelayCtrl,
           useSpd: useSpd,
           fastInit: fastInit || fastSim,
           exclusive: exclusive,
           scheduler:
               scheduler ??
               _board(
                 config,
                 board,
                 target,
                 _period(ckPeriodPs, ddrCkMhz),
                 lenient: fastSim || phyStandIn,
               ).scheduler,
           xilinxFault: xilinxFault,
           ecp5Fault: ecp5Fault,
         ),
       ) {
    _validate();
    final clk = addInput('clk', Logic());
    final reset = addInput('reset', Logic());
    if (_oneClock) {
      _build(clk, reset, clk, reset);
    } else {
      final ddrClk = addInput('ddr_clk', Logic());
      final ddrReset = addInput('ddr_reset', Logic());
      _build(clk, reset, ddrClk, ddrReset);
    }
  }

  /// The CK period for [ddrCkMhz], the realised rate, or [ckPeriodPs] when
  /// there is none. Throws when [ckPeriodPs] differs from the realised
  /// period by 1 ps or more.
  static int? _period(int? ckPeriodPs, double? ddrCkMhz) {
    if (ddrCkMhz == null) return ckPeriodPs;
    if (ddrCkMhz <= 0) {
      throw ArgumentError.value(ddrCkMhz, 'ddrCkMhz', 'must be above 0');
    }
    final exact = 1e6 / ddrCkMhz;
    if (ckPeriodPs != null && (ckPeriodPs - exact).abs() >= 1) {
      throw ArgumentError.value(
        ckPeriodPs,
        'ckPeriodPs',
        'the clock tree realises CK at $ddrCkMhz MHz, a period of '
            '${exact.toStringAsFixed(2)} ps',
      );
    }
    return exact.floor();
  }

  static HarborDdrConfig _config(HarborDdrConfig? c, HarborDdr3Board? b) {
    if (c == null && b == null) {
      throw ArgumentError('give a config or a board');
    }
    if (c != null && b != null && !identical(c, b.config)) {
      throw ArgumentError('config is not the config of the board');
    }
    return c ?? b!.config;
  }

  static HarborDdr3Board _board(
    HarborDdrConfig? c,
    HarborDdr3Board? b,
    HarborDeviceTarget? target,
    int? ckPeriodPs, {
    bool lenient = false,
  }) {
    final config = _config(c, b);
    if (b != null) return b;
    if (config.type != HarborDdrType.ddr3 &&
        config.type != HarborDdrType.ddr3l) {
      throw ArgumentError.value(config.type, 'config', 'not a DDR3 part');
    }
    final t = ckPeriodPs;
    // A part with a preset gets its board, never the generic one.
    final kc705Ranks = config.ranks;
    if ((kc705Ranks == 1 || kc705Ranks == 2) &&
        config == HarborDdrConfig.kc705(ranks: kc705Ranks)) {
      return t == null
          ? HarborDdr3Board.kc705(ranks: kc705Ranks)
          : HarborDdr3Board.kc705(tCkPs: t, ranks: kc705Ranks);
    }
    if (config == const HarborDdrConfig.ax7203()) {
      return t == null
          ? HarborDdr3Board.ax7203()
          : HarborDdr3Board.ax7203(tCkPs: t);
    }
    if (config == const HarborDdrConfig.orangeCrab()) {
      return t == null
          ? HarborDdr3Board.orangeCrab()
          : HarborDdr3Board.orangeCrab(tCkPs: t);
    }
    if (config == const HarborDdrConfig.nexysVideo()) {
      return t == null
          ? HarborDdr3Board.nexysVideo()
          : HarborDdr3Board.nexysVideo(tCkPs: t);
    }
    if (config == const HarborDdrConfig.artyS7()) {
      return t == null
          ? HarborDdr3Board.artyS7()
          : HarborDdr3Board.artyS7(tCkPs: t);
    }
    if (target is HarborFpgaTarget && !lenient) {
      throw ArgumentError.value(
        config,
        'config',
        'does not equal a board preset. Pass a board (HarborDdr3Board) for an '
            'FPGA target',
      );
    }
    return HarborDdr3Board.generic(
      config,
      ecp5:
          target is HarborFpgaTarget && target.vendor == HarborFpgaVendor.ecp5,
      tCkPs: t,
    );
  }

  static String _definitionName({
    required HarborDdrConfig config,
    required HarborDdr3Board board,
    required HarborDeviceTarget? target,
    required int? ckPeriodPs,
    required HarborFabricKind protocol,
    required int busAddressWidth,
    required int busDataWidth,
    required int idWidth,
    required int outstanding,
    required int wishboneBurstBeats,
    required int readChannels,
    required int? cdcDepth,
    required bool sameClock,
    required bool fastSim,
    required bool hostSim,
    required bool simExternalMem,
    required bool performanceMonitor,
    required bool phyStandIn,
    required bool idelayCtrl,
    required bool useSpd,
    required bool fastInit,
    required HarborAxi4Exclusive? exclusive,
    required HarborDdr3Scheduler scheduler,
    required Ddr3PhyXilinxFault xilinxFault,
    required Ddr3PhyEcp5Fault ecp5Fault,
  }) {
    final burst = protocol == HarborFabricKind.wishbone
        ? '_b$wishboneBurstBeats'
        : '';
    final spd = config.spd;
    return harborStableDefinitionName(
      'HarborDdr3_${hostSim
          ? (simExternalMem ? 'hostext' : 'host')
          : fastSim
          ? 'sim'
          : board.xilinx != null
          ? 'xilinx'
          : 'ecp5'}'
      '_${protocol.name}_i${idWidth}_n${outstanding}_c$readChannels$burst',
      [
        'a$busAddressWidth',
        'd$busDataWidth',
        config.type.name,
        'sz${config.size}',
        'dw${config.dataWidth}x${config.deviceWidth}',
        'k${config.ranks}b${config.banks}r${config.rowWidth}'
            'c${config.colWidth}',
        config.speedBin.name,
        config.density.name,
        if (config.extendedTemp) 'xt',
        if (config.rank1Mirrored) 'mir',
        if (config.dmRemapping != null) 'dm${config.dmRemapping!.join()}',
        if (spd != null && useSpd)
          'spd${spd.i2cAddr}_${spd.muxAddr}_${spd.muxChannel}'
              '_${spd.muxResetPin}',
        if (!fastSim) board.tag,
        if (fastSim) 't${board.tCkPs}',
        if (ckPeriodPs != null && ckPeriodPs != board.tCkPs) 'p$ckPeriodPs',
        if (cdcDepth != null) 'q$cdcDepth',
        if (sameClock && !hostSim) 'sc',
        if (performanceMonitor) 'pm',
        if (phyStandIn) 'stand',
        if (!idelayCtrl && board.xilinx != null && !fastSim && !phyStandIn)
          'nc',
        if (fastInit && !fastSim) 'fi',
        if (xilinxFault != Ddr3PhyXilinxFault.none) 'xf${xilinxFault.index}',
        if (ecp5Fault != Ddr3PhyEcp5Fault.none) 'ef${ecp5Fault.index}',
        ?exclusive?.tag,
        if (scheduler == HarborDdr3Scheduler.compact && !hostSim) 'cmp',
      ],
    );
  }

  void _validate() {
    final x = board.xilinx;
    if (x != null && x.fixedWriteShift && board.train.runtimeTrainable) {
      throw ArgumentError(
        'a fixed write shift ignores write latency requests, which firmware '
        'can send through the training window',
      );
    }
    if (outstanding < 1) {
      throw ArgumentError.value(outstanding, 'outstanding', 'must be >= 1');
    }
    if (protocol == HarborFabricKind.wishbone && outstanding != 1) {
      throw ArgumentError.value(
        outstanding,
        'outstanding',
        'a Wishbone port has one request in flight',
      );
    }
    if (exclusive != null && protocol != HarborFabricKind.axi4) {
      throw ArgumentError.value(
        protocol,
        'protocol',
        'an exclusive monitor needs an AXI4 port',
      );
    }
    if (readChannels < 1) {
      throw ArgumentError.value(readChannels, 'readChannels', 'must be >= 1');
    }
    if (readChannels > 1 && protocol != HarborFabricKind.axi4) {
      throw ArgumentError.value(
        protocol,
        'protocol',
        'read channels need AXI4 ports',
      );
    }
    if (ckPeriodPs > maxCkPeriodPs) {
      throw ArgumentError.value(
        ckPeriodPs,
        'ckPeriodPs',
        'DDR3 runs at 333.33 MHz CK or faster, a period of at most '
            '$maxCkPeriodPs ps',
      );
    }
    final realised = ddrCkMhz;
    if (realised != null) {
      // The PHY of a given board may use the rounded period.
      if ((board.tCkPs - 1e6 / realised).abs() >= 1) {
        throw ArgumentError.value(
          board.tCkPs,
          'board',
          'the board PHY is built for a CK period of ${board.tCkPs} ps, and '
              'the clock tree realises ${(1e6 / realised).toStringAsFixed(2)} '
              'ps',
        );
      }
    } else if (board.tCkPs != ckPeriodPs) {
      throw ArgumentError.value(
        ckPeriodPs,
        'ckPeriodPs',
        'the board PHY is built for a CK period of ${board.tCkPs} ps',
      );
    }
    if (_oneClock) _validateSameClock();
    if (performanceMonitor) {
      if (_hostSim) {
        throw ArgumentError('performanceMonitor needs a controller build');
      }
      if (!sameClock) {
        throw ArgumentError('performanceMonitor needs sameClock');
      }
      if (protocol == HarborFabricKind.wishbone) {
        throw ArgumentError(
          'performanceMonitor needs an AXI4 or TileLink port',
        );
      }
      if (scheduler != HarborDdr3Scheduler.full) {
        throw ArgumentError('performanceMonitor needs the full scheduler');
      }
      if (readChannels > 8) {
        throw ArgumentError.value(
          readChannels,
          'readChannels',
          'the read latency tags take at most 8',
        );
      }
    }
    if (simExternalMem && !_hostSim) {
      throw ArgumentError('simExternalMem needs a HarborSimTarget');
    }
    if (fastSim && phyStandIn) {
      throw ArgumentError('fastSim and phyStandIn exclude each other');
    }
    if (target is HarborFpgaTarget && !fastSim && !phyStandIn) {
      final vendor = (target! as HarborFpgaTarget).vendor;
      final ecp5 = vendor == HarborFpgaVendor.ecp5;
      if (ecp5 != (board.ecp5 != null)) {
        throw ArgumentError.value(
          vendor,
          'target',
          'the board PHY is for ${board.ecp5 != null ? 'ECP5' : '7-series'}',
        );
      }
    }
  }

  /// The refused [sameClock] builds. The PHY and the training engine are
  /// built for a controller clock of CK / 4, so `clk` must run at that rate.
  /// [cdcDepth] sets a crossing, and this build has none.
  void _validateSameClock() {
    final ckDiv4 = 1e12 / (4 * ckPeriodPs);
    if ((clockHz - ckDiv4).abs() > ckDiv4 / 100) {
      throw ArgumentError.value(
        clockHz,
        'clockHz',
        'with sameClock the controller runs on clk, which must be CK / 4, '
            '${(ckDiv4 / 1e6).toStringAsFixed(3)} MHz',
      );
    }
    if (cdcDepth != null) {
      throw ArgumentError.value(
        cdcDepth,
        'cdcDepth',
        'sameClock builds no crossing',
      );
    }
  }

  /// Memory waist of the bus ports.
  HarborMemoryWaistConfig get _waistConfig => HarborMemoryWaistConfig(
    addressWidth: busAddressWidth,
    dataWidth: busDataWidth,
    idWidth: idWidth,
    outstanding: outstanding,
  );

  /// The DRAM size less the bytes a training window takes.
  int get usableSize =>
      _hasWindow || _hasSpdInfo ? config.size - trainReserve : config.size;

  /// The build has the SPD result registers.
  bool get _hasSpdInfo => useSpd && config.spd != null && !_hostSim;

  /// Address of the SPD result registers, after the training window.
  int get spdInfoBase => trainBase + trainWindowSize;

  /// Bytes of the SPD result registers.
  static const int spdInfoSize = 64;

  /// The build has the training register window.
  bool get _hasWindow => board.train.runtimeTrainable && !fastSim && !_hostSim;

  /// Address of the training register window.
  int get trainBase => baseAddress + usableSize;

  bool get _oneClock => sameClock && !_hostSim;

  /// The build has the diagnostic read port.
  bool get _hasDebugPort =>
      !fastSim &&
      !_hostSim &&
      (board.train.deskewDump || (board.xilinx?.deskewDump ?? false));

  /// Byte lanes of the DRAM data bus.
  int get lanes => config.dataWidth ~/ 8;

  /// The seam of this build.
  Ddr3DfiConfig get dfiConfig {
    if (fastSim) return Ddr3DfiConfig.fromConfig(config);
    final x = board.xilinx;
    return x != null
        ? Ddr3PhyXilinx.dfiFor(config, x)
        : Ddr3PhyEcp5.dfiFor(config, board.ecp5!);
  }

  bool get _hostSim => target is HarborSimTarget;

  void _build(Logic clk, Logic reset, Logic ddrClk, Logic ddrReset) {
    if (_hostSim) {
      _buildHostSim(clk, reset);
      return;
    }
    final fabric = _oneClock ? null : HarborFabricClock(clk: clk, reset: reset);
    bus = HarborMemorySlavePort.create(
      module: this,
      name: 'bus',
      kind: protocol,
      config: _waistConfig,
      clk: ddrClk,
      reset: ddrReset,
      wishboneBurstBeats: wishboneBurstBeats,
      exclusive: exclusive,
      deviceAddressWidth: (config.size - 1).bitLength,
      fabricClock: fabric,
      cdcDepth: cdcDepth,
    );
    readPorts = [
      for (var k = 1; k < readChannels; k++)
        HarborMemorySlavePort.create(
          module: this,
          name: 'bus_r$k',
          kind: protocol,
          config: _waistConfig,
          clk: ddrClk,
          reset: ddrReset,
          readOnly: true,
          fabricClock: fabric,
          cdcDepth: cdcDepth,
        ),
    ];

    final dfi = Ddr3Dfi(dfiConfig);
    final reg = _trainWindow(ddrClk, ddrReset, fabric);
    final spdWin = _spdInfoWindow(ddrClk, ddrReset, fabric);
    final spd = useSpd ? config.spd : null;
    Logic? sclIn;
    Logic? sdaIn;
    if (spd != null) {
      sclIn = addInput('i2c_scl_in', Logic());
      sdaIn = addInput('i2c_sda_in', Logic());
    }
    final sched = board.sched;
    final trained = !fastSim;
    // The 7-series PHY is built after the controller. Its init flags go to
    // the training window status.
    final xPhy = !fastSim && board.xilinx != null;
    final phyTimeout = xPhy ? Logic(name: 'phy_init_timeout_w') : null;
    final phyRdy = xPhy ? Logic(name: 'phy_idelay_rdy_w') : null;
    controller = Ddr3Controller(
      ddrClk,
      bus.reset,
      start: Const(1),
      mirror: Const(config.rank1Mirrored ? 1 : 0),
      ageCap: Const((1 << sched.ageWidth) - 1, width: sched.ageWidth),
      dfi: dfi,
      waists: [bus.waist, for (final p in readPorts) p.waist],
      preset: Ddr3Timings.forPart(
        config.speedBin,
        config.density,
        ckPeriodPs,
        deviceWidth: config.deviceWidth,
        extendedTemp: config.extendedTemp,
      ).clocks(ckPeriodPs, ddrCkMhz == null ? null : 1e6 / ddrCkMhz!),
      tCkPs: ckPeriodPs,
      geometry: Ddr3Geometry.fromConfig(config),
      fastInit: fastInit,
      rttNom: board.rttNom,
      rttWr: board.rttWr,
      drive: board.drive,
      sched: sched,
      frontConfig: board.front,
      kind: scheduler,
      spd: spd,
      spdSimClockHz: fastSim && spd != null ? 200000 : null,
      sclIn: sclIn,
      sdaIn: sdaIn,
      extendedTemp: config.extendedTemp,
      train: trained ? board.train : null,
      trainWindow: reg,
      spdWindow: spdWin,
      deviceWidth: config.deviceWidth,
      phyInitTimeout: phyTimeout,
      phyIdelayRdy: phyRdy,
      readCheck: board.readCheck,
      zqPeriodMs: board.zqPeriodMs,
      perfTaps: performanceMonitor,
    );

    if (fastSim) {
      simDevice = Ddr3SimDevice(ddrClk, bus.reset, dfi: dfi);
    } else if (board.xilinx != null) {
      _xilinxPhy(ddrClk, dfi);
      phyTimeout! <= phyModule!.output('phy_init_timeout');
      phyRdy! <= phyModule!.output('phy_idelay_rdy');
    } else {
      _ecp5Phy(ddrClk, dfi);
    }

    for (final e in controller.statusOutputs.entries) {
      if (_hasDebugPort && debugSignals.contains(e.key)) continue;
      addOutput(e.key, width: e.value.width) <= e.value;
    }
    if (!trained) {
      addOutput('cal_done') <= Const(1);
      addOutput('cal_failed') <= Const(0);
    }
    if (_hasDebugPort) _debugPort(ddrClk);
    _busError(clk, reset);
    if (performanceMonitor) _performance(ddrClk);
  }

  /// `dbg_sel` and `dbg_data`. The controller and the PHY sources each get a
  /// [Ddr3DebugMux], so the wide nets stay at their sources and only two
  /// words come to `dbg_data`.
  void _debugPort(Logic clk) {
    final reset = bus.reset;
    final groups = [
      [
        for (final n in debugControllerSignals)
          if (controller.tryOutput(n) case final o?) (n, o),
      ],
      [
        for (final n in debugPhySignals)
          if (phyModule!.tryOutput(n) case final o?) (n, o),
      ],
    ];
    final map = <HarborDdr3DebugEntry>[];
    final sources = <List<(HarborDdr3DebugEntry, Logic)>>[];
    var next = 0;
    for (final g in groups) {
      final s = <(HarborDdr3DebugEntry, Logic)>[];
      for (final (n, o) in g) {
        final e = HarborDdr3DebugEntry(
          name: n,
          firstWord: next,
          words: (o.width + 31) ~/ 32,
          width: o.width,
        );
        next += e.words;
        map.add(e);
        s.add((e, o));
      }
      sources.add(s);
    }
    _debugMap = List.unmodifiable(map);
    final selIn = addInput(
      'dbg_sel',
      Logic(width: debugSelWidth),
      width: debugSelWidth,
    );
    final sel1 = Logic(name: 'dbg_sel_q1', width: debugSelWidth);
    final sel2 = Logic(name: 'dbg_sel_q2', width: debugSelWidth);
    Sequential(clk, reset: reset, [sel1 < selIn, sel2 < sel1]);
    final words = [
      for (final (i, s) in sources.indexed)
        if (s.isNotEmpty)
          Ddr3DebugMux(
            clk,
            reset,
            sel2,
            sources: s,
            name: i == 0 ? 'dbg_ctrl_mux' : 'dbg_phy_mux',
          ).word,
    ];
    final data = Logic(name: 'dbg_data_q', width: 32);
    Sequential(clk, reset: reset, [data < words.reduce((a, b) => a | b)]);
    addOutput('dbg_data', width: 32) <= data;
  }

  /// The monitor, from the burst handshake taps of the controller. The
  /// monitor registers its inputs, so the controller sees one load only.
  void _performance(Logic clk) {
    final reset = bus.reset;
    Logic tap(String name) => controller.output('tap_$name');

    final enqValid = tap('enq_valid');
    final enqNull = tap('enq_null');
    final enqWrite = tap('enq_write');
    final enqReady = tap('enq_ready');
    final enqWaist = tap('enq_waist');
    final retValid = tap('ret_valid');
    final retWaist = tap('ret_waist');
    final monitor = Ddr3PerformanceMonitor(
      clk: clk,
      reset: reset,
      clear: Const(0),
      waists: [bus.waist, for (final p in readPorts) p.waist],
      command: enqValid & ~enqNull,
      stalled: ~enqReady,
      returned: retValid,
      readLatency: (
        commandTag: [enqWaist.zeroExtend(3), ~enqWrite].concat(),
        returnTag: [retWaist.zeroExtend(3), Const(1)].concat(),
        depth: board.front.robDepth,
      ),
    );
    for (final MapEntry(:key, :value) in monitor.events.entries) {
      addOutput('perf_$key') <= value;
      performanceEvents[key] = output('perf_$key');
    }
    addOutput('perf_clk') <= clk;
    performanceClock = output('perf_clk');
  }

  /// The Verilator build: the bus ports on the fabric clock, joined to one
  /// memory beat port.
  void _buildHostSim(Logic clk, Logic reset) {
    bus = HarborMemorySlavePort.create(
      module: this,
      name: 'bus',
      kind: protocol,
      config: _waistConfig,
      clk: clk,
      reset: reset,
      wishboneBurstBeats: wishboneBurstBeats,
      exclusive: exclusive,
      deviceAddressWidth: (config.size - 1).bitLength,
    );
    readPorts = [
      for (var k = 1; k < readChannels; k++)
        HarborMemorySlavePort.create(
          module: this,
          name: 'bus_r$k',
          kind: protocol,
          config: _waistConfig,
          clk: clk,
          reset: reset,
          readOnly: true,
        ),
    ];
    var waist = bus.waist;
    if (readPorts.isNotEmpty) {
      final xb = HarborWaistArbiter.indexBits(readChannels);
      final out = HarborMemoryWaist(
        HarborMemoryWaistConfig(
          addressWidth: busAddressWidth,
          dataWidth: busDataWidth,
          idWidth: idWidth + xb,
          outstanding: outstanding * readChannels,
        ),
      );
      HarborWaistArbiter(
        clk,
        reset,
        sources: [bus.waist, for (final p in readPorts) p.waist],
        out: out,
      );
      waist = out;
    }
    final ack = Logic(name: 'mem_ack_w');
    final datOut = Logic(name: 'mem_dat_r_w', width: busDataWidth);
    final beats = HarborMemoryBeats(
      clk: clk,
      reset: reset,
      waist: waist,
      ack: ack,
      dataOut: datOut,
    );
    if (simExternalMem) {
      addOutput('mem_stb') <= beats.stb;
      addOutput('mem_we') <= beats.we;
      addOutput('mem_adr', width: beats.addr.width) <= beats.addr;
      addOutput('mem_dat_w', width: busDataWidth) <= beats.dataIn;
      addOutput('mem_sel', width: busDataWidth ~/ 8) <= beats.sel;
      ack <= addInput('mem_ack', Logic());
      datOut <=
          addInput(
            'mem_dat_r',
            Logic(width: busDataWidth),
            width: busDataWidth,
          );
    } else {
      final dram = HarborSimDram(
        addrWidth: beats.addr.width,
        dataWidth: busDataWidth,
        words: config.size ~/ (busDataWidth ~/ 8),
        byteSize: config.size,
      );
      addSubModule(dram);
      dram.input('clk').srcConnection! <= clk;
      dram.input('reset').srcConnection! <= reset;
      dram.input('stb').srcConnection! <= beats.stb;
      dram.input('we').srcConnection! <= beats.we;
      dram.input('adr').srcConnection! <= beats.addr;
      dram.input('dat_w').srcConnection! <= beats.dataIn;
      dram.input('sel').srcConnection! <= beats.sel;
      dram.input('cti').srcConnection! <= Const(0, width: 3);
      ack <= dram.output('ack');
      datOut <= dram.output('dat_r');
    }
    addOutput('init_done') <= Const(1);
    addOutput('init_failed') <= Const(0);
    addOutput('cal_done') <= Const(1);
    addOutput('cal_failed') <= Const(0);
    _busError(clk, reset);
  }

  /// The training register window as a bus slave `train` on `ddr_clk`, or
  /// null when the board has none.
  BusSlavePort? _trainPort;

  HarborRegisterWaist? _trainWindow(
    Logic ddrClk,
    Logic ddrReset,
    HarborFabricClock? fabric,
  ) {
    if (!_hasWindow) return null;
    final (port, w) = _registerPort('train', ddrClk, ddrReset, fabric);
    _trainPort = port;
    return w;
  }

  /// The SPD result registers as a bus slave `spd_info`, or null.
  BusSlavePort? _spdPort;

  HarborRegisterWaist? _spdInfoWindow(
    Logic ddrClk,
    Logic ddrReset,
    HarborFabricClock? fabric,
  ) {
    if (!_hasSpdInfo) return null;
    final (port, w) = _registerPort('spd_info', ddrClk, ddrReset, fabric);
    _spdPort = port;
    return w;
  }

  (BusSlavePort, HarborRegisterWaist) _registerPort(
    String name,
    Logic ddrClk,
    Logic ddrReset,
    HarborFabricClock? fabric,
  ) {
    // The port has the widths of the bus so a fabric can join it. The
    // registers have 6 address bits and 32 data bits.
    final port = BusSlavePort.create(
      module: this,
      name: name,
      kind: protocol,
      addressWidth: busAddressWidth,
      dataWidth: busDataWidth,
      clk: ddrClk,
      reset: ddrReset,
      useErr: true,
      fabricClock: fabric,
    );
    final w = HarborRegisterWaist(addressWidth: 6, dataWidth: 32);
    if (busDataWidth > 64) {
      throw ArgumentError.value(
        busDataWidth,
        'busDataWidth',
        'the register windows serve a 32-bit or 64-bit bus',
      );
    }
    if (busDataWidth == 64) {
      _steerLanes(port, w, ddrClk, ddrReset);
      return (port, w);
    }
    w.addr <= port.addr.getRange(0, 6);
    w.wdata <= port.dataIn.getRange(0, 32);
    w.stb <= port.stb;
    w.we <= port.we;
    w.sel <= port.sel.getRange(0, 4);
    port.dataOut <= w.rdata.zeroExtend(busDataWidth);
    port.ack <= w.ack;
    port.err! <= w.err;
    return (port, w);
  }

  /// Serves a 64-bit bus access from the 32-bit register window, one
  /// word for each selected half, low word first.
  void _steerLanes(
    BusSlavePort port,
    HarborRegisterWaist w,
    Logic clk,
    Logic reset,
  ) {
    final sel = port.sel;
    final selLo = sel.getRange(0, 4).or();
    final selHi = sel.getRange(4, 8).or();
    final none = ~(selLo | selHi);
    final loAct = (selLo | none & ~port.addr[2]).named('lane_lo_act');
    final hiAct = (selHi | none & port.addr[2]).named('lane_hi_act');
    final loDone = Logic(name: 'lane_lo_done');
    final loRd = Logic(name: 'lane_lo_rdata', width: 32);
    final hi = (loDone | ~loAct).named('lane_hi_phase');
    w.addr <= [port.addr.getRange(3, 6), hi, port.addr.getRange(0, 2)].concat();
    w.wdata <=
        mux(hi, port.dataIn.getRange(32, 64), port.dataIn.getRange(0, 32));
    w.sel <= mux(hi, sel.getRange(4, 8), sel.getRange(0, 4));
    w.stb <= port.stb;
    w.we <= port.we;
    final last = w.ack & (hi | ~hiAct | w.err);
    Sequential(clk, reset: reset, [
      If(
        last,
        then: [loDone < 0],
        orElse: [
          If(w.ack & ~hi, then: [loDone < 1, loRd < w.rdata]),
        ],
      ),
    ]);
    port.dataOut <=
        [
          mux(hi, w.rdata, Const(0, width: 32)),
          mux(loAct, mux(hi, loRd, w.rdata), Const(0, width: 32)),
        ].concat();
    port.ack <= last;
    port.err! <= w.err;
  }

  void _busError(Logic clk, Logic reset) {
    Logic beat = Const(0);
    for (final p in [bus, ...readPorts]) {
      final w = p.fabricWaist;
      beat =
          beat |
          harborPortErrorBeat(p.interfaceRef.internalInterface!) |
          (w.rdataValid & w.rdataReady & w.rdataErr) |
          (w.wrespValid & w.wrespReady & w.wrespErr);
    }
    for (final t in [?_trainPort, ?_spdPort]) {
      beat = beat | harborPortErrorBeat(t.interfaceRef.internalInterface!);
    }
    final err = Logic(name: 'bus_error_r');
    Sequential(clk, [
      If(
        reset,
        then: [err < 0],
        orElse: [
          If(beat, then: [err < 1]),
        ],
      ),
    ]);
    addOutput('bus_error') <= err;
    if (bus.writeError case final e?) addOutput('bus_write_error') <= e;
  }

  void _xilinxPhy(Logic ddrClk, Ddr3Dfi dfi) {
    final x = board.xilinx!;
    final c = dfi.config;
    final Ddr3PhyXilinxClocks? clocks;
    final Ddr3XilinxPads? pads;
    if (phyStandIn) {
      clocks = null;
      pads = null;
    } else {
      final ck = addInput('ddr_ck_fast', Logic());
      final ck90 = addInput('ddr_ck90_fast', Logic());
      clocks = Ddr3PhyXilinxClocks(
        ck: ck,
        ck90: ck90,
        clkDiv90: x.alignedDqClkDiv
            ? addInput('ddr_clkdiv90_fast', Logic())
            : null,
        ref: idelayCtrl ? addInput('ddr_idelay_ref', Logic()) : null,
        refMhz: x.refClkMhz.toDouble(),
        ckMhz: 1e6 / ckPeriodPs,
      );
      createPort('sdram_dq', PortDirection.inOut, width: c.dataWidth);
      createPort('sdram_dqs', PortDirection.inOut, width: c.lanes);
      createPort('sdram_dqs_n', PortDirection.inOut, width: c.lanes);
      pads = Ddr3XilinxPads(
        dq: inOut('sdram_dq') as LogicNet,
        dqsP: inOut('sdram_dqs') as LogicNet,
        dqsN: inOut('sdram_dqs_n') as LogicNet,
      );
    }
    final phy = Ddr3PhyXilinx(
      ddrClk,
      bus.reset,
      dfi: dfi,
      config: x,
      clocks: clocks,
      pads: pads,
      standIn: phyStandIn,
      idelayCtrl: idelayCtrl,
      fault: xilinxFault,
    );
    phyModule = phy;
    if (!phyStandIn && !idelayCtrl) {
      phy.input(HarborIdelayCtrlUser.rdyPort).srcConnection! <=
          addInput(HarborIdelayCtrlUser.rdyPort, Logic());
      addOutput(HarborIdelayCtrlUser.rstPort) <=
          phy.output(HarborIdelayCtrlUser.rstPort);
    }
    for (final n in const [
      'phy_idelay_rdy',
      'phy_rdy_lost',
      'phy_init_timeout',
      'phy_rank_fifo_err',
      'phy_dly_overlap',
      'phy_wr_dly_overlap',
    ]) {
      addOutput(n) <= phy.output(n);
    }
    for (final n in const ['phy_dq_oe_seen', 'phy_dqs_oe_seen']) {
      addOutput(n, width: c.lanes) <= phy.output(n);
    }
    for (final n in [
      'phy_dbg_wr_en',
      'phy_dbg_wr_data',
      'phy_dbg_dq_d',
      'phy_dbg_rd_q',
      if (x.deskewDump) 'phy_dbg_rd_code',
    ]) {
      addOutput(n, width: phy.output(n).width) <= phy.output(n);
    }
    if (phyStandIn) {
      _simPorts(phy);
      return;
    }
    _padOutputs(phy, ckN: phy.output('ddr3_ck_n'), ck: phy.output('ddr3_ck_p'));
  }

  void _ecp5Phy(Logic ddrClk, Ddr3Dfi dfi) {
    final e = board.ecp5!;
    final c = dfi.config;
    final Ddr3PhyEcp5Clocks? clocks;
    final Ddr3Ecp5Pads? pads;
    if (phyStandIn) {
      clocks = null;
      pads = null;
    } else {
      final ck = addInput('ddr_ck_fast', Logic());
      final locked = addInput('ddr_locked', Logic());
      clocks = Ddr3PhyEcp5Clocks(
        ck: ck,
        ckMhz: 1e6 / ckPeriodPs,
        ctrlMhz: 1e6 / ckPeriodPs / 4,
        locked: locked,
      );
      createPort('sdram_dq', PortDirection.inOut, width: c.dataWidth);
      createPort('sdram_dqs', PortDirection.inOut, width: c.lanes);
      pads = Ddr3Ecp5Pads(
        dq: inOut('sdram_dq') as LogicNet,
        dqs: inOut('sdram_dqs') as LogicNet,
      );
    }
    final phy = Ddr3PhyEcp5(
      ddrClk,
      bus.reset,
      dfi: dfi,
      config: e,
      clocks: clocks,
      pads: pads,
      standIn: phyStandIn,
      fault: ecp5Fault,
    );
    phyModule = phy;
    addOutput('phy_init_err', width: 2) <= phy.output('phy_init_err');
    for (final n in const [
      'phy_dll_lock',
      'phy_dll_lost',
      'phy_pll_lost',
      'phy_rd_underflow',
      'phy_upd_timeout',
      'phy_rd_fifo_err',
    ]) {
      addOutput(n) <= phy.output(n);
    }
    if (phyStandIn) {
      _simPorts(phy);
      return;
    }
    _padOutputs(phy, ck: phy.output('ddr3_ck'), ckN: phy.output('ddr3_ck_n'));
  }

  /// The `sim_*` ports of a stand-in [phy] on this module.
  void _simPorts(Module phy) {
    for (final i in phy.inputs.values) {
      if (!i.name.startsWith('sim_')) continue;
      createPort(i.name, PortDirection.input, width: i.width);
      i.srcConnection! <= input(i.name);
    }
    for (final o in phy.outputs.values) {
      if (!o.name.startsWith('sim_')) continue;
      addOutput(o.name, width: o.width) <= o;
    }
  }

  /// The command and mask pads from the PHY outputs.
  void _padOutputs(Module phy, {required Logic ck, required Logic ckN}) {
    final ranks = config.ranks;
    Logic rep(Logic l) => l.width == ranks ? l : l.replicate(ranks);
    addOutput('sdram_ck', width: ranks) <= rep(ck);
    addOutput('sdram_ck_n', width: ranks) <= rep(ckN);
    final map = {
      'cke': 'sdram_cke',
      if (config.chipSelect) 'cs_n': 'sdram_cs_n',
      'odt': 'sdram_odt',
      'ras_n': 'sdram_ras_n',
      'cas_n': 'sdram_cas_n',
      'we_n': 'sdram_we_n',
      'ba': 'sdram_ba',
      'addr': 'sdram_addr',
      'reset_n': 'sdram_reset_n',
    };
    for (final e in map.entries) {
      final o = phy.output('ddr3_${e.key}');
      addOutput(e.value, width: o.width) <= o;
    }
    final dm = phy.output('ddr3_dm');
    addOutput('sdram_dm', width: dm.width) <= dm;
  }

  String get _sdramType =>
      config.type == HarborDdrType.ddr3l ? 'ddr3l' : 'ddr3';

  Map<String, Object> get _commonProperties => {
    'sdram-type': _sdramType,
    'data-width': config.dataWidth,
    'clock-frequency': clockHz,
    'harbor,sdram-ranks': config.ranks,
    'harbor,sdram-banks': config.banks,
    'harbor,sdram-rows': config.rowWidth,
    'harbor,sdram-cols': config.colWidth,
    'harbor,ddr3-speed-bin': config.speedBin.name,
    if (_hasWindow) ...{
      'harbor,training-base': trainBase,
      'harbor,training-size': trainWindowSize,
    },
    if (_hasSpdInfo) ...{
      'harbor,spd-info-base': spdInfoBase,
      'harbor,spd-info-size': spdInfoSize,
    },
  };

  @override
  List<HarborSimModel> simModels(HarborSimModelContext ctx) {
    // Only with `simExternalMem`, when the memory bus is on the top ports.
    final ports = [
      for (final n in const [
        'mem_stb',
        'mem_we',
        'mem_adr',
        'mem_dat_w',
        'mem_sel',
        'mem_ack',
        'mem_dat_r',
      ])
        ctx.topPort(n),
    ];
    if (ports.any((p) => p == null)) return const [];
    final [stb, we, adr, datW, sel, ack, datR] = ports.cast<String>();
    final lanes = busDataWidth ~/ 8;
    final inst = '${name}_store';
    return [
      HarborSimModel(
        className: 'DramStore',
        // The model advances once per bus clock edge, so it gets the clock
        // of the bus and ticks on the primary clock.
        clockPort: ctx.primaryClockPort,
        header: harborDramStoreHeader,
        declaration:
            'static DramStore $inst("$name", ${config.size}ull, '
            '$lanes);',
        tick:
            '$inst.tick(top->${ctx.peripheralClockPort}, top->$stb, '
            'top->$we, top->$adr, top->$datW, top->$sel); '
            'top->$ack = $inst.ack; top->$datR = $inst.dat_r;',
        cliOption:
            'else if (!strncmp(argv[a], "--dram-image=", 13))\n'
            '      $inst.open_image(argv[a] + 13);',
      ),
    ];
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: const ['harbor,sdram-controller', 'harbor,ddr3-sdram'],
    reg: BusAddressRange(baseAddress, usableSize),
    properties: _commonProperties,
  );

  @override
  List<BusAddressRange> get systemMemory => [
    BusAddressRange(baseAddress, usableSize),
  ];

  @override
  HarborMemoryInfo get memoryInfo => HarborMemoryInfo(
    kind: HarborMemoryKind.ddr3,
    sizeBytes: usableSize,
    // The register slaves take the top of the DRAM window, so a fitted
    // module never gives more RAM than this.
    maxSizeBytes: usableSize,
    widthBits: config.dataWidth,
    formFactor: memoryFormFactor,
  );

  @override
  List<({String busInterfaceName, BusAddressRange range})>
  get secondarySlaves => [
    if (_hasWindow)
      (
        busInterfaceName: 'train',
        range: BusAddressRange(trainBase, trainWindowSize),
      ),
    if (_hasSpdInfo)
      (
        busInterfaceName: 'spd_info',
        range: BusAddressRange(spdInfoBase, spdInfoSize),
      ),
  ];

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, usableSize)],
    properties: {
      'compatible': const ['harbor,sdram-controller', 'harbor,ddr3-sdram'],
      ..._commonProperties,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'DDR3',
    groupName: 'DDR3',
    description: 'DDR3 SDRAM controller',
    baseAddress: baseAddress,
    size: usableSize,
  );
}
