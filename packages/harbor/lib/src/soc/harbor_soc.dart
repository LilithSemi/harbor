import 'dart:io';
import 'dart:math' show max;

import 'package:meta/meta.dart' show visibleForTesting;
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../bus/axi4/axi4_exclusive.dart';
import '../bus/axi4/axi4_fabric.dart';
import '../bus/axi4/axi4_interface.dart';
import '../bus/axi4/axi4_lite_interface.dart';
import '../bus/axi4/axi4_link_slice.dart';
import '../bus/bus.dart';
import '../bus/bus_error_source.dart';
import '../bus/bus_slave_port.dart';
import '../bus/fabric.dart';
import '../bus/fabric_narrow.dart';
import '../bus/guard/master_guard.dart';
import '../bus/port/memory_port.dart';
import '../bus/port/port_cdc.dart';
import '../bus/tilelink/tilelink_interface.dart';
import '../bus/wishbone/wishbone_arbiter.dart';
import '../bus/wishbone/wishbone_interface.dart';
import '../bus/wishbone/wishbone_register_stage.dart';
import '../blackbox/cyclone4/cyclone4.dart';
import '../blackbox/ecp5/ecp5.dart';
import '../blackbox/ice40/ice40.dart';
import '../blackbox/xilinx/xilinx.dart';
import '../clock/cdc.dart';
import '../clock/clock_buffer.dart';
import '../clock/clock_domain.dart';
import '../debug/jtag_bscan_tunnel.dart';
import '../pdk/chip_top.dart';
import '../pdk/klayout.dart';
import '../pdk/pad_library.dart';
import '../pdk/pad_plan.dart';
import '../peripherals/aplic.dart';
import '../peripherals/clint.dart';
import '../peripherals/flash.dart';
import '../peripherals/gpio.dart';
import '../peripherals/ddr3/harbor_ddr3.dart';
import '../peripherals/harbor_sdram.dart';
import '../peripherals/imsic.dart';
import '../peripherals/jtag_uart.dart';
import 'board_led.dart';
import '../peripherals/maskrom.dart';
import '../peripherals/noise_ring.dart';
import '../peripherals/power_controller.dart';
import '../peripherals/reset_controller.dart';
import '../peripherals/spi_flash.dart';
import '../peripherals/sram.dart';
import '../peripherals/trng.dart';
import 'acpi.dart';
import 'board.dart';
import 'boot_sequencer.dart';
import 'board_zon.dart';
import 'cpu.dart';
import 'device_tree.dart';
import 'doc_facts.dart';
import 'graph.dart';
import 'idelay_ctrl.dart';
import 'interrupt_routing.dart';
import 'svd.dart';
import 'typst.dart';
import 'target.dart';

part 'imsic_soc.dart';
part 'vivado_soc.dart';

/// The nets and ports that the `create_clock` lines of [xdc] constrain.
@visibleForTesting
Set<String> harborXdcClockNets(String xdc) => {
  for (final m in RegExp(
    r'^\s*create_clock\b[^\[\n]*\[get_(?:nets|ports)\s+\{?([^\]\}\s]+)',
    multiLine: true,
  ).allMatches(xdc))
    m.group(1)!,
};

/// Throws when a clock net in [netByDomain], keyed by domain name, is not in
/// [constrained]. A hierarchical name in [constrained] also matches its last
/// part. nextpnr gives a net with no constraint a 12 MHz default target and
/// does not fail.
@visibleForTesting
void harborCheckClockNets(
  Map<String, String> netByDomain,
  Set<String> constrained,
) {
  final names = {
    ...constrained,
    for (final c in constrained) c.split(RegExp('[./]')).last,
  };
  for (final MapEntry(key: domain, value: net) in netByDomain.entries) {
    if (names.contains(net)) continue;
    throw StateError(
      'Clock domain "$domain" runs on net $net, which has no clock '
      'constraint. nextpnr would time it at its 12 MHz default.',
    );
  }
}

/// Selects how a slave that more than one fabric channel reaches is shared.
///
/// A channel is a group of masters that reach the same slave subset. When
/// two channels both reach one slave (for example a DMA channel and the CPU
/// channel that meet only at memory), the convergence mode says how that
/// slave takes both.
enum HarborMemConverge {
  /// The fabric arbitrates the channels at the shared slave, so the slave
  /// sees one master at a time. This is the only mode that is built today.
  arbiter,

  /// Give the shared slave two independent ports (for a true dual-port memory).
  /// Not built yet.
  dualport,

  /// Let the channels keep separate decoders but share one decode map. Not
  /// built yet.
  sharedDecode,
}

/// The reset that a bus master takes (see [HarborSoC.addMaster]).
enum HarborMasterResetSource {
  /// The SoC reset: the reset pin, the power-on reset, the SoC reset
  /// request and the soft reset.
  system,

  /// The reset pin and the power-on reset only. The master keeps running
  /// through a SoC reset request and a soft reset, which includes a watchdog
  /// reset.
  hard,
}

/// A composable SoC built on rohd_bridge.
///
/// Provides a declarative API for assembling a RISC-V SoC: add
/// peripherals and bus masters, and [HarborSoC] auto-wires them
/// through a [HarborFabric] of [fabricKind]. For custom topology, drop down
/// to rohd_bridge's [addSubModule], [connectInterfaces], and
/// [connectPorts] directly.
///
/// ```dart
/// final soc = HarborSoC(
///   name: 'MySoC',
///   compatible: 'lilithsemi,creek-v1',
///   fabricKind: HarborFabricKind.wishbone,
/// );
///
/// // Declarative - auto-wired by address
/// soc.addPeripheral(HarborClint(baseAddress: 0x02000000));
/// soc.addPeripheral(HarborPlic(baseAddress: 0x0C000000));
/// soc.addPeripheral(HarborUart(baseAddress: 0x10000000));
///
/// // Expose UART pins at SoC level
/// soc.exposePin(uart, 'tx');
/// soc.exposePin(uart, 'rx');
///
/// // Add a bus master (CPU)
/// soc.addMaster(myRiverCore);
///
/// // Build the bus fabric
/// soc.buildFabric();
///
/// // Generate outputs
/// await soc.buildAndGenerateRTL();
/// File('soc.dts').writeAsStringSync(soc.generateDts());
/// File('soc.dot').writeAsStringSync(soc.generateDot());
/// ```
class HarborSoC extends BridgeModule implements HarborStatusPortSource {
  /// Root `compatible` string for the device tree.
  final String compatible;

  /// The kind of the bus fabric. Every peripheral and master port must be
  /// native to it.
  final HarborFabricKind fabricKind;

  /// The topology of the bus fabric. Null picks crossbar when [buildFabric]
  /// gets more than one channel, else shared.
  final HarborFabricTopology? fabricTopology;

  /// CPU information for the device tree.
  final List<HarborCpu> cpus;

  /// Build target (FPGA or ASIC). Controls what scripts are generated.
  final HarborDeviceTarget? target;

  final List<_PeripheralEntry> _peripherals = [];
  final List<_SecondarySlave> _secondarySlaves = [];
  final List<_MasterEntry> _masters = [];

  /// Every bus fabric [buildFabric] built: one, or with channels one per
  /// channel and one per shared slave.
  final List<HarborFabricModule> fabrics = [];

  /// The first fabric, the one of the primary channel. On a shared Wishbone
  /// fabric its `grant` output shows the master that owns the bus.
  HarborFabricModule? get fabric => fabrics.firstOrNull;

  /// The [HarborAxi4LinkSlice] stages on the path from a channel fabric
  /// through a converge fabric: 1 when [buildFabric] put them in with
  /// `convergeSlice`, else 0.
  int get convergeLinkSlices => _convergeLinkSlices;
  int _convergeLinkSlices = 0;

  /// The channels of each [HarborAxi4LinkSlice] that `convergeSlice` of
  /// [buildFabric] put in, or null with no slice.
  HarborLinkSliceChannels? get convergeSliceChannels => _convergeSliceChannels;
  HarborLinkSliceChannels? _convergeSliceChannels;

  /// The names of the AXI4 fabrics that [buildFabric] built with
  /// `registerResponses`.
  Set<String> get registeredResponseFabrics =>
      Set.unmodifiable(_registeredResponseFabrics);
  final Set<String> _registeredResponseFabrics = {};

  /// The pipeline level of the AXI4 fabrics that [buildFabric] built.
  HarborFabricPipeline get axi4Pipeline => _axi4Pipeline;
  HarborFabricPipeline _axi4Pipeline = HarborFabricPipeline.balanced;

  /// [HarborFabric.pathCyclesOf] of an access from a channel fabric through
  /// a converge fabric of this SoC, after [buildFabric]. It takes the fabric
  /// kind, the AXI4 pipeline level, [convergeLinkSlices] and
  /// [convergeSliceChannels] from the SoC. It counts registered responses
  /// once for any channel fabric in [registeredResponseFabrics] and once for
  /// any converge fabric there, so it is an upper bound for each path.
  int convergePathCycles({
    bool liteSlave = false,
    int memoryPorts = 1,
    int registerStages = 0,
    int cdcCycles = 0,
  }) => HarborFabric.pathCyclesOf(
    kind: fabricKind,
    pipeline: _axi4Pipeline,
    liteSlave: liteSlave,
    fabrics: 2,
    memoryPorts: memoryPorts,
    registerStages: registerStages,
    cdcCycles: cdcCycles,
    linkSlices: _convergeLinkSlices,
    linkSliceChannels: _convergeSliceChannels ?? HarborLinkSliceChannels.all,
    registeredResponses:
        (_registeredResponseFabrics.any((n) => n.startsWith('fabric_'))
            ? 1
            : 0) +
        (_registeredResponseFabrics.any((n) => n.startsWith('converge_'))
            ? 1
            : 0),
  );

  /// Sticky error flags of the master register stages.
  final List<Logic> _fabricErrorFlags = [];

  /// Adds a `bus_error` output (or [portName]) to the SoC. It stays high
  /// until reset once one of these happens:
  ///
  /// - a bus timeout cuts a slave off,
  /// - an error goes to a master that has no error signal, so the master
  ///   sees a normal response (an unmapped access or a slave error),
  /// - a master register stage gives such a response,
  /// - a peripheral that is a [HarborBusErrorSource] flags an error.
  ///
  /// An unmapped access from a master that has an error signal gets the
  /// native decode error and does not set it. Call it after [buildFabric].
  ///
  /// When a peripheral has a [HarborBusErrorSource.busWriteError], the SoC
  /// also gets [writePortName], the OR of those flags.
  Logic exposeBusError({
    String portName = 'bus_error',
    String writePortName = 'bus_write_error',
  }) {
    if (fabrics.isEmpty) {
      throw StateError('exposeBusError needs buildFabric first');
    }
    final sources = <Logic>[
      for (final f in fabrics) ...[
        f.busError,
        if (f.foldError case final fold?) fold,
      ],
      ..._fabricErrorFlags,
      for (final e in _peripherals)
        if (e.module case final HarborBusErrorSource m) m.busError,
    ];
    final port = addOutput(portName);
    port <= sources.reduce((a, b) => a | b);
    final writes = [
      for (final e in _peripherals)
        if (e.module case final HarborBusErrorSource m)
          if (m.busWriteError case final w?) w,
    ];
    if (writes.isNotEmpty) {
      addOutput(writePortName) <= writes.reduce((a, b) => a | b);
    }
    return port;
  }

  Logic? _busTimeouts;

  /// Adds a `bus_timeouts` output (or [portName]) with the number of slaves
  /// that a bus timeout cut off since reset, summed over every fabric. It is
  /// 8 bits wide and saturates at 255. [buildFabric] adds it as `bus_timeouts`
  /// when any slave has a timeout, and a later call returns that port.
  Logic exposeBusTimeouts({String portName = 'bus_timeouts'}) {
    if (fabrics.isEmpty) {
      throw StateError('exposeBusTimeouts needs buildFabric first');
    }
    if (_busTimeouts case final done?) {
      if (portName != done.name) {
        throw StateError('bus timeouts are already on ${done.name}');
      }
      return done;
    }
    final total = fabrics
        .map((f) => f.timeoutCount.zeroExtend(9))
        .reduce((a, b) => a + b);
    final port = addOutput(portName, width: 8);
    _busTimeouts = port;
    port <=
        mux(
          total.gte(Const(255, width: 9)),
          Const(255, width: 8),
          total.slice(7, 0),
        );
    return port;
  }

  /// Modules already added as submodules + clock-wired. A module may be BOTH a
  /// master and a peripheral (a dual-role device like a DMA or an accelerator
  /// with CSR slave + bus master). This set keeps the second [addMaster] /
  /// [addPeripheral] from double-adding or double-driving its clk/reset.
  final Set<BridgeModule> _wired = {};
  final Set<BridgeModule> _fabricWired = {};
  final Map<BridgeModule, String?> _boundDomain = {};
  final Set<BridgeModule> _hardResetModules = {};

  // The reset of [domain] from the reset pin and the power-on reset only.
  Logic _pinResetFor(HarborClockDomain? domain) =>
      domain != null ? _clockGen.pinResetOf(domain) : _hardResetSync;

  static bool _hasOwnClock(Object module) =>
      module is HarborOwnClockModule && module.ownClock;

  /// Adds [module] as a submodule and wires its clk/reset exactly once, even if
  /// it is registered as both a master and a peripheral. A module with
  /// [HarborOwnClockModule.ownClock] gets neither. With [hardReset], the
  /// module reset is the hard reset of its domain.
  void _wireOnce(
    BridgeModule module,
    String? clockDomainName, {
    bool hardReset = false,
  }) {
    if (_wired.contains(module)) {
      if (hardReset != _hardResetModules.contains(module)) {
        throw ArgumentError(
          '${module.name} is added with the hard reset and with the system '
          'reset. One module takes one reset.',
        );
      }
      return;
    }
    _wired.add(module);
    if (hardReset) _hardResetModules.add(module);
    addSubModule(module);
    if (module case HarborOwnClockModule(ownClock: true)) return;
    final domain = domainFor(clockDomainName);
    final (clk, reset) = domain != null
        ? (domain.clk, hardReset ? _pinResetFor(domain) : domain.reset)
        : (_boardClk, hardReset ? _hardResetSync : _systemReset);
    module.input('clk').srcConnection! <= clk;
    if (module is HarborResetController) {
      // The controller makes the soft reset, so its own reset is the hard
      // reset only.
      // The reset of its own domain, held with the PLL lock and without the
      // soft reset request, which the controller makes itself.
      module.input('por').srcConnection! <=
          (domain != null ? _clockGen.hardResetOf(domain) : _hardReset);
      final pin = _pinReset;
      if (pin == null) {
        module.input('ext_reset').srcConnection! <= Const(0);
      } else {
        final sync = Logic(name: 'ext_reset_sync', width: 2);
        Sequential(clk, [
          sync < [sync[0], pin].concat(),
        ]);
        module.input('ext_reset').srcConnection! <= sync[1];
      }
      module.input('wdog_reset').srcConnection! <= (_resetWatchdog ?? Const(0));
      module.input('watchdog_wired').srcConnection! <=
          Const(_resetWatchdog == null ? 0 : 1);
      module.input('debug_reset').srcConnection! <= (_resetDebug ?? Const(0));
      module.input('soft_reset').srcConnection! <= _powerResetRequest;
      _resetStart <= module.output('reset_start');
      _resetSource <= module.resetCause;
    } else if (module is HarborPowerController) {
      if (_softResetRequest == null) {
        throw StateError('the power controller needs softReset: true');
      }
      _powerController = true;
      // The controller is always on, so a soft reset does not reset it and
      // its scratch words survive a reboot.
      module.input('reset').srcConnection! <=
          (domain != null ? _clockGen.hardResetOf(domain) : _hardReset);
      final pin = _pinReset;
      if (pin == null) {
        module.input('ext_reset').srcConnection! <= Const(0);
      } else {
        final sync = Logic(name: 'power_ext_reset_sync', width: 2);
        Sequential(clk, [
          sync < [sync[0], pin].concat(),
        ]);
        module.input('ext_reset').srcConnection! <= sync[1];
      }
      module.input('reset_start').srcConnection! <= _resetStart;
      module.input('reset_source').srcConnection! <= _resetSource;
      _powerResetRequest <= module.resetRequest;
      _powerControllerDomain = clockDomainName;
      final t = target;
      final hz =
          domain?.config.frequency ??
          switch (t) {
            HarborFpgaTarget() => t.frequency,
            HarborSimTarget() => t.frequency,
            _ => null,
          };
      if (hz != null && module.config.clockHz != hz) {
        throw ArgumentError(
          'the power controller clockHz ${module.config.clockHz} differs '
          'from its clock domain frequency $hz',
        );
      }
      module.config.check(
        target: t is HarborFpgaTarget ? t : null,
        board: board,
        memorySelfRefresh: false,
      );
    } else {
      final extra = switch (module) {
        final HarborResetCopyInputs m => m.resetCopyInputs,
        _ => const <String>[],
      };
      final copies = _localResets(
        domain,
        reset,
        '${module.name}_reset_branch',
        1 + extra.length,
      );
      module.input('reset').srcConnection! <= copies.first;
      for (var i = 0; i < extra.length; i++) {
        module.input(extra[i]).srcConnection! <= copies[i + 1];
      }
      if (module case final HarborSystemResetInputs m) {
        for (final name in m.systemResetInputs) {
          module.input(name).srcConnection! <=
              (domain != null ? _clockGen.hardResetOf(domain) : _hardReset);
        }
      }
    }
  }

  // The domain name a module is registered under. The first registration
  // binds the module to its domain. A later one with no name keeps that
  // domain, and a later one with another domain throws.
  String? _bindDomain(BridgeModule module, String? clockDomainName) {
    if (!_boundDomain.containsKey(module)) {
      _boundDomain[module] = clockDomainName;
      return clockDomainName;
    }
    final bound = _boundDomain[module];
    if (clockDomainName == null) return bound;
    final first = domainFor(bound);
    final now = domainFor(clockDomainName);
    if (!identical(first?.clk, now?.clk)) {
      throw StateError(
        '${module.name} is on clock domain "${first?.config.name}" from its '
        'first registration, and now on "${now?.config.name}". A module has '
        'one clock domain.',
      );
    }
    return clockDomainName;
  }

  // Throws when [clockDomainName] is set and names no domain, so a typo does
  // not fall back to the fabric domain.
  void _requireDomain(BridgeModule module, String? clockDomainName) {
    if (clockDomainName == null || _clockDomains.containsKey(clockDomainName)) {
      return;
    }
    throw ArgumentError.value(
      clockDomainName,
      'clockDomainName',
      '${module.name} names a clock domain that does not exist '
          '(domains: ${_clockDomains.keys.join(', ')})',
    );
  }

  /// The clock domain a peripheral registered under [clockDomainName] actually
  /// runs on, or null when it rides the raw `clk` input because no domains are
  /// configured.
  ///
  /// [_wireOnce] and every rate this SoC reports go through here, so what a
  /// device tree claims about a peripheral's clock cannot drift from what the
  /// hardware is wired to.
  HarborClockDomain? domainFor(String? clockDomainName) {
    if (clockDomainName != null && _clockDomains.containsKey(clockDomainName)) {
      return _clockDomains[clockDomainName];
    }
    if (_clockDomains.isEmpty && fabricClockDomain == null) return null;
    return _fabricDomain;
  }

  /// The clock domain of the fabric, or null when the SoC has no domains.
  /// Throws when [fabricClockDomain] is set and names no domain.
  HarborClockDomain? get fabricDomain => _fabricDomain;

  /// The domain of the fabric and of every peripheral with no domain name.
  ///
  /// This is [fabricClockDomain] when it is set. Otherwise it is the
  /// conventional 'sys' domain, else the first registered one. It is not the
  /// primary domain: when sys is a CLKOS secondary, those are different
  /// clocks. It is null when no domains exist.
  HarborClockDomain? get _fabricDomain {
    final fabricName = fabricClockDomain;
    if (fabricName != null) {
      return _clockDomains[fabricName] ??
          (throw StateError(
            'SoC "$name": the fabric clock domain "$fabricName" does not '
            'exist (domains: ${_clockDomains.keys.join(', ')}). Add it with '
            'addClockDomainFromNet or the clocks list before addPeripheral '
            'or addMaster with no domain name, and before buildFabric.',
          ));
    }
    return _clockDomains['sys'] ?? _clockDomains.values.firstOrNull;
  }

  late final HarborClockGenerator _clockGen;

  // The reset that is not the soft reset: the reset pin or the power-on
  // reset, and the reset request. The SoC reset adds the soft reset request
  // to it.
  late final Logic _hardReset;

  late final Logic _hardResetSync;

  Logic? _powerOnReset;

  /// The power-on reset on [boardClk], high from power-up until the count
  /// ends. Neither the reset pin nor a run-time reset moves it. It is null
  /// when the SoC takes a `reset` port in place of a power-on reset.
  Logic? get powerOnReset => _powerOnReset;

  /// The reset pin or the power-on reset on [boardClk], without the reset
  /// request and the soft reset. It asserts at once and releases after two
  /// board clocks.
  Logic get hardReset => _hardResetSync;

  /// The minimum number of [boardClk] cycles that a reset request holds the
  /// SoC in reset.
  static const int resetRequestHoldCycles = 1024;

  /// The number of [boardClk] cycles that the power-on reset holds.
  static const int powerOnResetCycles = 128;

  // The flops on [boardClk] that release [hardReset].
  late final int _hardSyncStages;

  // The name of the reset request signal, or null with none.
  late final String? _resetRequestName;

  // The flops of the reset request synchronizer, or null with no request.
  int? _requestSyncStages;

  final List<HarborDocSection> _docSections = [];

  // The reset of everything on the SoC, with the soft reset request.
  late final Logic _systemReset;

  // The reset pin, active high, or null when the SoC has only the power-on
  // reset. The reset controller reports it as an external reset.
  late final Logic? _pinReset;

  Logic? _softResetRequest;

  // The SoC takes a reset request, so its reset can assert without the
  // reset pin or the power-on reset.
  late final bool _resetRequested;

  // The reset request of the power controller, for the reset controller.
  final Logic _powerResetRequest = Logic(name: 'powerResetRequest');
  bool _powerController = false;
  bool _powerResetDriven = false;
  String? _powerControllerDomain;

  // The reset start pulse and source of the reset controller, for the power
  // controller.
  final Logic _resetStart = Logic(name: 'resetStart');
  final Logic _resetSource = Logic(name: 'resetSource', width: 3);
  HarborResetController? _resetController;
  String? _resetControllerDomain;
  Logic? _resetWatchdog;
  Logic? _resetDebug;

  late final Logic _boardClk;

  /// The board clock after the input buffer. It is the `clk` port itself for
  /// a single-ended clock. It runs before any MMCM or PLL locks.
  Logic get boardClk => _boardClk;

  /// The net before the global buffer that a Vivado build puts on the board
  /// clock at once. Other builds have none.
  Logic? _rawBoardClk;

  /// The net that the clock buffers of the domains take as their input.
  Logic get _boardClkInput => _rawBoardClk ?? _boardClk;

  Logic? _sharedOscillator;

  /// The oscillator clock after the shared Xilinx input buffer, or null when
  /// the SoC has none. The DDR3 clock tree or a domain on the input clock
  /// makes it. A clock generator that adds an MMCM takes its input from here,
  /// so that every MMCM shares one buffer.
  Logic? get sharedOscillatorClock => _sharedOscillator;
  final Map<String, HarborClockDomain> _clockDomains = {};

  // Domain name to the name of the first domain of its phase aligned group.
  final Map<String, String> _phaseAlignedRoots = {};

  // The domains from addClockDomainFromNet with no phaseAlignedWith.
  final Set<String> _netDomains = {};

  // Related domain name to its group root and ratio.
  final Map<String, HarborClockRatio> _clockRatios = {};

  // Group root name to the members of the group, root first.
  final Map<String, List<({HarborClockConfig config, int mul, int div})>>
  _clockGroups = {};

  // Sim clock port to its half period in ps, for the ports of a group.
  final Map<String, int> _simHalfPeriodsPs = {};

  // The named output net of each buffered phase aligned domain, with its
  // rate in MHz. The top RTL keeps these nets and the build constrains them.
  final Map<String, double> _alignedClockMhz = {};

  // The real rate in Hz of each phase aligned domain.
  final Map<String, double> _alignedHz = {};

  // The real rate of [d] in Hz, where Harbor knows it, else the nominal one.
  double _realHz(HarborClockDomain d) =>
      d.pllClock?.hz ??
      d.achievedFrequencyHz ??
      _alignedHz[d.name] ??
      (d.config.source == HarborClockSource.ddr3Controller &&
              xilinxDdr3Clocks != null
          ? xilinxDdr3Clocks!.controllerClkMhz * 1e6
          : d.frequency.toDouble());

  // The clock buffer whose output [x] is, or null.
  static HarborClockBuffer? _bufferOf(Logic x) {
    final m = x.parentModule;
    return m is HarborClockBuffer &&
            identical(x, (m as HarborClockBuffer).clockBufferOutput)
        ? m as HarborClockBuffer
        : null;
  }

  // True when [clk] comes from the output of a clock buffer through wires.
  static bool _isBuffered(Logic clk) {
    Logic? x = clk;
    final seen = <Logic>{};
    while (x != null && seen.add(x)) {
      if (_bufferOf(x) != null) return true;
      x = x.srcConnection;
    }
    return false;
  }

  // Follows [clk] back to [source]. Returns the clock buffer on the path,
  // true for a wire with no buffer, or false when [clk] does not come from
  // the clock of [source] through one buffer at most. With a buffer input,
  // the buffer must take that input. With none, the buffer must take the
  // clock of [source], and that clock must not be a buffer output itself.
  static Object _alignedBuffer(Logic clk, HarborClockDomain source) {
    final root = source.bufferInput;
    HarborClockBuffer? buffer;
    Logic? x = clk;
    final seen = <Logic>{};
    while (x != null && seen.add(x)) {
      if (identical(x, source.clk)) {
        if (buffer == null) return true;
        if (root == null) return _isBuffered(source.clk) ? false : buffer;
      }
      if (root != null && buffer != null && identical(x, root)) return buffer;
      final b = _bufferOf(x);
      if (b != null) {
        if (buffer != null) return false;
        buffer = b;
        x = b.clockBufferInput;
        continue;
      }
      x = x.srcConnection;
    }
    return false;
  }

  String _phaseRoot(HarborClockDomain d) =>
      _phaseAlignedRoots[d.name] ?? d.name;

  // True when [domain] is phase aligned with the fabric domain, but is not
  // the same clock net.
  bool _phaseAlignedWithFabric(HarborClockDomain domain) {
    final fabric = _fabricDomain;
    return fabric != null &&
        !identical(domain.clk, fabric.clk) &&
        _phaseRoot(domain) == _phaseRoot(fabric);
  }

  /// The Xilinx DDR3-fast clock tree, built in this SoC's clock generation when
  /// [xilinxDdr3Tree] is provided. Null otherwise. Exposes the DDR CK / CLKDIV /
  /// IDELAYCTRL-ref / CK90 / DQS clocks for the DDR controller peripheral, and
  /// its spare `coreClk` drives any [HarborClockSource.ddr3Core] domain
  /// (so the core runs off the SAME MMCM as the DDR clocks: one MMCM on the pin).
  late final XilinxDdr3Clocks? xilinxDdr3Clocks;

  /// Realised core-clock MHz of the dedicated Xilinx core PLL, kept so the
  /// nextpnr `--pre-pack` addClock script can be emitted at build time.
  double? _xilinxCoreClkMhz;

  /// Board oscillator rate for the Xilinx DDR3 clock tree.
  double? _xilinxSourceClkMhz;

  /// Whether the SoC builds the Xilinx DDR3 clock tree. A DDR3 build times its
  /// PLL clocks in the DDR3 clocks.py, and not in pll_clocks.py.
  late final bool _hasDdr3ClockTree;

  /// Clock net name to MHz for each Xilinx PLL domain.
  final Map<String, double> _xilinxPllClockMhz = {};

  /// Rate in MHz of the shared input buffer net for the domains that run on
  /// it, or null when no domain does.
  double? _xilinxPassthroughMhz;

  // True once a Xilinx PLL domain is wired to the clock pin.
  bool _xilinxPadPlls = false;

  /// Clock net name to MHz for each domain on the DDR3 clock tree.
  final Map<String, double> _ddr3TreeClockMhz = {};

  /// Domain name to clock net for each domain on a Harbor PLL or MMCM.
  final Map<String, String> _domainClockNet = {};
  final String acpiOemId;
  final String acpiOemTableId;

  /// Product name for the device tree root `model` property. Defaults to
  /// [name]. ACPI has no product name field, so it does not appear there.
  final String model;
  final String? _explicitModel;

  /// Name on the title page and in the page header of the manual, such as
  /// "Stream V1". Defaults to [name].
  final String displayName;

  /// Manufacturer name. When set, it is the vendor of the generated SVD file
  /// and replaces [svdVendor]. Null leaves [svdVendor] in use.
  final String? manufacturer;

  /// The board preset this SoC builds for, or null. It fills the board fields
  /// of [generateBoardZon].
  final HarborBoard? board;

  /// The SoC family name for the board zon, such as "Estuary".
  final String? socFamily;

  /// The SoC variant name for the board zon, such as "V1".
  final String? socVariant;

  /// The board marketing name for the board zon, such as "KC705".
  final String? boardName;

  /// Vendor name for the generated CMSIS-SVD file.
  final String svdVendor;

  /// Version string for the generated CMSIS-SVD file.
  final String svdVersion;

  /// First interrupt source number handed out by the interrupt allocator.
  ///
  /// Source 0 is reserved (the "no interrupt" sentinel in PLIC/APLIC), so the
  /// default first real source is 1.
  final int interruptBase;

  /// The global system interrupt (GSI) that the interrupt controller's source
  /// 0 answers to.
  ///
  /// [interruptAssignments] names a controller source. ACPI names a GSI. The
  /// two spaces share an origin here: the GSI of a device is its source number
  /// plus this base, and an OS gets the source back with
  /// `source = gsi - gsiBase`. One SoC has one interrupt controller today and
  /// it owns the numbers from the start of the space, so the default is 0.
  ///
  /// This is the only place the origin is stated. The ACPI generator adds it
  /// to every `_CRS` interrupt and returns it from the controller's `_GSB`, so
  /// a change moves the whole space at once. Firmware must put the same value
  /// in the `GsiBase` field of the controller's MADT record: Linux matches the
  /// MADT record to the namespace device by that pair, and a mismatch (or a
  /// missing `_GSB`) stops the interrupt controller from probing at all.
  final int interruptGsiBase;

  /// The interrupt controller's contexts, in hardware context order.
  ///
  /// Entry N describes context N of the SoC's PLIC: which hart claims from
  /// it and which hart-local cause it drives. [generateDts] emits it as
  /// `interrupts-extended`, and the SoC integrator wires `ext_irq_<N>` from the
  /// same list, so the tables and the wires stay in step. A direct mode APLIC
  /// does not use this list. Its node lists one entry per hart index, and the
  /// integrator wires `meip` and `seip`.
  final List<HarborInterruptContext> interruptContexts;

  /// Add an active-low external reset input (`reset_n`) that ORs into the
  /// power-on reset. A board reset button can then restart the whole SoC (core
  /// to its reset vector, peripherals + DDR controller re-init) without a full
  /// FPGA reconfig. Only affects the FPGA power-on-reset path; the ASIC/sim
  /// path already takes a real external `reset` pin.
  final bool externalReset;

  /// Adds a software reset request to the SoC reset. The request comes from
  /// the controller that [addResetController] takes, and [buildFabric] throws
  /// when there is none.
  final bool softReset;

  /// Reservation slots per monitored memory slave that masters added with
  /// `exclusiveIds: HarborExclusive.auto` share (see
  /// [HarborExclusive.slotCounts]).
  final int exclusiveSlotBudget;

  /// The reservation granule of the memory exclusive monitors, in bytes.
  final int exclusiveGranuleBytes;

  /// The name of the clock domain of the fabric, or null for the default.
  ///
  /// The default is the sys domain, else the first domain. The named domain
  /// must exist before the first [addPeripheral] or [addMaster] with no domain
  /// name, and before [buildFabric]. Otherwise they throw. Do not name one
  /// output of a coClkos pair as the fabric while masters run on the other
  /// output: phase-locked outputs break the async crossing.
  final String? fabricClockDomain;

  /// Names of the domains where each module reset gets its own copy of the
  /// final release flop, on ECP5 and openXC7. Synthesis keeps each copy, so
  /// the reset fanout splits per module. A simulation target ignores them.
  /// Another target throws, and [buildFabric] throws for a name with no
  /// domain.
  final Set<String> localResetDomains;

  Logic _localReset(HarborClockDomain? domain, Logic fallback, String name) =>
      _localResets(domain, fallback, name, 1).single;

  List<Logic> _localResets(
    HarborClockDomain? domain,
    Logic fallback,
    String name,
    int copies,
  ) {
    final t = target;
    final taps = domain == null
        ? null
        : _clockGen.resetBranchSourceOf(fallback);
    if (domain == null ||
        taps == null ||
        !localResetDomains.contains(domain.config.name) ||
        t is! HarborFpgaTarget ||
        (t.vendor != HarborFpgaVendor.ecp5 &&
            t.vendor != HarborFpgaVendor.openXc7 &&
            t.vendor != HarborFpgaVendor.vivado)) {
      return List.filled(copies, fallback);
    }
    final branch = addSubModule(
      HarborRegisteredResetBranch(name: name, copies: copies),
    );
    branch.input('clk').srcConnection! <= domain.clk;
    branch.input('reset_assert').srcConnection! <= taps.hold;
    branch.input('release_in').srcConnection! <= taps.release;
    return branch.resetOuts;
  }

  /// [copies] copies of the reset of the clock domain [domainName], for logic
  /// that the SoC does not wire, from a branch with the instance name [name].
  /// In a domain of [localResetDomains], each copy is its own kept release
  /// flop and releases on the same edge as the domain reset.
  /// Otherwise each copy is the domain reset. Throws when there is no such
  /// domain.
  List<Logic> resetCopies(String domainName, String name, {int copies = 1}) {
    final domain = _clockDomains[domainName];
    if (domain == null) {
      throw ArgumentError.value(domainName, 'domainName', 'no such domain');
    }
    if (copies < 1) {
      throw ArgumentError.value(copies, 'copies', 'must be at least 1');
    }
    return _localResets(domain, domain.reset, name, copies);
  }

  bool _fabricBuilt = false;

  /// Creates a new SoC.
  ///
  /// Accepts an optional list of [clocks] to generate PLL-derived
  /// clock domains. If empty, the external `clk` input is used directly.
  ///
  /// A high [resetRequest] resets the logic of every clock domain, as the
  /// reset pin does. The SoC samples it on [boardClk] through two flops, so it
  /// must be high at a board clock edge. The request reaches the hold logic
  /// two board clocks after that edge. The reset then holds for at least
  /// [resetRequestHoldCycles] board clocks after it goes low. The PLLs and
  /// MMCMs keep running.
  ///
  /// [lockTimerCycles] is for tests only. It sets the length of the PLL lock
  /// timers, see [HarborClockGenerator.lockTimerCycles].
  HarborSoC({
    required String name,
    required this.compatible,
    String? model,
    String? displayName,
    this.manufacturer,
    this.board,
    this.socFamily,
    this.socVariant,
    this.boardName,
    this.fabricKind = HarborFabricKind.wishbone,
    this.fabricTopology,
    this.acpiOemId = 'LILSEM',
    this.acpiOemTableId = 'HARBOR',
    this.svdVendor = 'Lilith Semiconductor',
    this.svdVersion = '1.0',
    this.interruptBase = 1,
    this.interruptGsiBase = 0,
    this.interruptContexts = const [],
    this.externalReset = false,
    this.softReset = false,
    Logic? resetRequest,
    this.cpus = const [],
    this.target,
    this.exclusiveSlotBudget = HarborExclusive.defaultSlotBudget,
    this.exclusiveGranuleBytes = HarborExclusive.defaultGranuleBytes,
    List<HarborClockConfig> clocks = const [],
    XilinxDdr3TreeSpec? xilinxDdr3Tree,
    this.fabricClockDomain,
    this.localResetDomains = const {},
    @visibleForTesting
    int lockTimerCycles = HarborClockGenerator.defaultLockTimerCycles,
  }) : model = model ?? name,
       displayName = displayName ?? name,
       _explicitModel = model,
       super(name, name: name) {
    final t = target;
    if (lockTimerCycles != HarborClockGenerator.defaultLockTimerCycles &&
        t is! HarborSimTarget) {
      throw ArgumentError.value(
        lockTimerCycles,
        'lockTimerCycles',
        'only a HarborSimTarget test build takes a lock timer other than '
            '${HarborClockGenerator.defaultLockTimerCycles}',
      );
    }
    if (localResetDomains.isNotEmpty &&
        t != null &&
        t is! HarborSimTarget &&
        !(t is HarborFpgaTarget &&
            (t.vendor == HarborFpgaVendor.ecp5 ||
                t.vendor == HarborFpgaVendor.openXc7 ||
                t.vendor == HarborFpgaVendor.vivado))) {
      throw ArgumentError.value(
        localResetDomains,
        'localResetDomains',
        'local reset flops are for ECP5, openXC7 and Vivado targets, not ${t.name}',
      );
    }
    if (exclusiveSlotBudget < 1) {
      throw ArgumentError.value(
        exclusiveSlotBudget,
        'exclusiveSlotBudget',
        'must be at least 1',
      );
    }
    final g = exclusiveGranuleBytes;
    if (g < 1 || g & (g - 1) != 0 || g > 128) {
      throw ArgumentError.value(
        g,
        'exclusiveGranuleBytes',
        'must be a power of two of at most 128',
      );
    }
    createPort('clk', PortDirection.input);
    _boardClk = _buildBoardClock();

    final hasClockDomains = clocks.isNotEmpty;

    // Reset source is target-aware. FPGA targets with clock domains generate
    // an internal power-on reset: FPGA registers have a defined power-up
    // state of zero after configuration, so a counter self-starts at 0 and
    // holds reset asserted for its first 128 cycles, then releases forever
    // (it deliberately has no reset of its own: the power-up value is its
    // initializer). Everything else (FPGA SoCs without clock domains, ASIC
    // tapeouts whose flops have NO defined power-up state, and targetless/
    // simulation SoCs) gets a real external reset pin instead: the board,
    // PMIC, or testbench owns reset.
    // Without one of these, nonzero-reset state (such as a core's
    // reset-vector PC) never loads and the SoC wedges fetching from 0.
    final usePowerOnReset = hasClockDomains && target is HarborFpgaTarget;
    if (!usePowerOnReset) {
      createPort('reset', PortDirection.input);
    } else if (externalReset) {
      // Active-low board reset (e.g. an Arty RESET button), ORed into the POR
      // below so a press restarts the whole SoC. Held deasserted (high) by the
      // pad's external pull-up when the button is not pressed.
      createPort('reset_n', PortDirection.input);
    }

    Logic resetSignal;
    if (usePowerOnReset) {
      final porBit = powerOnResetCycles.bitLength - 1;
      final porCount = Logic(name: 'porCount', width: porBit + 1);
      Sequential(_boardClk, [
        If(~porCount[porBit], then: [porCount < porCount + 1]),
      ]);
      final por = (~porCount[porBit]).named('porReset');
      _powerOnReset = por;
      resetSignal = externalReset
          ? (por | ~input('reset_n')).named('sysReset')
          : por;
    } else {
      resetSignal = input('reset');
    }
    final boardReset = resetSignal;
    final hardSync = [
      Logic(name: 'hardResetSync1'),
      Logic(name: 'hardResetSync2'),
    ];
    Sequential(
      _boardClk,
      [hardSync[0] < 0, hardSync[1] < hardSync[0]],
      reset: boardReset,
      resetValues: {hardSync[0]: 1, hardSync[1]: 1},
      asyncReset: true,
    );
    _hardResetSync = hardSync[1].named('hardReset');
    _hardSyncStages = hardSync.length;
    // A module in the SoC can reset the logic of every domain. The request
    // is stretched here, and only the pin or the power-on reset clears the
    // stretch, so a request that its own reset clears still holds.
    _resetRequested = resetRequest != null;
    _resetRequestName = resetRequest?.name;
    if (resetRequest != null) {
      final requestSync = addSubModule(
        HarborCdcSync(name: 'resetRequestSync', powerUpValue: 0),
      );
      requestSync.input('async_in').srcConnection! <= resetRequest;
      requestSync.input('dst_clk').srcConnection! <= _boardClk;
      requestSync.input('dst_reset').srcConnection! <= _hardResetSync;
      _requestSyncStages = requestSync.stages;
      final requestQ = requestSync.syncOut;
      final hold = Logic(name: 'resetRequestHold');
      final left = Logic(
        name: 'resetRequestLeft',
        width: (resetRequestHoldCycles - 1).bitLength,
      );
      Sequential(_boardClk, reset: _hardResetSync, [
        If(
          requestQ,
          then: [left < resetRequestHoldCycles - 1, hold < 1],
          orElse: [
            If(left.neq(0), then: [left < left - 1], orElse: [hold < 0]),
          ],
        ),
      ]);
      resetSignal = (resetSignal | hold).named('systemResetRequest');
    }
    _hardReset = resetSignal;
    if (softReset) {
      _softResetRequest = Logic(name: 'softResetRequest');
      resetSignal = (resetSignal | _softResetRequest!).named('sysResetSoft');
    }
    _systemReset = resetSignal;
    _pinReset = !usePowerOnReset
        ? input('reset')
        : externalReset
        ? ~input('reset_n')
        : null;

    final resolved = HarborClockConfig.resolveRelated(clocks);
    clocks = resolved.configs;
    _clockRatios.addAll(resolved.ratios);
    final byName = {for (final c in clocks) c.name: c};
    for (final c in clocks) {
      final r = _clockRatios[c.name];
      if (r == null) continue;
      _clockGroups
          .putIfAbsent(
            r.root,
            () => [(config: byName[r.root]!, mul: 1, div: 1)],
          )
          .add((config: c, mul: r.mul, div: r.div));
    }

    // Without a DDR3 tree, a domain on the input clock and every MMCM share
    // one input BUFG, so the pin has a single load.
    final passthroughBuffer =
        xilinxDdr3Tree == null && _needsInputBuffer(clocks)
        ? _buildSharedInputBufg()
        : null;
    _clockGen = HarborClockGenerator(
      parent: this,
      inputClk: passthroughBuffer ?? _boardClk,
      inputReset: _hardReset,
      softReset: _softResetRequest,
      pinReset: resetRequest != null ? boardReset : null,
      target: target,
      lockTimerCycles: lockTimerCycles,
    );
    if (passthroughBuffer != null) {
      _clockGen
        ..bufferedInputClk = passthroughBuffer
        ..bufferedInputSource = _boardClkInput;
    }

    // Xilinx DDR3-fast (single-oscillator, e.g. Arty S7): build the shared DDR3
    // clock tree HERE (from the `clk` pin). The core/sys clock is generated by a
    // SEPARATE PLL (not a spare CLKOUT of the DDR MMCM): two outputs of one MMCM
    // are phase-locked at a fixed sub-cycle relationship, which parks the async
    // sys<->ctrl CDC synchronizer at a pathological metastable phase and corrupts
    // crossed reads (the creek boot coin-flip). Two independent PLLs drift, so
    // the crossing is genuinely async. Both PLLs source one shared input BUFG so
    // openXC7 accepts two PLLs on the pin's single clock-capable route.
    _hasDdr3ClockTree = xilinxDdr3Tree != null;
    final ddrSpec = xilinxDdr3Tree;
    ({
      Logic coreClk,
      Logic bufferInput,
      Logic locked,
      double coreMhz,
      List<({Logic clk, Logic bufferInput, double mhz})> related,
    })?
    corePll;
    // The members of the groups on the core PLL, in the order of its outputs.
    final coreMembers = [
      for (final c in clocks)
        if (c.source == HarborClockSource.ddr3Core)
          ...?_clockGroups[c.name]?.skip(1),
    ];
    if (ddrSpec != null) {
      // The core PLL is built first and uses DIVCLK_DIVIDE 1, so check the
      // source here. Then a bad source gets the message for its real cause.
      if (ddrSpec.sourceHz < xilinxPllPfdMinHz ||
          ddrSpec.sourceHz > xilinxPllPfdMaxHz) {
        throw StateError(
          'xilinxDdr3Tree source ${ddrSpec.sourceHz} Hz is outside the PLLE2 '
          'range of $xilinxPllPfdMinHz-$xilinxPllPfdMaxHz Hz for the core '
          'PLL and the DDR3 clock tree.',
        );
      }
      final shared = _buildSharedInputBufg();
      _clockGen
        ..bufferedInputClk = shared
        ..bufferedInputSource = _boardClkInput;
      // Decoupled core PLL off the shared input. The DDR tree no longer emits
      // its CLKOUT5 core clock.
      corePll = buildXilinxCorePll(
        this,
        source: shared,
        sourceHz: ddrSpec.sourceHz,
        coreClkHz: ddrSpec.coreClkHz,
        related: [
          for (final m in coreMembers)
            (name: m.config.name, mul: m.mul, div: m.div),
        ],
      );
      _xilinxCoreClkMhz = corePll.coreMhz;
      _xilinxSourceClkMhz = ddrSpec.sourceHz / 1e6;
      xilinxDdr3Clocks = buildXilinxDdr3ClockTree(
        this,
        source: shared,
        sourceHz: ddrSpec.sourceHz,
        ddrCkHz: ddrSpec.ddrCkHz,
        idelayRefHz: ddrSpec.idelayRefHz,
        dqsPhaseDeg: ddrSpec.dqsPhaseDeg,
        // Core clock now comes from the dedicated corePll, not CLKOUT5. When the
        // DDR runs a CK/8 controller, CLKOUT5 becomes that gearbox clock instead.
        coreClkHz: null,
        ddrGearRatio: ddrSpec.ddrGearRatio,
        alignedDqClkDiv: ddrSpec.alignedDqClkDiv,
      );
      // nextpnr times this net at its 12 MHz default, so it gets its rate
      // like a PLL domain net, and the top RTL must keep it.
      if (xilinxDdr3Clocks!.ddrClkDiv90 != null) {
        _xilinxPllClockMhz['ddr_clkdiv90'] = xilinxDdr3Clocks!.controllerMhz;
      }
      _idelayTree = xilinxDdr3Clocks;
    } else {
      xilinxDdr3Clocks = null;
    }

    for (final clkConfig in clocks) {
      // A related domain is built with the root of its group.
      if (clkConfig.relation != null) continue;
      if (clkConfig.source == HarborClockSource.ddr3Controller) {
        if (_clockGroups.containsKey(clkConfig.name)) {
          throw ArgumentError(
            'clock group "${clkConfig.name}": a group rooted at a ddr3Controller '
            'domain is not supported',
          );
        }
        _addDdr3ControllerClock(clkConfig);
        continue;
      }
      if (clkConfig.source == HarborClockSource.ddr3Core) {
        if (corePll == null) {
          throw StateError(
            'clock "${clkConfig.name}" has source ddr3Core but no '
            'xilinxDdr3Tree/coreClkHz was supplied to build its core clock.',
          );
        }
        final coreHz = (corePll.coreMhz * 1e6).round();
        if ((clkConfig.frequency - coreHz).abs() >
            coreHz * clkConfig.tolerancePpm / 1e6) {
          throw StateError(
            'clock "${clkConfig.name}" is '
            '${clkConfig.frequencyMhz.toStringAsFixed(3)} MHz but the core '
            'clock of the DDR3 tree is ${corePll.coreMhz.toStringAsFixed(3)} '
            'MHz. Use HarborClockSource.pll for a different rate.',
          );
        }
        // Hold reset until BOTH the core PLL and the DDR3 clock-tree PLL have
        // locked (the belt-and-suspenders timer in createDomainFromClock still
        // releases if a LOCKED never reaches the fabric). Gating only on the
        // core PLL left the DDR PLL's LOCKED unconnected, so the system could
        // release reset before the DDR clock tree was stable, and nothing ever
        // observed a DDR PLL lock-loss: a placement-independent, different-each-
        // boot hazard on top of the DDR's own margin.
        final ddrLocked = xilinxDdr3Clocks?.locked;
        final combinedLocked = ddrLocked == null
            ? corePll.locked
            : (corePll.locked & ddrLocked).named('core_ddr_pll_locked');
        // Give the PLL-derived BUFG output a stable name for generated timing
        // constraints. ROHD otherwise disambiguates output ports as O/O_0.
        final coreClk = corePll.coreClk.named('core_clk');
        _ddr3TreeClockMhz['core_clk'] = corePll.coreMhz;
        _domainClockNet[clkConfig.name] = 'core_clk';
        _clockDomains[clkConfig.name] = _clockGen.createDomainFromClock(
          clkConfig,
          coreClk,
          bufferInput: corePll.bufferInput,
          locked: combinedLocked,
          hardReset: _hardReset,
        );
        // The related outputs of the core PLL share its lock and reset hold.
        for (final m
            in _clockGroups[clkConfig.name]?.skip(1) ?? const <Never>[]) {
          final i = coreMembers.indexWhere(
            (c) => identical(c.config, m.config),
          );
          final out = corePll.related[i];
          final net = '${m.config.name}_clk';
          final clk =
              (target as HarborFpgaTarget).vendor == HarborFpgaVendor.openXc7
              ? out.clk.named(net)
              : out.clk;
          if (!identical(clk, out.clk)) {
            _xilinxPllClockMhz[net] = out.mhz;
            _domainClockNet[m.config.name] = net;
          }
          _clockDomains[m.config.name] = _clockGen.createDomainFromClock(
            m.config,
            clk,
            bufferInput: out.bufferInput,
            locked: combinedLocked,
            hardReset: _hardReset,
          );
        }
        continue;
      }
      _addPllClock(clkConfig);
    }
  }

  /// The clock domains whose clock is a top input port other than `clk`.
  /// A dynamic domain gives its maximum frequency.
  List<HarborClockInput> get asicClockInputs {
    final byPort = <String, HarborClockInput>{};
    for (final d in _clockDomains.values) {
      final port = inputs.entries
          .where((e) => e.key != 'clk' && identical(e.value, d.clk))
          .firstOrNull
          ?.key;
      if (port == null) continue;
      final hz = switch (d.config.rate) {
        HarborFixedClockRate(:final frequency) => frequency,
        HarborDynamicClockRate(:final maxFrequency) => maxFrequency,
      };
      final had = byPort[port];
      if (had != null && had.frequency != hz) {
        throw ArgumentError(
          'The clock domains "${had.domain}" and "${d.config.name}" are both '
          'on port $port with different frequencies',
        );
      }
      byPort[port] ??= (domain: d.config.name, port: port, frequency: hz);
    }
    return byPort.values.toList();
  }

  /// The reset ports that go into the logic only through the domain reset
  /// synchronizers and the reset pin synchronizer. Such a port asserts the
  /// resets at once and the flops release them, so the ASIC SDC does not
  /// time it. Logic that a user connects to the port directly is not in
  /// this list.
  List<String> get asicAsyncResetInputs => [
    if (inputs.containsKey('reset') &&
        _clockDomains.isNotEmpty &&
        !_clockGen.inputResetDirect)
      'reset',
  ];

  /// Adds a clock domain from [config] after the constructor, for a helper
  /// that needs its own domains. A [HarborClockConfig.coClkosSecondary]
  /// adds the secondary domain too. Returns the domain of [config]. Call it
  /// before [build], and not for a name that already has a domain.
  HarborClockDomain addClockDomain(HarborClockConfig config) {
    if (config.relation != null) {
      throw ArgumentError.value(
        config.name,
        'config',
        'a related clock domain must be in the clocks list of the SoC '
            'constructor, with its group root',
      );
    }
    if (_clockDomains.containsKey(config.name)) {
      throw ArgumentError.value(
        config.name,
        'config',
        'a clock domain with this name exists',
      );
    }
    _addPllClock(config);
    return _clockDomains[config.name]!;
  }

  /// Adds a clock domain driven by the net [clk], which another block makes.
  /// The rate of [config] must be the real rate of [clk], since the device
  /// tree reads it. This adds no timing constraint: the caller must constrain
  /// the net, or the module that makes it must be a [HarborClockRateProvider].
  /// A Himbächel build refuses a net that has no constraint.
  /// The reset of the domain holds while the SoC hard reset or the soft reset
  /// is high, and until [locked] is high or the lock timer ends. Call it before
  /// [buildFabric] and [build], and not for a name that already has a domain.
  ///
  /// [phaseAlignedWith] names a source domain of the same fixed rate whose
  /// clock is also [clk], with no phase shift. [clk] must be the clock of
  /// the source, a wire from it, or the output of one [HarborClockBuffer]
  /// whose input is the [HarborClockDomain.bufferInput] of the source (the
  /// clock of the source when it has no buffer input, and that clock is not
  /// a buffer output). Other clocks throw. The new domain takes the buffer
  /// input of its source, so a buffer on its clock is a second buffer.
  /// A bus port in one of the two domains then joins the fabric of the other
  /// with no crossing, and the SoC refuses an asynchronous crossing between
  /// them: the synchronizer of an asynchronous crossing fails on two
  /// phase-locked clocks. The caller must keep both clocks running during
  /// bus transfers. The buffer can have a clock enable, such as a
  /// [HarborTargetClockBuffer] with an enable. Then the caller must keep the
  /// enable high during bus transfers. With a buffer, the domain clock is the
  /// net `<name>_aligned_clk`, which the top RTL keeps. The SoC constrains it
  /// at the real rate of the source where the target flow takes a net clock
  /// rate, unless the buffer is a [HarborClockRateProvider].
  HarborClockDomain addClockDomainFromNet(
    HarborClockConfig config,
    Logic clk, {
    Logic? locked,
    String? phaseAlignedWith,
  }) {
    if (hasBuilt || _fabricBuilt) {
      throw StateError(
        'addClockDomainFromNet("${config.name}") was called after '
        'buildFabric or build',
      );
    }
    if (_clockDomains.containsKey(config.name)) {
      throw ArgumentError.value(
        config.name,
        'config',
        'a clock domain with this name exists',
      );
    }
    // On hardware the DDR3 sources bind their tree nets in the constructor.
    // A net domain with such a label would pass the sameClock check on the
    // wrong clock.
    if (config.source != HarborClockSource.pll && target is! HarborSimTarget) {
      throw ArgumentError.value(
        config.source,
        'config.source',
        'a net clock domain on hardware must have source pll',
      );
    }
    if (phaseAlignedWith != null) {
      final source = _clockDomains[phaseAlignedWith];
      if (source == null ||
          config.isDynamic ||
          source.config.isDynamic ||
          source.frequency != config.frequency) {
        throw ArgumentError.value(
          phaseAlignedWith,
          'phaseAlignedWith',
          'a phase aligned clock needs an existing fixed clock domain at the '
              'same rate',
        );
      }
      final buffer = _alignedBuffer(clk, source);
      if (buffer == false) {
        throw ArgumentError.value(
          phaseAlignedWith,
          'phaseAlignedWith',
          'the clock of "${config.name}" is not the clock of '
              '"$phaseAlignedWith" through one clock buffer at most, so the '
              'two domains are not phase aligned',
        );
      }
      final hz = _realHz(source);
      _alignedHz[config.name] = hz;
      _phaseAlignedRoots[config.name] = _phaseRoot(source);
      // The domain takes the buffer input of its source, so that a buffer
      // on its own clock counts as a second buffer.
      final bufferInput = buffer == true
          ? source.bufferInput
          : (source.bufferInput ?? source.clk);
      var net = clk;
      if (buffer is HarborClockBuffer) {
        // A stable net name, as the buffer output pin is not a net.
        net = clk.named('${config.name}_aligned_clk');
        if (buffer is! HarborClockRateProvider) {
          _alignedClockMhz[net.name] = hz / 1e6;
        }
      }
      return _clockDomains[config.name] = _clockGen.createDomainFromClock(
        config,
        net,
        bufferInput: bufferInput,
        locked: locked,
        hardReset: _hardReset,
      );
    }
    _netDomains.add(config.name);
    return _clockDomains[config.name] = _clockGen.createDomainFromClock(
      config,
      clk,
      locked: locked,
      hardReset: _hardReset,
    );
  }

  // The domain whose clock or buffer input the net domain [name] takes
  // through wires and clock buffers, such as a clock gate on it. Null when
  // [name] is not such a domain, the source is not a domain, or the source
  // has a different nominal rate, as the path then has a PLL in it. Only a
  // domain added before [name] can be the source, so two domains on one net
  // do not point at each other.
  String? _netSourceOf(String name) {
    if (!_netDomains.contains(name)) return null;
    final own = _clockDomains[name]!;
    final others = _clockDomains.values
        .takeWhile((d) => d.name != name)
        .toList();
    Logic? x = own.clk;
    final seen = <Logic>{};
    while (x != null && seen.add(x)) {
      for (final d in others) {
        if (identical(x, d.clk) || identical(x, d.bufferInput)) {
          return d.frequency == own.frequency ? d.name : null;
        }
      }
      final b = _bufferOf(x);
      x = b != null ? b.clockBufferInput : x.srcConnection;
    }
    return null;
  }

  void _addDdr3ControllerClock(HarborClockConfig config) {
    final tree = xilinxDdr3Clocks;
    if (tree == null) {
      throw StateError(
        'clock "${config.name}" has source ddr3Controller but the SoC has '
        'no xilinxDdr3Tree to give its controller clock.',
      );
    }
    final mhz = tree.controllerClkMhz;
    final hz = (mhz * 1e6).round();
    if ((config.frequency - hz).abs() > hz * config.tolerancePpm / 1e6) {
      throw StateError(
        'clock "${config.name}" is ${config.frequencyMhz.toStringAsFixed(3)} '
        'MHz but the controller clock of the DDR3 tree is '
        '${mhz.toStringAsFixed(3)} MHz.',
      );
    }
    _ddr3TreeClockMhz['ddr_clk'] = mhz;
    _domainClockNet[config.name] = 'ddr_clk';
    _clockDomains[config.name] = _clockGen.createDomainFromClock(
      config,
      tree.controllerClk,
      locked: tree.locked,
      hardReset: _hardReset,
    );
  }

  bool get _isXilinxFpga {
    final t = target;
    return t is HarborFpgaTarget &&
        (t.vendor == HarborFpgaVendor.vivado ||
            t.vendor == HarborFpgaVendor.openXc7);
  }

  // A passthrough domain takes the input clock with no PLL.
  bool _isPassthrough(HarborClockConfig c) =>
      c.source == HarborClockSource.pll &&
      c.coClkosSecondary == null &&
      c.relation == null &&
      !_clockGroups.containsKey(c.name) &&
      (c.isPrimary || (c.sourceFrequency == c.frequency && !c.forcePll));

  bool _needsInputBuffer(List<HarborClockConfig> clocks) =>
      _isXilinxFpga && clocks.any(_isPassthrough);

  /// The one BUFG on the input clock pin. Stable net names keep timing
  /// constraints independent of duplicate BUFG port names in the RTL.
  Logic _buildSharedInputBufg() {
    final existing = _sharedOscillator;
    if (existing != null) return existing;
    final bufg = addSubModule(XilinxBufg(name: 'sysosc_bufg'));
    bufg.input('I').srcConnection! <= _boardClk;
    return _sharedOscillator = bufg.output('O').named('sysosc_clk');
  }

  void _addPllClock(HarborClockConfig clkConfig) {
    final passthrough = _isXilinxFpga && _isPassthrough(clkConfig);
    if (passthrough) {
      final t = target as HarborFpgaTarget;
      if (t.frequency > 0 && t.frequency != clkConfig.frequency) {
        throw StateError(
          'clock "${clkConfig.name}" runs on the input clock at '
          '${clkConfig.frequency / 1e6} MHz, but the target clock is '
          '${t.frequency / 1e6} MHz.',
        );
      }
      if (_clockGen.bufferedInputClk == null) {
        if (_xilinxPadPlls) {
          throw StateError(
            'clock "${clkConfig.name}" runs on the input clock and was added '
            'after a PLL domain took the clock pin. Put it in the clocks '
            'list of the constructor.',
          );
        }
        _clockGen
          ..bufferedInputClk = _buildSharedInputBufg()
          ..bufferedInputSource = _boardClkInput;
      }
    }
    final t = target;
    final namePllClock =
        t is HarborFpgaTarget && t.vendor == HarborFpgaVendor.openXc7;
    final sec = clkConfig.coClkosSecondary;
    final group = _clockGroups[clkConfig.name];
    final List<HarborClockDomain> domains;
    if (group != null) {
      if (sec != null) {
        throw ArgumentError(
          'clock group "${clkConfig.name}": a group root cannot also have a '
          'coClkosSecondary',
        );
      }
      domains = _clockGen.createGroup(group, namePllClock: namePllClock);
      if (_isXilinxFpga) _xilinxPadPlls = true;
      if (t is HarborSimTarget) _addSimGroupClocks(group, domains);
    } else if (sec != null) {
      // One EHXPLLL drives both: CLKOP = this domain, CLKOS = the secondary.
      // Avoids a 2nd PLL block that may not lock on silicon.
      final shared = _clockGen.createDomainWithSecondary(
        clkConfig,
        secondaryFrequency: sec.frequency,
        secondaryName: sec.name,
        secondaryTolerancePpm: sec.tolerancePpm,
        namePllClock: namePllClock,
      );
      // Register the secondary FIRST so a 'sys'-named secondary stays the
      // default clock (values.first), then the CLKOP primary.
      domains = [shared.secondary, shared.primary];
      // On Xilinx both are exact outputs of one PLLE2, so the constraints
      // keep the pair timed as related clocks.
      if (_isXilinxFpga) {
        final g = sec.frequency.gcd(clkConfig.frequency);
        _clockRatios[sec.name] = (
          root: clkConfig.name,
          mul: sec.frequency ~/ g,
          div: clkConfig.frequency ~/ g,
        );
      }
    } else {
      final domain = _clockGen.createDomain(
        clkConfig,
        namePllClock: namePllClock,
      );
      domains = [domain];
      if (_isXilinxFpga && !passthrough) _xilinxPadPlls = true;
      if (_sharedOscillator != null &&
          identical(domain.clk, _sharedOscillator)) {
        final mhz = clkConfig.frequency / 1e6;
        if (_xilinxPassthroughMhz != null && _xilinxPassthroughMhz != mhz) {
          throw StateError(
            'clock "${clkConfig.name}" runs on the input clock at $mhz MHz, '
            'but another domain runs on it at $_xilinxPassthroughMhz MHz.',
          );
        }
        _xilinxPassthroughMhz = mhz;
      }
    }
    for (final domain in domains) {
      _checkAsicPadRate(domain);
      _clockDomains[domain.name] = domain;
      final pll = domain.pllClock;
      if (pll == null) continue;
      _xilinxPllClockMhz[pll.net] = pll.hz / 1e6;
      _domainClockNet[domain.name] = pll.net;
    }
  }

  // Harbor builds no PLL on an ASIC, so a domain on the clock pad runs at the
  // pad rate. Throws when the nominal rate of [d] is another rate.
  void _checkAsicPadRate(HarborClockDomain d) {
    final t = target;
    if (t is! HarborAsicTarget || d.isDynamic || !identical(d.clk, _boardClk)) {
      return;
    }
    final pad = t.frequency > 0
        ? t.frequency
        : d.config.sourceFrequency ?? d.frequency;
    if (d.frequency == pad) return;
    String mhz(int hz) => (hz / 1e6).toStringAsFixed(3);
    final port = t.padPlan == null ? 'clk' : 'clk_PAD';
    throw ArgumentError(
      'clock domain "${d.name}" is ${mhz(d.frequency)} MHz, but the ASIC '
      'target builds no PLL and the clock pad $port '
      'runs at ${mhz(pad)} MHz. Give the domain the pad rate.',
    );
  }

  void _addSimGroupClocks(
    List<({HarborClockConfig config, int mul, int div})> group,
    List<HarborClockDomain> domains,
  ) {
    final halves = harborRelatedHalfPeriodsPs(group.first.config.frequency, {
      for (var i = 0; i < group.length; i++)
        domains[i].simPort ?? 'clk': (mul: group[i].mul, div: group[i].div),
    });
    for (final e in halves.entries) {
      final had = _simHalfPeriodsPs[e.key];
      if (had != null && had != e.value) {
        throw StateError(
          'sim clock port ${e.key} is in two clock groups with different '
          'half periods ($had and ${e.value} ps)',
        );
      }
      _simHalfPeriodsPs[e.key] = e.value;
    }
  }

  /// The group root and the exact ratio `rate = root rate * mul / div` of the
  /// related domain [domain], or null when [domain] is not a related domain.
  HarborClockRatio? relatedOf(String domain) => _clockRatios[domain];

  /// The related domains of each group root, in the order of the clocks list.
  Map<String, List<String>> get clockGroups => {
    for (final e in _clockGroups.entries)
      e.key: [for (final m in e.value.skip(1)) m.config.name],
  };

  /// The real rate in Hz of the domain [name], where Harbor knows it, else the
  /// nominal rate. A related domain gives the real rate of its root times its
  /// ratio. A domain on the core PLL of the DDR3 tree gives the rate of that
  /// PLL. A domain from [addClockDomainFromNet] whose net comes from the clock
  /// of another domain through wires and clock buffers gives the rate of
  /// that domain. Throws when there is no such domain.
  double realHzOf(String name) {
    final d = _clockDomains[name];
    if (d == null) {
      throw ArgumentError.value(name, 'name', 'no such clock domain');
    }
    final ratio = _clockRatios[name];
    if (ratio != null) return realHzOf(ratio.root) * ratio.mul / ratio.div;
    final source = _netSourceOf(name);
    if (source != null) return realHzOf(source);
    final core = _xilinxCoreClkMhz;
    if (d.config.source == HarborClockSource.ddr3Core && core != null) {
      return core * 1e6;
    }
    return _realHz(d);
  }

  /// The half period in ps of each sim clock port of a related group, under
  /// [HarborSimTarget]. The Verilator harness uses these, so that the ratios
  /// in a group are exact. Drive the ports of a ROHD bench with a
  /// [HarborSimClockGroup] of these values.
  Map<String, int> get simClockHalfPeriodsPs =>
      Map.unmodifiable(_simHalfPeriodsPs);

  // Throws when the hold of [controller] on [clockDomainName] is under 4
  // edges of the slowest clock domain. A domain added later can make it so.
  void _checkResetHold(
    HarborResetController controller,
    String? clockDomainName,
  ) {
    final need = requiredResetHoldCycles(clockDomainName);
    if (controller.minHoldCycles >= need) return;
    final fix = need > HarborResetController.maxMinHoldCycles
        ? 'No valid minHoldCycles exists for this clock ratio, since the '
              'most it takes is ${HarborResetController.maxMinHoldCycles}. '
              'Put the controller on a slower clock domain.'
        : 'Build it with HarborResetController(minHoldCycles: $need).';
    throw ArgumentError(
      'the reset controller needs minHoldCycles of at least $need, which '
      'is 4 edges of the slowest clock domain, but it has '
      '${controller.minHoldCycles}. $fix',
    );
  }

  /// The least reset hold time in cycles of a controller on the domain
  /// [clockDomainName]: 4 edges of the slowest clock domain. A SoC with no
  /// clock domains needs none.
  int requiredResetHoldCycles(String? clockDomainName) {
    final own = domainFor(clockDomainName)?.config.frequency;
    if (own == null || _clockDomains.isEmpty) return 1;
    final slowest = _clockDomains.values
        .map((d) => d.config.frequency)
        .reduce((a, b) => a < b ? a : b);
    return (4 * own + slowest - 1) ~/ slowest;
  }

  /// Adds [controller] and ORs its `system_reset` into the SoC reset beside
  /// the reset pin, so a write of 0xDEAD to its SW_RST_KEY register reboots
  /// the SoC. The SoC needs `softReset: true`, and it takes one controller.
  ///
  /// - The controller runs on the hard reset only, the reset pin or the
  ///   power-on reset, so it keeps its state and its reset cause through a
  ///   soft reset. It holds the soft reset for its hold time, 256 clock
  ///   cycles by default, and then releases it on a clock edge.
  /// - The controller resets its own bus port with the SoC reset, so a
  ///   response that is still in the port at the start of a reset never
  ///   reaches the fabric after it.
  /// - The reset pin is the controller's `ext_reset`, so a pin reset reads as
  ///   external. A SoC that has only a reset pin and no power-on reset
  ///   (simulation, ASIC) also reads external after a cold boot.
  /// - The controller needs `minHoldCycles` of at least
  ///   [requiredResetHoldCycles], and this throws when it has less.
  /// - A [watchdog] makes WDOG_RST_EN 1 after reset, so an expiry resets the
  ///   SoC. Without one it is 0. The watchdog must run on the clock domain of
  ///   the controller, and this throws when it does not.
  /// - [watchdog] and [debug] are optional reset requests for its `wdog_reset`
  ///   and `debug_reset` inputs. A controller on another fabric clock is not
  ///   accepted, since its bus port would then reset itself.
  T addResetController<T extends HarborResetController>(
    T controller, {
    String? clockDomainName,
    Logic? watchdog,
    Logic? debug,
  }) {
    final request = _softResetRequest;
    if (request == null) {
      throw StateError('addResetController needs softReset: true');
    }
    if (_resetController != null) {
      throw StateError('a SoC takes one reset controller');
    }
    if (controller.tryInput(BusSlavePort.fabricClkPort) != null) {
      throw ArgumentError(
        'the reset controller must run on the fabric clock, without a '
        'crossing',
      );
    }
    if (watchdog != null) {
      for (final e in _peripherals) {
        if (!identical(e.module, watchdog.parentModule)) continue;
        if (!identical(
          domainFor(e.clockDomainName),
          domainFor(clockDomainName),
        )) {
          throw ArgumentError(
            'the watchdog ${e.module.name} and the reset controller run on '
            'different clock domains, and wdog_reset has no synchroniser. '
            'Put both on one domain.',
          );
        }
      }
    }
    _checkResetHold(controller, clockDomainName);
    _resetController = controller;
    _resetControllerDomain = clockDomainName;
    _resetWatchdog = watchdog;
    _resetDebug = debug;
    addPeripheral(controller, clockDomainName: clockDomainName);
    request <= controller.systemReset;
    return controller;
  }

  /// Gets a clock domain by name.
  ///
  /// Returns null if no domain with that name exists. Falls back to
  /// the raw `clk`/`reset` inputs if no domains were configured.
  HarborClockDomain? clockDomain(String name) => _clockDomains[name];

  /// The reset of the clock domain [name] from the reset pin, the power-on
  /// reset and the PLL lock only, or null when there is no such domain. A
  /// SoC reset request and a soft reset do not assert it.
  Logic? pinResetOf(String name) {
    final domain = _clockDomains[name];
    return domain == null ? null : _clockGen.pinResetOf(domain);
  }

  /// The inputs of a [HarborRegisteredResetBranch] for the domain [name], or
  /// null when there is no such domain.
  ({Logic hold, Logic release})? resetBranchSource(String name) {
    final domain = _clockDomains[name];
    return domain == null ? null : _clockGen.resetBranchSource(domain);
  }

  /// The default clock and reset signals.
  ///
  /// If clock domains are configured, returns the first domain.
  /// Otherwise returns the raw input clock and reset.
  (Logic clk, Logic reset) get defaultClock {
    final d = _fabricDomain;
    if (d != null) return (d.clk, d.reset);
    return (_boardClk, _systemReset);
  }

  /// The board clock net of the SoC. A Vivado build puts it on a global buffer
  /// at once, so the reset logic and the lock counters get a clock tree.
  Logic _buildBoardClock() {
    final raw = _buildRawBoardClock();
    final t = target;
    if (t is! HarborFpgaTarget || t.vendor != HarborFpgaVendor.vivado) {
      return raw;
    }
    _rawBoardClk = raw;
    final bufg = addSubModule(XilinxBufg(name: 'sysosc_bufg'));
    bufg.input('I').srcConnection! <= raw;
    return _sharedOscillator = bufg.output('O').named('sysosc_clk');
  }

  /// Joins a differential board clock (`clk` and the target's
  /// [HarborFpgaTarget.clockNPortName]) through an IBUFDS.
  Logic _buildRawBoardClock() {
    final t = target;
    final nName = t is HarborFpgaTarget ? t.clockNPortName : null;
    if (nName == null) return input('clk');
    t as HarborFpgaTarget;
    if (t.vendor != HarborFpgaVendor.vivado &&
        t.vendor != HarborFpgaVendor.openXc7) {
      throw UnsupportedError(
        'A differential board clock is only built for Xilinx targets.',
      );
    }
    if (t.clockPortName != 'clk') {
      throw ArgumentError(
        'The SoC clock input is `clk`, but the target names its P side '
        '"${t.clockPortName}".',
      );
    }
    createPort(nName, PortDirection.input);
    final buf = addSubModule(XilinxIbufds(name: 'sysclk_ibufds'));
    buf.input('I').srcConnection! <= input('clk');
    buf.input('IB').srcConnection! <= input(nName);
    // A fixed net name lets the XDC put the board clock constraint on it.
    final net = Logic(name: HarborFpgaTarget.differentialClockNet);
    net <= buf.o;
    return net;
  }

  /// All registered peripherals.
  List<BridgeModule> get peripherals =>
      _peripherals.map((e) => e.module).toList();

  /// All registered bus masters.
  List<BridgeModule> get masters => _masters.map((e) => e.module).toList();

  /// The address and data widths of the fabric of [channel], which are the
  /// widths of the first master on it. Null when the channel has no master
  /// yet. Each master of the channel must have these widths.
  ({int addressWidth, int dataWidth})? channelWidths([
    String channel = 'primary',
  ]) {
    for (final m in _masters) {
      if (m.channel != channel) continue;
      final (a, d) = harborPortWidths(
        m.module.interface(m.busInterfaceName).interface,
      );
      return (addressWidth: a, dataWidth: d);
    }
    return null;
  }

  /// Adds a peripheral to the SoC.
  ///
  /// The peripheral must implement [HarborDeviceTreeNodeProvider] so
  /// the address mapping can be derived from its [HarborDeviceTreeNode.reg].
  ///
  /// Clock and reset are auto-wired. The bus interface is connected
  /// when [buildFabric] is called.
  ///
  /// [busTimeoutCycles] sets the timeout of this peripheral on the fabric
  /// and overrides the one of [buildFabric]. 0 turns it off.
  T addPeripheral<T extends BridgeModule>(
    T peripheral, {
    String? clockDomainName,
    int? busTimeoutCycles,
  }) {
    if (peripheral is! HarborDeviceTreeNodeProvider) {
      throw ArgumentError(
        'Peripheral ${peripheral.name} must implement '
        'HarborDeviceTreeNodeProvider.',
      );
    }
    if (peripheral is HarborImsic && !identical(peripheral, _addingImsic)) {
      throw ArgumentError(
        'Add the IMSIC ${peripheral.name} with addImsic. It connects the SoC '
        'reset to the core side, the fabric address width and the counts.',
      );
    }

    if (peripheral is HarborIdelayCtrlUser &&
        (peripheral as HarborIdelayCtrlUser).ownIdelayCtrl) {
      throw ArgumentError(
        '${peripheral.name} builds its own IDELAYCTRL. Build it with no '
        'IDELAYCTRL (idelayCtrl false), and the SoC gives it one.',
      );
    }
    _requireDomain(peripheral, clockDomainName);
    if (peripheral is HarborDdr3) {
      _checkDdr3Ck(peripheral);
      _wireDdr3ClkDiv90(peripheral);
    }
    clockDomainName = _bindDomain(peripheral, clockDomainName);
    final dt = (peripheral as HarborDeviceTreeNodeProvider).dtNode;
    _peripherals.add(
      _PeripheralEntry(
        module: peripheral,
        addressRange:
            (peripheral is HarborSecondarySlaveProvider
                ? (peripheral as HarborSecondarySlaveProvider).busRange
                : null) ??
            dt.reg,
        clockDomainName: clockDomainName,
        busTimeoutCycles: busTimeoutCycles,
      ),
    );
    if (peripheral is HarborSecondarySlaveProvider) {
      for (final slave
          in (peripheral as HarborSecondarySlaveProvider).secondarySlaves) {
        addPeripheralSlave(peripheral, slave.busInterfaceName, slave.range);
      }
    }
    _wireOnce(peripheral, clockDomainName);
    _wireFabricClock(peripheral);

    // A driver that divides its input clock cannot work without knowing the
    // rate. The peripheral does not know which domain it landed on, the SoC
    // does, so fill it in rather than let the property go silently missing.
    if (peripheral is HarborInputClockConsumer) {
      final consumer = peripheral as HarborInputClockConsumer;
      final hz = inputClockHzFor(clockDomainName);
      if (hz > 0) consumer.provideInputClockHz(hz);
    }
    return peripheral;
  }

  final List<(Logic, int)> _undrivenTies = [];

  // The IMSIC that addImsic adds now. addPeripheral takes no other IMSIC.
  HarborImsic? _addingImsic;

  /// Drives [net] with [value] at [build] when nothing else drives it, for
  /// an input that a later helper can join.
  void tieWhenUndriven(Logic net, int value) => _undrivenTies.add((net, value));

  // The CSR ports of addImsic with internal ports. A core drives them, or
  // tieOff does.
  final List<HarborImsicHart> _imsicHarts = [];

  /// The CSR ports of every IMSIC that [HarborSoCImsic.addImsic] added with
  /// internal ports, for a core in the SoC.
  List<HarborImsicHart> get imsicHarts => List.unmodifiable(_imsicHarts);

  @override
  Future<void> build() async {
    _tieDdr3DebugSel();
    _buildIdelayCtrl();
    for (final h in _imsicHarts) {
      h._checkDriven();
    }
    for (final (net, value) in _undrivenTies) {
      if (net.srcConnection == null) net <= Const(value, width: net.width);
    }
    await super.build();
    _checkJtagUarts(this, this);
    _checkIdelayCtrls();
  }

  // nextpnr-xilinx takes one IDELAYCTRL cell, and the SoC builds it.
  void _checkIdelayCtrls() {
    final cells = <String>[];
    void walk(Module m, String path) {
      for (final c in m.subModules) {
        final p = '$path/${c.uniqueInstanceName}';
        if (c is XilinxIdelayctrl) cells.add(p);
        walk(c, p);
      }
    }

    walk(this, name);
    if (cells.length > 1) {
      throw StateError(
        '$name has ${cells.length} IDELAYCTRL cells (${cells.join(', ')}). '
        'Build each block with no IDELAYCTRL, and the SoC builds one.',
      );
    }
  }

  XilinxDdr3Clocks? _idelayTree;

  /// Clocks the SoC IDELAYCTRL from the reference of [tree]. The DDR3 tree of
  /// the SoC sets it. A second tree throws.
  void useDdr3IdelayRef(XilinxDdr3Clocks tree) {
    if (_idelayTree != null && !identical(_idelayTree, tree)) {
      throw StateError(
        '$name has an IDELAYCTRL reference from a DDR3 tree already.',
      );
    }
    _idelayTree = tree;
  }

  // One IDELAYCTRL for all blocks that take one from the SoC. Its REFCLK is
  // the reference of the DDR3 clock tree, else a clock domain at the rate
  // that the blocks expect. Its RST holds while the RST of any block holds,
  // and for 16 REFCLK edges after.
  // With more than one user the cell has no LOC, so the tools copy it into
  // every clock region with delay lines. RDY goes to the users through a
  // flop on REFCLK.
  void _buildIdelayCtrl() {
    final users = [
      for (final p in _peripherals)
        if (p.module case final HarborIdelayCtrlUser u
            when u.idelayRefMhz != null)
          (module: p.module, user: u),
    ];
    if (users.isEmpty) return;
    final names = users.map((e) => e.module.name).join(', ');
    final t = target;
    if (t is! HarborFpgaTarget ||
        (t.vendor != HarborFpgaVendor.vivado &&
            t.vendor != HarborFpgaVendor.openXc7)) {
      throw StateError(
        '$name: $names need an IDELAYCTRL, which only a Xilinx '
        '7-series target has.',
      );
    }
    final mhzs = {for (final e in users) e.user.idelayRefMhz!};
    if (mhzs.length > 1) {
      final rates = users
          .map((e) => '${e.module.name} ${e.user.idelayRefMhz} MHz')
          .join(', ');
      throw StateError(
        '$name: the IDELAYCTRL users expect different references ($rates). '
        'The SoC has one IDELAYCTRL with one reference.',
      );
    }
    final mhz = mhzs.single;
    final Logic refClk;
    if (_idelayTree case final tree?) {
      if ((tree.idelayRefMhz - mhz).abs() > 2) {
        throw StateError(
          '$name: the DDR3 clock tree gives a ${tree.idelayRefMhz} MHz '
          'IDELAYCTRL reference, and the IDELAYCTRL users expect $mhz MHz.',
        );
      }
      refClk = tree.idelayRef;
    } else {
      final domain = _clockDomains.values
          .where((d) => (realHzOf(d.name) / 1e6 - mhz).abs() <= 2)
          .firstOrNull;
      if (domain == null) {
        throw StateError(
          '$name: $names need a $mhz MHz IDELAYCTRL '
          'reference. The SoC has no DDR3 clock tree and no clock domain at '
          '$mhz MHz.',
        );
      }
      refClk = domain.clk;
    }
    final rst = harborCdcJoinReset(
      refClk,
      users
          .map((e) => e.module.output(HarborIdelayCtrlUser.rstPort))
          .reduce((a, b) => a | b),
      Const(0),
      stages: 16,
      name: 'idelayctrl_rst',
    );
    final cell = addSubModule(
      XilinxIdelayctrl(
        refclk: refClk,
        rst: rst,
        iodelayGroup: HarborIdelayCtrlUser.group,
        loc: users.length == 1 ? users.single.user.idelayLoc : null,
      ),
    );
    final rdy = Logic(name: HarborIdelayCtrlUser.rdyFlop);
    Sequential(refClk, [rdy < cell.rdy], reset: rst);
    for (final e in users) {
      if (e.module.tryInput(HarborIdelayCtrlUser.rdyPort) case final port?) {
        port.srcConnection! <= rdy;
      }
    }
  }

  void _checkJtagUarts(Module m, Module top) {
    if (m is HarborJtagUart) m.checkFrontEnd(top: top);
    for (final child in m.subModules) {
      _checkJtagUarts(child, top);
    }
  }

  /// Ties `dbg_sel` of each [HarborDdr3] to 0 when nothing drives it, so
  /// `dbg_data` reads word 0 and the net is not undriven.
  void _tieDdr3DebugSel() {
    for (final p in _peripherals) {
      final m = p.module;
      if (m is! HarborDdr3) continue;
      final sel = m.tryInput('dbg_sel')?.srcConnection;
      if (sel != null && sel.srcConnection == null) {
        sel <= Const(0, width: sel.width);
      }
    }
  }

  /// Connects `ddr_clkdiv90_fast` of [ddr] to the tree. Throws when the tree
  /// has no [XilinxDdr3Clocks.ddrClkDiv90].
  void _wireDdr3ClkDiv90(HarborDdr3 ddr) {
    if (!ddr.inputs.containsKey('ddr_clkdiv90_fast')) return;
    final div = xilinxDdr3Clocks?.ddrClkDiv90;
    if (div == null) {
      throw StateError(
        '${ddr.name} has alignedDqClkDiv, so it needs ddr_clkdiv90_fast, but '
        'the SoC has no xilinxDdr3Tree with alignedDqClkDiv.',
      );
    }
    ddr.input('ddr_clkdiv90_fast').srcConnection! <= div;
  }

  /// Throws when [ddr] does not time its parts at the CK the Xilinx DDR3
  /// clock tree realises. The DDR3 timings in nCK come from `ckPeriodPs`, so
  /// it must be the tree period rounded down. A hardware DDR3 must also take
  /// [XilinxDdr3Clocks.ddrCkMhz] as its `ddrCkMhz`.
  void _checkDdr3Ck(HarborDdr3 ddr) {
    final tree = xilinxDdr3Clocks;
    if (tree == null) return;
    final want = tree.ddrCkMhz;
    final got = ddr.ddrCkMhz;
    final wrongPeriod = ddr.ckPeriodPs != tree.ddrCkPeriodPs;
    final wrongMhz =
        ddr.target is! HarborSimTarget &&
        (got == null || (got - want).abs() > want * 1e-9);
    if (wrongPeriod || wrongMhz) {
      final has = [
        if (wrongPeriod) 'ckPeriodPs ${ddr.ckPeriodPs}',
        if (wrongMhz) got == null ? 'no ddrCkMhz' : 'ddrCkMhz $got',
      ];
      throw StateError(
        '${ddr.name} must time its parts at the CK the DDR3 clock tree '
        'realises, ${want.toStringAsFixed(4)} MHz, a period of '
        '${tree.ddrCkPeriodPs} ps rounded down. Build it with ddrCkMhz: '
        'xilinxDdr3Clocks.ddrCkMhz. It has ${has.join(' and ')}.',
      );
    }
  }

  /// Rate in Hz of the clock a peripheral registered under [clockDomainName]
  /// actually runs on, from [realHzOf] and rounded to a whole number of Hz.
  ///
  /// Returns 0 when no clock domains are configured, because the peripheral
  /// then rides the raw `clk` pin and only the board knows its rate. 0 leaves
  /// the property OUT rather than emitting a guess: a missing `clock-frequency`
  /// stops a driver at probe with a clear message, while a wrong one makes it
  /// compute a wrong divider and fail somewhere much less obvious.
  int inputClockHzFor(String? clockDomainName) {
    final domain = domainFor(clockDomainName);
    return domain == null ? 0 : realHzOf(domain.name).round();
  }

  // The device tree clock of each DDR3 controller, and a fixed clock for
  // each DDR3 tree net that drives a `ddr_clk` and that no domain has. A DDR3
  // with no `ddr_clk` runs on its domain. A `ddr_clk` from an unknown source
  // gives no clock. Throws when the DDR3 clockHz is not the real rate.
  ({Map<HarborDdr3, String> names, List<HarborDeviceTreeClock> nets})
  _ddr3Clocks() {
    final names = <HarborDdr3, String>{};
    final nets = <Logic, HarborDeviceTreeClock>{};
    for (final e in _peripherals) {
      final ddr = e.module;
      if (ddr is! HarborDdr3) continue;
      final port = ddr.tryInput('ddr_clk');
      final source = port == null
          ? domainFor(e.clockDomainName)
          : _ddrClkSource(port);
      final int hz;
      final String name;
      if (source is HarborClockDomain) {
        name = source.name;
        hz = realHzOf(name).round();
      } else if (source is Logic) {
        final c = nets.putIfAbsent(
          source,
          () => HarborDeviceTreeClock.fixed(
            nets.isEmpty ? 'ddr_clk' : 'ddr_clk${nets.length}',
            hz: ddr3ControllerClockHz[source]!.round(),
          ),
        );
        name = c.name;
        hz = c.hz!;
      } else {
        continue;
      }
      if (ddr.clockHz != hz) {
        throw ArgumentError.value(
          ddr.clockHz,
          'HarborDdr3.clockHz',
          '${ddr.name} has clockHz ${ddr.clockHz} Hz, but its controller '
              'clock "$name" runs at $hz Hz. Pass the real rate',
        );
      }
      names[ddr] = name;
    }
    return (names: names, nets: nets.values.toList());
  }

  // The domain, or the DDR3 tree net with no domain, that drives [port]
  // through wires and clock buffers. Null when the source is not known.
  Object? _ddrClkSource(Logic port) => _clockSourceOf(port, ddrNets: true);

  // The domain whose clock or buffer input drives [port] through wires and
  // clock buffers. With [ddrNets], a DDR3 tree net with no domain stops the
  // walk and is the result. Without it, the walk also goes through the
  // buffers of [_docClockStep] and gives the PLL instance and output of a
  // PLL net with no domain, such as `ddr3clk_pll.CLKOUT0`, with its rate when
  // the PLL parameters give it. Null when the source is not known.
  Object? _clockSourceOf(Logic port, {bool ddrNets = false}) {
    Logic? x = port.srcConnection;
    final seen = <Logic>{};
    while (x != null && seen.add(x)) {
      for (final d in _clockDomains.values) {
        if (identical(x, d.clk) || identical(x, d.bufferInput)) return d;
      }
      if (ddrNets && ddr3ControllerClockHz[x] != null) return x;
      final b = _bufferOf(x);
      if (b != null) {
        x = b.clockBufferInput;
        continue;
      }
      final m = x.parentModule;
      if (!ddrNets && m != null && !identical(m, this) && x.isOutput) {
        final step = _docClockStep(m);
        if (step?.kind == 'pll') {
          return (net: '${m.name}.${x.name}', hz: _pllOutputHz(m, x.name));
        }
        if (step?.kind == 'buffer') {
          x = step!.input;
          continue;
        }
      }
      x = x.srcConnection;
    }
    return null;
  }

  // The rate in Hz of the output [port] of the Xilinx PLL or MMCM [m] from
  // its parameters, or null when they do not give it.
  static int? _pllOutputHz(Module m, String port) {
    if (m is! XilinxPlle2Adv && m is! XilinxMmcme2Adv) return null;
    final p = (m as BridgeModule).instantiationParameters;
    double? get(String k) => double.tryParse(p[k] ?? p['${k}_F'] ?? '');
    final period = get('CLKIN1_PERIOD');
    final mult = get('CLKFBOUT_MULT');
    final div = get('DIVCLK_DIVIDE');
    final out = get('${port}_DIVIDE');
    if (period == null || mult == null || div == null || out == null) {
      return null;
    }
    return (1e9 / period * mult / div / out).round();
  }

  // The clock domains other than [bus] that the input ports of [m] take,
  // in port order. The bus clock, the bus reset and the fabric clock inputs
  // are not walked, since they give the bus domain. A PLL net with no
  // domain puts its rate in [rates] when it is known.
  List<String> _otherDomainsOf(
    BridgeModule m,
    String bus,
    Map<String, int> rates,
  ) {
    const skip = {
      'clk',
      'reset',
      BusSlavePort.fabricClkPort,
      BusSlavePort.fabricResetPort,
    };
    final found = <String>[];
    for (final p in m.inputs.entries) {
      if (p.value.width != 1 || skip.contains(p.key)) continue;
      final name = switch (_clockSourceOf(p.value)) {
        final HarborClockDomain d => d.name,
        (:final String net, :final int? hz) => () {
          if (hz != null) rates[net] = hz;
          return net;
        }(),
        _ => null,
      };
      if (name != null && name != bus && !found.contains(name)) {
        found.add(name);
      }
    }
    return found;
  }

  // The device tree clock provider of each domain. A dynamic domain is a
  // fixed clock at its nominal rate.
  List<HarborDeviceTreeClock> _deviceTreeClocks() => [
    for (final d in _clockDomains.values)
      if (d.config.relation case final r?)
        HarborDeviceTreeClock.factor(
          d.name,
          parent: r.relatedTo,
          mult: r.mul,
          div: r.div,
        )
      else if (_phaseAlignedRoots[d.name] ?? _netSourceOf(d.name)
          case final source?)
        HarborDeviceTreeClock.factor(d.name, parent: source)
      else
        HarborDeviceTreeClock.fixed(d.name, hz: realHzOf(d.name).round()),
  ];

  int? _hartResetVector(HarborCpu cpu, int? sequencer) {
    final own = cpu.resetVector;
    if (own != null && sequencer != null && own != sequencer) {
      throw StateError(
        'hart ${cpu.hartId} has the reset vector 0x${own.toRadixString(16)} '
        'but the boot sequencer has 0x${sequencer.toRadixString(16)}',
      );
    }
    return own ?? sequencer;
  }

  // The harts with their clock domain, clock rate and timebase from the SoC
  // clocks. The clock rate is the real rate of the hart domain. The timebase
  // is the real rate of the CLINT domain. A caller value that is not the real
  // rate throws.
  List<HarborCpu> _resolvedCpus() {
    final fabric = _fabricDomain;
    if (fabric == null) {
      for (final cpu in cpus) {
        if (cpu.clockDomain != null) {
          throw ArgumentError.value(
            cpu.clockDomain,
            'HarborCpu.clockDomain',
            'hart ${cpu.hartId} names a clock domain, but the SoC has no '
                'clock domains',
          );
        }
      }
      return cpus;
    }
    final clint = _peripherals
        .where((e) => e.module is HarborClint)
        .firstOrNull;
    final timebase = clint == null
        ? null
        : inputClockHzFor(clint.clockDomainName);
    return [for (final cpu in cpus) _resolvedCpu(cpu, fabric.name, timebase)];
  }

  HarborCpu _resolvedCpu(HarborCpu cpu, String fabric, int? timebase) {
    final domain = cpu.clockDomain ?? fabric;
    if (!_clockDomains.containsKey(domain)) {
      throw ArgumentError.value(
        domain,
        'HarborCpu.clockDomain',
        'hart ${cpu.hartId} names a clock domain that does not exist '
            '(domains: ${_clockDomains.keys.join(', ')})',
      );
    }
    final hz = realHzOf(domain).round();
    if (cpu.clockFrequency != null && cpu.clockFrequency != hz) {
      throw ArgumentError.value(
        cpu.clockFrequency,
        'HarborCpu.clockFrequency',
        'hart ${cpu.hartId} has clockFrequency ${cpu.clockFrequency} Hz, but '
            'its domain "$domain" runs at $hz Hz. Leave clockFrequency null '
            'to use the domain rate',
      );
    }
    if (timebase != null &&
        cpu.timebaseFrequency != null &&
        cpu.timebaseFrequency != timebase) {
      throw ArgumentError.value(
        cpu.timebaseFrequency,
        'HarborCpu.timebaseFrequency',
        'hart ${cpu.hartId} has timebaseFrequency ${cpu.timebaseFrequency} '
            'Hz, but the CLINT domain runs at $timebase Hz. Leave '
            'timebaseFrequency null to use the CLINT rate',
      );
    }
    return cpu.copyWith(
      clockDomain: domain,
      clockFrequency: hz,
      timebaseFrequency: timebase,
    );
  }

  // The name of a master in the manual and in [HarborCpu.master]: its module
  // name, or the module name and its bus interface name when two master
  // ports have that module name.
  String _masterKey(_MasterEntry e) =>
      _masters.where((m) => m.module.name == e.module.name).length > 1
      ? '${e.module.name}.${e.busInterfaceName}'
      : e.module.name;

  // The master port that runs [cpu], or null when it names no master.
  // Throws when the name matches no master port or more than one.
  _MasterEntry? _masterOfCpu(HarborCpu cpu) {
    final key = cpu.master;
    if (key == null) return null;
    final found = [
      for (final e in _masters)
        if (_masterKey(e) == key || e.module.name == key) e,
    ];
    if (found.length == 1) return found.single;
    throw ArgumentError.value(
      key,
      'HarborCpu.master',
      found.isEmpty
          ? 'hart ${cpu.hartId} names no master of $name (masters: '
                '${_masters.map(_masterKey).join(', ')})'
          : 'hart ${cpu.hartId} names ${found.length} master ports. Name '
                'one of ${found.map(_masterKey).join(', ')}, and give two '
                'master modules with one name different names',
    );
  }

  /// Maps a second slave interface of an already-added peripheral into
  /// the fabric at [range]. Unlike [addPeripheral] it does NOT register the
  /// module again (its dtNode / clock / interrupts are already wired) - it only
  /// adds a decoder slot bound to [busInterfaceName]. For peripherals that
  /// expose more than one bus face, e.g. the ddr3 controller's runtime-training
  /// register window carved from the top of its own region.
  void addPeripheralSlave(
    BridgeModule module,
    String busInterfaceName,
    BusAddressRange range,
  ) {
    _secondarySlaves.add(
      _SecondarySlave(
        module: module,
        busInterfaceName: busInterfaceName,
        addressRange: range,
      ),
    );
  }

  /// Adds a bus master (e.g., CPU core) to the SoC.
  ///
  /// [busInterfaceName] is the name of the master's provider interface
  /// (default `'dataBus'`). It must be native to [fabricKind].
  ///
  /// When [pipeline] is set, a [WishboneRegisterStage] is interposed on this
  /// master's leg to the fabric, so a physically distant master (for example
  /// a DMA engine at an I/O pad) drives a registered bus instead of a
  /// die-crossing combinational one. That costs two extra bus-latency cycles
  /// on this master alone. It needs a Wishbone fabric.
  ///
  /// [channel] names the fabric channel this master joins. The masters of a
  /// channel reach the slaves [buildFabric] gives that channel in
  /// `channelSlaves`. The default `'primary'` keeps the classic SoC.
  ///
  /// [memory] marks a memory port (see [HarborFabricMaster.memory]). Null
  /// picks true for an `Axi4Interface` and false for every other port, so a
  /// master built on [HarborMemoryMasterPort] passes true. [outstanding] is
  /// the most requests in flight (see [HarborFabricMaster.outstanding]).
  /// [readChannel] picks the read channel at a slave with more than one (see
  /// [HarborFabricMaster.readChannel]). [exclusiveIds] turns on AXI4
  /// exclusive access for this master (see [HarborFabricMaster.exclusiveIds]
  /// and [memoryBusShape]).
  ///
  /// [realtime] makes this a real-time master (see
  /// [HarborFabricMaster.realtime]): it wins arbitration, and the bursts of
  /// the other masters are capped while it waits (see
  /// [buildFabric]'s `realtimeBurstCap`).
  ///
  /// [writeStallFree] declares that this master never stalls write data
  /// inside a burst (see [HarborFabricMaster.writeStallFree]).
  ///
  /// [targetRanges] lists the address ranges this master is meant to reach.
  /// [buildFabric] throws when a range is not fully covered by the slaves of
  /// the master's channel. Null skips the check.
  ///
  /// [burstRanges] lists the address ranges where this master issues
  /// multi-beat bursts, for example the ranges a cache with a line over one
  /// bus word refills from, or a DMA engine moves data to. A master with no
  /// [burstRanges] issues single beats only. [buildFabric] throws when a
  /// burst range holds a slave that cannot take bursts (see
  /// [HarborFabric.slaveTakesBursts]).
  ///
  /// [reachTargetsOnly] limits the [channel] to the slaves that overlap the
  /// [targetRanges] of its masters. [buildFabric] adds that channel to
  /// `channelSlaves` itself, so an access outside the ranges gets a bus error.
  /// Every master of the channel must set it and pass [targetRanges]. A
  /// `channelSlaves` entry of the caller for the channel takes its place.
  ///
  /// A module can be a peripheral and a master, or have more than one
  /// master port. Its master then takes the name
  /// `<module>_<busInterfaceName>` on the fabric.
  ///
  /// [resetSource] picks the reset of the master. With
  /// [HarborMasterResetSource.hard], the master, its reset copies, its fabric
  /// clock inputs and its register stages reset only on the reset pin and
  /// the power-on reset ([hardResetOf] of their domains). A guard between the
  /// port and the fabric answers the accesses in flight with an error when
  /// the fabric resets. A SoC with no soft reset and no reset request has one
  /// reset, so it builds no guard. An ownClock master cannot use it, and a
  /// hard master that is also added as a peripheral throws. On an AXI4 fabric
  /// it needs an AXI4 or AXI4-Lite port, and on a TileLink fabric a TL-UL or
  /// TL-UH port.
  ///
  /// Clock and reset are auto-wired.
  T addMaster<T extends BridgeModule>(
    T master, {
    String busInterfaceName = 'dataBus',
    String? clockDomainName,
    bool pipeline = false,
    String channel = 'primary',
    bool? memory,
    int? outstanding,
    int? readChannel,
    int? exclusiveIds,
    bool realtime = false,
    bool writeStallFree = false,
    List<BusAddressRange>? targetRanges,
    List<BusAddressRange>? burstRanges,
    bool reachTargetsOnly = false,
    HarborMasterResetSource resetSource = HarborMasterResetSource.system,
  }) {
    if (reachTargetsOnly && (targetRanges == null || targetRanges.isEmpty)) {
      throw ArgumentError.value(
        targetRanges,
        'targetRanges',
        'reachTargetsOnly needs target ranges',
      );
    }
    if (resetSource == HarborMasterResetSource.hard && _hasOwnClock(master)) {
      throw ArgumentError(
        '${master.name} has its own clock and reset, so it cannot take '
        'the hard reset',
      );
    }
    _requireDomain(master, clockDomainName);
    clockDomainName = _bindDomain(master, clockDomainName);
    final hardReset =
        resetSource == HarborMasterResetSource.hard &&
        (softReset || _resetRequested);
    if (hardReset && fabricKind == HarborFabricKind.axi4) {
      final port = master.interface(busInterfaceName).interface;
      if (port is! Axi4Interface && port is! Axi4LiteInterface) {
        throw ArgumentError(
          '${master.name}: the hard reset needs an AXI4 or AXI4-Lite port',
        );
      }
    }
    if (hardReset && fabricKind == HarborFabricKind.tilelink) {
      final port = master.interface(busInterfaceName).interface;
      if (port is TileLinkInterface &&
          (port.bValid != null || port.cValid != null || port.eValid != null)) {
        throw ArgumentError(
          '${master.name}: the hard reset needs a TL-UL or TL-UH port, '
          'without B, C or E channels',
        );
      }
    }
    _wireOnce(master, clockDomainName, hardReset: hardReset);
    _wireFabricClock(master);
    _masters.add(
      _MasterEntry(
        module: master,
        busInterfaceName: busInterfaceName,
        clockDomainName: clockDomainName,
        pipeline: pipeline,
        channel: channel,
        memory: memory,
        outstanding: outstanding,
        readChannel: readChannel,
        exclusiveIds: exclusiveIds,
        realtime: realtime,
        writeStallFree: writeStallFree,
        targetRanges: targetRanges,
        burstRanges: burstRanges,
        reachTargetsOnly: reachTargetsOnly,
        hardReset: hardReset,
      ),
    );
    return master;
  }

  /// Pulls a peripheral's port up to the SoC level as an external pin.
  ///
  /// Useful for UART TX/RX, GPIO, SPI, etc.
  PortReference exposePin(
    BridgeModule peripheral,
    String portName, {
    String? externalName,
  }) {
    final topName = externalName ?? '${peripheral.name}_$portName';
    // Remembered so a sim model can be told the TOP-LEVEL name of a pin it
    // has to read; the peripheral itself only knows its own port names.
    (_exposedPins[peripheral] ??= {})[portName] = topName;
    return pullUpPort(peripheral.port(portName), newPortName: topName);
  }

  /// Pulls a peripheral output up to a status port of the SoC, such as an
  /// error count. The name is `<peripheral>_<portName>` when [externalName]
  /// is null.
  ///
  /// A status port is an output of the SoC module, so a simulation or a scan
  /// chain can read it. It does not need a pin. On an FPGA, synthesis removes
  /// the net unless the port has a pin or an ILA keeps it. The pad ring
  /// gives it no pad.
  PortReference exposeStatus(
    BridgeModule peripheral,
    String portName, {
    String? externalName,
  }) {
    if (!peripheral.outputs.containsKey(portName)) {
      throw ArgumentError.value(
        portName,
        'portName',
        'is not an output of ${peripheral.name}, so it cannot be a status port',
      );
    }
    final topName = externalName ?? '${peripheral.name}_$portName';
    _statusPorts.add(topName);
    return pullUpPort(peripheral.port(portName), newPortName: topName);
  }

  /// Adds a status output [name] of [width] bits. Drive it with `<=`.
  /// See [exposeStatus].
  Logic addStatusOutput(String name, {int width = 1}) {
    _statusPorts.add(name);
    return addOutput(name, width: width);
  }

  final Set<String> _statusPorts = {};

  /// The names of the status ports, in the order they were added.
  @override
  Set<String> get statusPorts => Set.unmodifiable(_statusPorts);

  /// Binds the pins of [driver] to the LED pins of [board].
  ///
  /// Channel `k` of [driver] drives `board.ledChannels[k]`. A catalog pin
  /// such as `led[3]` joins one top-level vector port `led`, bit 3, so that
  /// the pin constraints match. A pin without an index, such as `led0_r`,
  /// is a 1-bit port of the same name. The pin indices of one vector must be
  /// 0 to N-1 with no gap.
  void bindBoardLeds(HarborLedDriver driver, HarborBoard board) {
    if (board.ledChannels.length > driver.channelCount) {
      throw ArgumentError(
        '${board.name} has ${board.ledChannels.length} LED channels but the '
        'driver has ${driver.channelCount}',
      );
    }
    final vectors = <String, Map<int, Logic>>{};
    for (var k = 0; k < board.ledChannels.length; k++) {
      final pins = board.ledChannels[k].pins;
      final outs = driver.channelOut(k);
      if (pins.length != outs.length) {
        throw ArgumentError(
          'LED channel $k has ${outs.length} outputs for ${pins.length} pins',
        );
      }
      for (var i = 0; i < pins.length; i++) {
        final m = RegExp(r'^(\w+)\[(\d+)\]$').firstMatch(pins[i]);
        if (m == null) {
          addOutput(pins[i]) <= outs[i];
        } else {
          (vectors[m.group(1)!] ??= {})[int.parse(m.group(2)!)] = outs[i];
        }
      }
    }
    for (final MapEntry(key: name, value: bits) in vectors.entries) {
      for (var i = 0; i < bits.length; i++) {
        if (!bits.containsKey(i)) {
          throw ArgumentError('LED pin $name[$i] is missing');
        }
      }
      addOutput(name, width: bits.length) <=
          [for (var i = 0; i < bits.length; i++) bits[i]!].rconcat();
    }
  }

  /// Peripheral -> (its port name -> top-level port name), for every pin
  /// pulled up with [exposePin].
  final Map<BridgeModule, Map<String, String>> _exposedPins = {};

  /// The clock nets and rates of every [HarborClockRateProvider] module in
  /// the hierarchy of the SoC, a bus peripheral or not. Each module gets its
  /// instance path from the SoC, with `.` between the names. Call it after
  /// the build.
  Map<String, double> _peripheralClockMhz() {
    final rates = <String, double>{};
    void walk(Module m, String path) {
      if (m is HarborClockRateProvider) {
        rates.addAll((m as HarborClockRateProvider).clockRates(path));
      }
      for (final child in m.subModules) {
        walk(child, '$path.${child.uniqueInstanceName}');
      }
    }

    for (final child in subModules) {
      walk(child, child.uniqueInstanceName);
    }
    return rates;
  }

  /// Throws when a clock domain runs on a net that is not in [constrained].
  /// A domain on the board clock has the pad constraint.
  void _checkClockDomainConstraints(Set<String> constrained) {
    harborCheckClockNets({
      for (final MapEntry(key: domain, value: d) in _clockDomains.entries)
        if (!identical(d.clk, _boardClk))
          domain: _domainClockNet[domain] ?? d.clk.name,
    }, constrained);
  }

  /// Lines of every [HarborPinConstraintProvider] peripheral and of every
  /// [HarborCellPlacementProvider] module, each line once.
  List<String> _devicePinConstraints(HarborFpgaTarget t) {
    final lines = <String>{};
    for (final e in _peripherals) {
      final m = e.module;
      if (m is! HarborPinConstraintProvider) continue;
      final pins = _exposedPins[m] ?? const {};
      lines.addAll(
        (m as HarborPinConstraintProvider).pinConstraints(
          t,
          (p) => pins[p],
          m.name,
        ),
      );
    }
    void walk(Module m, String path) {
      if (m is HarborCellPlacementProvider) {
        lines.addAll(
          (m as HarborCellPlacementProvider).cellPlacements(t, path),
        );
      }
      for (final child in m.subModules) {
        walk(child, '$path.${child.uniqueInstanceName}');
      }
    }

    for (final child in subModules) {
      walk(child, child.uniqueInstanceName);
    }
    return lines.toList();
  }

  /// Top-level names of [peripheral]'s exposed pins. Empty if it has none.
  Map<String, String> exposedPinsOf(BridgeModule peripheral) =>
      Map.unmodifiable(_exposedPins[peripheral] ?? const {});

  /// The top-level clock port and frequency a peripheral actually runs on
  /// under [HarborSimTarget].
  ///
  /// Under that target every non-primary domain is its own top-level input
  /// named `<domain>_clk` (see `HarborClockGenerator`), and the primary is
  /// plain `clk`. A host-side model has to agree with this or it samples at
  /// the wrong rate: a UART sink ticked on a 100 MHz clock while sizing its
  /// bit period from a 50 MHz one decodes pure garbage.
  ({String port, int hz}) simClockOf(BridgeModule peripheral, int primaryHz) {
    final entry = _peripherals
        .where((e) => identical(e.module, peripheral))
        .firstOrNull;
    final domainName = entry?.clockDomainName;
    // A peripheral with no explicit domain is wired to [defaultClock], not the
    // primary input clock. [domainFor] gives the clock its bus runs on, which
    // is what a sim model must sample.
    if (target is! HarborSimTarget) {
      throw StateError('simClockOf is for a HarborSimTarget SoC only');
    }
    final domain = domainFor(domainName);
    if (domain == null || domain.config.isPrimary) {
      return (port: 'clk', hz: primaryHz);
    }
    // A domain with no port of its own that runs on the input clock samples
    // `clk`. A domain made from a net has no sim port to sample.
    final port = domain.simPort;
    if (port == null) {
      if (!identical(domain.clk, _boardClk)) {
        throw StateError(
          'clock domain "${domain.config.name}" has no sim clock port: it '
          'comes from a net, and a sim model cannot sample it',
        );
      }
      return (port: 'clk', hz: primaryHz);
    }
    return (port: port, hz: domain.config.frequency);
  }

  /// Checks the SoC for build-time integrity problems and returns every
  /// problem found as a human-readable string. An empty list means the SoC is
  /// consistent.
  ///
  /// [buildFabric] calls this and refuses to build when it returns anything,
  /// so these checks turn silent surprises into loud failures. The checks are:
  ///
  /// - peripheral address windows must not overlap,
  /// - a peripheral's register map must have no overlapping fields,
  /// - every register must fit within the peripheral's address block,
  /// - no interrupt number may be assigned to two peripherals.
  List<String> validate() {
    final errors = <String>[];

    // Peripheral address windows must not overlap.
    final mappings = _peripherals.indexed
        .map(
          (e) =>
              HarborAddressMapping(range: e.$2.addressRange, slaveIndex: e.$1),
        )
        .toList();
    errors.addAll(validateAddressMappings(mappings));

    // A second port may sit inside its own peripheral's window, but not in
    // the window of another peripheral or of another second port.
    for (final (i, a) in _secondarySlaves.indexed) {
      for (final b in _secondarySlaves.skip(i + 1)) {
        final x = a.addressRange;
        final y = b.addressRange;
        if (x.start < y.end && y.start < x.end) {
          errors.add(
            '${a.module.name}.${a.busInterfaceName} overlaps '
            '${b.module.name}.${b.busInterfaceName}: $x and $y',
          );
        }
      }
    }
    for (final slave in _secondarySlaves) {
      for (final e in _peripherals) {
        if (identical(e.module, slave.module)) continue;
        final a = slave.addressRange;
        final b = e.addressRange;
        if (a.start < b.end && b.start < a.end) {
          errors.add(
            '${slave.module.name}.${slave.busInterfaceName} overlaps '
            '${e.module.name}: $a and $b',
          );
        }
      }
    }

    // Register maps: the map check and the map size against the address block.
    for (final entry in _peripherals) {
      final m = entry.module;
      if (m is! HarborSvdPeripheralProvider) continue;
      final provider = m as HarborSvdPeripheralProvider;
      for (final (i, sp) in [
        provider.svdPeripheral,
        ...provider.extraSvdPeripherals,
      ].indexed) {
        final regs = sp.registers;
        if (regs == null) continue;
        for (final issue in regs.check()) {
          errors.add('${sp.name}: $issue');
        }
        if (regs.size > sp.size) {
          errors.add(
            '${sp.name}: register map size 0x${regs.size.toRadixString(16)} '
            'exceeds address block size 0x${sp.size.toRadixString(16)}',
          );
        } else {
          final slot = i == 0
              ? entry.addressRange.size
              : _secondarySlaves
                    .where(
                      (s) =>
                          identical(s.module, m) &&
                          s.addressRange.start == sp.baseAddress,
                    )
                    .map((s) => s.addressRange.size)
                    .firstOrNull;
          if (slot != null && regs.span > slot) {
            errors.add(
              '${sp.name}: register map span 0x${regs.span.toRadixString(16)} '
              'exceeds address slot size 0x${slot.toRadixString(16)}',
            );
          }
        }
      }
    }

    // No interrupt number may be assigned twice.
    final seen = <int, String>{};
    interruptLineAssignments().forEach((module, irqs) {
      for (final irq in irqs) {
        final existing = seen[irq];
        if (existing != null) {
          errors.add(
            'interrupt $irq assigned to both $existing and ${module.name}',
          );
        } else {
          seen[irq] = module.name;
        }
      }
    });

    return errors;
  }

  /// Builds the bus fabric that connects the masters to the peripherals.
  ///
  /// It runs [validate] first and throws a [StateError] for any problem.
  /// Call it after every [addPeripheral] and [addMaster], before [build].
  ///
  /// The fabric is a [HarborFabric] of [fabricKind] on the [defaultClock].
  /// Every master and peripheral port must be native to [fabricKind]. A slave
  /// sees the offset of the access in its own region, and an access that
  /// hits no slave ends with the native decode error (see [exposeBusError]
  /// for masters with no error signal). [HarborSram], [HarborSdram] and the
  /// [HarborDdr3] data port are memory slaves with their outstanding depth.
  ///
  /// When [pipeline] is set on a Wishbone fabric, a [WishboneRegisterStage]
  /// goes in front of every master, so no path from a master through the
  /// fabric is fully combinational. That costs two cycles per transfer. The
  /// AXI4 and TileLink fabrics register their edges already, so [pipeline]
  /// has no effect on them.
  ///
  /// [channelSlaves] maps a channel name to the set of slave module names
  /// the masters of that channel can reach. A master reaches no other slave.
  /// When it is null every master reaches every slave. A channel that has
  /// masters must appear in it, and every slave must be in reach of some
  /// channel. With more than one channel and no [fabricTopology], each
  /// channel gets its own shared fabric over its reach set, and each slave
  /// that more than one channel reaches gets a converge fabric in front of
  /// it, so the channels move at the same time and meet only there. With a
  /// [fabricTopology] it is one fabric of that topology with a reach set per
  /// master.
  ///
  /// [converge] selects how a shared slave merges its channels. Only
  /// [HarborMemConverge.arbiter] is built. The other modes throw
  /// [UnimplementedError].
  ///
  /// [busTimeoutCycles] is the timeout of every slave that does not hold
  /// memory (see [HarborFabricSlave.timeout]). A slave that times out is cut
  /// off until reset. Memory (system RAM, SRAM, flash, mask ROM) gets none,
  /// because DDR3 holds its bus until calibration ends and may calibrate
  /// again. A board that lets a master such as PCIe DMA reach DDR3 early
  /// passes a long [addPeripheral] `busTimeoutCycles` for that memory, so the
  /// master gets an error response instead of waiting for ever.
  /// A fabric with a timeout on any slave adds the `bus_timeouts` output (see
  /// [exposeBusTimeouts]).
  /// [maxGrantCycles] sets the Wishbone grant hold cap (see
  /// [WishboneArbiter.maxGrantCycles]). It is [harborDefaultWishboneGrantCap]
  /// on a Wishbone fabric with two or more masters, so a master that polls
  /// back to back cannot starve the others. Pass null or 0 to turn it off.
  /// [busTimeoutCycles] is off by default.
  /// [realtimeBurstCap] is the most beats of a burst another master sends
  /// to a slave in one grant while a real-time master waits (see
  /// [HarborFabric.build]). It has no effect without a real-time master.
  /// [axi4Pipeline] sets the register stages of each AXI4 fabric (see
  /// [HarborFabricPipeline]). It defaults to the target's
  /// [HarborDeviceTarget.defaultAxi4Pipeline]. Wishbone and TileLink fabrics
  /// ignore it.
  /// [convergeSlice] puts a [HarborAxi4LinkSlice] on each AXI4 leg from a
  /// channel fabric to a converge fabric, with flops on the channels it
  /// names: [HarborLinkSliceChannels.responses] for B and R,
  /// [HarborLinkSliceChannels.requests] for AW, AR and W, or
  /// [HarborLinkSliceChannels.all]. Each of those channels takes one more
  /// cycle on that path (see [convergeLinkSlices] and [convergePathCycles]).
  /// Null puts in no slice. On AXI4 it throws when the SoC has no such leg.
  /// Other fabric kinds ignore it.
  /// [registerResponses] names the AXI4 fabrics that get the response
  /// stages of the fast level at the balanced level (see
  /// [HarborAxi4Fabric.registerResponses]): `fabric` for the one fabric,
  /// `fabric_<channel>` for a channel fabric and `converge_<slave>` for a
  /// converge fabric. B and R take 2 more cycles through each of them. It
  /// throws for a name that is not a fabric of the build, and on Wishbone
  /// and TileLink.
  void buildFabric({
    bool pipeline = false,
    Map<String, Set<String>>? channelSlaves,
    HarborMemConverge converge = HarborMemConverge.arbiter,
    int? busTimeoutCycles,
    int? maxGrantCycles = harborDefaultWishboneGrantCap,
    int realtimeBurstCap = HarborFabric.defaultRealtimeBurstCap,
    HarborFabricPipeline? axi4Pipeline,
    HarborLinkSliceChannels? convergeSlice,
    Set<String> registerResponses = const {},
  }) {
    _fabricBuilt = true;
    final axi4Level =
        axi4Pipeline ??
        target?.defaultAxi4Pipeline ??
        HarborFabricPipeline.balanced;
    _axi4Pipeline = axi4Level;
    final linkSlice = fabricKind == HarborFabricKind.axi4
        ? convergeSlice
        : null;
    if (registerResponses.isNotEmpty && fabricKind != HarborFabricKind.axi4) {
      throw ArgumentError.value(
        registerResponses,
        'registerResponses',
        'is for AXI4 fabrics only',
      );
    }
    _fabricDomain; // throws when fabricClockDomain names no domain
    final unknown = localResetDomains.where(
      (n) => !_clockDomains.containsKey(n),
    );
    if (unknown.isNotEmpty) {
      throw StateError(
        'localResetDomains names ${unknown.join(', ')}, but $name has no '
        'clock domain with that name.',
      );
    }
    final errors = validate();
    if (errors.isNotEmpty) {
      throw StateError('Validation errors in $name:\n${errors.join("\n")}');
    }
    cpus.forEach(_masterOfCpu);
    final fabricAddressWidth = channelWidths()?.addressWidth;
    for (final imsic in peripherals.whereType<HarborImsic>()) {
      if (fabricAddressWidth != null &&
          imsic.fabricAddressWidth != fabricAddressWidth) {
        throw StateError(
          '${imsic.name} has a ${imsic.fabricAddressWidth} bit fabric '
          'address, but the fabric of $name has $fabricAddressWidth bits. '
          'Give addImsic the fabricAddressWidth $fabricAddressWidth.',
        );
      }
    }
    for (final aplic in peripherals.whereType<HarborAplic>()) {
      if (aplic.delivery == HarborAplicDelivery.msi &&
          !this.masters.contains(aplic)) {
        throw StateError(
          '${aplic.name} is in MSI delivery mode, but its MSI master is not '
          'on the fabric. Call addMsiMaster of the interrupt routing before '
          'buildFabric.',
        );
      }
    }
    if (softReset && _resetController == null) {
      throw StateError('$name has softReset but no reset controller');
    }
    if (_powerController && _resetController == null) {
      throw StateError('$name has a power controller but no reset controller');
    }
    if (_powerController &&
        domainFor(_powerControllerDomain) !=
            domainFor(_resetControllerDomain)) {
      throw StateError(
        '$name: the power controller and the reset controller must share '
        'one clock domain',
      );
    }
    if (_resetController case final c?) {
      _checkResetHold(c, _resetControllerDomain);
    }
    if (!_powerController && !_powerResetDriven) {
      _powerResetDriven = true;
      _powerResetRequest <= Const(0);
    }

    if (_peripherals.isEmpty) {
      for (final m in _masters) {
        final target = m.targetRanges?.firstOrNull;
        if (target != null) {
          throw StateError(
            '${m.module.name}_${m.busInterfaceName}: target range $target '
            'is not covered by any slave, the SoC has none',
          );
        }
      }
    }
    if (_peripherals.isEmpty || _masters.isEmpty) {
      _ddr3Clocks();
      return;
    }
    if (fabrics.isNotEmpty) {
      throw StateError('buildFabric was already called');
    }

    final slaves =
        <({BridgeModule module, String iface, BusAddressRange range})>[
          for (final e in _peripherals)
            (module: e.module, iface: 'bus', range: e.addressRange),
          for (final s in _secondarySlaves)
            (
              module: s.module,
              iface: s.busInterfaceName,
              range: s.addressRange,
            ),
        ];
    String slaveName(int i) => i < _peripherals.length
        ? slaves[i].module.name
        : '${slaves[i].module.name}_${slaves[i].iface}';

    for (final s in slaves) {
      _checkNative(s.module, s.module.interface(s.iface).interface, 'slave');
    }
    for (final m in _masters) {
      _checkNative(
        m.module,
        m.module.interface(m.busInterfaceName).interface,
        'master',
      );
    }
    _checkClockDomains();
    _ddr3Clocks();

    // The slaves each channel reaches. Null when every master reaches all.
    final channels = {for (final m in _masters) m.channel};

    // A channel of target-only masters reaches the slaves that overlap its
    // target ranges. The other channels keep the map of the caller.
    final limited = <String, Set<String>>{};
    for (final c in channels) {
      final ms = [
        for (final m in _masters)
          if (m.channel == c) m,
      ];
      if (!ms.any((m) => m.reachTargetsOnly)) continue;
      if (!ms.every((m) => m.reachTargetsOnly)) {
        throw StateError(
          'channel "$c" mixes masters with and without reachTargetsOnly',
        );
      }
      limited[c] = {
        for (final s in slaves)
          if (ms.any(
            (m) => m.targetRanges!.any(
              (t) => t.start < s.range.end && s.range.start < t.end,
            ),
          ))
            s.module.name,
      };
    }
    final reachMap = limited.isEmpty
        ? channelSlaves
        : {
            for (final c in channels)
              if (channelSlaves?[c] ??
                      limited[c] ??
                      (channelSlaves == null
                          ? {for (final s in slaves) s.module.name}
                          : null)
                  case final names?)
                c: names,
          };
    Set<String>? reachOf(String channel) {
      if (reachMap == null) return null;
      final names = reachMap[channel];
      if (names == null) {
        throw StateError(
          'channel "$channel" has masters but is absent from channelSlaves',
        );
      }
      final reach = {
        for (var i = 0; i < slaves.length; i++)
          if (names.contains(slaves[i].module.name)) slaveName(i),
      };
      if (reach.isEmpty) {
        throw StateError('channel "$channel" reaches no slave');
      }
      return reach;
    }

    final reach = {for (final c in channels) c: reachOf(c)};
    for (final m in _masters) {
      for (final target in m.targetRanges ?? const <BusAddressRange>[]) {
        final covers = [
          for (var i = 0; i < slaves.length; i++)
            if (reach[m.channel]?.contains(slaveName(i)) ?? true)
              slaves[i].range,
        ]..sort((a, b) => a.start.compareTo(b.start));
        var next = target.start;
        for (final r in covers) {
          if (r.start <= next && r.end > next) next = r.end;
        }
        if (next < target.end) {
          throw StateError(
            '${m.module.name}_${m.busInterfaceName}: target range $target is '
            'not covered by the slaves of channel "${m.channel}"',
          );
        }
      }
    }
    if (reachMap != null) {
      final orphans = [
        for (var i = 0; i < slaves.length; i++)
          if (!reach.values.any((r) => r!.contains(slaveName(i))))
            slaves[i].module.name,
      ];
      if (orphans.isNotEmpty) {
        throw StateError(
          'slaves unreachable from every channel: ${orphans.join(", ")}',
        );
      }
      final shared = [
        for (var i = 0; i < slaves.length; i++)
          if (reach.values.where((r) => r!.contains(slaveName(i))).length > 1)
            i,
      ];
      if (shared.isNotEmpty &&
          channels.length > 1 &&
          converge != HarborMemConverge.arbiter) {
        throw UnimplementedError(
          'converge ${converge.name} not yet implemented',
        );
      }
    }

    final (clk, reset) = defaultClock;
    PairInterface slaveIntf(int i) =>
        slaves[i].module.interface(slaves[i].iface).interface;
    int timeoutOf(int i) {
      final own = i < _peripherals.length
          ? _peripherals[i].busTimeoutCycles
          : null;
      return own ?? (_isMemory(slaves[i].module) ? 0 : busTimeoutCycles ?? 0);
    }

    ({bool memory, int outstanding}) shapeOf(int i) =>
        _slaveShape(slaves[i].module, slaves[i].iface, slaveIntf(i));

    for (final m in _masters) {
      for (final target in m.burstRanges ?? const <BusAddressRange>[]) {
        for (var i = 0; i < slaves.length; i++) {
          final r = slaves[i].range;
          if (!(reach[m.channel]?.contains(slaveName(i)) ?? true)) continue;
          if (r.start >= target.end || r.end <= target.start) continue;
          if (HarborFabric.slaveTakesBursts(
            fabricKind,
            memory: shapeOf(i).memory,
          )) {
            continue;
          }
          throw StateError(
            '${m.module.name}_${m.busInterfaceName}: burst range $target '
            'holds ${slaveName(i)} at $r, which cannot take bursts',
          );
        }
      }
    }
    // The map check takes the largest Wishbone burst block of any slave.
    final burstBeats = slaves
        .map(
          (s) => switch (s.module) {
            HarborSram(:final wishboneBurstBeats) ||
            HarborDdr3(:final wishboneBurstBeats) ||
            HarborSdram(:final wishboneBurstBeats) => wishboneBurstBeats,
            _ => 8,
          },
        )
        .fold(8, max);

    // The read-only ports of a slave with more than one read channel.
    List<PairInterface> readIntfs(int i) => switch (slaves[i].module) {
      final HarborDdr3 d when slaves[i].iface == 'bus' => [
        for (var k = 1; k < d.readChannels; k++)
          d.interface('bus_r$k').interface,
      ],
      _ => const [],
    };

    // The exclusive monitor IDs of a memory slave port.
    HarborAxi4Exclusive? exclusiveOf(int i) => switch (slaves[i].module) {
      HarborSram(:final exclusive) ||
      HarborDdr3(:final exclusive) ||
      HarborSdram(:final exclusive) when slaves[i].iface == 'bus' => exclusive,
      _ => null,
    };
    for (var i = 0; i < slaves.length; i++) {
      final g = exclusiveOf(i)?.granuleBytes;
      if (g != null && g != exclusiveGranuleBytes) {
        throw ArgumentError(
          '${slaveName(i)}: the exclusive monitor granule is $g bytes, but '
          'exclusiveGranuleBytes is $exclusiveGranuleBytes. Build the memory '
          'with memoryBusShape().',
        );
      }
    }

    HarborFabricSlave realSlave(int i) => HarborFabricSlave(
      name: slaveName(i),
      range: slaves[i].range,
      interface: slaveIntf(i),
      readInterfaces: readIntfs(i),
      exclusive: exclusiveOf(i),
      outstanding: shapeOf(i).outstanding,
      timeout: timeoutOf(i),
      memory: shapeOf(i).memory,
      offset: true,
      narrowOk: slaves[i].module is HarborNarrowSlaveOk,
    );

    // A master takes its module name, or the module name plus its bus
    // interface name when a slave or another master has that name.
    final taken = {for (var i = 0; i < slaves.length; i++) slaveName(i)};
    String masterName(_MasterEntry m) {
      final base = m.module.name;
      final name = taken.contains(base)
          ? '${base}_${m.busInterfaceName}'
          : base;
      if (!taken.add(name)) {
        throw ArgumentError('two fabric masters are named $name');
      }
      return name;
    }

    final slotsOf = _exclusiveSlotsOf();
    final masters = <String, List<HarborFabricMaster>>{};
    for (final m in _masters) {
      var port = m.module.interface(m.busInterfaceName);
      if (m.pipeline && fabricKind == HarborFabricKind.wishbone) {
        port = _registerStage(port, hardReset: m.hardReset);
      }
      if (pipeline && fabricKind == HarborFabricKind.wishbone) {
        port = _registerStage(port, hardReset: m.hardReset);
      }
      final name = masterName(m);
      var intf = port.interface;
      if (m.hardReset) {
        final guard = harborMasterGuard(
          fabricKind,
          intf,
          config: const HarborMasterGuardConfig(),
          outstanding: m.outstanding ?? 4,
          name: '${name}_reset_guard',
        );
        addSubModule(guard);
        final (fabricClk, fabricReset) = defaultClock;
        guard.input('clk').srcConnection! <= fabricClk;
        guard.input('reset').srcConnection! <=
            _localReset(
              _fabricDomain,
              _pinResetFor(_fabricDomain),
              '${name}_reset_guard_branch',
            );
        guard.input('fabric_reset').srcConnection! <=
            _localReset(
              _fabricDomain,
              fabricReset,
              '${name}_reset_guard_fabric_branch',
            );
        guard.input('reset_request').srcConnection! <= Const(0);
        intf = guard.down;
      }
      (masters[m.channel] ??= []).add(
        HarborFabricMaster(
          name: name,
          interface: intf,
          outstanding: m.outstanding,
          memory: m.isMemoryPort,
          reach: reach[m.channel],
          readChannel: m.readChannel,
          exclusiveIds: slotsOf[m],
          realtime: m.realtime,
          writeStallFree: m.writeStallFree,
        ),
      );
    }

    void exposeTimeouts() {
      if (_busTimeouts == null &&
          Iterable<int>.generate(slaves.length).any((i) => timeoutOf(i) > 0)) {
        exposeBusTimeouts();
      }
    }

    // Every name in registerResponses must be a fabric of this build.
    void finish() {
      final missing = registerResponses.difference({
        for (final f in fabrics) f.name,
      });
      if (missing.isNotEmpty) {
        throw ArgumentError.value(
          registerResponses,
          'registerResponses',
          'names ${missing.join(', ')}, but the fabrics are '
              '${fabrics.map((f) => f.name).join(', ')}',
        );
      }
      exposeTimeouts();
    }

    HarborFabricModule build(
      String name,
      HarborFabricTopology topology,
      List<HarborFabricMaster> ms,
      List<HarborFabricSlave> ss,
    ) {
      final f = HarborFabric.build(
        kind: fabricKind,
        topology: topology,
        clk: clk,
        reset: _localReset(_fabricDomain, reset, '${name}_reset_branch'),
        masters: ms,
        slaves: ss,
        wishboneBurstBeats: burstBeats,
        maxGrantCycles: maxGrantCycles,
        realtimeBurstCap: realtimeBurstCap,
        pipeline: axi4Level,
        registerResponses: registerResponses.contains(name),
        name: name,
      );
      fabrics.add(f);
      if (registerResponses.contains(name)) {
        _registeredResponseFabrics.add(name);
      }
      return f;
    }

    // One fabric, unless channels keep the channel shape: a shared bus per
    // channel over its reach set, and a converge fabric in front of each
    // slave that more than one channel reaches.
    if (channels.length == 1 || fabricTopology != null) {
      if (linkSlice != null) throw _noLeg();
      build(
        'fabric',
        fabricTopology ?? HarborFabricTopology.shared,
        [for (final c in channels) ...masters[c]!],
        [for (var i = 0; i < slaves.length; i++) realSlave(i)],
      );
      finish();
      return;
    }

    final order = channels.toList()
      ..sort((a, b) {
        if (a == b) return 0;
        if (a == 'primary') return -1;
        if (b == 'primary') return 1;
        return a.compareTo(b);
      });
    List<String> users(int i) => [
      for (final c in order)
        if (reach[c]?.contains(slaveName(i)) ?? true) c,
    ];
    final legs = <int, List<(String, PairInterface)>>{};
    for (final c in order) {
      final ss = <HarborFabricSlave>[];
      for (var i = 0; i < slaves.length; i++) {
        if (!(reach[c]?.contains(slaveName(i)) ?? true)) continue;
        if (users(i).length == 1) {
          ss.add(realSlave(i));
          continue;
        }
        if (readIntfs(i).isNotEmpty) {
          throw StateError(
            '${slaveName(i)}: a slave with more than one read channel cannot '
            'sit behind a converge fabric, use one fabric with a topology',
          );
        }
        // A leg to the converge fabric. It passes the full address on, and
        // on Wishbone it has ERR so a cut off reaches the master as ERR.
        // A narrow slave gets a leg of the fabric widths, and the converge
        // fabric adapts it.
        final (fabricAddrW, fabricDataW) = harborPortWidths(
          masters[c]!.first.interface,
        );
        final (slaveAddrW, slaveDataW) = harborPortWidths(slaveIntf(i));
        final leg = switch (slaveAddrW == fabricAddrW &&
                slaveDataW == fabricDataW
            ? slaveIntf(i)
            : harborWidenPort(
                slaveIntf(i),
                addressWidth: fabricAddrW,
                dataWidth: fabricDataW,
              )) {
          final WishboneInterface w => WishboneInterface(
            w.config.copyWith(useErr: true),
          ),
          final other => other.clone(),
        };
        if (linkSlice != null) {
          final down = leg.clone();
          final sliceName = 'converge_${slaveName(i)}_${c}_slice';
          HarborAxi4LinkSlice.nameLink(leg, '${sliceName}_m');
          HarborAxi4LinkSlice.nameLink(down, '${sliceName}_s');
          HarborAxi4LinkSlice(
            clk: clk,
            reset: _localReset(_fabricDomain, reset, '${sliceName}_reset'),
            manager: leg,
            subordinate: down,
            name: sliceName,
            channels: linkSlice,
          );
          (legs[i] ??= []).add((c, down));
        } else {
          (legs[i] ??= []).add((c, leg));
        }
        ss.add(
          HarborFabricSlave(
            name: slaveName(i),
            range: slaves[i].range,
            interface: leg,
            outstanding: shapeOf(i).outstanding,
            memory: shapeOf(i).memory,
          ),
        );
      }
      build('fabric_$c', HarborFabricTopology.shared, [
        for (final m in masters[c]!)
          HarborFabricMaster(
            name: m.name,
            interface: m.interface,
            outstanding: m.outstanding,
            memory: m.memory,
            exclusiveIds: m.exclusiveIds,
            realtime: m.realtime,
            writeStallFree: m.writeStallFree,
          ),
      ], ss);
    }
    if (linkSlice != null) {
      if (legs.isEmpty) throw _noLeg();
      _convergeLinkSlices = 1;
      _convergeSliceChannels = linkSlice;
    }
    for (final MapEntry(key: i, value: ls) in legs.entries) {
      build(
        'converge_${slaveName(i)}',
        HarborFabricTopology.shared,
        [
          for (final (c, leg) in ls)
            HarborFabricMaster(
              name: c,
              interface: leg,
              outstanding: shapeOf(i).outstanding,
              memory: shapeOf(i).memory,
              realtime: masters[c]!.any((m) => m.realtime),
              writeStallFree: masters[c]!.every((m) => m.writeStallFree),
            ),
        ],
        [realSlave(i)],
      );
    }
    finish();
  }

  // The masters in the order of the one fabric that [buildFabric] builds.
  List<_MasterEntry> get _fabricOrder {
    final channels = {for (final m in _masters) m.channel};
    return [
      for (final c in channels)
        for (final m in _masters)
          if (m.channel == c) m,
    ];
  }

  // The resolved exclusive slot count of each master, in fabric order. It
  // throws when exclusive masters cannot share one fabric.
  Map<_MasterEntry, int> _exclusiveSlotsOf() {
    final order = _fabricOrder;
    if (!order.any((m) => (m.exclusiveIds ?? 0) != 0)) {
      return {for (final m in order) m: 0};
    }
    final channels = {for (final m in order) m.channel};
    if (channels.length > 1 && fabricTopology == null) {
      throw StateError(
        'exclusive access needs one fabric, so a SoC with more than one '
        'channel needs a fabricTopology',
      );
    }
    final counts = HarborExclusive.slotCounts(
      [
        for (final m in order)
          switch (m.module.interface(m.busInterfaceName).interface) {
            final Axi4Interface a => a.idWidth,
            _ => 1,
          },
      ],
      [for (final m in order) m.exclusiveIds],
      budget: exclusiveSlotBudget,
    );
    return {for (final (i, m) in order.indexed) m: counts[i]};
  }

  /// The reservation slots of each exclusive master by module name, after
  /// [HarborExclusive.auto] is resolved. Empty when no master is exclusive.
  Map<String, int> get exclusiveSlots => {
    for (final e in _exclusiveSlotsOf().entries)
      if (e.value > 0) e.key.module.name: e.value,
  };

  /// The memory bus shape to build an AXI4 memory slave with (`idWidth` and
  /// `exclusive` of [HarborSram], [HarborSdram] and [HarborDdr3]): the ID
  /// width that carries full master IDs, and the exclusive monitor, or null
  /// when no master is exclusive. Call it after every [addMaster].
  ({int idWidth, HarborAxi4Exclusive? exclusive}) memoryBusShape() {
    if (fabricKind != HarborFabricKind.axi4 || _masters.isEmpty) {
      return (idWidth: 1, exclusive: null);
    }
    final slots = _exclusiveSlotsOf();
    final ms = [
      for (final (i, m) in _fabricOrder.indexed)
        HarborFabricMaster(
          name: 'm$i',
          interface: m.module.interface(m.busInterfaceName).interface,
          exclusiveIds: slots[m],
        ),
    ];
    return (
      idWidth: HarborAxi4Fabric.fullIdWidthOf(ms),
      exclusive: HarborAxi4Fabric.exclusiveOf(
        ms,
        granuleBytes: exclusiveGranuleBytes,
      ),
    );
  }

  StateError _noLeg() => StateError(
    '$name: convergeSlice is set, but no slave sits behind a converge '
    'fabric, so there is no link to slice',
  );

  // A slave that holds memory, which a SoC-wide timeout leaves out.
  static bool _isMemory(BridgeModule m) =>
      m is HarborSystemMemoryProvider ||
      m is HarborSram ||
      m is HarborSdram ||
      m is HarborDdr3 ||
      m is HarborFlash ||
      m is HarborSpiFlashController ||
      m is HarborMaskRom;

  // The memory flag and outstanding depth of a slave port. Other ports are
  // register ports, except a full AXI4 port.
  static ({bool memory, int outstanding}) _slaveShape(
    BridgeModule m,
    String iface,
    PairInterface intf,
  ) => switch (m) {
    HarborSram() => (memory: true, outstanding: HarborSram.outstanding),
    HarborDdr3(:final outstanding) when iface == 'bus' => (
      memory: true,
      outstanding: outstanding,
    ),
    HarborSdram(:final outstanding) when iface == 'bus' => (
      memory: true,
      outstanding: outstanding,
    ),
    _ => (memory: intf is Axi4Interface, outstanding: 1),
  };

  /// Throws when [intf] of [module] is not a port of [fabricKind].
  void _checkNative(BridgeModule module, PairInterface intf, String role) {
    final native = switch (fabricKind) {
      HarborFabricKind.wishbone => intf is WishboneInterface,
      HarborFabricKind.axi4 =>
        intf is Axi4Interface || intf is Axi4LiteInterface,
      HarborFabricKind.tilelink => intf is TileLinkInterface,
    };
    if (native) return;
    throw StateError(
      '$role ${module.name} has a ${intf.runtimeType} port, but the fabric '
      'of $name is ${fabricKind.name}.',
    );
  }

  // Drives the fabric clock inputs of the ports of [module] once, whether it
  // is a master, a peripheral or both.
  void _wireFabricClock(BridgeModule module) {
    if (module.tryInput(BusSlavePort.fabricClkPort) == null) return;
    if (!_fabricWired.add(module)) return;
    final (clk, reset) = defaultClock;
    module.input(BusSlavePort.fabricClkPort).srcConnection! <= clk;
    module.input(BusSlavePort.fabricResetPort).srcConnection! <=
        _localReset(
          _fabricDomain,
          _hardResetModules.contains(module)
              ? _pinResetFor(_fabricDomain)
              : reset,
          '${module.name}_fabric_reset_branch',
        );
  }

  // True when [fabricClk], the fabric clock a port crosses to, is the
  // `fabric_clk` input of [module], which the SoC drives.
  bool _crossedToOwnClock(BridgeModule module, Logic? fabricClk) =>
      fabricClk != null &&
      identical(fabricClk, module.tryInput(BusSlavePort.fabricClkPort));

  /// Throws when a peripheral or a master runs on a clock other than the
  /// fabric clock and has a bus port with no crossing to it.
  void _checkClockDomains() {
    final (fabricClk, _) = defaultClock;
    // A module off the fabric clock crosses through its fabric clock input,
    // which the SoC drives. A module on the fabric clock can cross inward to
    // its own device clock with no such input.
    void needFabricClk(BridgeModule m) {
      if (m.tryInput(BusSlavePort.fabricClkPort) != null) return;
      throw StateError(
        '${m.name} has a clock crossing but no '
        '${BusSlavePort.fabricClkPort} input to drive. Build its fabric '
        'clock with BusSlavePort.fabricClockInputs.',
      );
    }

    for (final e in _peripherals) {
      final own = switch (e.module) {
        HarborOwnClockModule(ownClock: true) => true,
        _ => false,
      };
      final domain = domainFor(e.clockDomainName);
      final ownOffFabric = own && !_drivenBy(e.module.input('clk'), fabricClk);
      if (!ownOffFabric &&
          (domain == null || identical(domain.clk, fabricClk))) {
        continue;
      }
      final crossed = harborCrossedPorts(e.module);
      final ports = [
        'bus',
        for (final s in _secondarySlaves)
          if (identical(s.module, e.module)) s.busInterfaceName,
      ];
      final domainName = ownOffFabric
          ? 'of its own clock'
          : 'clock domain "${domain!.config.name}"';
      if (!ownOffFabric && _phaseAlignedWithFabric(domain!)) {
        _refuseAsyncCrossing(
          'peripheral ${e.module.name}',
          domain,
          ports.where((n) => crossed[n] != null),
        );
        continue;
      }
      final open = ports.where(
        (n) => !_crossedToOwnClock(e.module, crossed[n]),
      );
      if (open.isNotEmpty) {
        throw StateError(
          'peripheral ${e.module.name} runs on $domainName, not on the '
          'fabric clock. Port ${open.join(', ')} has no crossing to its '
          '${BusSlavePort.fabricClkPort}. Build it with '
          'crossFabricClock so its port crosses to the fabric clock.',
        );
      }
      needFabricClk(e.module);
    }
    for (final e in _peripherals) {
      final m = e.module;
      if (m is! HarborDdr3 || !m.sameClock) continue;
      final domain = domainFor(e.clockDomainName);
      if (domain == null ||
          domain.config.source != HarborClockSource.ddr3Controller ||
          !identical(domain.clk, fabricClk) ||
          (xilinxDdr3Clocks != null &&
              !identical(domain.clk, xilinxDdr3Clocks!.controllerClk))) {
        throw StateError(
          '${m.name} is built with sameClock, so it must sit on the fabric '
          'clock domain and that domain must have source ddr3Controller. It '
          'sits on ${domain == null ? 'no clock domain' : '"${domain.config.name}"'}.',
        );
      }
    }
    for (final e in _masters) {
      final domain = domainFor(e.clockDomainName);
      if (domain == null || identical(domain.clk, fabricClk)) continue;
      if (_phaseAlignedWithFabric(domain)) {
        _refuseAsyncCrossing('master ${e.module.name}', domain, [
          if (harborCrossedPorts(e.module)[e.busInterfaceName] != null)
            e.busInterfaceName,
        ]);
        continue;
      }
      if (!_crossedToOwnClock(
        e.module,
        harborCrossedPorts(e.module)[e.busInterfaceName],
      )) {
        throw StateError(
          'master ${e.module.name} port ${e.busInterfaceName} runs on clock '
          'domain "${domain.config.name}", not on the fabric clock. Build the '
          'port with a fabricClock built on the ${BusSlavePort.fabricClkPort} '
          'input so it crosses to the fabric clock.',
        );
      }
      needFabricClk(e.module);
    }
  }

  // True when [signal] is driven from [source] through plain connections.
  static bool _drivenBy(Logic signal, Logic source) {
    final seen = <Logic>{};
    final pending = [signal];
    while (pending.isNotEmpty) {
      final s = pending.removeLast();
      if (identical(s, source)) return true;
      if (seen.add(s)) pending.addAll(s.srcConnections);
    }
    return false;
  }

  void _refuseAsyncCrossing(
    String what,
    HarborClockDomain domain,
    Iterable<String> crossed,
  ) {
    if (crossed.isEmpty) return;
    throw StateError(
      '$what runs on clock domain "${domain.config.name}", which is phase '
      'aligned with the fabric clock, but port ${crossed.join(', ')} has an '
      'asynchronous crossing. Its synchronizer fails on phase-locked clocks. '
      'Build the port with no crossing.',
    );
  }

  // Puts a register stage in front of a master port and returns the stage's
  // fabric side.
  int _registerStages = 0;

  InterfaceReference _registerStage(
    InterfaceReference port, {
    bool hardReset = false,
  }) {
    final cfg = (port.interface as WishboneInterface).config;
    final reg = WishboneRegisterStage(config: cfg);
    addSubModule(reg);
    _fabricErrorFlags.add(reg.output('bus_error'));
    final (clk, reset) = defaultClock;
    reg.input('clk').srcConnection! <= clk;
    reg.input('reset').srcConnection! <=
        _localReset(
          _fabricDomain,
          hardReset ? _pinResetFor(_fabricDomain) : reset,
          '${reg.name}_${_registerStages++}_reset_branch',
        );
    connectInterfaces(port, reg.interface('up'));
    return reg.interface('down');
  }

  /// Assigns an interrupt source number to every peripheral that sources an
  /// interrupt, in the order peripherals were added.
  ///
  /// This is the single interrupt-number allocator for the SoC: the device
  /// tree, ACPI, SVD, and graph generators all read this assignment rather
  /// than each peripheral hardcoding its own number. A peripheral is treated
  /// as an interrupt source when it has an `interrupt` output port and is not
  /// itself an interrupt controller.
  ///
  /// The returned map is keyed by the peripheral module.
  Map<BridgeModule, int> interruptAssignments() => {
    for (final e in interruptLineAssignments().entries) e.key: e.value.first,
  };

  /// Gives the interrupt lines of [module] to the interrupt controller. [lines]
  /// is a bus with one bit for each line, on the fabric clock. The module
  /// takes the place of an `interrupt` output, with consecutive source
  /// numbers. Call it once for each module, before [buildFabric].
  void addInterruptLines(BridgeModule module, Logic lines) {
    if (_interruptLines.containsKey(module)) {
      throw StateError('${module.name} has interrupt lines already');
    }
    _interruptLines[module] = lines;
  }

  final Map<BridgeModule, Logic> _interruptLines = {};

  // How the interrupt of [module] reaches [controller]: whether it crosses
  // to the controller clock, the controller domain and the source clock and
  // reset. A module with its own clock always crosses.
  ({
    bool crosses,
    HarborClockDomain? dest,
    Logic? sourceClk,
    Logic? sourceReset,
  })
  _interruptPath(BridgeModule module, BridgeModule controller) {
    final lines = _interruptLines[module];
    final dest = domainFor(_boundDomain[controller]);
    if (lines == null && _hasOwnClock(module)) {
      return (
        crosses: true,
        dest: dest,
        sourceClk: module.input('clk').srcConnection,
        sourceReset: module.input('reset').srcConnection,
      );
    }
    final source = lines == null
        ? domainFor(_boundDomain[module])
        : _fabricDomain;
    if (dest == null || identical(source?.clk, dest.clk)) {
      return (crosses: false, dest: dest, sourceClk: null, sourceReset: null);
    }
    return (
      crosses: true,
      dest: dest,
      sourceClk: source?.clk ?? _boardClk,
      sourceReset: source?.reset ?? _systemReset,
    );
  }

  /// The signal of line [line] of [module] for the interrupt controller. It is
  /// the `interrupt` output, or the bus of [addInterruptLines].
  ///
  /// With [controller], a line on another clock than the controller goes
  /// through two flops on the controller clock. This adds 2 controller
  /// cycles. The `interrupt` output of a module with its own clock always
  /// goes through the two flops. A crossing line with an edge trigger must
  /// hold each level for 2 controller clock periods or more.
  ///
  /// A crossing line that no flop drives first goes through one flop on its
  /// source clock, so the synchronizer samples no logic. This adds 1 source
  /// cycle.
  Logic interruptSignal(
    BridgeModule module,
    int line, {
    BridgeModule? controller,
  }) {
    final lines = _interruptLines[module];
    var irq = lines == null ? module.output('interrupt') : lines[line];
    if (controller == null) return irq;
    final path = _interruptPath(module, controller);
    if (!path.crosses) return irq;
    final dest = path.dest;
    final sourceClk = path.sourceClk;
    final sourceReset = path.sourceReset;
    final name = lines == null ? module.name : '${module.name}_line$line';
    if (!harborFromFlop(irq)) {
      if (sourceClk == null || sourceReset == null) {
        throw StateError(
          'the interrupt of ${module.name} crosses to another clock and no '
          'flop drives it. Connect clk and reset of the module before the '
          'interrupt controller is wired, or drive the interrupt from a flop',
        );
      }
      final q = Logic(name: '${name}_irq_src');
      Sequential(sourceClk, reset: sourceReset, [q < irq]);
      irq = q;
    }
    final sync = Logic(name: '${name}_irq_sync', width: 2);
    Sequential(dest?.clk ?? _boardClk, reset: dest?.reset ?? _systemReset, [
      sync < [sync[0], irq].concat(),
    ]);
    final out = Logic(name: '${name}_irq_sync_q');
    out <= sync[1];
    return out;
  }

  /// Like [interruptAssignments], with every source number of a module. A
  /// module with an `interrupt` output has one number. A module of
  /// [addInterruptLines] has one for each line, in line order.
  Map<BridgeModule, List<int>> interruptLineAssignments() {
    final result = <BridgeModule, List<int>>{};
    var next = interruptBase;
    for (final entry in _peripherals) {
      final m = entry.module;
      if (m is HarborDeviceTreeNodeProvider &&
          (m as HarborDeviceTreeNodeProvider).dtNode.interruptController) {
        continue;
      }
      final lines = _interruptLines[m];
      if (lines != null) {
        result[m] = [for (var i = 0; i < lines.width; i++) next++];
      } else if (_hasInterruptOutput(m)) {
        result[m] = [next++];
      }
    }
    return result;
  }

  bool _hasInterruptOutput(BridgeModule m) {
    try {
      m.output('interrupt');
      return true;
    } on Exception {
      return false;
    }
  }

  /// Generates the ACPI data tables: the MADT of the SoC when it has CPUs,
  /// and the tables of the peripherals, such as the MCFG of a PCIe host
  /// bridge. The key is the table signature. Two tables with one signature
  /// are an error.
  Map<String, HarborAcpiTable> generateAcpiTables() {
    final tables = <String, (HarborAcpiTable, String)>{};
    void add(HarborAcpiTable t, String owner) {
      if (tables[t.signature] case (_, final other)) {
        throw StateError(
          'both $other and $owner make the ACPI table ${t.signature}',
        );
      }
      tables[t.signature] = (t, owner);
    }

    if (_madt() case final t?) add(t, name);
    for (final e in _peripherals) {
      if (e.module case final HarborAcpiTableProvider p) {
        for (final t in p.acpiDataTables(
          oemId: acpiOemId,
          oemTableId: acpiOemTableId,
        )) {
          add(t, e.module.name);
        }
      }
    }
    return {for (final e in tables.entries) e.key: e.value.$1};
  }

  // The MADT from the CPUs and the interrupt routing. Each CPU with an
  // S-level external interrupt has a RINTC with its hart ID as processor UID,
  // the same value as the DSDT `_UID`. An M-only hart gets no RINTC, because
  // the ACPI OS cannot run on it. The controllers have the GSI base of the
  // DSDT. With no RINTC there is no MADT.
  HarborAcpiTable? _madt() {
    final routing = HarborInterruptRouting.forSoC(this);
    final plic = routing?.plic;
    final aplic = routing?.aplic;
    final imsics = peripherals.whereType<HarborImsic>().toList();
    if (imsics.length > 1) {
      throw StateError('$name has ${imsics.length} IMSICs, the MADT takes one');
    }
    final imsic = imsics.firstOrNull;
    final aplicWired = aplic != null && routing?.imsic == null;

    // The External Interrupt Controller ID of the S-level external interrupt
    // of a hart, or null when the hart has none.
    int? externalId(int hart) {
      if (plic != null) {
        if (interruptContexts.isEmpty) {
          return hart < plic.contexts ? hart : null;
        }
        final i = interruptContexts.indexWhere(
          (c) => c.hartId == hart && c.cause == 9,
        );
        return i < 0 ? null : i;
      }
      if (aplicWired) {
        return aplic.hasSupervisor && hart < aplic.harts ? hart : null;
      }
      if (imsic != null) return hart < imsic.harts ? 0 : null;
      return null;
    }

    final harts = <HarborAcpiRintc>[];
    final seen = <int>{};
    for (final c in _resolvedCpus()) {
      final id = externalId(c.hartId);
      if (id == null) continue;
      if (!seen.add(c.hartId)) {
        throw StateError('$name has hart ID ${c.hartId} more than once');
      }
      harts.add(
        HarborAcpiRintc(
          hartId: c.hartId,
          externalInterruptControllerId: id,
          imsicBase: imsic == null || c.hartId >= imsic.harts
              ? 0
              : imsic.supervisorFile(c.hartId),
          imsicSize: imsic == null ? 0 : 1 << imsic.sStrideBits,
        ),
      );
    }
    if (harts.isEmpty) return null;
    // The OS owns the S domain of the APLIC, so the entry describes it.
    final aplicDomain = aplic?.dtNode.reg;
    return harborAcpiMadt(
      oemId: acpiOemId,
      oemTableId: acpiOemTableId,
      harts: harts,
      imsic: imsic?.acpiImsic,
      aplic: aplic == null
          ? null
          : HarborAcpiAplic(
              idcs: aplicWired ? aplic.harts : 0,
              sources: aplic.sources - 1,
              base: aplicDomain!.start,
              size: aplicDomain.size,
              gsiBase: interruptGsiBase,
            ),
      plic: plic == null
          ? null
          : HarborAcpiPlic(
              sources: plic.sources,
              maxPriority: (1 << plic.priorityBits) - 1,
              base: plic.baseAddress,
              size: plic.dtNode.reg.size,
              gsiBase: interruptGsiBase,
            ),
    );
  }

  /// Generates a ACPICA compatible `.asl` file.
  String generateAcpi() {
    _ddr3Clocks();
    final assign = interruptLineAssignments();
    final providers = _peripherals
        .map((e) => e.module)
        .whereType<HarborAcpiDeviceProvider>()
        .toList();
    return HarborAcpiGenerator(
      oemId: acpiOemId,
      oemTableId: acpiOemTableId,
      cpus: _resolvedCpus(),
      peripherals: providers,
      interrupts: {
        for (final p in providers)
          if (assign[p] != null) p: assign[p]!,
      },
      gsiBase: interruptGsiBase,
    ).generate();
  }

  /// Generates a Linux/U-Boot compatible `.dts` file.
  String generateDts() {
    final ddr3 = _ddr3Clocks();
    final assign = interruptLineAssignments();
    final providers = _peripherals
        .map((e) => e.module)
        .whereType<HarborDeviceTreeNodeProvider>()
        .toList();
    // Devices that back usable RAM contribute root `memory@` nodes, not just
    // their controller node under `/soc`, so an OS/SBI payload finds RAM.
    final memories = _peripherals
        .map((e) => e.module)
        .whereType<HarborSystemMemoryProvider>()
        .expand((p) => p.systemMemory)
        .toList();
    return HarborDeviceTreeGenerator(
      model: model,
      compatible: compatible,
      cpus: _resolvedCpus(),
      clocks: [..._deviceTreeClocks(), ...ddr3.nets],
      deviceClocks: {
        for (final e in _peripherals)
          if (e.module case final HarborDeviceTreeNodeProvider p)
            if (!_hasOwnClock(e.module))
              if (p is HarborDdr3
                      ? ddr3.names[p]
                      : domainFor(e.clockDomainName)?.name
                  case final name?)
                p: name,
      },
      peripherals: providers,
      memories: memories,
      reservedMemories: _peripherals
          .map((e) => e.module)
          .whereType<HarborReservedMemoryProvider>()
          .expand((p) => p.reservedMemory)
          .toList(),
      interrupts: {
        for (final p in providers)
          if (assign[p] != null) p: assign[p]!,
      },
      interruptContexts: interruptContexts,
    ).generate();
  }

  /// Generates the Zig object notation file that the firmware reads to make
  /// its SMBIOS tables.
  ///
  /// Each field is present only when this SoC knows it. The memory fields
  /// come from the peripherals that back system memory. When [socFamily],
  /// [socVariant] or [boardName] is set, the firmware makes the product name
  /// from them, so [model] does not go in as the product.
  String generateBoardZon() => HarborBoardZonGenerator(
    vendor: manufacturer,
    product: socFamily == null && socVariant == null && boardName == null
        ? _explicitModel
        : null,
    family: name,
    cpus: _resolvedCpus(),
    memories: _peripherals
        .map((e) => e.module)
        .whereType<HarborSystemMemoryProvider>()
        .map((p) => p.memoryInfo)
        .toList(),
    board: board,
    socFamily: socFamily,
    socVariant: socVariant,
    boardName: boardName,
  ).generate();

  /// Adds [section] as a chapter of the manual. The chapters come right
  /// after the power-up chapter, in call order. The text and the table
  /// cells are plain text, as in a peripheral section.
  void addDocSection(HarborDocSection section) => _docSections.add(section);

  /// Writes the Typst manual of the SoC into [directory].
  void generateDocs(Directory directory) {
    for (final e in HarborTypstGenerator(docFacts()).generate().entries) {
      final f = File('${directory.path}/${e.key}');
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(e.value);
    }
  }

  /// Generates a CMSIS-SVD (System View Description) file.
  String generateSvd() {
    final assign = interruptLineAssignments();
    final providers = _peripherals
        .map((e) => e.module)
        .whereType<HarborSvdPeripheralProvider>()
        .toList();
    return HarborSvdGenerator(
      vendor: manufacturer ?? svdVendor,
      name: name,
      version: svdVersion,
      description: _explicitModel ?? compatible,
      cpus: cpus,
      peripherals: providers,
      interrupts: {
        for (final p in providers)
          if (assign[p] != null) p: assign[p]!,
      },
    ).generate();
  }

  static String _causeName(int cause) => switch (cause) {
    1 => 'S software',
    3 => 'M software',
    5 => 'S timer',
    7 => 'M timer',
    9 => 'S external',
    11 => 'M external',
    _ => 'cause $cause',
  };

  // The source, primary flag and rate of [d] for the manual. A clock is
  // primary when it comes from a top input port with no PLL or divider in
  // the path.
  ({String source, bool primary, int hz}) _docClockOf(HarborClockDomain d) {
    final hz = realHzOf(d.name).round();
    switch (d.config.source) {
      case HarborClockSource.ddr3Core:
        return (source: 'DDR3 core PLL', primary: false, hz: hz);
      case HarborClockSource.ddr3Controller:
        return (source: 'DDR3 controller clock', primary: false, hz: hz);
      case HarborClockSource.pll:
        break;
    }
    final dividers = <String>[];
    String? port;
    String? pll;
    String? other;
    Logic? x = d.clk;
    final seen = <Logic>{};
    while (x != null && seen.add(x)) {
      final at = x;
      port = inputs.entries
          .where((e) => identical(e.value, at))
          .firstOrNull
          ?.key;
      if (port != null) break;
      final b = _bufferOf(x);
      if (b != null) {
        x = b.clockBufferInput;
        continue;
      }
      final m = x.parentModule;
      if (m == null || identical(m, this) || !x.isOutput) {
        x = x.srcConnection;
        continue;
      }
      final step = _docClockStep(m);
      if (step == null) {
        other = m is Sequential ? 'flop divider' : null;
        break;
      }
      switch (step.kind) {
        case 'pll':
          pll = m.definitionName;
        case 'divider':
          dividers.add(step.label);
      }
      if (pll != null) break;
      x = step.input;
    }
    final via = dividers.isEmpty ? '' : '${dividers.join(' of ')} of ';
    if (pll != null) {
      return (source: '${via}PLL $pll', primary: false, hz: hz);
    }
    if (port == null) {
      return (
        source: other == null
            ? 'net ${d.clk.name}'
            : '$other, net ${d.clk.name}',
        primary: false,
        hz: hz,
      );
    }
    final t = target;
    final String pin;
    switch (t) {
      case HarborAsicTarget():
        final pad = t.padPlan?.all.any((p) => p.port?.name == port) ?? false;
        pin = pad ? 'pad ${port}_PAD' : 'port $port';
      case HarborFpgaTarget():
        final site = t
            .padFacts(knownPorts: inputs.keys.toSet())
            .where((p) => p.signal == port)
            .firstOrNull
            ?.site;
        pin = site == null ? 'pin $port' : 'pin $port ($site)';
      case HarborSimTarget():
        pin = 'simulator port $port';
      case null:
        pin = 'port $port';
    }
    return (source: '$via$pin', primary: dividers.isEmpty, hz: hz);
  }

  // How a clock goes through the cell [m]: a PLL, a buffer that passes it,
  // or a divider. Gives the input to follow, or null for an unknown cell.
  static ({String kind, String label, Logic? input})? _docClockStep(Module m) {
    String bufr() => m is BridgeModule
        ? (m.instantiationParameters['BUFR_DIVIDE'] ?? '').replaceAll('"', '')
        : '';
    return switch (m) {
      XilinxMmcme2Adv() ||
      XilinxPlle2Adv() ||
      Ecp5Ehxplll() ||
      Ice40SbPll40Core() ||
      Ice40SbPll40Pad() ||
      Cyclone4Pll() => (kind: 'pll', label: '', input: null),
      XilinxIbufds() ||
      XilinxBufh() ||
      XilinxBufio() => (kind: 'buffer', label: '', input: m.input('I')),
      XilinxBufr() when bufr() == 'BYPASS' || bufr().isEmpty => (
        kind: 'buffer',
        label: '',
        input: m.input('I'),
      ),
      XilinxBufr() => (
        kind: 'divider',
        label: 'BUFR divide ${bufr()}',
        input: m.input('I'),
      ),
      Ecp5Eclksyncb() => (kind: 'buffer', label: '', input: m.input('ECLKI')),
      Ecp5Clkdivf() => (
        kind: 'divider',
        label:
            'CLKDIVF divide '
            '${m.instantiationParameters['DIV']?.replaceAll('"', '') ?? ''}',
        input: m.input('CLKI'),
      ),
      Cyclone4Clkctrl() => (kind: 'buffer', label: '', input: m.input('inclk')),
      BusSubset() => (kind: 'buffer', label: '', input: m.inputs.values.first),
      Concat() => switch (m.inputs.values
          .where((p) => p.srcConnection is! Const)
          .toList()) {
        [final only] => (kind: 'buffer', label: '', input: only),
        _ => null,
      },
      _ => null,
    };
  }

  // The device port on the top port [port], such as `uart0.tx`, for the
  // pinout of the manual. Empty when no device port connects to it.
  String _docPortFunction(String port, int? bit) {
    final t = target;
    final top = tryInput(port);
    if (port == 'clk' ||
        (t is HarborFpgaTarget && port == t.clockNPortName) ||
        _clockDomains.values.any(
          (d) => d.simPort == port || identical(d.clk, top),
        )) {
      return 'SoC clock input';
    }
    if (port == 'reset' || (externalReset && port == 'reset_n')) {
      return 'SoC reset input';
    }
    bool onDevice(Logic x) {
      final m = x.parentModule;
      return m is BridgeModule && identical(m.parent, this);
    }

    String at(Logic p) => bit == null || p.width == 1
        ? '${p.parentModule!.name}.${p.name}'
        : '${p.parentModule!.name}.${p.name}[$bit]';
    final out = tryOutput(port);
    if (out != null) {
      Logic? x = out.srcConnection;
      final seen = <Logic>{};
      while (x != null && seen.add(x)) {
        if (x.isOutput && onDevice(x)) return at(x);
        x = x.srcConnection;
      }
      return '';
    }
    final start = top ?? tryInOut(port);
    if (start == null) return '';
    // An inout net has connections both ways, so it follows both.
    final both = start.isInOut;
    final found = <String>[];
    final seen = <Logic>{start};
    final next = [start];
    while (next.isNotEmpty) {
      final x = next.removeLast();
      for (final d in [...x.dstConnections, if (both) ...x.srcConnections]) {
        if (!seen.add(d)) continue;
        if ((both ? d.isInOut : d.isInput) && onDevice(d)) {
          found.add(at(d));
        } else if (d.parentModule == null || identical(d.parentModule, this)) {
          next.add(d);
        }
      }
    }
    return found.join(', ');
  }

  /// The facts of this SoC that the generated manual pages print. Every list
  /// has a fixed order, so the pages do not depend on map order. Call it after
  /// [buildFabric], since the clock crossings of the ports are known then.
  HarborDocFacts docFacts() {
    if (!_fabricBuilt) {
      throw StateError(
        '$name: docFacts needs the fabric, because the clock crossings of '
        'the ports are known after buildFabric.',
      );
    }
    final assign = interruptLineAssignments();
    String domainOf(String? domainName) => domainFor(domainName)?.name ?? '';
    final fabricName = _fabricDomain?.name ?? '';
    final netRates = <String, int>{};

    final masters = [
      for (final e in _masters)
        HarborDocMaster(
          name: _masterKey(e),
          domain: domainOf(e.clockDomainName),
          crossed: harborCrossedPorts(e.module)[e.busInterfaceName] != null,
          hardReset: e.hardReset,
          hart: cpus
              .where((c) => identical(_masterOfCpu(c), e))
              .map((c) => c.hartId)
              .firstOrNull,
          otherDomains: _otherDomainsOf(
            e.module,
            domainOf(e.clockDomainName),
            netRates,
          ),
        ),
    ];

    // A second bus port can be on a module with no device tree node.
    HarborDeviceTreeNode? dtOf(BridgeModule m) =>
        m is HarborDeviceTreeNodeProvider
        ? (m as HarborDeviceTreeNodeProvider).dtNode
        : null;
    String kindOf(BridgeModule m) => dtOf(m)?.interruptController ?? false
        ? 'irqc'
        : m is HarborSystemMemoryProvider || m is HarborSpiFlashController
        ? 'mem'
        : 'dev';
    final controller = _peripherals
        .map((e) => e.module)
        .where((m) => dtOf(m)?.interruptController ?? false)
        .firstOrNull;

    final devices = [
      for (final e in _peripherals)
        () {
          final m = e.module;
          final svd = m is HarborSvdPeripheralProvider
              ? [
                  (m as HarborSvdPeripheralProvider).svdPeripheral,
                  ...(m as HarborSvdPeripheralProvider).extraSvdPeripherals,
                ]
              : <HarborSvdPeripheral>[];
          final irqs = assign[m] ?? const <int>[];
          return HarborDocDevice(
            name: m.name,
            title: svd.isEmpty ? m.name : svd.first.name,
            description: svd.firstOrNull?.description ?? '',
            compatible: dtOf(m)?.compatible.firstOrNull,
            base: e.addressRange.start,
            size: e.addressRange.size,
            domain: domainOf(e.clockDomainName),
            fabricCrossed: harborCrossedPorts(m)['bus'] != null,
            otherDomains: _otherDomainsOf(
              m,
              domainOf(e.clockDomainName),
              netRates,
            ),
            kind: kindOf(m),
            irqs: List.of(irqs),
            controller: irqs.isEmpty ? null : controller?.name,
            svd: svd,
            lineNames: m is HarborGpio ? (m.lineNames ?? const []) : const [],
            sections: m is HarborDocSectionProvider
                ? (m as HarborDocSectionProvider).docSections
                : const [],
          );
        }(),
    ];

    final entryOf = {for (final e in _peripherals) e.module: e};
    final memoryMap =
        [
          for (final d in devices)
            HarborDocMemoryRow(
              base: d.base,
              size: d.size,
              name: d.name,
              kind: d.kind,
              domain: d.domain,
              compatible: d.compatible ?? '-',
            ),
          for (final s in _secondarySlaves)
            HarborDocMemoryRow(
              base: s.addressRange.start,
              size: s.addressRange.size,
              name: '${s.module.name}.${s.busInterfaceName}',
              kind: kindOf(s.module),
              domain: domainOf(entryOf[s.module]?.clockDomainName),
              compatible: dtOf(s.module)?.compatible.firstOrNull ?? '-',
            ),
        ]..sort((a, b) {
          final c = a.base.compareTo(b.base);
          return c != 0 ? c : harborNaturalCompare(a.name, b.name);
        });

    final clocks = [
      for (final d in _clockDomains.values)
        if (_docClockOf(d) case (:final source, :final primary, :final hz))
          HarborDocClock(
            name: d.name,
            frequency: hz,
            source: source,
            primary: primary,
            devices: [
              for (final dev in devices)
                if (dev.domains.contains(d.name)) dev.name,
              for (final m in masters)
                if (m.domains.contains(d.name)) m.name,
            ],
          ),
    ]..sort((a, b) => harborNaturalCompare(a.name, b.name));

    final interrupts = <HarborDocIrq>[];
    for (final (i, e) in _peripherals.indexed) {
      final d = devices[i];
      final crosses =
          controller != null && _interruptPath(e.module, controller).crosses;
      for (final irq in d.irqs) {
        interrupts.add(
          HarborDocIrq(
            controller: d.controller ?? '',
            line: irq,
            device: d.name,
            target: d.controller ?? '',
            crossing: crosses ? 'sync' : 'none',
          ),
        );
      }
    }
    interrupts.sort((a, b) {
      final c = harborNaturalCompare(a.controller, b.controller);
      if (c != 0) return c;
      final l = a.line.compareTo(b.line);
      return l != 0 ? l : harborNaturalCompare(a.device, b.device);
    });
    final hartRows = <HarborDocIrq>[];
    for (final e in _peripherals) {
      final m = e.module;
      if (m is! HarborDeviceTreeNodeProvider) continue;
      final provider = m as HarborDeviceTreeNodeProvider;
      final node = provider.dtNode;
      for (final n in [node, ...provider.extraDtNodes]) {
        final isContexts = n.hartInterrupts.isEmpty;
        final contexts = !isContexts
            ? n.hartInterrupts
            : identical(n, node) && n.interruptController && !n.msiDelivery
            ? interruptContexts
            : const <HarborInterruptContext>[];
        for (final (i, ctx) in contexts.indexed) {
          if (!cpus.any((c) => c.hartId == ctx.hartId)) continue;
          hartRows.add(
            HarborDocIrq(
              controller: m.name,
              line: ctx.cause,
              device: isContexts && contexts.isNotEmpty
                  ? 'context $i'
                  : 'hart ${ctx.hartId}',
              target: 'hart ${ctx.hartId} ${_causeName(ctx.cause)}',
              crossing: 'none',
            ),
          );
        }
      }
    }
    hartRows.sort((a, b) {
      final c = harborNaturalCompare(a.controller, b.controller);
      if (c != 0) return c;
      final d = harborNaturalCompare(a.device, b.device);
      return d != 0 ? d : a.line.compareTo(b.line);
    });

    final t = target;
    final pads = <HarborDocPad>[];
    final labels = <String, String>{};
    final lines = <String, String>{};
    for (final g in _peripherals.map((e) => e.module).whereType<HarborGpio>()) {
      final names = g.lineNames;
      if (names == null) continue;
      for (final (bit, pin) in names.indexed) {
        if (pin.isEmpty) continue;
        lines[pin] = '${g.name} GPIO$bit';
        var first = 0;
        final alternates = <String>[];
        for (final bank in g.banks) {
          if (bit >= first && bit < first + bank.padCount) {
            for (final f in bank.functionsOf(bit - first)) {
              if (!alternates.contains(f.name)) alternates.add(f.name);
            }
          }
          first += bank.padCount;
        }
        if (alternates.isNotEmpty) {
          labels[pin] = ['GPIO$bit', ...alternates].join('/');
          lines[pin] = '${g.name} ${labels[pin]}';
        }
      }
    }
    String functionOf(String signal, String pin, [String? port]) {
      final line = lines[pin] ?? lines[signal];
      if (line != null) return line;
      final m = RegExp(r'^(.+)\[(\d+)\]$').firstMatch(signal);
      return _docPortFunction(
        port ?? m?.group(1) ?? signal,
        m == null ? null : int.parse(m.group(2)!),
      );
    }

    if (t is HarborFpgaTarget) {
      final ports = [...inputs.values, ...outputs.values, ...inOuts.values];
      for (final p in t.padFacts(
        knownPorts: {...inputs.keys, ...outputs.keys, ...inOuts.keys},
        portWidths: {for (final p in ports) p.name: p.width},
      )) {
        final base = p.signal.replaceFirst(RegExp(r'\[\d+\]$'), '');
        pads.add(
          HarborDocPad(
            signal: p.signal,
            site: p.site,
            type: inputs.containsKey(base)
                ? 'input'
                : outputs.containsKey(base)
                ? 'output'
                : 'inout',
            standard: p.standard,
            voltage: harborIoStandardVoltage(p.standard),
            function: functionOf(p.signal, p.pin),
            label: labels[p.pin] ?? labels[p.signal] ?? '',
            pin: p.pin,
          ),
        );
      }
    } else if (t is HarborAsicTarget && t.padPlan != null) {
      final plan = t.padPlan!;
      final library = t.padCells.library;
      // The core power pads use the I/O power cell, so the core supply of
      // the PDK is the supply of every pad.
      final volts = t.provider.supplyVoltage;
      final voltage =
          library.master[HarborPadKind.ioPower] ==
              library.master[HarborPadKind.corePower]
          ? harborVoltText(volts)
          : '';
      for (final edge in HarborPadPlan.sideOrder) {
        for (final (i, pad) in plan.side(edge).indexed) {
          final port = pad.port;
          final signal = port == null
              ? pad.inst
              : port.width > 1
              ? '${port.name}[${pad.bit}]'
              : port.name;
          final function = switch (pad.kind) {
            HarborPadKind.ioPower => 'I/O supply',
            HarborPadKind.ioGround => 'I/O ground',
            HarborPadKind.corePower => 'core supply',
            HarborPadKind.coreGround => 'core ground',
            HarborPadKind.spare => 'not used, tied off',
            _ =>
              port == null
                  ? ''
                  : functionOf(
                      signal,
                      signal,
                      port.kind == HarborPadKind.bidir
                          ? port.outputName
                          : port.name,
                    ),
          };
          pads.add(
            HarborDocPad(
              signal: signal,
              site: '${edge.name} $i',
              type: [
                switch (pad.kind) {
                  HarborPadKind.clockInput => 'clock input',
                  HarborPadKind.ioPower => 'I/O power',
                  HarborPadKind.ioGround => 'I/O ground',
                  HarborPadKind.corePower => 'core power',
                  HarborPadKind.coreGround => 'core ground',
                  final k => k.name,
                },
                if (pad.schmitt ||
                    (library.schmittMaster.containsKey(pad.kind) &&
                        pad.master ==
                            library.padCellName(pad.kind, schmitt: true)))
                  'Schmitt',
                if (pad.pull != HarborPadPull.none) 'pull ${pad.pull.name}',
              ].join(', '),
              standard: pad.master,
              voltage: switch (pad.kind) {
                HarborPadKind.ioGround ||
                HarborPadKind.coreGround ||
                HarborPadKind.analog ||
                HarborPadKind.spare => '',
                _ => voltage,
              },
              function: function,
              label: '',
              note: pad.note ?? '',
            ),
          );
        }
      }
    }
    pads.sort((a, b) {
      final c = harborNaturalCompare(a.signal, b.signal);
      return c != 0 ? c : harborNaturalCompare(a.site, b.site);
    });

    final sequencerVector = subModules
        .whereType<HarborBootSequencer>()
        .where((s) => s.output('reset_vector').dstConnections.isNotEmpty)
        .firstOrNull
        ?.resetVector;

    return HarborDocFacts(
      name: name,
      title: displayName,
      fabricKind: fabricKind.name,
      fabricDataWidth: channelWidths()?.dataWidth,
      fabricDomain: fabricName,
      harts: [
        for (final c in _resolvedCpus())
          () {
            // The hart runs on the clock of its master when it has one.
            final e = _masterOfCpu(c);
            final m = e == null ? null : masters[_masters.indexOf(e)];
            final domain = m?.domain ?? domainOf(c.clockDomain);
            return HarborDocHart(
              id: c.hartId,
              isa: c.isa,
              model: c.model,
              domain: domain,
              master: m?.name,
              resetVector: _hartResetVector(c, sequencerVector),
              frequency: _clockDomains.containsKey(domain)
                  ? realHzOf(domain).round()
                  : c.clockFrequency ?? 0,
            );
          }(),
      ]..sort((a, b) => a.id.compareTo(b.id)),
      masters: masters,
      devices: devices,
      clockNets: netRates,
      memoryMap: memoryMap,
      clocks: clocks,
      interrupts: [...interrupts, ...hartRows],
      pads: pads,
      statusPorts: {for (final s in _statusPorts) s: outputs[s]!.width},
      powerUp: _powerUpFacts(domainOf),
      sections: List.of(_docSections),
    );
  }

  // The rate of the board clock `clk` in Hz, or 0 when it is not known.
  int _boardHz() {
    final b = board;
    if (b != null) return b.oscillatorHz;
    final mhz = _xilinxSourceClkMhz;
    if (mhz != null) return (mhz * 1e6).round();
    for (final d in _clockDomains.values) {
      if (identical(d.clk, _boardClk) ||
          identical(d.clk, _sharedOscillator) ||
          identical(d.clk, _clockGen.bufferedInputClk)) {
        return realHzOf(d.name).round();
      }
    }
    final t = target;
    if (t is HarborSimTarget) return t.frequency;
    return _clockDomains.values
            .map((d) => d.config.sourceFrequency)
            .nonNulls
            .firstOrNull ??
        0;
  }

  HarborDocPowerUp _powerUpFacts(String Function(String?) domainOf) {
    final inputHz = _boardHz();
    final por = _powerOnReset;
    final resetPort = inputs.containsKey('reset')
        ? 'reset'
        : inputs.containsKey('reset_n')
        ? 'reset_n'
        : '';
    final hard = [
      for (final e in _masters)
        if (e.hardReset) _masterKey(e),
    ];
    final notHard = hard.isEmpty
        ? ''
        : ' Not the masters on the hard reset: ${hard.join(', ')}.';
    const all =
        'Every domain reset, the reset controller and the masters on the '
        'hard reset.';
    final ctrl = _resetController;
    String moduleOf(Logic l) => l.parentModule?.name ?? l.name;
    final powers = [
      for (final e in _peripherals)
        if (e.module is HarborPowerController) e.module.name,
    ];
    // The inputs that take the hard reset of their domain.
    final hardInputs = [
      for (final m in {
        for (final e in _peripherals) e.module,
        for (final e in _masters) e.module,
      })
        if (m case final HarborSystemResetInputs s
            when s.systemResetInputs.isNotEmpty)
          '${m.name} ${s.systemResetInputs.join(', ')}',
    ];
    final sources = <HarborDocResetSource>[
      if (por != null)
        HarborDocResetSource(
          name: 'power-on reset',
          signal: por.name,
          resets: all,
          holdCycles: powerOnResetCycles,
          holdClock: 'clk',
          holdHz: inputHz,
        ),
      if (resetPort == 'reset')
        const HarborDocResetSource(
          name: 'reset port',
          signal: 'reset',
          resets: 'Active high. $all',
        ),
      if (resetPort == 'reset_n')
        const HarborDocResetSource(
          name: 'reset pin',
          signal: 'reset_n',
          resets: 'Active low, with the power-on reset. $all',
        ),
      if (_resetRequestName case final r?)
        HarborDocResetSource(
          name: 'SoC reset request',
          signal: r,
          resets:
              'Every domain reset and the reset controller, through '
              '${_requestSyncStages} flops on clk.$notHard',
          holdCycles: resetRequestHoldCycles,
          holdClock: 'clk',
          holdHz: inputHz,
        ),
      if (ctrl != null) ...[
        HarborDocResetSource(
          name: 'soft reset',
          signal: '${ctrl.name}.system_reset',
          resets:
              'The system reset of every domain. A write of '
              '0x${HarborResetController.swResetKey.toRadixString(16)} to '
              'SW_RST_KEY at 0x${(ctrl.baseAddress + HarborResetController.swResetKeyOffset).toRadixString(16)} '
              'starts it. It holds for HOLD_TIME + 1 cycles, which is '
              '${HarborResetController.holdTimeReset + 1} after the hard '
              'reset, and software can write HOLD_TIME. Not '
              '${['the reset controller', ...powers, ...hardInputs].join(', ')}.'
              '$notHard',
          holdCycles: HarborResetController.holdTimeReset + 1,
          holdClock: domainOf(_resetControllerDomain),
          holdHz: inputClockHzFor(_resetControllerDomain),
        ),
        if (_resetWatchdog case final w?)
          HarborDocResetSource(
            name: 'watchdog ${moduleOf(w)}',
            signal: '${ctrl.name}.wdog_reset',
            resets:
                'The soft reset, while WDOG_RST_EN is 1. It is 1 after '
                'the hard reset.',
          ),
        if (_resetDebug case final d?)
          HarborDocResetSource(
            name: 'debug ${moduleOf(d)}',
            signal: '${ctrl.name}.debug_reset',
            resets: 'The soft reset.',
          ),
        for (final p in powers)
          HarborDocResetSource(
            name: 'power controller $p',
            signal: '${ctrl.name}.soft_reset',
            resets: 'The soft reset.',
          ),
      ],
    ];

    const _DocTime unknown = (at: null, atMost: null);
    _DocTime exact(double? v) => v == null ? unknown : (at: v, atMost: null);
    _DocTime later(_DocTime a, _DocTime b) {
      final x = a.at ?? a.atMost;
      final y = b.at ?? b.atMost;
      if (x == null || y == null) return unknown;
      final t = max(x, y);
      return a.at != null && b.at != null
          ? (at: t, atMost: null)
          : (at: null, atMost: t);
    }

    _DocTime plus(_DocTime a, double? ns) => ns == null
        ? unknown
        : (
            at: a.at == null ? null : a.at! + ns,
            atMost: a.atMost == null ? null : a.atMost! + ns,
          );

    final porNs = por == null
        ? 0.0
        : inputHz == 0
        ? null
        : powerOnResetCycles * 1e9 / inputHz;
    final inputNs = inputHz == 0 ? null : 1e9 / inputHz;
    final info = _clockGen.resetInfo;
    HarborDomainResetInfo infoOf(String name) =>
        info[name] ??
        (throw StateError('the reset of clock domain "$name" has no facts'));
    double? periodNs(String name) {
      final hz = realHzOf(name);
      return hz == 0 ? null : 1e9 / hz;
    }

    // The fall of the reset source of [name] without the soft reset.
    _DocTime own(String name) {
      final w = infoOf(name).wait;
      if (w.timerCycles == 0) {
        return w.lock == null ? exact(porNs) : unknown;
      }
      double? end;
      if (inputNs != null && porNs != null) {
        end = w.timerAfterReset
            ? porNs +
                  (HarborClockGenerator.resetSyncStages + w.timerCycles) *
                      inputNs
            : max(porNs, w.timerCycles * inputNs);
      }
      final t = exact(end);
      return w.lock == null ? t : (at: null, atMost: t.at);
    }

    _DocTime synced(String name, _DocTime t) {
      final p = periodNs(name);
      return plus(t, p == null ? null : infoOf(name).syncStages * p);
    }

    // The soft reset falls HOLD_TIME + 1 controller cycles after the hard
    // reset of the controller domain releases.
    var soft = unknown;
    final ctrlDomain = domainFor(_resetControllerDomain)?.name;
    if (ctrl != null && ctrlDomain != null) {
      final p = periodNs(ctrlDomain);
      soft = plus(
        synced(ctrlDomain, own(ctrlDomain)),
        p == null ? null : (HarborResetController.holdTimeReset + 1) * p,
      );
    }

    final domains = <HarborDocDomainReset>[];
    for (final d in _clockDomains.values) {
      final r = infoOf(d.name);
      final w = r.wait;
      final waitsSoft = r.softReset && ctrl != null;
      final t = synced(
        d.name,
        waitsSoft ? later(own(d.name), soft) : own(d.name),
      );
      domains.add(
        HarborDocDomainReset(
          domain: d.name,
          frequency: realHzOf(d.name).round(),
          lock: w.lock,
          timerCycles: w.timerCycles,
          timerAfterReset: w.timerAfterReset,
          afterLockCycles: w.afterLockCycles,
          afterLockClock: w.afterLockClock,
          syncStages: r.syncStages,
          softReset: waitsSoft,
          releaseNs: t.at,
          latestNs: t.atMost,
        ),
      );
    }
    int rank(HarborDocDomainReset r) => r.releaseNs != null
        ? 0
        : r.latestNs != null
        ? 1
        : 2;
    domains.sort((a, b) {
      final c = rank(a).compareTo(rank(b));
      if (c != 0) return c;
      final t = (a.releaseNs ?? a.latestNs ?? 0).compareTo(
        b.releaseNs ?? b.latestNs ?? 0,
      );
      return t != 0 ? t : harborNaturalCompare(a.domain, b.domain);
    });

    final sim = target is HarborSimTarget;
    final memories = [
      for (final e in _peripherals)
        if (e.module case final HarborDdr3 m)
          HarborDocMemoryInit(
            device: m.name,
            domain: domainOf(e.clockDomainName),
            step: 'calibration',
            text:
                'The controller calibrates after its reset releases. It '
                'holds its bus until calibration ends, so an access to it '
                'waits until then.',
          )
        else if (e.module case final HarborSdram m)
          HarborDocMemoryInit(
            device: m.name,
            domain: domainOf(e.clockDomainName),
            step: 'init',
            text: sim
                ? 'On this simulation target a HarborSimDram model takes the '
                      'place of the controller.'
                : 'After its memory reset, the controller waits for the '
                      'power-up time, then runs the init sequence with '
                      '${m.cycles.initRefreshes} auto refreshes. init_done '
                      'goes high at the end.',
            waitCycles: sim ? 0 : m.cycles.powerUp,
            waitHz: sim ? 0 : m.clockHz,
          ),
    ];

    return HarborDocPowerUp(
      inputHz: inputHz,
      porCycles: por == null ? 0 : powerOnResetCycles,
      resetPort: resetPort,
      hardSyncStages: _hardSyncStages,
      sources: sources,
      softReleaseNs: soft.at,
      softLatestNs: soft.atMost,
      domains: domains,
      memories: memories,
    );
  }

  /// Generates a Mermaid flowchart of this SoC's topology.
  String generateMermaid() => _graphGenerator().mermaid();

  /// Generates a Graphviz DOT graph of this SoC's topology.
  String generateDot() => _graphGenerator().dot();

  HarborSoCGraphGenerator _graphGenerator() {
    final assign = interruptLineAssignments();
    final providers = _peripherals
        .map((e) => e.module)
        .whereType<HarborDeviceTreeNodeProvider>()
        .toList();
    return HarborSoCGraphGenerator(
      name: name,
      cpus: cpus,
      peripherals: providers,
      interrupts: {
        for (final p in providers)
          if (assign[p] != null) p: assign[p]!,
      },
      hasJtagDebug: masters.whereType<HarborJtagDebug>().isNotEmpty,
    );
  }

  /// Builds RTL and writes all generated outputs to [outputPath].
  ///
  /// Generates:
  /// - `rtl/`: SystemVerilog files + filelist.f (via rohd_bridge)
  /// - `<name>.dts`: device tree source
  /// - `<name>.board.zon`: firmware SMBIOS board data
  /// - `<name>.dot`: Graphviz topology graph
  /// - `<name>.mermaid.md`: Mermaid topology graph
  /// - Target-specific files:
  ///   - FPGA: constraint file (`.pcf`/`.lpf`/`.xdc`)
  ///   - ASIC: SDC timing constraints
  ///
  /// [openocdAdapterSerial] pins the generated `openocd.cfg` to one USB
  /// adapter when several share the host.
  ///
  /// [docs] writes the Typst manual into `doc/`. The manual needs the fabric,
  /// so with [docs] true it throws until [buildFabric] ran.
  Future<void> generateAll(
    Directory directory, {
    String? openocdAdapterSerial,
    bool docs = true,
  }) async {
    if (docs && !_fabricBuilt) {
      throw StateError(
        '$name: generateAll writes the manual and needs the fabric. Call '
        'buildFabric first or pass docs: false.',
      );
    }
    directory.createSync(recursive: true);
    final path = directory.path;

    // RTL generation: emit one SystemVerilog file per UNIQUIFIED module name.
    //
    // We deliberately do NOT use rohd_bridge's `buildAndGenerateRTL`, which
    // names each output file by `module.definitionName`. When ROHD's
    // synthesizer uniquifies two *distinct* modules that requested the same
    // `definitionName` (e.g. `ParallelPrefixAdder_W64` and the second,
    // structurally-different instance emitted as `ParallelPrefixAdder_W64_0`),
    // both modules still report the same `definitionName`, so they collide onto
    // a single file: one body clobbers the other (corrupting its `endmodule`)
    // and the filelist lists it twice -> Verilator MODDUP/ENDLABEL errors.
    //
    // ROHD already prevents this: `SynthFileContents.name` carries the correct
    // uniquified module name. Keying filenames on that yields one file per
    // emitted module with no collision.
    await build();
    final synthBuilder = SynthBuilder(this, SystemVerilogSynthesizer());
    final rtlPath = '$path/rtl';
    Directory(rtlPath).createSync(recursive: true);
    final filelist = StringBuffer();
    final vivadoRtl = <String, String>{};
    final tgt = target;
    final preserved =
        tgt is HarborFpgaTarget && tgt.vendor == HarborFpgaVendor.vivado
        ? harborSynthesisMarks(this).preserve.toSet()
        : <String>{};
    Map<String, Set<String>>? syncMarks;
    for (final fileContents in synthBuilder.getSynthFileContents()) {
      final fileName = '${fileContents.name}.sv';
      var contents = fileContents.contents;
      // ROHD emits the bidirectional `net_connect` helper with TWO ports that
      // share the name `w` (`module net_connect #(...) (w, w)`), which yosys
      // rejects as a duplicate port. Rewrite it to two distinct cross-assigned
      // inout ports. Instantiations are positional, so this is transparent.
      if (fileContents.name == 'net_connect' &&
          RegExp(r'\(\s*w\s*,\s*w\s*\)').hasMatch(contents)) {
        contents =
            '// A special module for connecting two nets '
            'bidirectionally\n'
            'module net_connect #(parameter int WIDTH=1) (w0, w1);\n'
            'inout wire [WIDTH-1:0] w0;\n'
            'inout wire [WIDTH-1:0] w1;\n'
            'assign w0 = w1;\n'
            'assign w1 = w0;\n'
            'endmodule\n';
      }
      if (fileContents.name == name && _xilinxSourceClkMhz != null) {
        // These clock aliases otherwise disappear in Yosys because they are
        // only consumed as clocks. Keep the actual BUFG output nets named so
        // the nextpnr addClock hook can target mapped nets reliably.
        for (final clockNet in ['sysosc_clk', 'core_clk', 'ddr_clk']) {
          final declaration = RegExp(
            '^logic $clockNet;\\s*\$',
            multiLine: true,
          );
          if (!declaration.hasMatch(contents)) {
            throw StateError(
              'Generated top RTL is missing preserved clock net $clockNet.',
            );
          }
          contents = contents.replaceFirst(
            declaration,
            '(* keep = 1 *) logic $clockNet;',
          );
        }
      }
      if (fileContents.name == name) {
        for (final clockNet in [
          // The DDR3 clock tree keeps its own input net.
          if (_xilinxPassthroughMhz != null && !_hasDdr3ClockTree) 'sysosc_clk',
          ..._xilinxPllClockMhz.keys,
        ]) {
          final declaration = RegExp(
            '^logic $clockNet;\\s*\$',
            multiLine: true,
          );
          if (!declaration.hasMatch(contents)) {
            throw StateError(
              'Generated top RTL is missing the PLL clock net $clockNet.',
            );
          }
          contents = contents.replaceFirst(
            declaration,
            '(* keep = 1 *) logic $clockNet;',
          );
        }
      }
      if (fileContents.name == name) {
        for (final clockNet in _alignedClockMhz.keys) {
          final declaration = RegExp(
            '^logic $clockNet;\\s*\$',
            multiLine: true,
          );
          if (!declaration.hasMatch(contents)) {
            throw StateError(
              'Generated top RTL is missing the phase aligned clock net '
              '$clockNet. Clock a module with its domain or remove it.',
            );
          }
          contents = contents.replaceFirst(
            declaration,
            '(* keep = 1 *) logic $clockNet;',
          );
        }
      }
      final fpga = target;
      if (fpga is HarborFpgaTarget && fileContents.name == name) {
        contents = _dropTopOutputs(contents, _fpgaDroppedStatus(fpga));
      }
      if (fpga is HarborFpgaTarget && fpga.vendor == HarborFpgaVendor.vivado) {
        syncMarks ??= _vivadoSyncMarks();
        contents = _vivadoAsyncReg(
          contents,
          syncMarks[fileContents.name] ?? const {},
        );
        contents = _vivadoCdcKeep(contents, fileContents.name);
        if (preserved.contains(fileContents.name)) {
          contents = _vivadoDontTouch(contents);
          contents = contents.replaceFirst(
            RegExp(r'^module ', multiLine: true),
            '(* keep_hierarchy = "yes" *) module ',
          );
        }
        vivadoRtl[fileContents.name] = contents;
      }
      File('$rtlPath/$fileName').writeAsStringSync(contents);
      filelist.writeln('./rtl/$fileName');
    }
    File('$path/filelist.f').writeAsStringSync(filelist.toString());

    // Generate blackbox stubs for leaf modules (SRAM macros, etc.)
    final blackboxStubs = _generateBlackboxStubs();
    if (blackboxStubs.isNotEmpty) {
      File('$path/blackboxes.v').writeAsStringSync(blackboxStubs);
    }

    // ACPI
    File('$path/$name.asl').writeAsStringSync(generateAcpi());
    for (final t in generateAcpiTables().values) {
      File(
        '$path/$name.${t.signature.toLowerCase()}.asl',
      ).writeAsStringSync(t.text);
    }

    // Device tree
    File('$path/$name.dts').writeAsStringSync(generateDts());
    File('$path/$name.board.zon').writeAsStringSync(generateBoardZon());

    // CMSIS-SVD
    File('$path/$name.svd').writeAsStringSync(generateSvd());
    if (docs) generateDocs(Directory('$path/doc'));

    // Graphs
    File('$path/$name.dot').writeAsStringSync(generateDot());
    File(
      '$path/$name.mermaid.md',
    ).writeAsStringSync('```mermaid\n${generateMermaid()}\n```\n');
    final slots = exclusiveSlots;
    if (slots.isNotEmpty) {
      File('$path/$name.exclusive.txt').writeAsStringSync(
        'AXI4 exclusive reservation slots per monitored memory slave '
        '(budget $exclusiveSlotBudget, granule $exclusiveGranuleBytes '
        'bytes):\n${[for (final e in slots.entries) '${e.key}: ${e.value}\n'].join()}',
      );
    }

    // Target-specific outputs
    final t = target;
    if (t != null) {
      switch (t) {
        case HarborSimTarget():
          // Behavioral bodies for leaves that only exist in simulation. These
          // go into the filelist so Verilator compiles them with the design;
          // blackboxes.v is a synthesis artifact and is NOT in the filelist.
          //
          // Every leaf must supply one. A stubbed leaf drives X into the
          // design and reads as a design bug, so refuse the build instead.
          final leaves = <BridgeModule>[];
          _collectLeafModules(this, leaves);
          final unimplemented = <String>{};
          final extraRtl = <String>[];
          final writtenLeaves = <String>{};
          for (final leaf in leaves) {
            if (leaf is! HarborSimLeaf) {
              unimplemented.add(leaf.definitionName);
              continue;
            }
            // Name the file after the module, so the two cannot disagree.
            if (!writtenLeaves.add(leaf.definitionName)) continue;
            final rel = 'sim/${leaf.definitionName}.sv';
            final f = File('$path/$rel')..parent.createSync(recursive: true);
            f.writeAsStringSync((leaf as HarborSimLeaf).simRtl);
            extraRtl.add('./$rel');
          }
          if (unimplemented.isNotEmpty) {
            throw StateError(
              'Verilator target: these leaf modules have no behavioral model, '
              'so the simulation would see them as undriven X: '
              '${(unimplemented.toList()..sort()).join(', ')}. '
              'Mix HarborSimLeaf into each, or keep them off the sim build.',
            );
          }
          if (extraRtl.isNotEmpty) {
            File('$path/filelist.f').writeAsStringSync(
              '${filelist.toString()}${extraRtl.join('\n')}\n',
            );
          }

          // The clock wheel needs every domain's port name and frequency, and
          // the primary input clock, which only the SoC knows.
          // Only the domains that actually became top-level inputs. A domain
          // running at the source rate short-circuits to the input clock and
          // has no port of its own, so listing it by name would make the
          // harness bind a port that does not exist.
          final domains = <String, int>{
            for (final e in _clockDomains.entries)
              if (e.value.simPort case final port?)
                port: e.value.config.frequency,
          };
          // Host-side C++ models, one context per module so each is told the
          // TOP-LEVEL names its own pins were exposed under. Masters are
          // scanned too: what hangs off a pin does not depend on which side of
          // the fabric the module sits on (a display's TMDS lanes reach a
          // monitor whether or not it also answers as a slave). Plain
          // submodules at any depth, such as a display on a memory read port,
          // are asked too. A module is asked once.
          Iterable<Module> descendants(Module m) sync* {
            for (final c in m.subModules) {
              yield c;
              yield* descendants(c);
            }
          }

          final models = <HarborSimModel>[];
          final askedForModels = <BridgeModule>{};
          for (final p
              in peripherals
                  .followedBy(masters)
                  .followedBy(descendants(this).whereType<BridgeModule>())
                  .whereType<HarborSimModelProvider>()) {
            final mod = p as BridgeModule;
            if (!askedForModels.add(mod)) continue;
            final periClk = simClockOf(mod, t.frequency);
            models.addAll(
              p.simModels(
                HarborSimModelContext(
                  exposedPins: exposedPinsOf(mod),
                  clockHz: t.frequency,
                  primaryClockPort: 'clk',
                  peripheralClockPort: periClk.port,
                  peripheralClockHz: periClk.hz,
                ),
              ),
            );
          }
          // One header per class, however many instances use it.
          final writtenHeaders = <String>{};
          for (final m in models) {
            if (!writtenHeaders.add(m.headerPath)) continue;
            final f = File('$path/${m.headerPath}')
              ..parent.createSync(recursive: true);
            f.writeAsStringSync(m.header);
          }

          final jtag = masters.whereType<HarborJtagDebug>();
          Directory('$path/sim').createSync(recursive: true);
          File('$path/sim/main.cpp').writeAsStringSync(
            t.generateMain(
              topCell: t.topCell,
              clockPorts: domains,
              halfPeriodsPs: _simHalfPeriodsPs,
              models: models,
              hasJtag: jtag.isNotEmpty,
            ),
          );
          File(
            '$path/Makefile',
          ).writeAsStringSync(t.generateMakefile(name, models: models));
          if (jtag.isNotEmpty) {
            final dm = jtag.first;
            File('$path/openocd.cfg').writeAsStringSync(
              t.generateOpenocdConfig(dmIdcode: dm.jtagDmIdcode),
            );
          }
        case HarborFpgaTarget():
          // Only constrain pins the design actually exposes. A board defines a
          // pin for every connector it carries (an unused HDMI header, a spare
          // Pmod); a constraint for a port the netlist has no top-level signal
          // for makes nextpnr reject the design. inOuts covers the bidirectional
          // pads (DDR DQ, SD CMD/DAT).
          // The status ports with no pin are not ports of the FPGA top.
          final dropped = _fpgaDroppedStatus(t);
          final topPorts = [
            ...inputs.values,
            ...outputs.values.where((p) => !dropped.contains(p.name)),
            ...inOuts.values,
          ];
          final knownPorts = {for (final p in topPorts) p.name};
          // nextpnr-xilinx and nextpnr cyclone4 reject a design with an
          // unconstrained IO, and Vivado stops at bitstream time. Fail here
          // and name the ports.
          if (t.vendor == HarborFpgaVendor.openXc7 ||
              t.vendor == HarborFpgaVendor.vivado ||
              t.vendor == HarborFpgaVendor.cyclone4) {
            final missing = t.missingPins({
              for (final p in topPorts) p.name: p.width,
            });
            if (missing.isNotEmpty) {
              throw StateError(
                'Top-level ports of $name have no pin in the ${t.name} '
                'pin map: ${missing.join(', ')}.',
              );
            }
          }
          File('$path/$name.${t.constraintExtension}').writeAsStringSync(
            t.generateConstraints(
              knownPorts: knownPorts,
              portWidths: {for (final p in topPorts) p.name: p.width},
              deviceLines: _devicePinConstraints(t),
            ),
          );
          final rtlDir = Directory('$path/rtl');
          final svFiles = rtlDir.existsSync()
              // The file system order is not stable, so sort the list.
              ? (rtlDir
                    .listSync()
                    .where((f) => f.path.endsWith('.sv'))
                    .map((f) => 'rtl/${f.uri.pathSegments.last}')
                    .toList()
                  ..sort())
              : <String>[];
          if (t.vendor == HarborFpgaVendor.vivado) {
            File('$path/build.tcl').writeAsStringSync(
              t.generateVivadoTcl(
                name,
                svFiles: svFiles,
                resetBranchCells: _vivadoResetBranchCells(
                  _vivadoResetBranches().paths,
                ),
                resetBranchCount: _vivadoResetBranches().count,
              ),
            );
          } else {
            final marks = harborSynthesisMarks(this);
            File('$path/synth.tcl').writeAsStringSync(
              t.generateYosysTcl(
                name,
                svFiles: svFiles,
                blockRamModules: marks.blockRam,
                preserveRegisterModules: marks.preserve,
                keepFdreModules: marks.keepFdre,
              ),
            );
          }
          final providedClocks = {
            ..._peripheralClockMhz(),
            ..._alignedClockMhz,
          };
          final pllClocks = {
            if (_xilinxPassthroughMhz != null && !_hasDdr3ClockTree)
              'sysosc_clk': _xilinxPassthroughMhz!,
            ..._xilinxPllClockMhz,
            ...providedClocks,
          };
          final pllScript =
              t.vendor == HarborFpgaVendor.openXc7 &&
              !t.useHimbaechel &&
              pllClocks.isNotEmpty &&
              !_hasDdr3ClockTree;
          File('$path/Makefile').writeAsStringSync(
            t.generateMakefile(
              name,
              pllClockScript: pllScript,
              knownPorts: knownPorts,
              designPnrFlags: [
                if (peripherals.whereType<HarborTrng>().any(
                  (p) => !p.testNoise,
                ))
                  ...HarborNoiseRing.nextpnrFlags(t),
              ],
            ),
          );

          // OpenOCD config, auto-emitted when the SoC has a JTAG debug master.
          final jtag = masters.whereType<HarborJtagDebug>();
          if (jtag.isNotEmpty) {
            final dm = jtag.first;
            File('$path/openocd.cfg').writeAsStringSync(
              t.generateOpenocdConfig(
                innerIrWidth: dm.jtagInnerIrWidth,
                dmIdcode: dm.jtagDmIdcode,
                adapterSerial: openocdAdapterSerial,
              ),
            );
          }

          // nextpnr --pre-place fragments. Two sources feed the ONE
          // support/nextpnr/constraints.py file: the openXC7 DDR train-SERDES
          // pins, and every peripheral that mixes in
          // HarborNextpnrPreplaceProvider. The fragments are collected and
          // joined, so a second contributor does not overwrite the first.
          // Nothing is written when no source contributes, which leaves the
          // Makefile --pre-place hook empty.
          final preplacePy = <String>[];

          // openXC7 DDR3 nextpnr helper scripts. Legacy nextpnr-xilinx needs
          // the train SERDES pinned off the dead _SING tile through pre-place
          // and the clocks.py script below. Himbächel has no Python, so it
          // pairs the SERDES during packing and reads the clocks from the XDC.
          var clocksPyWritten = false;
          if (t.vendor == HarborFpgaVendor.openXc7) {
            final ddr = peripherals.whereType<HarborDdr3>().firstOrNull;
            if (ddr != null) {
              if (!t.useHimbaechel) {
                preplacePy.add(t.generateDdrPreplacePy(lanes: ddr.lanes));
                Directory('$path/support/nextpnr').createSync(recursive: true);
                File(
                  '$path/support/nextpnr/show_bels.py',
                ).writeAsStringSync(t.generateDdrShowBelsPy());
              }
              // nextpnr-xilinx does not carry the XDC clock through the
              // PLL/BUFG, so a --pre-pack addClock gives each derived clock
              // its real rate. A missed clock fails the build. Himbächel
              // derives the rates from the cell parameters and takes no
              // Python hooks.
              final coreMhz = _xilinxCoreClkMhz;
              final sourceMhz = _xilinxSourceClkMhz;
              // The script constrains the `ddr_clk` net = the controller
              // LOGIC clock (controllerClk), which is CK/8 at gearRatio 2 and
              // CK/4 at gearRatio 1. Use controllerClkMhz (the realised logic
              // rate), NOT controllerMhz (the SERDES/CLKDIV rate, which stays
              // CK/4). At gearRatio 1 the two are equal, so this is byte-
              // identical for the legacy path.
              final ddrCtrlMhz = xilinxDdr3Clocks?.controllerClkMhz;
              if (!t.useHimbaechel &&
                  coreMhz != null &&
                  sourceMhz != null &&
                  ddrCtrlMhz != null) {
                clocksPyWritten = true;
                Directory('$path/support/nextpnr').createSync(recursive: true);
                File('$path/support/nextpnr/clocks.py').writeAsStringSync(
                  t.generateClockConstraintPy(
                    coreClkMhz: coreMhz,
                    coreClockNet: 'core_clk',
                    sourceClockNet: 'sysosc_clk',
                    sourceClkMhz: sourceMhz,
                    ddrCtrlMhz: ddrCtrlMhz,
                    extraClocks: pllClocks,
                  ),
                );
              }
            }
            if (_hasDdr3ClockTree &&
                !t.useHimbaechel &&
                pllClocks.isNotEmpty &&
                !clocksPyWritten) {
              throw StateError(
                'The clock rates of ${pllClocks.keys.join(', ')} need '
                'support/nextpnr/clocks.py, and a design with a DDR3 clock '
                'tree writes it only with a DDR3 controller and the rates of '
                'its clocks. Use Himbächel or add the controller.',
              );
            }
            if (t.useHimbaechel) {
              // One create_clock for each clock net. A net that the board
              // constraints already time is not timed again.
              final ddrClkMhz = xilinxDdr3Clocks?.controllerClkMhz;
              final xdc = File('$path/$name.${t.constraintExtension}');
              final text = xdc.readAsStringSync();
              final timed = harborXdcClockNets(text);
              final lines = StringBuffer(text);
              for (final e in {
                if (_hasDdr3ClockTree && _xilinxPassthroughMhz != null)
                  'sysosc_clk': _xilinxPassthroughMhz!,
                ..._ddr3TreeClockMhz,
                if (ddr != null && ddrClkMhz != null) 'ddr_clk': ddrClkMhz,
                ...pllClocks,
              }.entries) {
                if (!timed.add(e.key)) continue;
                lines.writeln(
                  'create_clock -period '
                  '${(1000 / e.value).toStringAsFixed(3)} '
                  '[get_nets ${e.key}]',
                );
              }
              xdc.writeAsStringSync(lines.toString());
              _checkClockDomainConstraints(timed);
            } else if (!_hasDdr3ClockTree && pllClocks.isNotEmpty) {
              Directory('$path/support/nextpnr').createSync(recursive: true);
              File(
                '$path/support/nextpnr/pll_clocks.py',
              ).writeAsStringSync(t.generatePllClockConstraintPy(pllClocks));
            }
          } else if (t.vendor == HarborFpgaVendor.vivado) {
            final lines = _vivadoConstraints(
              _peripheralClockMhz(),
              t.clockPortName,
              vivadoRtl,
            );
            final xdc = File('$path/$name.${t.constraintExtension}');
            final split = _vivadoSplitXdc(
              '${xdc.readAsStringSync()}'
              '${lines.isEmpty ? '' : '# BEGIN vivado clock and cdc constraints\n'
                        '${lines.join('\n')}\n'
                        '# END vivado clock and cdc constraints\n'}',
            );
            xdc.writeAsStringSync(split.pre);
            File(
              '$path/${name}_timing.${t.constraintExtension}',
            ).writeAsStringSync(split.timing);
          }

          // Peripheral-contributed pins. The peripheral names its own cells;
          // the part those cells must land on comes down in the context, so a
          // provider can decline a family or a device it has no verified
          // placement for.
          if (!t.useHimbaechel) {
            final preplaceCtx = HarborNextpnrPreplaceContext(
              vendor: t.vendor,
              device: t.device,
              package: t.package,
            );
            for (final p
                in peripherals.whereType<HarborNextpnrPreplaceProvider>()) {
              final fragment = p.nextpnrPreplacePy(preplaceCtx);
              if (fragment == null || fragment.trim().isEmpty) continue;
              preplacePy.add(fragment);
            }
          }

          if (preplacePy.isNotEmpty) {
            Directory('$path/support/nextpnr').createSync(recursive: true);
            File(
              '$path/support/nextpnr/constraints.py',
            ).writeAsStringSync(preplacePy.join('\n'));
          }
        case HarborAsicTarget():
          final plan = t.padPlan;
          if (plan != null) {
            File('$path/chip_top.v').writeAsStringSync(
              harborChipTopVerilog(
                plan: plan,
                library: t.padCells.library,
                coreModule: t.topCell,
                corePorts: _padCorePorts(plan),
                topName: t.flowTop,
              ),
            );
          }
          File('$path/${t.flowTop}.sdc').writeAsStringSync(
            t.generateSdc(
              clockInputs: asicClockInputs,
              asyncResetInputs: asicAsyncResetInputs,
            ),
          );
          File('$path/synth.tcl').writeAsStringSync(
            t.generateYosysTcl(hasBlackboxes: blackboxStubs.isNotEmpty),
          );
          final leaves = <BridgeModule>[];
          _collectLeafModules(this, leaves);
          File('$path/pnr.tcl').writeAsStringSync(
            t.generateOpenroadTcl(
              leafCells: [for (final m in leaves) m.definitionName],
            ),
          );

          // Hierarchical macro scripts
          if (t.isHierarchical) {
            final macroDir = Directory('$path/macros');
            macroDir.createSync(recursive: true);
            for (final macro in t.macros) {
              File(
                '$path/macros/${macro.moduleName}_synth.tcl',
              ).writeAsStringSync(t.generateMacroYosysTcl(macro));
              File(
                '$path/macros/${macro.moduleName}_pnr.tcl',
              ).writeAsStringSync(t.generateMacroOpenroadTcl(macro));
            }
          }

          // KLayout scripts
          final klayout = HarborKlayoutScripts(
            pdkName: t.provider.name,
            topCell: t.flowTop,
            drc: t.klayoutDrc,
            lvsNetlistPath: '${t.flowTop}_final.v',
          );

          final klayoutDir = Directory('$path/klayout');
          klayoutDir.createSync(recursive: true);

          // DEF to GDS conversion
          final lib = t.provider.standardCellLibrary;
          File('$path/klayout/def2gds.py').writeAsStringSync(
            klayout.generateDefToGds(
              defPath: '${t.flowTop}_final.def',
              techLefPath: lib.techLefPath ?? lib.lefPath,
              outputGdsPath: '${t.flowTop}.gds',
            ),
          );

          // GDS merge (if analog blocks present)
          if (t.analogGdsPaths.isNotEmpty) {
            File('$path/klayout/gds_merge.py').writeAsStringSync(
              klayout.generateGdsMerge(
                digitalGdsPath: '${t.flowTop}.gds',
                analogGdsPaths: t.analogGdsPaths,
                outputGdsPath: '${t.flowTop}_merged.gds',
              ),
            );
          }

          // asix runs drc.py when it exists, so write it only with a deck.
          if (t.klayoutDrc != null) {
            File('$path/klayout/drc.py').writeAsStringSync(
              klayout.generateDrc(gdsPath: '${t.flowTop}.gds'),
            );
          }

          // LVS
          File(
            '$path/klayout/lvs.py',
          ).writeAsStringSync(klayout.generateLvs(gdsPath: '${t.flowTop}.gds'));
      }
    }
  }

  /// The status ports that have no pin of [t] on any bit. Throws for a status
  /// port with pins on some bits only, because some flows put the other bits
  /// on any free pin.
  Set<String> _fpgaDroppedStatus(HarborFpgaTarget t) {
    final dropped = <String>{};
    for (final s in _statusPorts) {
      final width = outputs[s]!.width;
      final missing = t.missingPins({s: width});
      if (missing.length == width) {
        dropped.add(s);
      } else if (missing.isNotEmpty) {
        throw StateError(
          'Status port $s of $name has pins on some bits only. Add pins in '
          'the ${t.name} pin map for ${missing.join(', ')} or remove the '
          'others.',
        );
      }
    }
    return dropped;
  }

  /// [sv], the RTL of the SoC module, with the outputs in [ports] changed to
  /// internal nets. Nothing reads the nets, so synthesis removes them.
  String _dropTopOutputs(String sv, Set<String> ports) {
    if (ports.isEmpty) return sv;
    final head = RegExp(
      '^module $name \\(\\n(.*?)\\n\\);\\n',
      multiLine: true,
      dotAll: true,
    ).firstMatch(sv);
    if (head == null) {
      throw StateError('Generated top RTL of $name has no port list.');
    }
    final kept = <String>[];
    final nets = <String>[];
    for (final line in head.group(1)!.split(',\n')) {
      final m = RegExp(r'^output (\w+ )?(\[[^\]]*\] )?(\w+)$').firstMatch(line);
      if (m != null && ports.contains(m.group(3))) {
        nets.add('logic ${m.group(2) ?? ''}${m.group(3)};');
      } else {
        kept.add(line);
      }
    }
    if (nets.length != ports.length) {
      throw StateError('Generated top RTL of $name misses a status output.');
    }
    return sv.replaceRange(
      head.start,
      head.end,
      'module $name (\n${kept.join(',\n')}\n);\n${nets.join('\n')}\n',
    );
  }

  /// The distinct ports of [plan], each checked against a port of this SoC.
  List<HarborPadPort> _padCorePorts(HarborPadPlan plan) {
    void check(String port, int width, Map<String, Logic> dir, String kind) {
      if (dir[port]?.width != width) {
        throw ArgumentError(
          'Pad port $port is not a $width bit $kind of $definitionName',
        );
      }
    }

    final ports = <HarborPadPort>[];
    for (final pad in plan.all) {
      final p = pad.port;
      if (p == null || ports.contains(p)) continue;
      ports.add(p);
      switch (p.kind) {
        case HarborPadKind.input || HarborPadKind.clockInput:
          check(p.name, p.width, inputs, 'input');
        case HarborPadKind.output:
          check(p.name, p.width, outputs, 'output');
        case HarborPadKind.bidir:
          check(p.outputName!, p.width, outputs, 'output');
          check(p.outputEnable!, p.width, outputs, 'output');
          check(p.inputName!, p.width, inputs, 'input');
        case _:
          check(p.name, p.width, {...inputs, ...outputs, ...inOuts}, 'port');
      }
    }
    final covered = <String>{
      for (final p in ports)
        if (p.kind == HarborPadKind.bidir) ...[
          p.outputName!,
          p.outputEnable!,
          p.inputName!,
        ] else
          p.name,
    };
    for (final port in [...inputs.keys, ...outputs.keys, ...inOuts.keys]) {
      if (!covered.contains(port) && !_statusPorts.contains(port)) {
        throw ArgumentError(
          'Port $port of $definitionName has no pad in the pad plan',
        );
      }
    }
    return ports;
  }

  /// Generates Verilog blackbox stubs for all SystemVerilog leaf modules.
  ///
  /// These are hard IP blocks (SRAM macros, PLLs, etc.) that have no
  /// ROHD-generated definition. The stubs let Yosys recognize the
  /// module interfaces during synthesis.
  String _generateBlackboxStubs() {
    final leafModules = <BridgeModule>[];
    _collectLeafModules(this, leafModules);
    if (leafModules.isEmpty) return '';

    final buf = StringBuffer();
    buf.writeln('// Auto-generated blackbox stubs for synthesis');
    final seen = <String>{};
    for (final mod in leafModules) {
      if (!seen.add(mod.definitionName)) continue;

      buf.writeln('(* blackbox *)');
      buf.write('module ${mod.definitionName}(');

      final ports = <String>[];
      for (final entry in mod.inputs.entries) {
        final w = entry.value.width;
        ports.add(
          w > 1 ? 'input [${w - 1}:0] ${entry.key}' : 'input ${entry.key}',
        );
      }
      for (final entry in mod.outputs.entries) {
        final w = entry.value.width;
        ports.add(
          w > 1 ? 'output [${w - 1}:0] ${entry.key}' : 'output ${entry.key}',
        );
      }
      buf.writeln(ports.join(', '));
      buf.writeln(');');
      buf.writeln('endmodule');
      buf.writeln();
    }
    return buf.toString();
  }

  static void _collectLeafModules(Module mod, List<BridgeModule> result) {
    if (mod is BridgeModule && mod.isSystemVerilogLeaf) {
      result.add(mod);
    }
    for (final sub in mod.subModules) {
      _collectLeafModules(sub, result);
    }
  }
}

class _PeripheralEntry {
  final BridgeModule module;
  final BusAddressRange addressRange;

  /// Clock domain this peripheral was wired to, or null for the default. Kept
  /// so a sim model can be ticked on the domain its peripheral actually runs
  /// on rather than assuming the primary.
  final String? clockDomainName;

  /// Fabric timeout of this peripheral, or null for the SoC default.
  final int? busTimeoutCycles;

  const _PeripheralEntry({
    this.busTimeoutCycles,
    required this.module,
    required this.addressRange,
    this.clockDomainName,
  });
}

/// A secondary bus slave of an already-registered peripheral (see
/// [HarborSoC.addPeripheralSlave]): another decoder slot only, no dtNode/clock.
class _SecondarySlave {
  final BridgeModule module;
  final String busInterfaceName;
  final BusAddressRange addressRange;

  const _SecondarySlave({
    required this.module,
    required this.busInterfaceName,
    required this.addressRange,
  });
}

class _MasterEntry {
  final BridgeModule module;
  final String busInterfaceName;

  /// The clock domain of the master, or null for the fabric domain.
  final String? clockDomainName;
  final bool pipeline;

  /// The fabric channel this master lives on.
  final String channel;

  /// Memory port flag, or null to pick from the interface class.
  final bool? memory;

  /// Most requests in flight, or null for the fabric default.
  final int? outstanding;

  /// Read channel at a slave with more than one, or null for the default.
  final int? readChannel;

  /// AXI4 exclusive slots, as in [HarborFabricMaster.exclusiveIds].
  final int? exclusiveIds;

  /// Real-time flag, as in [HarborFabricMaster.realtime].
  final bool realtime;

  /// Write stall flag, as in [HarborFabricMaster.writeStallFree].
  final bool writeStallFree;

  /// Address ranges the master must reach, or null for no check.
  final List<BusAddressRange>? targetRanges;

  /// Address ranges where the master issues bursts, or null for none.
  final List<BusAddressRange>? burstRanges;

  /// The channel reaches only the slaves that overlap [targetRanges].
  final bool reachTargetsOnly;

  /// The master takes the hard reset and a guard on its port.
  final bool hardReset;

  /// The memory port flag: [memory], else true for a full AXI4 port.
  bool get isMemoryPort =>
      memory ?? module.interface(busInterfaceName).interface is Axi4Interface;

  const _MasterEntry({
    required this.module,
    required this.busInterfaceName,
    this.clockDomainName,
    this.pipeline = false,
    this.channel = 'primary',
    this.memory,
    this.outstanding,
    this.readChannel,
    this.exclusiveIds,
    this.realtime = false,
    this.writeStallFree = false,
    this.targetRanges,
    this.burstRanges,
    this.reachTargetsOnly = false,
    this.hardReset = false,
  });
}

/// The definition names of the [HarborPreferBlockRam] modules that prefer
/// block RAM, of the [HarborPreserveRegisters] modules and of the
/// [HarborKeepFdre] modules under the built module [top]. The synthesis script finds a module by this name, so a
/// marked module must reserve its definition name. Otherwise this throws.
({List<String> blockRam, List<String> preserve, List<String> keepFdre})
harborSynthesisMarks(Module top) {
  final blockRam = <String>{};
  final preserve = <String>{};
  final keepFdre = <String>{};
  void walk(Module m) {
    final ram = m is HarborPreferBlockRam;
    final keep = m is HarborPreserveRegisters;
    final fdre = m is HarborKeepFdre;
    if ((ram || keep || fdre) && !m.reserveDefinitionName) {
      throw StateError(
        '${m.name} is marked for synthesis but does not reserve its '
        'definition name ${m.definitionName}, so the script cannot find it.',
      );
    }
    if (ram && (m as HarborPreferBlockRam).preferBlockRam) {
      blockRam.add(m.definitionName);
    }
    if (keep) preserve.add(m.definitionName);
    if (fdre) keepFdre.add(m.definitionName);
    m.subModules.forEach(walk);
  }

  walk(top);
  return (
    blockRam: blockRam.toList(),
    preserve: preserve.toList(),
    keepFdre: keepFdre.toList(),
  );
}

// A time in ns: [at] when it is known, else at most [atMost], else not known.
typedef _DocTime = ({double? at, double? atMost});
