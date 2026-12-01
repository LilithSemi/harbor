import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/axi4/axi4_exclusive.dart';
import '../bus/bus.dart';
import '../bus/bus_error_source.dart';
import '../bus/bus_slave_port.dart';
import '../bus/fabric_util.dart';
import '../bus/port/memory_port.dart';
import '../bus/port/memory_waist.dart';
import '../bus/port/port_cdc.dart';
import '../clock/cdc.dart';
import '../soc/acpi.dart';
import '../soc/board_zon.dart'
    show HarborMemoryFormFactor, HarborMemoryInfo, HarborMemoryKind;
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import '../soc/target.dart';
import 'ddr3_config.dart' show HarborDdrConfig, HarborDdrType;
import 'ddr3_burst_adapter.dart';
import 'ddr3_controller.dart';
import 'ddr3_gearbox.dart';
import 'ddr3_memory_port.dart';
import 'ddr3_performance_monitor.dart';
import 'ddr3_params.dart';
import 'ddr3_phy.dart';
import 'ddr3_phy_base.dart';
import 'ddr3_phy_ecp5.dart';
import 'ddr3_read_return_stage.dart';
import 'memory_waist_beats.dart';
import 'sim_dram.dart';

/// Clean SoC wrapper for the production [Ddr3Controller] + [Ddr3Phy] (the
/// UberDDR3-derived, silicon-proven stack: read/write calibration + multi-row
/// bank management verified on the Arty S7).
///
/// It presents one fixed external contract so genip wires it the same way on
/// every target: a memory slave port `'bus'` of [protocol], the read-only
/// ports `bus_r1` and up when [readChannels] is more than 1, the DDR3 clock
/// inputs (`clk`, `reset`, `ddr_clk`, `ddr_reset`, `ddr_ck_fast`,
/// `ddr_ck90_fast`, `ddr_ck_dqs_fast`, `ddr_idelay_ref`), and the `sdram_*`
/// pads. Internally:
///
///   bus, bus_r1.. (clk, [outstanding] each) -> port layer crossing to ddr_clk
///     -> Ddr3MemoryPort (one command per controller word, round robin)
///     -> Ddr3Controller -> Ddr3Phy -> sdram_* pads (all on ddr_clk = CK/4)
///
/// A Wishbone port keeps one request in flight and the older front end:
/// HarborMemoryBeats (one beat at a time) and Ddr3BurstAdapter.
///
/// Writes are not posted. WRESP goes out when the controller accepts the
/// last write command, so a later read from any port is ordered after it.
///
/// No writeVerify / readLevel / trainableRead workarounds: the controller
/// self-calibrates and keeps the bus stalled (o_wb_stall high) until
/// calibration completes, so a CPU access naturally waits for a ready array.
///
/// On an ECP5 target the PHY is [Ddr3PhyEcp5]. Clock contract there:
/// `ddr_clk` (CK/4) and `ddr_ck_fast` (CK) come from one PLL with aligned
/// rising edges. If its read leveling fails [Ddr3Controller.defaultMaxCalAttempts]
/// times, the controller stops in a failed state, opens the bus, and raises
/// [Ddr3Controller.calFailed] (STATUS bit 1 in the knob window).
///
/// Status outputs, all on `clk`:
///
/// - `init_done`: the power-up and mode register sequence is complete. The
///   sequence pauses while the calibration FSM runs, so `init_done` rises
///   after calibration ends. A calibration restart clears it.
/// - `cal_done`: calibration is complete and the controller accepts traffic.
///   It is DONE_CALIBRATE and `init_done` together.
/// - `cal_failed`: calibration gave up. It stays high until `reset`. Only
///   the ECP5 PHY can detect a failure. On Xilinx the controller restarts
///   calibration with no limit, so `cal_failed` is 0.
/// - `cal_state`: the 6-bit calibration FSM state. 0 IDLE,
///   1 BITSLIP_DQS_TRAIN_1, 2 MPR_READ, 3 COLLECT_DQS, 4 ANALYZE_DQS,
///   5 CALIBRATE_DQS, 6 BITSLIP_DQS_TRAIN_2, 7 START_WRITE_LEVEL,
///   9 ISSUE_WRITE_1, 10 ISSUE_WRITE_2, 11 ISSUE_READ, 12 READ_DATA,
///   13 ANALYZE_DATA, 23 DONE_CALIBRATE, and on ECP5 also 24 READ_LEVEL,
///   25 READ_LEVEL_WAIT and 26 CAL_FAILED.
///
/// - `cal_attempts`: 8-bit count of calibration starts, saturating at 255.
///   The first start counts as 1, so a value above 1 means calibration
///   restarted. Only `ddr_reset` clears the count in the controller, and
///   `reset` clears the copy on `clk`. A sim target reports 1.
///
/// With [sameClock] on a hardware target, the `port_reset` input resets the
/// bus ports and the memory port. It must be a copy of `reset` that releases
/// on the same edge. The SoC drives it from the branch of `reset`, so the
/// placer can put this copy near the memory port.
///
/// `init_done`, `cal_done` and `cal_failed` cross from `ddr_clk` through a
/// two-flop synchronizer, and `cal_state` with `cal_attempts` through a
/// handshake that samples a stable value. A sim target has no controller:
/// `init_done` and `cal_done` are 1, `cal_failed` is 0 and `cal_state` is 23.
class HarborDdr3 extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborSystemMemoryProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborSimModelProvider,
        HarborBusErrorSource
    implements HarborResetCopyInputs {
  final HarborDdrConfig config;

  @override
  List<String> get resetCopyInputs => [
    if (tryInput(portResetInput) != null) portResetInput,
  ];

  /// The name of the reset input of the bus ports and the memory port.
  static const portResetInput = 'port_reset';

  /// Throws a [StateError] when `port_reset` exists and nothing drives it.
  @override
  Future<void> build() async {
    final port = tryInput(portResetInput);
    if (port != null && port.srcConnection?.srcConnection == null) {
      throw StateError(
        '$name has no driver on $portResetInput. With sameClock on a '
        'hardware target it must be a copy of reset that releases on the '
        'same edge. HarborSoC.addPeripheral drives it.',
      );
    }
    await super.build();
  }

  @override
  Logic get busError => output('bus_error');
  final int baseAddress;
  final int clockHz;
  final HarborDeviceTarget? target;

  /// DDR CK period in ps (3333 = 300 MHz, the proven Arty S7 x16 point).
  final int ckPeriodPs;

  /// Controller-logic gearing. 1 (default) = the historical CK/4 controller
  /// clocked by `ddr_clk`, no gearbox, byte-identical RTL. 2 = the CK/8
  /// controller: `ddr_clk` becomes CK/8 (the slow, timing-margin logic clock)
  /// and a second `ddr_serdes_clk` input (CK/4) clocks the [Ddr3Phy] and the
  /// interposed [Ddr3ControllerGearbox] that bridges the 128-bit o_phy_*
  /// boundary. The CK/8 + CK/4 clock tree itself is the SoC's job (T4); this
  /// module only consumes the two clocks.
  final int controllerGearRatio;

  /// When true, the device side runs on `clk` and `reset` on hardware. The
  /// `ddr_clk` and `ddr_reset` ports do not exist and no clock crossing is
  /// built. `clk` must be the controller clock of the DDR3 clock tree, and
  /// `reset` must be synchronous to it. The sim target is unchanged.
  final bool sameClock;

  /// When true, a [Ddr3PerformanceMonitor] watches the memory ports and the
  /// controller, and its events go out on [performanceEvents]. It needs
  /// [sameClock], so the events are on the fabric clock, and an AXI4 or
  /// TileLink port.
  final bool performanceMonitor;

  /// When true, the controller runs in train=runtime: the PHY calibration
  /// knobs are exposed through an extra SoC-facing wishbone slave [trainBus]
  /// (the wb2 knob-ABI window) and the dtNode gains a `training` child. When
  /// false (default), wb2 stays tied off and dtNode is unchanged from train=hw.
  final bool runtimeTrainable;

  /// How the DRAM is fitted to the board. A socketed DRAM has a fitted size
  /// that the build cannot know.
  final HarborMemoryFormFactor memoryFormFactor;

  /// The fabric kind of [bus] and [trainBus].
  final HarborFabricKind protocol;

  /// Request ID width of [bus].
  final int idWidth;

  /// The aligned block a Wishbone burst request on [bus] covers.
  final int wishboneBurstBeats;

  /// The IDs of the AXI4 exclusive monitor on [bus], or null for no
  /// monitor. See [HarborMemorySlavePort.create].
  final HarborAxi4Exclusive? exclusive;

  /// Read channels on AXI4. Channel 0 is [bus]. Channel k is the read-only
  /// port `bus_r<k>` in [readBuses]. Wishbone and TileLink have 1.
  final int readChannels;

  /// Requests each memory port holds in flight. The default is 1 on
  /// Wishbone and 8 on AXI4 and TileLink. Wishbone takes only 1.
  final int outstanding;

  /// Merge sequential narrow writes into one BL8 burst in the Wishbone burst
  /// adapter. Wishbone only.
  final bool writeCombine;

  /// Empty controller cycles between two read commands on AXI4 and
  /// TileLink. The default is 1 until seamless reads are proven on silicon.
  /// Try 0 on Xilinx for full read bandwidth. The ECP5 PHY needs 1. Wishbone
  /// ignores this (its default is 0, and any value is accepted) since its
  /// adapter keeps one read in flight.
  final int readGap;

  /// Controller words in the read buffer of each read channel. The default
  /// is 2 with one request in flight, else 4.
  final int readWords;

  /// Simulation only, on a Xilinx target. The controller skips calibration
  /// and there is no PHY: the controller side of the PHY goes to the `phy_*`
  /// ports, for a model on `ddr_clk`.
  final bool fastSim;

  /// Memory clock cycles that the controller reset guard keeps rst_n low
  /// after the domain reset releases. The guard covers the openXC7 MMCM lock.
  /// The JEDEC 200 us and 500 us waits stay in the init ROM. The default is
  /// 4095. A shorter hold is for simulation only. [fastSim] fixes the hold at
  /// 15 cycles, so a value other than 4095 with [fastSim] is refused.
  final int powerOnCycles;

  /// Under Verilator, present the DRAM as a host-side C++ mmap model instead of
  /// a Verilated behavioral RAM. The memory bus is routed to top-level ports and
  /// a [DramStore] drives it, so the whole address space is presented but only
  /// the pages the firmware touches cost host memory. Off by default, so the
  /// standalone sim tests keep the self-contained RTL RAM.
  final bool simExternalMem;

  /// Size of the train (knob-ABI) window in bytes. genip maps it at
  /// baseAddress + config.size - [trainWindowSize].
  static const int trainWindowSize = 0x1000;

  /// The knob-ABI registers are 8-byte strided (a clean 64-bit stride, so the
  /// register index is the byte offset >> [trainStrideLog2]).
  static const int trainStride = 8;
  static const int trainStrideLog2 = 3;

  /// The memory slave port. On a hardware target it crosses from `clk` to
  /// `ddr_clk` in the port layer.
  late final HarborMemorySlavePort bus;

  /// The read-only ports of read channels 1 and up.
  late final List<HarborMemorySlavePort> readBuses;

  /// The knob-ABI register slave, present only when [runtimeTrainable]. It
  /// crosses to `ddr_clk` the same way.
  BusSlavePort? trainBus;

  /// The wrapped controller, exposed for simulation tests.
  Ddr3Controller? controller;

  /// The event signals of the [Ddr3PerformanceMonitor], by event name.
  /// Each is also the output `perf_<name>`. Only a build with
  /// [performanceMonitor] has them.
  final Map<String, Logic> performanceEvents = {};

  /// The clock of [performanceEvents], or null when there are no events.
  Logic? performanceClock;

  /// The reset of [performanceEvents], or null when there are no events.
  Logic? performanceReset;

  /// True when [target] is a Lattice ECP5, which builds [Ddr3PhyEcp5].
  bool get isEcp5 => switch (target) {
    HarborFpgaTarget(vendor: HarborFpgaVendor.ecp5) => true,
    _ => false,
  };

  late final DdrParams _p;

  HarborDdr3({
    required this.config,
    required this.baseAddress,
    required this.clockHz,
    this.target,
    int? busAddressWidth,
    int? busDataWidth,
    this.ckPeriodPs = 3333,
    this.controllerGearRatio = 1,
    this.sameClock = false,
    this.performanceMonitor = false,
    this.runtimeTrainable = false,
    this.memoryFormFactor = HarborMemoryFormFactor.chip,
    this.simExternalMem = false,
    this.protocol = HarborFabricKind.wishbone,
    this.idWidth = 1,
    this.wishboneBurstBeats = 8,
    this.exclusive,
    this.readChannels = 1,
    int? outstanding,
    int? readWords,
    this.fastSim = false,
    this.powerOnCycles = 4095,
    this.writeCombine = false,
    int? readGap,
    super.name = 'ddr3',
  }) : outstanding = outstanding ?? _defaultOutstanding(target, protocol),
       readWords =
           readWords ??
           defaultReadWords(
             outstanding ?? _defaultOutstanding(target, protocol),
           ),
       readGap = readGap ?? defaultReadGap(protocol),
       super(
         _definitionName(
           config: config,
           target: target,
           busAddressWidth: busAddressWidth ?? config.size.bitLength,
           busDataWidth: busDataWidth ?? 32,
           ckPeriodPs: ckPeriodPs,
           controllerGearRatio: controllerGearRatio,
           sameClock: sameClock,
           performanceMonitor: performanceMonitor,
           runtimeTrainable: runtimeTrainable,
           simExternalMem: simExternalMem,
           protocol: protocol,
           idWidth: idWidth,
           wishboneBurstBeats: wishboneBurstBeats,
           readChannels: readChannels,
           outstanding: outstanding ?? _defaultOutstanding(target, protocol),
           readWords:
               readWords ??
               defaultReadWords(
                 outstanding ?? _defaultOutstanding(target, protocol),
               ),
           fastSim: fastSim,
           powerOnCycles: powerOnCycles,
           writeCombine: writeCombine,
           readGap: readGap ?? defaultReadGap(protocol),
           exclusive: exclusive,
         ),
       ) {
    final wishbone = protocol == HarborFabricKind.wishbone;
    if (wishbone && this.outstanding != 1) {
      throw ArgumentError.value(
        this.outstanding,
        'outstanding',
        'a Wishbone port holds 1 request',
      );
    }
    if (performanceMonitor &&
        (wishbone || !sameClock || target is HarborSimTarget)) {
      throw ArgumentError.value(
        performanceMonitor,
        'performanceMonitor',
        'needs sameClock, an AXI4 or TileLink port and a hardware target',
      );
    }
    if (writeCombine && !wishbone) {
      throw ArgumentError.value(
        writeCombine,
        'writeCombine',
        'is for the Wishbone burst adapter only',
      );
    }
    // Wishbone ignores readGap (the controller always runs its gap at 0
    // there), so the ECP5 seamless-read guard is for AXI4 and TileLink only.
    if (this.readGap < 0 ||
        this.readGap > 7 ||
        (!wishbone && isEcp5 && this.readGap < 1)) {
      throw ArgumentError.value(
        this.readGap,
        'readGap',
        'must be 0 to 7, and at least 1 on ECP5',
      );
    }
    if (readChannels < 1 || readChannels > Ddr3MemoryPort.maxReadChannels) {
      throw ArgumentError.value(
        readChannels,
        'readChannels',
        'must be 1 to ${Ddr3MemoryPort.maxReadChannels}',
      );
    }
    if (readChannels > 1 && protocol != HarborFabricKind.axi4) {
      throw ArgumentError.value(
        readChannels,
        'readChannels',
        'more than 1 read channel needs an AXI4 port',
      );
    }
    if (this.outstanding < 1) {
      throw ArgumentError.value(
        this.outstanding,
        'outstanding',
        'must be >= 1',
      );
    }
    if (powerOnCycles < 1 || powerOnCycles > 4095) {
      throw ArgumentError.value(
        powerOnCycles,
        'powerOnCycles',
        'must be 1 to 4095',
      );
    }
    if (fastSim && powerOnCycles != 4095) {
      throw ArgumentError.value(
        powerOnCycles,
        'powerOnCycles',
        'fastSim fixes the hold at 15 cycles',
      );
    }
    final xilinx = switch (target) {
      HarborFpgaTarget(
        vendor: HarborFpgaVendor.ecp5 || HarborFpgaVendor.ice40,
      ) ||
      HarborSimTarget() ||
      null => false,
      _ => true,
    };
    if (fastSim && (!xilinx || controllerGearRatio != 1)) {
      throw ArgumentError.value(
        fastSim,
        'fastSim',
        'needs a Xilinx target and controllerGearRatio 1',
      );
    }
    // fastSim builds no PHY, so a target wired to real sdram_* pads is a
    // bitstream build, not a test. Board presets carry those pins only when
    // asked to, so this cannot fire on the bare targets a sim build uses.
    final fpgaTarget = target;
    if (fastSim &&
        fpgaTarget is HarborFpgaTarget &&
        fpgaTarget.pinMap.keys.any((k) => k.startsWith('sdram_'))) {
      throw ArgumentError.value(
        fastSim,
        'fastSim',
        'the target wires sdram_* pads for a bitstream; fastSim has no PHY',
      );
    }
    final clk = addInput('clk', Logic());
    final reset = addInput('reset', Logic());
    // The sim memory runs on `clk`, so only a hardware build crosses.
    final sim = target is HarborSimTarget;
    final same = sameClock && !sim;
    if (same && controllerGearRatio != 1) {
      throw ArgumentError.value(
        sameClock,
        'sameClock',
        'needs controllerGearRatio 1',
      );
    }
    final ddrClk = same ? clk : addInput('ddr_clk', Logic());
    final ddrResetIn = same ? reset : addInput('ddr_reset', Logic());
    final portReset = same ? addInput(portResetInput, Logic()) : null;
    // CK/8 controller (gearRatio 2): ddr_clk is the CK/8 logic clock and the
    // SERDES/PHY + gearbox run on a separate CK/4 clock. gearRatio 1 keeps a
    // single clock (no new port), so the elaborated RTL is byte-identical.
    final serdesClk = controllerGearRatio > 1
        ? addInput('ddr_serdes_clk', Logic())
        : ddrClk;
    final ddrCk = addInput('ddr_ck_fast', Logic());
    final ddrCk90 = addInput('ddr_ck90_fast', Logic());
    addInput(
      'ddr_ck_dqs_fast',
      Logic(),
    ); // provided by genip; unused by this PHY
    final idelayRef = addInput('ddr_idelay_ref', Logic());

    final busDW = busDataWidth ?? 32;
    final busAW = busAddressWidth ?? config.size.bitLength;
    // ddr_reset can come from another clock domain. It asserts at once and
    // releases on ddr_clk. With sameClock the reset is already synchronous.
    final ddrReset = sim || same ? ddrResetIn : _syncReset(ddrClk, ddrResetIn);
    final devClk = sim ? clk : ddrClk;
    final devReset = sim ? reset : portReset ?? ddrReset;
    final fabric = HarborFabricClock(clk: clk, reset: reset);
    final waistConfig = HarborMemoryWaistConfig(
      addressWidth: busAW,
      dataWidth: busDW,
      idWidth: idWidth,
      outstanding: this.outstanding,
    );
    bus = HarborMemorySlavePort.create(
      module: this,
      name: 'bus',
      kind: protocol,
      config: waistConfig,
      clk: devClk,
      reset: devReset,
      wishboneBurstBeats: wishboneBurstBeats,
      fabricClock: fabric,
      exclusive: exclusive,
      deviceAddressWidth: (config.size - 1).bitLength,
    );
    readBuses = [
      for (var k = 1; k < readChannels; k++)
        HarborMemorySlavePort.create(
          module: this,
          name: 'bus_r$k',
          kind: protocol,
          config: waistConfig,
          clk: devClk,
          reset: devReset,
          fabricClock: fabric,
          readOnly: true,
        ),
    ];

    if (isEcp5 && controllerGearRatio != 1) {
      throw ArgumentError.value(
        controllerGearRatio,
        'controllerGearRatio',
        'the ECP5 DDR3 PHY needs a CK/4 controller',
      );
    }
    // The controller runs CL 6 and CWL 5. JEDEC allows CWL 5 only at
    // tCK 2.5 ns or more, so a faster CK is out of spec.
    if (ckPeriodPs < 2500) {
      throw ArgumentError.value(
        ckPeriodPs,
        'ckPeriodPs',
        'CWL 5 needs tCK of at least 2500 ps',
      );
    }
    // The ECP5 board is the OrangeCrab r0.2 (MT41K64M16). On Xilinx the
    // geometry comes from the config. The sim memory has no controller, so it
    // keeps the Arty geometry and skips the config check.
    final p = isEcp5
        ? DdrParams.orangeCrab(ckPeriodPs: ckPeriodPs)
        : target is HarborSimTarget
        ? DdrParams.artyS7(
            ckPeriodPs: ckPeriodPs,
            controllerGearRatio: controllerGearRatio,
          )
        : DdrParams.fromConfig(
            config,
            ckPeriodPs: ckPeriodPs,
            controllerGearRatio: controllerGearRatio,
          );
    _p = p;

    // Knob-ABI register slave (train=runtime only). The port layer crosses
    // it into the DDR clock domain.
    if (runtimeTrainable) {
      trainBus = BusSlavePort.create(
        module: this,
        name: 'train',
        kind: protocol,
        // FULL bus width: the fabric decoder drives every slave the
        // range-relative address AND data at bus width. The wb2 boundary in
        // _build narrows data/sel and converts the word address to the
        // controller's fixed 32-bit / register-index port.
        addressWidth: busAW,
        dataWidth: busDW,
        clk: devClk,
        reset: devReset,
        useErr: true,
        fabricClock: fabric,
      );
      trainBus!.err! <= Const(0);
    }

    // Sticky: a bus cycle on either port ended with an error. The device
    // gives no error itself, so this is a crossing that poisoned an access
    // during a DDR clock reset, or a request the port layer refused.
    final errBeat = [
      for (final b in [bus, ...readBuses])
        harborPortErrorBeat(b.interfaceRef.internalInterface!),
      if (trainBus != null)
        harborPortErrorBeat(trainBus!.interfaceRef.internalInterface!),
    ].reduce((a, b) => a | b);
    final busErr = Logic(name: 'bus_error_sticky');
    Sequential(clk, [
      If(
        reset,
        then: [busErr < 0],
        orElse: [
          If(errBeat, then: [busErr < 1]),
        ],
      ),
    ]);
    addOutput('bus_error') <= busErr;
    addOutput('init_done');
    addOutput('cal_done');
    addOutput('cal_failed');
    addOutput('cal_state', width: 6);
    addOutput('cal_attempts', width: 8);

    // Under Verilator there is no PHY, so there are no pads to expose and
    // nothing to drive them. Creating them anyway would leave the bidirectional
    // dq/dqs nets undriven, which is exactly the tristate shape Verilator
    // handles worst.
    if (target is HarborSimTarget) {
      output('init_done') <= Const(1);
      output('cal_done') <= Const(1);
      output('cal_failed') <= Const(0);
      output('cal_state') <= Const(Ddr3Controller.calStateDone, width: 6);
      output('cal_attempts') <= Const(1, width: 8);
      if (simExternalMem) {
        _buildSimExternal(busDW, busAW);
      } else {
        _buildSim(clk, busDW);
      }
      return;
    }

    if (fastSim) {
      _build(
        clk,
        reset,
        ddrClk,
        serdesClk,
        ddrReset,
        ddrCk,
        ddrCk90,
        idelayRef,
        p,
        busDW,
        busAW,
      );
      return;
    }

    // SDRAM pads (single-ended SSTL135 + explicit _n complements; matches the
    // legacy Xilinx path so the genip exposePin list is unchanged).
    createPort('sdram_ck', PortDirection.output);
    createPort('sdram_ck_n', PortDirection.output);
    createPort('sdram_cke', PortDirection.output);
    createPort('sdram_cs_n', PortDirection.output);
    createPort('sdram_ras_n', PortDirection.output);
    createPort('sdram_cas_n', PortDirection.output);
    createPort('sdram_we_n', PortDirection.output);
    createPort('sdram_ba', PortDirection.output, width: p.baBits);
    createPort('sdram_addr', PortDirection.output, width: p.rowBits);
    createPort('sdram_dm', PortDirection.output, width: p.lanes);
    createPort('sdram_dq', PortDirection.inOut, width: p.dqBits * p.lanes);
    createPort('sdram_dqs', PortDirection.inOut, width: p.lanes);
    createPort('sdram_dqs_n', PortDirection.inOut, width: p.lanes);
    createPort('sdram_odt', PortDirection.output);
    createPort('sdram_reset_n', PortDirection.output);

    _build(
      clk,
      reset,
      ddrClk,
      serdesClk,
      ddrReset,
      ddrCk,
      ddrCk90,
      idelayRef,
      p,
      busDW,
      busAW,
    );
  }

  /// The default [readWords]: 2 with one request in flight, else 4.
  static int defaultReadWords(int outstanding) => outstanding == 1 ? 2 : 4;

  /// The default [outstanding] for a port of [protocol] on [target].
  static int _defaultOutstanding(
    HarborDeviceTarget? target,
    HarborFabricKind protocol,
  ) => target == null
      ? (protocol == HarborFabricKind.wishbone ? 1 : 8)
      : target.defaultOutstanding(protocol);

  /// The default [readGap] for a port of [protocol]. Wishbone ignores
  /// [readGap] (it always runs the controller gap at 0), so its default is
  /// 0 and not the AXI4/TileLink seamless-read guard value of 1.
  static int defaultReadGap(HarborFabricKind protocol) =>
      protocol == HarborFabricKind.wishbone ? 0 : 1;

  static String _definitionName({
    required HarborDdrConfig config,
    required HarborDeviceTarget? target,
    required int busAddressWidth,
    required int busDataWidth,
    required int ckPeriodPs,
    required int controllerGearRatio,
    required bool sameClock,
    required bool performanceMonitor,
    required bool runtimeTrainable,
    required bool simExternalMem,
    required HarborFabricKind protocol,
    required int idWidth,
    required int wishboneBurstBeats,
    required int readChannels,
    required int outstanding,
    required int readWords,
    required bool fastSim,
    required int powerOnCycles,
    required bool writeCombine,
    required int readGap,
    required HarborAxi4Exclusive? exclusive,
  }) {
    final sim = target is HarborSimTarget;
    final ecp5 = switch (target) {
      HarborFpgaTarget(vendor: HarborFpgaVendor.ecp5) => true,
      _ => false,
    };
    final phy = switch (target) {
      null => 'generic',
      HarborSimTarget() => simExternalMem ? 'simext' : 'sim',
      HarborFpgaTarget(:final vendor, :final useHimbaechel) =>
        useHimbaechel ? '${vendor.name}_himbaechel' : vendor.name,
      _ => target.name.replaceAll(RegExp('[^A-Za-z0-9]'), '_'),
    };
    final burst = protocol == HarborFabricKind.wishbone
        ? '_b$wishboneBurstBeats'
        : '';
    final cdc = sim ? 0 : harborCdcDepth(outstanding);
    final sc = sameClock && !sim;
    if (protocol == HarborFabricKind.wishbone) {
      final dm = ecp5 && config.dmRemapping != null
          ? '_dm${config.dmRemapping!.join()}'
          : '';
      return 'HarborDdr3_${phy}_s${config.size}_a${busAddressWidth}'
          '_d${busDataWidth}_ck${ckPeriodPs}_g$controllerGearRatio'
          '${runtimeTrainable ? '_rt' : ''}${writeCombine ? '_wc' : ''}$dm'
          '${config.readReturnStage ? '_rr' : ''}'
          '_${protocol.name}_i${idWidth}_n${outstanding}_q$cdc$burst'
          '${fastSim ? '_fast' : ''}'
          '${powerOnCycles != 4095 ? '_p$powerOnCycles' : ''}'
          '${sc ? '_sc' : ''}';
    }
    final c = config;
    return harborStableDefinitionName(
      'HarborDdr3_${phy}_${protocol.name}_i${idWidth}_n${outstanding}'
      '_c${readChannels}_q$cdc$burst',
      [
        's${c.size}',
        'a$busAddressWidth',
        'd$busDataWidth',
        'ck$ckPeriodPs',
        'g$controllerGearRatio',
        if (runtimeTrainable) 'rt',
        '${c.type.name}w${c.dataWidth}f${c.frequency}k${c.ranks}'
            'b${c.banks}r${c.rowWidth}c${c.colWidth}l${c.casLatency}'
            '${c.density.name}',
        if (ecp5 && c.dmRemapping != null) 'dm${c.dmRemapping!.join()}',
        if (c.readReturnStage) 'rr',
        'rw$readWords',
        'rg$readGap',
        if (fastSim) 'fast',
        if (powerOnCycles != 4095) 'p$powerOnCycles',
        if (sc) 'sc',
        if (performanceMonitor) 'pm',
        ?exclusive?.tag,
      ],
    );
  }

  /// The device side reset of every memory port together.
  Logic get _clear => [
    for (final b in [bus, ...readBuses]) b.reset,
  ].reduce((a, b) => a | b);

  /// One waist for the one-beat sim memory. With more read channels it
  /// takes one request at a time from the ports, round robin, and sends the
  /// answer back to the port it came from.
  HarborMemoryWaist _simWaist(Logic clk) {
    if (readBuses.isEmpty) return bus.waist;
    final ws = [bus.waist, for (final b in readBuses) b.waist];
    final m = HarborMemoryWaist(bus.waist.config);
    final n = ws.length;
    final busy = Logic(name: 'sim_merge_busy');
    final own = [for (var c = 0; c < n; c++) Logic(name: 'sim_merge_own$c')];
    final g = roundRobin('sim_merge', clk, _clear, [
      for (final w in ws) w.reqValid & ~busy & m.reqReady,
    ]);
    m.reqValid <= ~busy & anyOf([for (final w in ws) w.reqValid]);
    m.reqId <= pick(g, [for (final w in ws) w.reqId]);
    m.reqWrite <= pick(g, [for (final w in ws) w.reqWrite]);
    m.reqAddr <= pick(g, [for (final w in ws) w.reqAddr]);
    m.reqLen <= pick(g, [for (final w in ws) w.reqLen]);
    m.reqSize <= pick(g, [for (final w in ws) w.reqSize]);
    m.reqBurst <= pick(g, [for (final w in ws) w.reqBurst]);
    m.reqExclusive <= pick(g, [for (final w in ws) w.reqExclusive]);
    m.wdataValid <= ws[0].wdataValid & own[0];
    m.wdataData <= ws[0].wdataData;
    m.wdataStrb <= ws[0].wdataStrb;
    m.wdataLast <= ws[0].wdataLast;
    m.rdataReady <= pick(own, [for (final w in ws) w.rdataReady]);
    m.wrespReady <= ws[0].wrespReady & own[0];
    for (var c = 0; c < n; c++) {
      final w = ws[c];
      w.reqReady <= g[c];
      w.rdataValid <= m.rdataValid & own[c];
      w.rdataId <= m.rdataId;
      w.rdataData <= m.rdataData;
      w.rdataErr <= m.rdataErr;
      w.rdataLast <= m.rdataLast;
      w.rdataExOkay <= m.rdataExOkay;
      if (c == 0) {
        w.wdataReady <= m.wdataReady & own[0];
        w.wrespValid <= m.wrespValid & own[0];
        w.wrespId <= m.wrespId;
        w.wrespErr <= m.wrespErr;
        w.wrespExOkay <= m.wrespExOkay;
      } else {
        w.wdataReady <= Const(0);
        w.wrespValid <= Const(0);
        w.wrespId <= Const(0, width: w.config.idWidth);
        w.wrespErr <= Const(0);
        w.wrespExOkay <= Const(0);
      }
    }
    final done =
        (m.rdataValid & m.rdataReady & m.rdataLast) |
        (m.wrespValid & m.wrespReady);
    final take = m.reqValid & m.reqReady;
    Sequential(clk, reset: _clear, [
      If.block([
        Iff(take, [busy < 1, for (var c = 0; c < n; c++) own[c] < g[c]]),
        ElseIf(done, [busy < 0]),
      ]),
    ]);
    return m;
  }

  /// Verilator build: a behavioral memory on the same bus port, at the same
  /// base address, with the same device tree. No CDC, no burst adapter, no
  /// controller, no PHY, so no calibration to sit through before the first
  /// access. The timing this drops is exactly the timing Verilator could not
  /// have reproduced anyway.
  void _buildSim(Logic clk, int busDW) {
    final words = usableSize ~/ (busDW ~/ 8);
    final ack = Logic(name: 'mem_ack');
    final datOut = Logic(name: 'mem_dat_r', width: busDW);
    final beats = HarborMemoryBeats(
      clk: clk,
      reset: _clear,
      waist: _simWaist(clk),
      ack: ack,
      dataOut: datOut,
    );
    final dram = HarborSimDram(
      addrWidth: beats.addr.width,
      dataWidth: busDW,
      words: words,
      byteSize: usableSize,
    );
    addSubModule(dram);
    dram.input('clk').srcConnection! <= clk;
    dram.input('reset').srcConnection! <= _clear;
    dram.input('stb').srcConnection! <= beats.stb;
    dram.input('we').srcConnection! <= beats.we;
    dram.input('adr').srcConnection! <= beats.addr;
    dram.input('dat_w').srcConnection! <= beats.dataIn;
    dram.input('sel').srcConnection! <= beats.sel;
    // No classic/registered-feedback burst from the fabric yet, so this
    // leaf always sees a classic cycle.
    dram.input('cti').srcConnection! <= Const(0, width: 3);
    ack <= dram.output('ack');
    datOut <= dram.output('dat_r');
  }

  // Set by [_buildSimExternal] for [simModels] to size the host store.
  int? _simBusDW;
  int? _simByteSize;

  /// Verilator with a host-side model: route the beats of the memory port to
  /// top-level ports so a C++ [DramStore] can be the slave, the same split-port
  /// move the SDIO controller uses under sim. The store mmaps the whole address
  /// space, so only the pages the firmware touches cost host memory. Behaviour
  /// mirrors [_buildSim]: a single-cycle wishbone-B4 slave on the bus clock.
  void _buildSimExternal(int busDW, int busAW) {
    final ack = Logic(name: 'mem_ack_in');
    final datOut = Logic(name: 'mem_dat_r_in', width: busDW);
    final beats = HarborMemoryBeats(
      clk: input('clk'),
      reset: _clear,
      waist: _simWaist(input('clk')),
      ack: ack,
      dataOut: datOut,
    );
    createPort('mem_stb', PortDirection.output);
    createPort('mem_we', PortDirection.output);
    createPort('mem_adr', PortDirection.output, width: busAW);
    createPort('mem_dat_w', PortDirection.output, width: busDW);
    createPort('mem_sel', PortDirection.output, width: busDW ~/ 8);
    createPort('mem_ack', PortDirection.input);
    createPort('mem_dat_r', PortDirection.input, width: busDW);
    output('mem_stb') <= beats.stb;
    output('mem_we') <= beats.we;
    output('mem_adr') <= beats.addr;
    output('mem_dat_w') <= beats.dataIn;
    output('mem_sel') <= beats.sel;
    ack <= input('mem_ack');
    datOut <= input('mem_dat_r');
    _simBusDW = busDW;
    _simByteSize = usableSize;
  }

  @override
  List<HarborSimModel> simModels(HarborSimModelContext ctx) {
    // Only when the memory bus was routed to the top (simExternalMem, a
    // Verilator build). Otherwise the RTL RAM stands in and there is nothing
    // for a host model to drive.
    final stb = ctx.topPort('mem_stb');
    final we = ctx.topPort('mem_we');
    final adr = ctx.topPort('mem_adr');
    final datW = ctx.topPort('mem_dat_w');
    final sel = ctx.topPort('mem_sel');
    final ack = ctx.topPort('mem_ack');
    final datR = ctx.topPort('mem_dat_r');
    if ([stb, we, adr, datW, sel, ack, datR].any((p) => p == null)) {
      return const [];
    }
    final lanes = (_simBusDW ?? 64) ~/ 8;
    final bytes = _simByteSize ?? usableSize;
    final inst = '${name}_store';
    return [
      HarborSimModel(
        className: 'DramStore',
        // Ticked on the PRIMARY clock (the harness level-gates on the fastest
        // clock), but the bus runs on the peripheral's own domain, so the model
        // is handed that clock and edge-detects it: the handshake must advance
        // once per FABRIC cycle, not once per primary tick, or the ack pulse
        // toggles away before the slower fabric samples it.
        clockPort: ctx.primaryClockPort,
        header: _dramStoreHeader,
        declaration: 'static DramStore $inst("$name", ${bytes}ull, $lanes);',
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

  /// The host-side DRAM model. A wishbone-B4 single-cycle slave backed by an
  /// anonymous mmap, so the full address space is presented but only touched
  /// pages are resident. Ticks lockstep with the primary clock (the bus port
  /// runs on it), mirroring the RTL always_ff it stands in for.
  static const _dramStoreHeader = r'''
#pragma once
// Behavioral DRAM for the Verilator harness. Presents the whole address space
// as host memory backed by an anonymous mmap, so only the pages the firmware
// touches cost real memory. Replaces the DDR3 controller + PHY (vendor IP).
//
// A wishbone-B4 single-cycle slave. It mirrors the RTL it stands in for:
//   ack   <= stb & ~ack;   (registered; the master drops stb on the ack)
//   dat_r <= mem[widx];    (registered read, one memory word per access)
// The harness ticks every model on the primary clock (its fastest), but the
// bus runs on the peripheral's own domain, handed in as `clk`. The model
// edge-detects it and advances the handshake once per FABRIC rising edge: the
// primary clock is faster, so a level tick would fire several times per bus
// cycle and toggle the ack pulse away before the fabric ever samples it.
#include <cstdio>
#include <cstdint>
#include <sys/mman.h>

struct DramStore {
  const char* tag;
  uint64_t bytes;   // size of the address space (a power of two)
  int lanes;        // byte lanes in one bus word
  uint8_t* base;    // mmap-backed store, or nullptr on failure
  int prev_clk = 0; // last bus-clock level, for rising-edge detection
  uint8_t ack = 0;  // registered outputs to the bus
  uint64_t dat_r = 0;

  DramStore(const char* t, uint64_t sz, int l) : tag(t), bytes(sz), lanes(l) {
    base = (uint8_t*)mmap(nullptr, bytes, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (base == MAP_FAILED) {
      fprintf(stderr, "[dram] %s: mmap of %llu bytes failed\n", tag,
              (unsigned long long)bytes);
      base = nullptr;
    }
  }

  // Load a raw image at the base of the store (offset 0). Optional: the boot
  // firmware is usually a ROM in the RTL, but a DRAM image can be preloaded.
  void open_image(const char* path) {
    if (!base) return;
    FILE* f = fopen(path, "rb");
    if (!f) {
      fprintf(stderr, "[dram] %s: cannot open %s\n", tag, path);
      return;
    }
    size_t n = fread(base, 1, bytes, f);
    fclose(f);
    fprintf(stderr, "[dram] %s: loaded %zu bytes from %s\n", tag, n, path);
  }

  void tick(uint8_t clk, uint8_t stb, uint8_t we, uint64_t adr, uint64_t dat_w,
            uint8_t sel) {
    if (!base) return;
    // Advance only on the bus clock's rising edge, so the handshake matches the
    // fabric cycle rather than the faster primary tick.
    int rising = clk && !prev_clk;
    prev_clk = clk;
    if (!rising) return;
    // Idle: no access, so ack stays low and no stray address faults a page in.
    if (!stb) {
      ack = 0;
      return;
    }
    // ack = stb & ~ack, with stb known 1 here, and the write is gated on the
    // same pre-edge ~ack so a held access writes exactly once.
    uint8_t prev_ack = ack;
    ack = prev_ack ? 0 : 1;
    uint64_t off = (adr & (bytes - 1)) & ~(uint64_t)(lanes - 1);
    uint8_t* word = base + off;
    uint64_t old = 0;
    for (int l = 0; l < lanes; l++) old |= (uint64_t)word[l] << (8 * l);
    if (!prev_ack && we) {
      for (int l = 0; l < lanes; l++)
        if (sel & (1u << l)) word[l] = (dat_w >> (8 * l)) & 0xff;
    }
    dat_r = old;
  }
};
''';

  Logic _syncReset(Logic clk, Logic reset) {
    final stage1 = Logic(name: 'ddr_reset_sync1');
    final stage2 = Logic(name: 'ddr_reset_sync2');
    Sequential(
      clk,
      [stage1 < 0, stage2 < stage1],
      reset: reset,
      resetValues: {stage1: 1, stage2: 1},
      asyncReset: true,
    );
    return stage2;
  }

  // The controller status on the one clock, with no crossing.
  void _buildStatusSameClock(Logic clk, Logic reset, Ddr3Controller ctrl) {
    // Registered, so a flag has no glitch from the compare of the state.
    final flags = Logic(name: 'status_flags', width: 3);
    Sequential(clk, [
      If(
        reset,
        then: [flags < 0],
        orElse: [
          flags <
              [
                ctrl.calFailed ?? Const(0),
                ctrl.calState.eq(Ddr3Controller.calStateDone) & ctrl.initDone,
                ctrl.initDone,
              ].concat(),
        ],
      ),
    ]);
    final failed = Logic(name: 'cal_failed_sticky');
    Sequential(clk, [
      If(
        reset,
        then: [failed < 0],
        orElse: [
          If(flags[2], then: [failed < 1]),
        ],
      ),
    ]);
    output('init_done') <= flags[0];
    output('cal_done') <= flags[1];
    output('cal_failed') <= failed;
    output('cal_state') <= ctrl.calState;
    output('cal_attempts') <= ctrl.calStarts;
  }

  // Crosses the controller status from ddr_clk to clk.
  void _buildStatus(
    Logic clk,
    Logic reset,
    Logic ddrClk,
    Logic ddrReset,
    Ddr3Controller ctrl,
  ) {
    // Registered on ddr_clk, so the synchronizer sees no glitches.
    final flags = Logic(name: 'ddr_status_flags', width: 3);
    Sequential(ddrClk, [
      If(
        ddrReset,
        then: [flags < 0],
        orElse: [
          flags <
              [
                ctrl.calFailed ?? Const(0),
                ctrl.calState.eq(Ddr3Controller.calStateDone) & ctrl.initDone,
                ctrl.initDone,
              ].concat(),
        ],
      ),
    ]);
    final sync = addSubModule(HarborCdcSync(width: 3, name: 'status_sync'));
    sync.input('async_in').srcConnection! <= flags;
    sync.input('dst_clk').srcConnection! <= clk;
    sync.input('dst_reset').srcConnection! <= reset;
    final level = sync.syncOut;

    final failed = Logic(name: 'cal_failed_sticky');
    Sequential(clk, [
      If(
        reset,
        then: [failed < 0],
        orElse: [
          If(level[2], then: [failed < 1]),
        ],
      ),
    ]);
    output('init_done') <= level[0];
    output('cal_done') <= level[1];
    output('cal_failed') <= failed;

    final hs = addSubModule(
      HarborCdcHandshake(dataWidth: 14, name: 'cal_state_cdc'),
    );
    hs.input('src_clk').srcConnection! <= ddrClk;
    hs.input('src_reset').srcConnection! <= ddrReset;
    hs.input('src_data').srcConnection! <=
        [ctrl.calStarts, ctrl.calState].concat();
    hs.input('src_valid').srcConnection! <= Const(1);
    hs.input('dst_clk').srcConnection! <= clk;
    hs.input('dst_reset').srcConnection! <= reset;
    hs.input('dst_ready').srcConnection! <= ~hs.output('dst_valid');
    final state = Logic(name: 'cal_state_sync', width: 6);
    final attempts = Logic(name: 'cal_attempts_sync', width: 8);
    Sequential(clk, [
      If(
        reset,
        then: [state < 0, attempts < 0],
        orElse: [
          If(
            hs.output('dst_valid'),
            then: [
              state < hs.output('dst_data').slice(5, 0),
              attempts < hs.output('dst_data').slice(13, 6),
            ],
          ),
        ],
      ),
    ]);
    output('cal_state') <= state;
    output('cal_attempts') <= attempts;
  }

  void _build(
    Logic clk,
    Logic reset,
    Logic ddrClk,
    Logic serdesClk,
    Logic ddrReset,
    Logic ddrCk,
    Logic ddrCk90,
    Logic idelayRef,
    DdrParams p,
    int busDW,
    int busAW,
  ) {
    // Power-on reset on the DDR clock: hold rst_n low for [powerOnCycles] cycles
    // after the domain reset releases (openXC7 MMCM LOCKED may never reach the fabric), the
    // same guard the standalone harness proved.
    final porCnt = Logic(name: 'ddr_por_cnt', width: 12);
    final rstN = Logic(name: 'ddr_rst_n');
    Sequential(ddrClk, [
      If(
        ddrReset,
        then: [porCnt < Const(0, width: 12), rstN < Const(0)],
        orElse: [
          If(
            porCnt.lt(fastSim ? 15 : powerOnCycles),
            then: [porCnt < porCnt + 1, rstN < Const(0)],
            orElse: [rstN < Const(1)],
          ),
        ],
      ),
    ]);

    final wishbone = protocol == HarborFabricKind.wishbone;
    // --- Wishbone: one beat at a time from the memory port, on ddr clk ---
    Logic? beatAck;
    Logic? beatData;
    HarborMemoryBeats? beats;
    if (wishbone) {
      beatAck = Logic(name: 'beat_ack');
      beatData = Logic(name: 'beat_data', width: busDW);
      beats = HarborMemoryBeats(
        clk: ddrClk,
        reset: bus.reset,
        waist: bus.waist,
        ack: beatAck,
        dataOut: beatData,
      );
    }

    // --- front end + controller <-> phy, all on ddr clk ---
    // Placeholder nets break the controller<->front end<->phy construction
    // cycles.
    final ctrlStall = Logic(name: 'ctrl_stall');
    final ctrlAck = Logic(name: 'ctrl_ack');
    final ctrlAckAux = Logic(
      name: 'ctrl_ack_aux',
      width: Ddr3Controller.auxWidth,
    );
    final ctrlData = Logic(name: 'ctrl_data', width: p.wbDataBits);
    final phyData = Logic(
      name: 'phy_iserdes_data',
      width: p.dqBits * p.lanes * 8,
    );
    final phyDqs = Logic(name: 'phy_iserdes_dqs', width: p.lanes * 8);
    final phyBsRef = Logic(name: 'phy_iserdes_bsref', width: p.lanes * 8);
    final phyRdy = Logic(name: 'phy_idelayctrl_rdy');

    final Module front;
    if (wishbone) {
      front = Ddr3BurstAdapter(
        busAddrWidth: busAW,
        ddrAddrWidth: p.wbAddrBits,
        busDataWidth: busDW,
        ddrDataWidth: p.wbDataBits,
        auxWidth: Ddr3Controller.auxWidth,
        writeCombine: writeCombine,
        clk: ddrClk,
        // The crossing device side and the adapter reset together, so a stale
        // response cannot complete the first request after a reset.
        reset: bus.reset,
        ctrlReset: ddrReset,
        sCyc: beats!.stb,
        sStb: Const(1),
        sWe: beats.we,
        sAddr: beats.addr,
        sData: beats.dataIn,
        sSel: beats.sel,
        sLast: beats.last,
        mStall: ctrlStall,
        mAck: ctrlAck,
        mAckAux: ctrlAckAux,
        mData: ctrlData,
      );
      beatAck! <= front.output('s_ack');
      beatData! <= front.output('s_data_out');
    } else {
      front = Ddr3MemoryPort(
        clk: ddrClk,
        reset: tryInput(portResetInput) ?? ddrReset,
        // The crossings and the front end reset together, so a stale answer
        // cannot complete a request after a reset.
        clear: _clear,
        waists: [bus.waist, for (final b in readBuses) b.waist],
        ctrlAddrWidth: p.wbAddrBits,
        ctrlDataWidth: p.wbDataBits,
        ctrlStall: ctrlStall,
        ctrlAck: ctrlAck,
        ctrlAckAux: ctrlAckAux,
        ctrlData: ctrlData,
        ctrlAckPipeDepth: Ddr3Controller.ackPipeDepth(p),
        readWords: readWords,
      );
    }
    if (performanceMonitor) {
      performanceClock = addOutput('perf_clk')..gets(ddrClk);
      performanceReset = addOutput('perf_reset')..gets(ddrReset);
      final monitor = Ddr3PerformanceMonitor(
        clk: ddrClk,
        reset: ddrReset,
        clear: _clear,
        waists: [bus.waist, for (final b in readBuses) b.waist],
        command: front.output('m_cyc') & front.output('m_stb'),
        stalled: ctrlStall,
        returned: ctrlAck,
        readLatency: (
          commandTag: front.output('m_aux'),
          returnTag: ctrlAckAux,
          depth: readWords,
        ),
      );
      for (final entry in monitor.events.entries) {
        performanceEvents[entry.key] = addOutput('perf_${entry.key}')
          ..gets(entry.value);
      }
    }

    String m(String adapter, String port) => wishbone ? adapter : port;

    // --- wb2 knob-ABI window: train port (crossed to ddr clk) -> wb2 ---
    Logic wb2Cyc = Const(0);
    Logic wb2Stb = Const(0);
    Logic wb2We = Const(0);
    Logic wb2Addr = Const(0, width: Ddr3Controller.wb2AddrBits);
    Logic wb2Sel = Const(0, width: Ddr3Controller.wb2SelBits);
    Logic wb2Data = Const(0, width: Ddr3Controller.wb2DataBits);
    Logic? wb2Ack;
    Logic? wb2DataOut;
    final train = trainBus;
    if (train != null) {
      wb2Ack = Logic(name: 'ctrl_wb2_ack');
      wb2DataOut = Logic(
        name: 'ctrl_wb2_data',
        width: Ddr3Controller.wb2DataBits,
      );

      // --- wb2 boundary adaptation (fabric bus width -> fixed 32b / reg-index) ---
      // The port address is a byte offset. The controller decodes a register
      // index, the byte offset divided by the 8-byte stride.
      final idxEnd = trainStrideLog2 + Ddr3Controller.wb2AddrBits;
      wb2Addr = train.addr.width >= idxEnd
          ? train.addr.getRange(trainStrideLog2, idxEnd)
          : train.addr
                .getRange(trainStrideLog2)
                .zeroExtend(Ddr3Controller.wb2AddrBits);

      wb2Cyc = train.stb;
      wb2Stb = Const(1);
      wb2We = train.we;
      // DATA/SEL: the 32-bit register lives in the low word of the bus word.
      wb2Sel = train.sel.getRange(0, Ddr3Controller.wb2SelBits);
      wb2Data = train.dataIn.getRange(0, Ddr3Controller.wb2DataBits);
      train.ack <= wb2Ack;
      // Zero-extend the 32-bit read response back to the bus width.
      train.dataOut <= wb2DataOut.zeroExtend(busDW);
    }

    // A self-training PHY (ECP5) reports its read leveling back.
    final phyLevelDone = isEcp5 ? Logic(name: 'phy_read_level_done') : null;
    final ctrl = Ddr3Controller(
      p,
      controllerClk: ddrClk,
      // ECP5: the controller starts once the PHY can drive the pins (DLL lock
      // and init done), so a late lock cannot use up a calibration try.
      rstN: isEcp5 ? rstN & phyRdy : rstN,
      wbCyc: front.output('m_cyc'),
      wbStb: front.output('m_stb'),
      wbWe: front.output('m_we'),
      wbAddr: front.output('m_addr'),
      wbData: front.output(m('m_data_out', 'm_data')),
      wbSel: front.output('m_sel'),
      aux: front.output('m_aux'),
      wb2Cyc: wb2Cyc,
      wb2Stb: wb2Stb,
      wb2We: wb2We,
      wb2Addr: wb2Addr,
      wb2Sel: wb2Sel,
      wb2Data: wb2Data,
      phyIserdesData: phyData,
      phyIserdesDqs: phyDqs,
      phyIserdesBitslipReference: phyBsRef,
      phyIdelayctrlRdy: phyRdy,
      runtimeTrainable: runtimeTrainable,
      phyReadLevelDone: phyLevelDone,
      phySelfTrainsRead: isEcp5,
      phyReadPipeTicks: isEcp5 ? Ddr3PhyEcp5.readPipeTicks : 0,
      skipCalibration: fastSim,
      // The Wishbone adapter has one read in flight, so it needs no gap.
      minReadGap: wishbone ? 0 : readGap,
    );
    controller = ctrl;
    if (sameClock && target is! HarborSimTarget) {
      _buildStatusSameClock(clk, reset, ctrl);
    } else {
      _buildStatus(clk, reset, ddrClk, ddrReset, ctrl);
    }
    ctrlStall <= ctrl.output('o_wb_stall');
    ctrlAck <= ctrl.output('o_wb_ack');
    ctrlAckAux <= ctrl.output('o_aux');
    ctrlData <= ctrl.output('o_wb_data');
    if (runtimeTrainable) {
      wb2Ack! <= ctrl.output('o_wb2_ack');
      wb2DataOut! <= ctrl.output('o_wb2_data');
    }

    if (fastSim) {
      // The controller side of the PHY goes to ports for a model.
      addOutput('phy_cmd', width: ctrl.phyCmd.width) <= ctrl.phyCmd;
      addOutput('phy_data', width: p.wbDataBits) <= ctrl.output('o_phy_data');
      addOutput('phy_dm', width: p.wbSelBits) <= ctrl.output('o_phy_dm');
      addOutput('phy_reset') <= ctrl.phyReset;
      phyData <=
          addInput(
            'phy_iserdes_data',
            Logic(width: phyData.width),
            width: phyData.width,
          );
      phyDqs <= Const(0, width: phyDqs.width);
      phyBsRef <= Const(0, width: phyBsRef.width);
      phyRdy <= Const(1);
      return;
    }

    // --- inout pads to the PHY (harbor idiom: net through createPort/inOut) ---
    final dqPad = inOut('sdram_dq') as LogicNet;
    final dqsPad = inOut('sdram_dqs') as LogicNet;
    final dqsNPad = inOut('sdram_dqs_n') as LogicNet;

    // gearRatio > 1: the controller runs at CK/8 (ddrClk) and the PHY at CK/4
    // (serdesClk); the gearbox bridges the 128-bit o_phy_* boundary. The command
    // + write data both ride the phase-0 SERDES tick (writeDataPhase 0): the CWL
    // CK separation is produced by the controller's now-gearRatio-aware launch
    // pipeline (STAGE2_DATA_DEPTH halves 2->1 at CK/8, writeSlot unchanged, so
    // controllerClkRatio*depth - writeSlot stays CWL), NOT by a cross-phase
    // gearbox trick (the proven gearbox gates command and DQ on one phase). Phase
    // 1 is always a DESELECT bubble. readCapturePhase 1 is the HW-retuned read
    // window knob (T7). gearRatio 1 keeps the direct controller<->PHY wiring so
    // the RTL is byte-identical.
    final geared = p.gearRatio > 1;
    // Placeholder CK/4 ISERDES returns feed the gearbox at construction (the
    // PHY is built after); only needed when geared, so gearRatio 1 stays
    // byte-identical (direct phy.iserdes* -> controller, no extra net).
    final phyIserRawData = geared
        ? Logic(name: 'phy_iserdes_data_raw', width: p.dqBits * p.lanes * 8)
        : null;
    final phyIserRawDqs = geared
        ? Logic(name: 'phy_iserdes_dqs_raw', width: p.lanes * 8)
        : null;
    final phyIserRawBs = geared
        ? Logic(name: 'phy_iserdes_bsref_raw', width: p.lanes * 8)
        : null;

    Ddr3ControllerGearbox? gb;
    if (geared) {
      gb = Ddr3ControllerGearbox(
        p,
        controllerClk: ddrClk,
        serdesClk: serdesClk,
        rstN: rstN,
        cPhyCmd: ctrl.phyCmd,
        cPhyDqsTriControl: ctrl.output('o_phy_dqs_tri_control'),
        cPhyDqTriControl: ctrl.output('o_phy_dq_tri_control'),
        cPhyToggleDqs: ctrl.output('o_phy_toggle_dqs'),
        cPhyData: ctrl.output('o_phy_data'),
        cPhyDm: ctrl.output('o_phy_dm'),
        cPhyReset: ctrl.phyReset,
        cPhyOdelayDataCntvaluein: ctrl.output('o_phy_odelay_data_cntvaluein'),
        cPhyOdelayDqsCntvaluein: ctrl.output('o_phy_odelay_dqs_cntvaluein'),
        cPhyIdelayDataCntvaluein: ctrl.output('o_phy_idelay_data_cntvaluein'),
        cPhyIdelayDqsCntvaluein: ctrl.output('o_phy_idelay_dqs_cntvaluein'),
        cPhyOdelayDataLd: ctrl.output('o_phy_odelay_data_ld'),
        cPhyOdelayDqsLd: ctrl.output('o_phy_odelay_dqs_ld'),
        cPhyIdelayDataLd: ctrl.output('o_phy_idelay_data_ld'),
        cPhyIdelayDqsLd: ctrl.output('o_phy_idelay_dqs_ld'),
        cPhyBitslip: ctrl.output('o_phy_bitslip'),
        cPhyWriteLevelingCalib: ctrl.output('o_phy_write_leveling_calib'),
        pIserdesData: phyIserRawData!,
        pIserdesDqs: phyIserRawDqs!,
        pIserdesBitslipReference: phyIserRawBs!,
        writeDataPhase: 0,
        readCapturePhase: 1,
      );
    }

    // PHY inputs come from the gearbox (CK/4) when geared, else the controller.
    Logic phyIn(String gbOut, String ctrlOut) =>
        geared ? gb!.output(gbOut) : ctrl.output(ctrlOut);

    // Xilinx 7-series PHY build, shared by every target this stack can
    // serve today. Captured as a closure so the vendor switch below picks
    // a PHY without repeating this argument list per case.
    Ddr3Phy buildXilinxPhy() => Ddr3Phy(
      p,
      controllerClk: serdesClk,
      ddr3Clk: ddrCk,
      refClk: idelayRef,
      ddr3Clk90: ddrCk90,
      rstN: rstN,
      controllerReset: phyIn('o_p_phy_reset', 'o_phy_reset'),
      cmd: phyIn('o_p_phy_cmd', 'o_phy_cmd'),
      dqsTriControl: phyIn('o_p_phy_dqs_tri_control', 'o_phy_dqs_tri_control'),
      dqTriControl: phyIn('o_p_phy_dq_tri_control', 'o_phy_dq_tri_control'),
      toggleDqs: phyIn('o_p_phy_toggle_dqs', 'o_phy_toggle_dqs'),
      data: phyIn('o_p_phy_data', 'o_phy_data'),
      dm: phyIn('o_p_phy_dm', 'o_phy_dm'),
      odelayDataCntValueIn: phyIn(
        'o_p_phy_odelay_data_cntvaluein',
        'o_phy_odelay_data_cntvaluein',
      ),
      odelayDqsCntValueIn: phyIn(
        'o_p_phy_odelay_dqs_cntvaluein',
        'o_phy_odelay_dqs_cntvaluein',
      ),
      idelayDataCntValueIn: phyIn(
        'o_p_phy_idelay_data_cntvaluein',
        'o_phy_idelay_data_cntvaluein',
      ),
      idelayDqsCntValueIn: phyIn(
        'o_p_phy_idelay_dqs_cntvaluein',
        'o_phy_idelay_dqs_cntvaluein',
      ),
      odelayDataLd: phyIn('o_p_phy_odelay_data_ld', 'o_phy_odelay_data_ld'),
      odelayDqsLd: phyIn('o_p_phy_odelay_dqs_ld', 'o_phy_odelay_dqs_ld'),
      idelayDataLd: phyIn('o_p_phy_idelay_data_ld', 'o_phy_idelay_data_ld'),
      idelayDqsLd: phyIn('o_p_phy_idelay_dqs_ld', 'o_phy_idelay_dqs_ld'),
      bitslip: phyIn('o_p_phy_bitslip', 'o_phy_bitslip'),
      writeLevelingCalib: phyIn(
        'o_p_phy_write_leveling_calib',
        'o_phy_write_leveling_calib',
      ),
      dqPad: dqPad,
      dqsPad: dqsPad,
      dqsNPad: dqsNPad,
    );

    // Lattice ECP5 PHY (gearRatio 1 only, so straight from the controller).
    Ddr3PhyEcp5 buildEcp5Phy() => Ddr3PhyEcp5(
      p,
      controllerClk: serdesClk,
      ddr3Clk: ddrCk,
      refClk: idelayRef,
      ddr3Clk90: ddrCk90,
      rstN: rstN,
      controllerReset: ctrl.output('o_phy_reset'),
      cmd: ctrl.output('o_phy_cmd'),
      dqsTriControl: ctrl.output('o_phy_dqs_tri_control'),
      dqTriControl: ctrl.output('o_phy_dq_tri_control'),
      toggleDqs: ctrl.output('o_phy_toggle_dqs'),
      data: ctrl.output('o_phy_data'),
      dm: ctrl.output('o_phy_dm'),
      odelayDataCntValueIn: ctrl.output('o_phy_odelay_data_cntvaluein'),
      odelayDqsCntValueIn: ctrl.output('o_phy_odelay_dqs_cntvaluein'),
      idelayDataCntValueIn: ctrl.output('o_phy_idelay_data_cntvaluein'),
      idelayDqsCntValueIn: ctrl.output('o_phy_idelay_dqs_cntvaluein'),
      odelayDataLd: ctrl.output('o_phy_odelay_data_ld'),
      odelayDqsLd: ctrl.output('o_phy_odelay_dqs_ld'),
      idelayDataLd: ctrl.output('o_phy_idelay_data_ld'),
      idelayDqsLd: ctrl.output('o_phy_idelay_dqs_ld'),
      bitslip: ctrl.output('o_phy_bitslip'),
      writeLevelingCalib: ctrl.output('o_phy_write_leveling_calib'),
      readLevelStart: ctrl.output('o_phy_read_level_start'),
      readLevelCheck: ctrl.output('o_phy_read_level_check'),
      readLevelPass: ctrl.output('o_phy_read_level_pass'),
      readClkSel: runtimeTrainable ? ctrl.output('o_phy_read_clk_sel') : null,
      dqPad: dqPad,
      dqsPad: dqsPad,
      dqsNPad: dqsNPad,
      runtimeTrainable: runtimeTrainable,
      dmRemapping: config.dmRemapping,
    );

    // Pick the PHY by target vendor. iCE40 has no DDR3 PHY in this stack.
    final Ddr3PhyBase phy = switch (target) {
      HarborFpgaTarget(vendor: HarborFpgaVendor.ice40) =>
        throw ArgumentError.value(
          target,
          'target',
          'HarborDdr3 has no DDR3 PHY for iCE40',
        ),
      HarborFpgaTarget(vendor: HarborFpgaVendor.ecp5) => buildEcp5Phy(),
      _ => buildXilinxPhy(),
    };
    if (phyLevelDone != null) phyLevelDone <= phy.readLevelDone!;
    if (geared) {
      // Raw CK/4 ISERDES returns feed the gearbox, which re-times them to CK/8.
      phyIserRawData! <= phy.iserdesData;
      phyIserRawDqs! <= phy.iserdesDqs;
      phyIserRawBs! <= phy.iserdesBitslipReference;
      phyData <= gb!.output('o_c_iserdes_data');
      phyDqs <= gb.output('o_c_iserdes_dqs');
      phyBsRef <= gb.output('o_c_iserdes_bitslip_reference');
    } else {
      // gearRatio 1: direct controller<->PHY (byte-identical to the CK/4 stack),
      // or one register stage on the returns when the config asks for it.
      if (config.readReturnStage && !isEcp5) {
        final stage = Ddr3ReadReturnStage(
          clk: serdesClk,
          data: phy.iserdesData,
          dqs: phy.iserdesDqs,
          bitslipReference: phy.iserdesBitslipReference,
        );
        phyData <= stage.data;
        phyDqs <= stage.dqs;
        phyBsRef <= stage.bitslipReference;
      } else {
        phyData <= phy.iserdesData;
        phyDqs <= phy.iserdesDqs;
        phyBsRef <= phy.iserdesBitslipReference;
      }
    }
    phyRdy <= phy.idelayctrlRdy;

    // --- drive the SDRAM control/address pads ---
    output('sdram_ck') <= phy.oDdr3ClkP;
    output('sdram_ck_n') <= phy.oDdr3ClkN;
    output('sdram_cke') <= phy.oDdr3Cke;
    output('sdram_cs_n') <= phy.oDdr3CsN;
    output('sdram_ras_n') <= phy.oDdr3RasN;
    output('sdram_cas_n') <= phy.oDdr3CasN;
    output('sdram_we_n') <= phy.oDdr3WeN;
    output('sdram_ba') <= phy.oDdr3BaAddr;
    output('sdram_addr') <= phy.oDdr3Addr;
    output('sdram_dm') <= phy.oDdr3Dm;
    output('sdram_odt') <= phy.oDdr3Odt;
    output('sdram_reset_n') <= phy.oDdr3ResetN;
  }

  /// Number of DQ byte lanes (dataWidth / 8). Used by the openXC7 DDR
  /// nextpnr pre-place script generator to know how many train SERDES pairs
  /// to pin.
  int get lanes => _p.lanes;

  /// Base of the knob-ABI window: end of the DRAM aperture minus one page.
  int get trainBase => baseAddress + config.size - trainWindowSize;

  /// Usable DRAM span. In train=runtime the top [trainWindowSize] bytes are the
  /// knob-ABI slave (a distinct decoder slot), so they are NOT DRAM: the main
  /// bus mapping + the memory node must exclude them to avoid a decoder overlap.
  int get usableSize =>
      runtimeTrainable ? config.size - trainWindowSize : config.size;

  /// The `training` device-tree child (train=runtime only): geometry-free knob
  /// table + register window that the FSBL sweep engine reads. Reg offsets match
  /// the [Ddr3Controller] wb2 knob-ABI decode; APPLY order = child order.
  HarborDeviceTreeChild get _trainingNode => HarborDeviceTreeChild(
    name: 'training',
    properties: {
      'harbor,train-reg': [trainBase, trainWindowSize],
      'harbor,train-stride': 8,
    },
    children: isEcp5 ? _ecp5Knobs : _xilinxKnobs,
  );

  /// Xilinx knob table (write leveling, write and read taps, bitslip).
  static const _xilinxKnobs = [
    HarborDeviceTreeChild(
      name: 'knob@0',
      properties: {
        'harbor,knob': 'write-level',
        'harbor,reg': [0x00],
        'harbor,scope': 'per-lane',
        'harbor,feedback': 'map',
      },
    ),
    HarborDeviceTreeChild(
      name: 'knob@1',
      properties: {
        'harbor,knob': 'write-odelay',
        'harbor,reg': [0x08],
        'harbor,scope': 'per-lane',
        'harbor,feedback': 'pattern',
        'harbor,min': [0],
        'harbor,max': [31],
      },
    ),
    HarborDeviceTreeChild(
      name: 'knob@2',
      properties: {
        'harbor,knob': 'read-idelay',
        'harbor,reg': [0x10],
        'harbor,scope': 'per-lane',
        'harbor,feedback': 'pattern',
        'harbor,min': [0],
        'harbor,max': [31],
      },
    ),
    HarborDeviceTreeChild(
      name: 'knob@3',
      properties: {
        'harbor,knob': 'bitslip',
        'harbor,reg': [0x18],
        'harbor,scope': 'per-lane',
        'harbor,feedback': 'pattern',
        'harbor,min': [0],
        'harbor,max': [7],
      },
    ),
  ];

  /// ECP5 knob table. ECP5 has no write taps and is not write leveled. Read
  /// leveling is a 2D search (bitslip outer, read clock select inner, as the
  /// LiteX BIOS does), then the DELAYF read tap.
  static const _ecp5Knobs = [
    HarborDeviceTreeChild(
      name: 'knob@3',
      properties: {
        'harbor,knob': 'bitslip',
        'harbor,reg': [0x18],
        'harbor,scope': 'per-lane',
        'harbor,feedback': 'pattern',
        'harbor,min': [0],
        'harbor,max': [15],
      },
    ),
    HarborDeviceTreeChild(
      name: 'knob@7',
      properties: {
        'harbor,knob': 'read-clk-sel',
        'harbor,reg': [0x38],
        'harbor,scope': 'per-lane',
        'harbor,feedback': 'pattern',
        'harbor,min': [0],
        'harbor,max': [7],
      },
    ),
    HarborDeviceTreeChild(
      name: 'knob@2',
      properties: {
        'harbor,knob': 'read-idelay',
        'harbor,reg': [0x10],
        'harbor,scope': 'per-lane',
        'harbor,feedback': 'pattern',
        'harbor,min': [0],
        'harbor,max': [31],
      },
    ),
  ];

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: [
      'harbor,sdram-controller',
      if (config.type == HarborDdrType.ddr3 ||
          config.type == HarborDdrType.ddr3l)
        'harbor,ddr3-sdram',
    ],
    reg: BusAddressRange(baseAddress, usableSize),
    properties: {
      'sdram-type': config.type.name,
      'data-width': config.dataWidth,
      'clock-frequency': config.frequency,
      if (runtimeTrainable) ...{
        'harbor,ddr-rows': _p.rowBits,
        'harbor,ddr-cols': _p.colBits,
        'harbor,ddr-banks': 1 << _p.baBits,
        'harbor,ddr-ranks': _p.dualRankDimm ? 2 : 1,
        'harbor,ddr-lanes': _p.lanes,
      },
    },
    children: [if (runtimeTrainable) _trainingNode],
  );

  @override
  List<BusAddressRange> get systemMemory => [
    BusAddressRange(baseAddress, usableSize),
  ];

  @override
  HarborMemoryInfo get memoryInfo => HarborMemoryInfo(
    kind: switch (config.type) {
      HarborDdrType.ddr => HarborMemoryKind.ddr,
      HarborDdrType.ddr2 => HarborMemoryKind.ddr2,
      HarborDdrType.ddr3 || HarborDdrType.ddr3l => HarborMemoryKind.ddr3,
      HarborDdrType.ddr4 => HarborMemoryKind.ddr4,
      HarborDdrType.ddr5 => HarborMemoryKind.ddr5,
      HarborDdrType.lpddr4 => HarborMemoryKind.lpddr4,
      HarborDdrType.lpddr5 => HarborMemoryKind.lpddr5,
    },
    sizeBytes: usableSize,
    maxSizeBytes: config.size,
    widthBits: config.dataWidth,
    formFactor: memoryFormFactor,
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, usableSize)],
    properties: {
      'compatible': [
        'harbor,sdram-controller',
        if (config.type == HarborDdrType.ddr3 ||
            config.type == HarborDdrType.ddr3l)
          'harbor,ddr3-sdram',
      ],
      'sdram-type': config.type.name,
      'data-width': config.dataWidth,
      'clock-frequency': config.frequency,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'DDR',
    groupName: 'DDR',
    description: 'SDRAM memory controller (Ddr3Controller)',
    baseAddress: baseAddress,
    size: config.size,
  );
}
