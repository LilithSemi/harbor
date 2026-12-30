import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../soc/target.dart';
import '../blackbox/ice40/ice40.dart';
import '../blackbox/cyclone4/cyclone4.dart';
import '../blackbox/ecp5/ecp5.dart';
import '../blackbox/xilinx/xilinx.dart';
import '../util/pretty_string.dart';
import 'cdc.dart' show harborSimPowerUp;

/// Configuration for a clock domain.
///
/// Describes the desired frequency and relationship to a source
/// clock. Used by [HarborClockGenerator] to select the appropriate PLL
/// primitive for the target device.
/// Clock rate mode.
sealed class HarborClockRate {
  const HarborClockRate();
}

/// Fixed clock rate: single frequency, no dynamic scaling.
class HarborFixedClockRate extends HarborClockRate {
  /// Frequency in Hz.
  final int frequency;

  const HarborFixedClockRate(this.frequency);

  @override
  String toString() => '${(frequency / 1e6).toStringAsFixed(1)} MHz';
}

/// Dynamic clock rate: supports frequency scaling between min and max.
///
/// Used for DVFS (Dynamic Voltage and Frequency Scaling) / turbo mode.
/// The PLL must support runtime reconfiguration, or multiple PLLs
/// with clock muxing are used.
class HarborDynamicClockRate extends HarborClockRate {
  /// Minimum frequency in Hz (power-saving mode).
  final int minFrequency;

  /// Maximum frequency in Hz (turbo/boost mode).
  final int maxFrequency;

  /// Default/nominal frequency in Hz.
  final int nominalFrequency;

  /// Frequency steps available between min and max.
  /// Empty means continuously variable (PLL-dependent).
  final List<int> steps;

  const HarborDynamicClockRate({
    required this.minFrequency,
    required this.maxFrequency,
    required this.nominalFrequency,
    this.steps = const [],
  });

  /// All available frequencies (min, steps, max).
  List<int> get allFrequencies {
    if (steps.isEmpty) return [minFrequency, nominalFrequency, maxFrequency];
    return [minFrequency, ...steps, maxFrequency];
  }

  @override
  String toString() =>
      '${(minFrequency / 1e6).toStringAsFixed(0)}-'
      '${(maxFrequency / 1e6).toStringAsFixed(0)} MHz '
      '(nom ${(nominalFrequency / 1e6).toStringAsFixed(0)} MHz)';
}

/// The root of a related clock domain and the exact ratio of its rate to the
/// rate of the root: `rate = root rate * mul / div`, with `mul` and `div`
/// coprime.
typedef HarborClockRatio = ({String root, int mul, int div});

/// Where the clock of a [HarborClockConfig] comes from.
enum HarborClockSource {
  /// A PLL or MMCM of the clock generator, or the input clock itself.
  pll,

  /// The separate core PLL beside the Xilinx DDR3 clock tree. The SoC needs an
  /// `xilinxDdr3Tree`.
  ddr3Core,

  /// The controller clock of the DDR3 clock tree, which is also the `ddr_clk`
  /// of the DDR3 controller. The rate of the config must be its real rate.
  ddr3Controller,
}

/// Configuration for a clock domain.
///
/// Describes the desired frequency (fixed or dynamic) and relationship
/// to a source clock. Used by [HarborClockGenerator] to select the appropriate
/// PLL primitive for the target device.
class HarborClockConfig with HarborPrettyString {
  /// Human-readable name for this clock domain.
  final String name;

  /// Clock rate: fixed or dynamic.
  final HarborClockRate rate;

  /// Source clock frequency in Hz (input to PLL).
  final int? sourceFrequency;

  /// Whether this is the primary clock (not derived from a PLL).
  final bool isPrimary;

  /// Force a real PLL even when [frequency] equals [sourceFrequency].
  ///
  /// Normally a 1:1 ratio short-circuits to the raw input clock (a 1:1 PLL is
  /// pointless and costs a hard PLL block). But an ECP5 DDR PHY needs its edge
  /// clock (ECLK) to come from a PLL output (CLKOP): nextpnr only assigns the
  /// dedicated ECLK network to a PLL/clock-tree source, not a raw I/O pad, so a
  /// raw-pad-fed ECLKSYNCB fails to route ("no route found" for the edge-clock
  /// source). Setting this on the same-rate DDR domain makes the generator emit
  /// a CLKOP at the source rate on a real clock network, the litex ECP5DDRPHY
  /// structure. Ignored when [isPrimary].
  final bool forcePll;

  /// Optional CLKOS secondary clock derived from the same PLL as this domain.
  ///
  /// When set, this domain is the PLL primary (CLKOP) and the named secondary
  /// is a CLKOS output off the same VCO, sharing one EHXPLLL and one LOCK and
  /// saving a PLL block. A second EHXPLLL once failed to lock in River's
  /// OrangeCrab r0.2 work, but a ULX3S build runs three off one pin, so that
  /// was one site, not the ECP5.
  ///
  /// The VCO is `frequency * CLKOP_DIV` and must be an integer multiple of the
  /// secondary frequency (e.g. 144*4 = 576 MHz, 576/24 = 24), unless
  /// [tolerancePpm] authorises an approximate pair. The generator emits both
  /// domains, see [HarborClockGenerator.createDomainWithSecondary].
  final ({String name, int frequency, int tolerancePpm})? coClkosSecondary;

  /// Where the clock of this domain comes from. See [HarborClockSource].
  final HarborClockSource source;

  /// Allowed error of the achieved frequency, in parts per million. 0 (the
  /// default) demands an exact PLL solution. A pixel clock may set this.
  /// System and memory clocks keep 0.
  final int tolerancePpm;

  /// The domain this domain is related to and the ratio of the rates, or null.
  /// See [HarborClockConfig.related].
  final ({String relatedTo, int mul, int div})? relation;

  const HarborClockConfig({
    required this.name,
    required this.rate,
    this.sourceFrequency,
    this.isPrimary = false,
    this.forcePll = false,
    this.coClkosSecondary,
    this.source = HarborClockSource.pll,
    this.tolerancePpm = 0,
    this.relation,
  });

  /// A domain at exactly `rate of relatedTo * mul / div`, on the same PLL as
  /// [relatedTo]. [relatedTo] can be a related domain too. The SoC resolves
  /// the chain to its root with [resolveRelated] and builds one PLL for the
  /// root and all domains related to it.
  static HarborClockConfig related(
    String name, {
    required String relatedTo,
    required int mul,
    required int div,
  }) {
    if (mul < 1 || div < 1) {
      throw ArgumentError(
        'related clock "$name": mul ($mul) and div ($div) must be 1 or more',
      );
    }
    return HarborClockConfig(
      name: name,
      rate: const HarborFixedClockRate(0),
      relation: (relatedTo: relatedTo, mul: mul, div: div),
    );
  }

  /// Resolves each related config of [configs] to its group root. Returns
  /// [configs] in the same order, with each related config at its exact rate
  /// and with the source rate of its root, and the ratio of each related
  /// domain to its root.
  ///
  /// Throws [ArgumentError] for an unknown parent, a cycle, a root that is
  /// not a fixed rate, or a rate that is not a whole number of Hz.
  static ({
    List<HarborClockConfig> configs,
    Map<String, HarborClockRatio> ratios,
  })
  resolveRelated(List<HarborClockConfig> configs) {
    final byName = {for (final c in configs) c.name: c};
    final ratios = <String, HarborClockRatio>{};
    final out = <HarborClockConfig>[];
    for (final c in configs) {
      final rel = c.relation;
      if (rel == null) {
        out.add(c);
        continue;
      }
      var mul = 1;
      var div = 1;
      var at = c;
      final seen = <String>{c.name};
      for (var r = at.relation; r != null; r = at.relation) {
        final parent = byName[r.relatedTo];
        if (parent == null) {
          throw ArgumentError(
            'related clock "${c.name}": parent "${r.relatedTo}" is not a '
            'clock domain of this list',
          );
        }
        if (!seen.add(parent.name)) {
          throw ArgumentError(
            'related clock "${c.name}": the chain ${seen.join(' -> ')} -> '
            '${parent.name} is a cycle',
          );
        }
        mul *= r.mul;
        div *= r.div;
        final g = mul.gcd(div);
        mul ~/= g;
        div ~/= g;
        at = parent;
      }
      final root = at;
      if (root.isDynamic) {
        throw ArgumentError(
          'related clock "${c.name}": root "${root.name}" has a dynamic rate',
        );
      }
      final num = root.frequency * mul;
      if (num % div != 0) {
        throw ArgumentError(
          'related clock "${c.name}": ${root.frequency} Hz * $mul / $div is '
          'not a whole number of Hz, so the rate is not exact',
        );
      }
      ratios[c.name] = (root: root.name, mul: mul, div: div);
      out.add(
        HarborClockConfig(
          name: c.name,
          rate: HarborFixedClockRate(num ~/ div),
          sourceFrequency:
              root.sourceFrequency ?? (root.isPrimary ? root.frequency : null),
          relation: rel,
        ),
      );
    }
    return (configs: out, ratios: ratios);
  }

  /// Convenience factory for fixed-frequency clocks.
  static HarborClockConfig fixed({
    required String name,
    required int frequency,
    int? sourceFrequency,
    bool isPrimary = false,
    bool forcePll = false,
    int tolerancePpm = 0,
  }) => HarborClockConfig(
    name: name,
    rate: HarborFixedClockRate(frequency),
    sourceFrequency: sourceFrequency,
    isPrimary: isPrimary,
    forcePll: forcePll,
    tolerancePpm: tolerancePpm,
  );

  /// Convenience factory for dynamic-frequency clocks.
  static HarborClockConfig dynamic_({
    required String name,
    required int minFrequency,
    required int maxFrequency,
    required int nominalFrequency,
    List<int> steps = const [],
    int? sourceFrequency,
    bool isPrimary = false,
  }) => HarborClockConfig(
    name: name,
    rate: HarborDynamicClockRate(
      minFrequency: minFrequency,
      maxFrequency: maxFrequency,
      nominalFrequency: nominalFrequency,
      steps: steps,
    ),
    sourceFrequency: sourceFrequency,
    isPrimary: isPrimary,
  );

  /// The nominal/default frequency in Hz.
  int get frequency {
    final hz = switch (rate) {
      HarborFixedClockRate(:final frequency) => frequency,
      HarborDynamicClockRate(:final nominalFrequency) => nominalFrequency,
    };
    if (hz == 0 && relation != null) {
      throw StateError(
        'related clock "$name" has no rate until resolveRelated resolves it',
      );
    }
    return hz;
  }

  /// Whether this clock supports dynamic frequency scaling.
  bool get isDynamic => rate is HarborDynamicClockRate;

  /// Period in nanoseconds at nominal frequency.
  double get periodNs => 1e9 / frequency;

  /// Frequency in MHz at nominal frequency.
  double get frequencyMhz => frequency / 1e6;

  @override
  String toString() => switch ((rate, relation)) {
    (HarborFixedClockRate(frequency: 0), final r?) =>
      'HarborClockConfig($name, ${r.relatedTo} * ${r.mul} / ${r.div})',
    _ => 'HarborClockConfig($name, ${frequencyMhz.toStringAsFixed(1)} MHz)',
  };

  @override
  String toPrettyString([
    HarborPrettyStringOptions options = const HarborPrettyStringOptions(),
  ]) {
    final p = options.prefix;
    final c = options.childPrefix;
    final buf = StringBuffer('${p}HarborClockConfig(\n');
    buf.writeln('${c}name: $name,');
    buf.writeln('${c}rate: $rate,');
    if (sourceFrequency != null) {
      buf.writeln('${c}source: $sourceFrequency Hz,');
    }
    if (isPrimary) buf.writeln('${c}primary,');
    if (source != HarborClockSource.pll) {
      buf.writeln('${c}clockSource: ${source.name},');
    }
    if (relation case final r?) {
      buf.writeln('${c}relatedTo: ${r.relatedTo} * ${r.mul} / ${r.div},');
    }
    buf.write('$p)');
    return buf.toString();
  }
}

/// A resolved clock domain with actual Logic signals.
///
/// Created by [HarborClockGenerator] after selecting the appropriate
/// PLL for the target.
class HarborClockDomain {
  /// The configuration this domain was created from.
  final HarborClockConfig config;

  /// The clock signal.
  final Logic clk;

  /// The input of the global buffer that makes [clk], or null when the
  /// target has no such buffer. Use it to drive another buffer of the same
  /// clock, such as a clock gate.
  final Logic? bufferInput;

  /// The reset signal (active high).
  final Logic reset;

  /// Whether the PLL has locked (null if no PLL used).
  final Logic? locked;

  /// Frequency select input for dynamic clocking.
  ///
  /// Only present when [HarborClockConfig.isDynamic] is true. Write to this
  /// signal to change the operating frequency at runtime.
  /// The encoding is target-specific (e.g., PLL divider values).
  final Logic? frequencySelect;

  /// Top-level input port this domain is driven by under [HarborSimTarget],
  /// or null when it has none.
  ///
  /// A simulation has no PLL, so a derived domain becomes its own input clock
  /// for the harness to drive. A domain that already runs at the source rate
  /// is the source clock, with NO port of its own; a harness that assumed one
  /// would bind a port that does not exist.
  final String? simPort;

  /// The achieved frequency in Hz when a PLL tolerance was used, else null.
  final double? achievedFrequencyHz;

  /// The named net of the Xilinx MMCM clock and the rate it really runs at,
  /// or null when the domain was not asked to name it.
  final ({String net, double hz})? pllClock;

  const HarborClockDomain({
    required this.config,
    required this.clk,
    required this.reset,
    this.bufferInput,
    this.locked,
    this.frequencySelect,
    this.simPort,
    this.achievedFrequencyHz,
    this.pllClock,
  });

  /// The domain name.
  String get name => config.name;

  /// The nominal frequency in Hz.
  int get frequency => config.frequency;

  /// Whether this domain supports dynamic frequency scaling.
  bool get isDynamic => config.isDynamic;
}

/// What the reset of a clock domain waits for after the input reset.
class HarborResetWait {
  /// The PLL lock output, such as `sys_pll LOCK`, or null when the reset does
  /// not wait for a lock.
  final String? lock;

  /// The cycles of the input clock that the lock timer counts, or 0 for no
  /// timer. With [lock], the reset releases on the lock or at the timer end,
  /// whichever comes first.
  final int timerCycles;

  /// True when the timer starts after the input reset releases, through its
  /// own synchronizer. Else it starts at power-up.
  final bool timerAfterReset;

  /// The cycles of [afterLockClock] that the reset holds after [lock] rises,
  /// or 0.
  final int afterLockCycles;

  /// The domain whose clock counts [afterLockCycles], or empty.
  final String afterLockClock;

  const HarborResetWait({
    this.lock,
    this.timerCycles = 0,
    this.timerAfterReset = false,
    this.afterLockCycles = 0,
    this.afterLockClock = '',
  });

  /// The reset waits only for the input reset.
  static const none = HarborResetWait();
}

/// The reset of one clock domain, as [HarborClockGenerator] built it.
class HarborDomainResetInfo {
  /// The extra wait of the reset.
  final HarborResetWait wait;

  /// The flops on the domain clock that release the reset, or 0 when the
  /// domain takes the input reset with no synchronizer.
  final int syncStages;

  /// True when the soft reset request also asserts the reset.
  final bool softReset;

  const HarborDomainResetInfo({
    required this.wait,
    required this.syncStages,
    required this.softReset,
  });
}

/// Generates clock domains using target-appropriate PLL primitives.
///
/// For primary clocks (no PLL needed), passes through the input.
/// For derived clocks, instantiates the correct PLL blackbox based
/// on the [HarborDeviceTarget].
///
/// ```dart
/// final gen = HarborClockGenerator(
///   parent: soc,
///   inputClk: soc.port('clk').port,
///   inputReset: soc.port('reset').port,
///   target: HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
/// );
///
/// final sysDomain = gen.createDomain(HarborClockConfig(
///   name: 'sys',
///   frequency: 48000000,
///   sourceFrequency: 12000000,
/// ));
///
/// // sysDomain.clk is now driven by an SB_PLL40_CORE
/// ```
class HarborClockGenerator {
  /// Parent module to add PLL submodules into.
  final BridgeModule parent;

  /// Input clock signal.
  final Logic inputClk;

  /// Input reset signal.
  final Logic inputReset;

  /// The target device (determines which PLL primitive to use).
  final HarborDeviceTarget? target;

  /// A software reset request, or null for none. Every domain reset asserts
  /// while it is high, in addition to [inputReset] and the PLL lock. The
  /// request is not in [hardResetOf].
  final Logic? softReset;

  /// The reset pin and the power-on reset without the other parts of
  /// [inputReset], or null when [inputReset] has no other parts.
  final Logic? pinReset;

  /// The global-buffered copy of [inputClk], or null for none. A domain that
  /// passes the input clock through runs on this net when it is set. The Xilinx
  /// SoC sets it, since a clock from a pad needs a BUFG there.
  Logic? bufferedInputClk;

  /// The input of the global buffer that drives [bufferedInputClk]. A domain
  /// that runs on [bufferedInputClk] takes it as its
  /// [HarborClockDomain.bufferInput].
  Logic? bufferedInputSource;

  final List<HarborClockDomain> _domains = [];
  final Map<Logic, Logic> _hardResets = {};
  final Map<Logic, ({Logic clk, Logic? hold, String name})> _pinSources = {};
  final Map<Logic, Logic> _pinResets = {};
  final Set<Logic> _directResets = {};
  final Map<Logic, ({Logic hold, Logic release})> _resetBranchSources = {};
  var _inputResetDirect = false;

  /// Whether logic takes [inputReset] other than through a domain reset
  /// synchronizer. When false, [inputReset] asserts each reset at once and
  /// releases it through two flops on the clock of that reset.
  bool get inputResetDirect => _inputResetDirect;

  /// The inputs of a [HarborRegisteredResetBranch] for [domain]: the
  /// immediate reset source and the stage before the final release flop.
  ({Logic hold, Logic release})? resetBranchSource(HarborClockDomain domain) =>
      _resetBranchSources[domain.reset];

  /// Like [resetBranchSource], for a [reset] that this generator re-timed,
  /// such as a [hardResetOf] result. Null for any other signal.
  ({Logic hold, Logic release})? resetBranchSourceOf(Logic reset) =>
      _resetBranchSources[reset];

  HarborClockGenerator({
    required this.parent,
    required this.inputClk,
    required this.inputReset,
    this.target,
    this.softReset,
    this.pinReset,
    this.lockTimerCycles = defaultLockTimerCycles,
  }) : _lockTimerBit = lockTimerCycles.bitLength - 1 {
    if (lockTimerCycles < 2 || lockTimerCycles & (lockTimerCycles - 1) != 0) {
      throw ArgumentError.value(
        lockTimerCycles,
        'lockTimerCycles',
        'must be a power of two of at least 2',
      );
    }
    if (lockTimerCycles != defaultLockTimerCycles &&
        target is! HarborSimTarget) {
      throw ArgumentError.value(
        lockTimerCycles,
        'lockTimerCycles',
        'only a HarborSimTarget test build takes a lock timer other than '
            '$defaultLockTimerCycles',
      );
    }
  }

  /// The flops on the domain clock that release a domain reset.
  static const int resetSyncStages = 2;

  /// The cycles of the input clock that a PLL lock timer counts by default.
  static const int defaultLockTimerCycles = 1 << 17;

  /// The cycles of the input clock that a PLL lock timer counts. Only a test
  /// sets a value other than [defaultLockTimerCycles].
  final int lockTimerCycles;

  final int _lockTimerBit;

  final Map<String, HarborDomainResetInfo> _resetInfo = {};

  /// The reset of each created domain, by domain name.
  Map<String, HarborDomainResetInfo> get resetInfo =>
      Map.unmodifiable(_resetInfo);

  /// The reset of [domain] without the software reset request: its reset
  /// source and PLL lock, with the same re-timing. It is the reset of
  /// [domain] when the generator has no [softReset].
  Logic hardResetOf(HarborClockDomain domain) =>
      _hardResets[domain.reset] ?? domain.reset;

  /// The reset of [domain] from [pinReset] and the PLL lock only, with the
  /// same re-timing. The first call for a domain builds it. It is
  /// [hardResetOf] when there is no [pinReset].
  Logic pinResetOf(HarborClockDomain domain) {
    final pin = pinReset;
    if (pin == null) return hardResetOf(domain);
    if (_directResets.contains(domain.reset)) return pin;
    final src = _pinSources[domain.reset];
    if (src == null) return hardResetOf(domain);
    final hold = src.hold;
    return _pinResets[domain.reset] ??= _retimed(
      src.clk,
      hold == null ? pin : pin | hold,
      '${src.name}Pin',
    );
  }

  /// All created clock domains.
  List<HarborClockDomain> get domains => List.unmodifiable(_domains);

  /// Builds a domain reset that asserts on [inputReset] or [hold]: assertion
  /// is asynchronous (the pipe clears at once, so it holds even before the
  /// domain clock runs) and no signal of another domain reaches the reset users. Deassertion is re-timed through a two-flop synchronizer clocked in the
  /// domain. This avoids recovery/removal hazards when the source (input
  /// reset, power-on reset, or PLL lock) releases asynchronously to [domClk].
  /// The pipe clears at once while the reset source is high, also with no clock
  /// edge, and shifts in ones after it falls, so reset releases two clean
  /// domain edges later. Thus a [HarborRegisteredResetBranch] on the pipe
  /// sees each pulse that the domain reset sees. FPGA
  /// flops power up to zero (reset asserted), and on ASIC the externally
  /// held reset clears the pipe within two edges regardless of power-up
  /// state.
  /// [wait] tells what [hold] is, and a [hold] needs one.
  Logic _domainReset(
    Logic domClk,
    Logic? hold,
    String name, {
    HarborResetWait? wait,
  }) {
    if ((hold == null) != (wait == null)) {
      throw StateError('the reset hold of domain "$name" needs a wait fact');
    }
    return _domainResetOf(
      domClk,
      hold == null ? inputReset : inputReset | hold,
      name,
      hold: hold,
      wait: wait ?? HarborResetWait.none,
    );
  }

  // With [pin], [pinResetOf] can build the reset again from [pinReset] and
  // [hold].
  Logic _domainResetOf(
    Logic domClk,
    Logic assertSrc,
    String name, {
    required HarborResetWait wait,
    Logic? hold,
    bool pin = true,
  }) {
    _resetInfo[name] = HarborDomainResetInfo(
      wait: wait,
      syncStages: resetSyncStages,
      softReset: softReset != null,
    );
    final soft = softReset;
    final full = _retimed(
      domClk,
      soft == null ? assertSrc : assertSrc | soft,
      name,
    );
    if (soft != null) {
      _hardResets[full] = _retimed(domClk, assertSrc, '${name}Hard');
    }
    if (pin) _pinSources[full] = (clk: domClk, hold: hold, name: name);
    return full;
  }

  Logic _retimed(Logic domClk, Logic assertSrc, String name) {
    final pipe = Logic(name: '${name}RstSync', width: resetSyncStages);
    Sequential(
      domClk,
      [
        pipe < [pipe[0], Const(1)].concat(),
      ],
      reset: assertSrc,
      asyncReset: true,
    );
    harborSimPowerUp(domClk, [pipe], value: 0);
    final result = (~pipe[1]).named('${name}Reset');
    _resetBranchSources[result] = (hold: assertSrc, release: pipe[0]);
    return result;
  }

  /// Creates a clock domain.
  ///
  /// If [HarborClockConfig.isPrimary] is true, passes through the input clock.
  /// Otherwise, instantiates a PLL for the target device.
  /// Creates a domain driven by an already-generated [providedClk] (e.g. a
  /// spare CLKOUT of another MMCM's clock tree) instead of instantiating a
  /// dedicated PLL/MMCM. The domain reset is re-synchronised into [providedClk]
  /// exactly like [createDomain]. Used to run the core off the shared Xilinx
  /// DDR3-fast clock tree on a single-oscillator board, where a second MMCM on
  /// the raw clock pin cannot share the pin's one dedicated clock route.
  HarborClockDomain createDomainFromClock(
    HarborClockConfig config,
    Logic providedClk, {
    Logic? bufferInput,
    Logic? locked,
    Logic? hardReset,
  }) {
    // Reset hold until the providing PLL is up, BELT-AND-SUSPENDERS: release on
    // (PLL LOCKED) OR (a fixed fallback timer expires), whichever comes first.
    // The openXC7 flow gates on PLL LOCKED, but whether
    // LOCKED physically reaches the fabric is PLACEMENT-DEPENDENT on openXC7's
    // lenient router (some netlists route it, some silently do not. A pure
    // LOCKED gate then hangs that build in reset forever even though the clock
    // is fine). So ALSO run an 18-bit counter (131072 cycles, ~1.3 ms at 100 MHz,
    // comfortably past the ~100 us lock) on the RAW input clock (stable once the
    // clock pin's IOSTANDARD matches its bank. A clock pin in a DDR3 1.35 V bank
    // MUST be SSTL135, not LVCMOS33): if LOCKED never arrives, the timer releases
    // anyway. The release is re-synchronised onto [providedClk]. No counter reset.
    // The FPGA INIT=0 power-up value initialises it.
    final lockCnt = Logic(
      name: '${config.name}_provLockCnt',
      width: _lockTimerBit + 1,
    );
    // A target that is not an FPGA has no defined power-up value, so the
    // timer takes the hard reset there, with a synchronized release.
    final timerReset = target is HarborFpgaTarget
        ? null
        : _retimed(inputClk, inputReset, '${config.name}Timer');
    Sequential(inputClk, reset: timerReset, [
      If(~lockCnt[_lockTimerBit], then: [lockCnt < lockCnt + 1]),
    ]);
    final timerHold = ~lockCnt[_lockTimerBit];
    // Assert while NOT-locked AND timer-not-expired => release on LOCKED or timer.
    final lockHold = locked != null ? (~locked & timerHold) : timerHold;
    // [hardReset] holds the domain whatever the lock state.
    final assertSrc = (hardReset != null ? (lockHold | hardReset) : lockHold)
        .named('${config.name}_provResetHold');
    // [inputReset] (the raw-pin POR counter) is intentionally NOT mixed in
    // unless the caller passes [hardReset]: the timer above already covers
    // power-up, and dropping it lets that POR counter DCE so the raw pin feeds
    // ONLY the PLL.
    // With [hardReset], the lock hold asserts the reset only through the pipe
    // clear. Thus no timed path goes from the timer into the reset users.
    final domain = HarborClockDomain(
      config: config,
      clk: providedClk,
      bufferInput: bufferInput,
      reset: _domainResetOf(
        providedClk,
        assertSrc,
        config.name,
        hold: lockHold,
        wait: HarborResetWait(
          lock: locked == null ? null : _lockName(locked),
          timerCycles: lockTimerCycles,
          timerAfterReset: timerReset != null,
        ),
        pin: identical(hardReset, inputReset),
      ),
      locked: locked,
    );
    _domains.add(domain);
    return domain;
  }

  HarborClockDomain createDomain(
    HarborClockConfig config, {
    bool namePllClock = false,
  }) {
    final passClk = bufferedInputClk ?? inputClk;
    if (config.isPrimary) {
      final domain = HarborClockDomain(
        config: config,
        clk: passClk,
        bufferInput: bufferedInputClk == null ? null : bufferedInputSource,
        reset: _domainReset(passClk, null, config.name),
      );
      _domains.add(domain);
      return domain;
    }

    final sourceFreq = config.sourceFrequency;
    if (sourceFreq == null) {
      throw ArgumentError(
        'Non-primary clock "${config.name}" requires sourceFrequency',
      );
    }

    // No frequency change: pass the source clock through directly. A 1:1 PLL
    // is pointless, costs a hard PLL block, and on iCE40 conflicts with placing
    // the clock-input pad. EXCEPTION: [forcePll] keeps the PLL even at 1:1
    // (the ECP5 DDR edge clock must be a PLL/CLKOP source, not a raw pad, for
    // nextpnr to assign the dedicated ECLK network).
    if (config.frequency == sourceFreq && !config.forcePll) {
      final domain = HarborClockDomain(
        config: config,
        clk: passClk,
        bufferInput: bufferedInputClk == null ? null : bufferedInputSource,
        reset: _domainReset(passClk, null, config.name),
      );
      _domains.add(domain);
      return domain;
    }

    final t = target;
    if (t == null) {
      // No target: just pass through (simulation mode)
      final domain = HarborClockDomain(
        config: config,
        clk: inputClk,
        reset: _domainReset(inputClk, null, config.name),
      );
      _domains.add(domain);
      return domain;
    }

    switch (t) {
      case HarborFpgaTarget():
        return _createFpgaPll(config, sourceFreq, t, namePllClock);
      case HarborAsicTarget():
        return _createAsicPll(config, sourceFreq);
      case HarborSimTarget():
        return _createSimClock(config);
    }
  }

  /// Verilator has no PLL to instantiate, so each derived domain becomes its
  /// OWN top-level input port that the generated C++ clock wheel drives at
  /// [HarborClockConfig.frequency].
  ///
  /// Passing the source clock through instead would be simpler, but it would
  /// collapse every domain onto one clock and quietly turn all the
  /// clock-crossing logic synchronous, which is precisely the logic a
  /// simulator is worth having for. Separate ports keep the crossings real.
  HarborClockDomain _createSimClock(HarborClockConfig config) {
    final portName = '${config.name}_clk';
    parent.createPort(portName, PortDirection.input);
    final domClk = parent.input(portName);
    final domain = HarborClockDomain(
      config: config,
      clk: domClk,
      // No LOCKED to wait on: the harness supplies a running clock from the
      // first tick, so the domain leaves reset off the shared input reset.
      reset: _domainReset(domClk, null, config.name),
      simPort: portName,
    );
    _domains.add(domain);
    return domain;
  }

  HarborClockDomain _createFpgaPll(
    HarborClockConfig config,
    int sourceFreq,
    HarborFpgaTarget fpga,
    bool namePllClock,
  ) {
    switch (fpga.vendor) {
      case HarborFpgaVendor.ice40:
        return _createIce40Pll(config, sourceFreq);
      case HarborFpgaVendor.ecp5:
        return _createEcp5Pll(config, sourceFreq);
      case HarborFpgaVendor.vivado:
      case HarborFpgaVendor.openXc7:
        return _createXilinxPll(config, sourceFreq, namePllClock: namePllClock);
      case HarborFpgaVendor.cyclone4:
        return _createCyclone4Group(
          config.name,
          [(config: config, mul: 1, div: 1)],
          sourceFreq,
          namePllClock,
        ).single;
    }
  }

  HarborClockDomain _createIce40Pll(HarborClockConfig config, int sourceFreq) {
    // Calculate PLL dividers
    // fout = (fin * (DIVF + 1)) / ((DIVR + 1) * (1 << DIVQ))
    final (divr, divf, divq) = calculateDividers(sourceFreq, config.frequency);

    final pll = parent.addSubModule(
      Ice40SbPll40Core(
        divr: divr,
        divf: divf,
        divq: divq,
        filterRange: ice40FilterRange(sourceFreq ~/ (divr + 1)),
        name: '${config.name}_pll',
      ),
    );

    pll.input('REFERENCECLK').srcConnection! <= inputClk;
    pll.input('RESETB').srcConnection! <= Const(1);
    pll.input('BYPASS').srcConnection! <= Const(0);

    final pllClk = pll.output('PLLOUTGLOBAL');
    final pllLock = pll.output('LOCK');

    // Reset is active until the PLL locks, then released into the PLL clock.
    final domain = HarborClockDomain(
      config: config,
      clk: pllClk,
      reset: _domainReset(
        pllClk,
        ~pllLock,
        config.name,
        wait: HarborResetWait(lock: _lockName(pllLock)),
      ),
      locked: pllLock,
    );
    _domains.add(domain);
    return domain;
  }

  // ECP5 EHXPLLL operating limits, from prjtrellis's ecppll.cpp #define block
  // (https://github.com/YosysHQ/prjtrellis/blob/master/libtrellis/tools/ecppll.cpp#L26-L33):
  // INPUT 8-400 MHz, OUTPUT 10-400 MHz, PFD 3.125-400 MHz, VCO 400-800 MHz.
  static const double _ecp5InputMinHz = 8e6;
  static const double _ecp5InputMaxHz = 400e6;
  static const double _ecp5OutputMinHz = 10e6;
  static const double _ecp5OutputMaxHz = 400e6;
  static const double _ecp5PfdMinHz = 3.125e6;
  static const double _ecp5PfdMaxHz = 400e6;
  static const double _ecp5VcoMinHz = 400e6;
  static const double _ecp5VcoMaxHz = 800e6;
  // Divider ranges from the same file's search loops: CLKI_DIV/CLKOP_DIV/
  // CLKOS_DIV 1-128, CLKFB_DIV 1-80.
  static const int _ecp5ClkiDivMax = 128;
  static const int _ecp5ClkfbDivMax = 80;
  static const int _ecp5OutDivMax = 128;

  // ecppll.cpp's pll_params() constructor always sets CLKOP_CPHASE to 9 and
  // never recomputes it on the highres path (and write_pll_config always
  // emits CLKOP_FPHASE(0), which [Ecp5Ehxplll] already hardcodes).
  static const int _ecp5HighresClkopCphase = 9;

  // ecppll.cpp's highres mode never computes CLKOS_CPHASE/CLKOS_FPHASE at all
  // (calc_pll_params_highres only ever sets params.secondary[0].div/.enabled/
  // .freq, never .cphase/.fphase), so a real ecppll --highres run emits
  // whatever was already on the stack there (uninitialized memory, not a
  // function of the requested frequencies: not safe to bake in as a
  // constant). The one real phase rule the tool does have is
  // generate_secondary_output's zero-phase case (ecppll.cpp lines 357-368):
  // with phase 0, cphase = primary_cphase and fphase = 0. Applying that rule
  // to CLKOS here (CLKOS_CPHASE = the CLKOP_CPHASE above, CLKOS_FPHASE = 0)
  // is the one sourced, zero-phase default for a CLKOS output with no
  // specific phase request.
  static const int _ecp5HighresClkosFphase = 0;

  static void _ecp5CheckInOut(int sourceFreq, int targetFreq) {
    if (sourceFreq < _ecp5InputMinHz || sourceFreq > _ecp5InputMaxHz) {
      throw ArgumentError(
        'ECP5 EHXPLLL input $sourceFreq Hz is outside the 8-400 MHz input '
        'band.',
      );
    }
    if (targetFreq < _ecp5OutputMinHz || targetFreq > _ecp5OutputMaxHz) {
      throw ArgumentError(
        'ECP5 EHXPLLL output $targetFreq Hz is outside the 10-400 MHz '
        'output band.',
      );
    }
  }

  /// Direct port of prjtrellis ecppll.cpp's `calc_pll_params`: CLKOP is the
  /// real output. Searches CLKI_DIV x CLKFB_DIV x CLKOP_DIV keeping the PFD
  /// and VCO in band, picks the smallest |fout - targetFreq|, and breaks ties
  /// toward the VCO closest to 600 MHz (ecppll.cpp's own tie-break; fout does
  /// not depend on CLKOP_DIV at all in this mode, so this is the only thing
  /// that ever decides a tie). Returns null when nothing is in band.
  static ({
    int clkiDiv,
    int clkfbDiv,
    int clkopDiv,
    double pfd,
    double vco,
    double fout,
  })?
  _ecp5SimpleSearch(int sourceFreq, int targetFreq) {
    var bestErr = double.infinity;
    var bestVco = 0.0;
    int? bClkiDiv, bClkfbDiv, bClkopDiv;
    var bestPfd = 0.0, bestFout = 0.0;
    for (var clkiDiv = 1; clkiDiv <= _ecp5ClkiDivMax; clkiDiv++) {
      final pfd = sourceFreq / clkiDiv;
      if (pfd < _ecp5PfdMinHz || pfd > _ecp5PfdMaxHz) continue;
      for (var clkfbDiv = 1; clkfbDiv <= _ecp5ClkfbDivMax; clkfbDiv++) {
        for (var clkopDiv = 1; clkopDiv <= _ecp5OutDivMax; clkopDiv++) {
          final vco = pfd * clkfbDiv * clkopDiv;
          if (vco < _ecp5VcoMinHz || vco > _ecp5VcoMaxHz) continue;
          final fout = pfd * clkfbDiv; // == vco / clkopDiv
          final err = (fout - targetFreq).abs();
          if (err < bestErr ||
              (err == bestErr &&
                  (vco - 600e6).abs() < (bestVco - 600e6).abs())) {
            bestErr = err;
            bestVco = vco;
            bestPfd = pfd;
            bestFout = fout;
            bClkiDiv = clkiDiv;
            bClkfbDiv = clkfbDiv;
            bClkopDiv = clkopDiv;
          }
        }
      }
    }
    if (bClkiDiv == null) return null;
    return (
      clkiDiv: bClkiDiv,
      clkfbDiv: bClkfbDiv!,
      clkopDiv: bClkopDiv!,
      pfd: bestPfd,
      vco: bestVco,
      fout: bestFout,
    );
  }

  /// Direct port of prjtrellis ecppll.cpp's `calc_pll_params_highres`
  /// (`ecppll --highres`): CLKOP is feedback-only (FEEDBK_PATH "CLKOP") and
  /// CLKOS is the real output. Same PFD/VCO band checks as [_ecp5SimpleSearch]
  /// plus one more: the CLKOP feedback frequency must also land in the
  /// output band (ecppll.cpp around line 326). A solver that checked only the
  /// VCO would accept the broken 1 MHz PFD instance this fixes.
  ///
  /// CLKOS_DIV is a literal brute-force loop over 1..128, matching
  /// ecppll.cpp exactly, rather than a `round(vco / targetFreq)` shortcut: a
  /// review found `round` does not always land on the integer divisor with
  /// the least error (fout = vco / div is a reciprocal, not linear, function
  /// of div, so nearest-integer rounding of the real-valued ratio is not
  /// always the brute-force optimum). This runs once per clock domain at
  /// elaboration, not in a hot path, so the extra loop cost is cheap to pay
  /// for exactness.
  static ({
    int clkiDiv,
    int clkfbDiv,
    int clkopDiv,
    int clkosDiv,
    double pfd,
    double vco,
    double feedback,
    double fout,
  })?
  _ecp5HighresSearch(int sourceFreq, int targetFreq) {
    var bestErr = double.infinity;
    var bestVco = 0.0;
    int? bClkiDiv, bClkfbDiv, bClkopDiv, bClkosDiv;
    var bestPfd = 0.0, bestFeedback = 0.0, bestFout = 0.0;
    for (var clkiDiv = 1; clkiDiv <= _ecp5ClkiDivMax; clkiDiv++) {
      final pfd = sourceFreq / clkiDiv;
      if (pfd < _ecp5PfdMinHz || pfd > _ecp5PfdMaxHz) continue;
      for (var clkfbDiv = 1; clkfbDiv <= _ecp5ClkfbDivMax; clkfbDiv++) {
        for (var clkopDiv = 1; clkopDiv <= _ecp5OutDivMax; clkopDiv++) {
          final vco = pfd * clkfbDiv * clkopDiv;
          if (vco < _ecp5VcoMinHz || vco > _ecp5VcoMaxHz) continue;
          final feedback = vco / clkopDiv;
          if (feedback < _ecp5OutputMinHz || feedback > _ecp5OutputMaxHz) {
            continue;
          }
          for (var clkosDiv = 1; clkosDiv <= _ecp5OutDivMax; clkosDiv++) {
            final fout = vco / clkosDiv;
            final err = (fout - targetFreq).abs();
            if (err < bestErr ||
                (err == bestErr &&
                    (vco - 600e6).abs() < (bestVco - 600e6).abs())) {
              bestErr = err;
              bestVco = vco;
              bestPfd = pfd;
              bestFeedback = feedback;
              bestFout = fout;
              bClkiDiv = clkiDiv;
              bClkfbDiv = clkfbDiv;
              bClkopDiv = clkopDiv;
              bClkosDiv = clkosDiv;
            }
          }
        }
      }
    }
    if (bClkiDiv == null) return null;
    return (
      clkiDiv: bClkiDiv,
      clkfbDiv: bClkfbDiv!,
      clkopDiv: bClkopDiv!,
      clkosDiv: bClkosDiv!,
      pfd: bestPfd,
      vco: bestVco,
      feedback: bestFeedback,
      fout: bestFout,
    );
  }

  /// ECP5 EHXPLLL divider selection for self-feedback (CLKFB driven by CLKOP),
  /// CLKOP-direct mode only (ecppll.cpp's `calc_pll_params`, no `--highres`).
  ///
  /// At lock fCLKOP = sourceFreq * CLKFB_DIV / CLKI_DIV, and the VCO
  /// fVCO = fCLKOP * CLKOP_DIV must land in the ECP5 400-800 MHz band, and the
  /// PFD (sourceFreq / CLKI_DIV) in the 3.125-400 MHz band. The old code
  /// reduced target:source by GCD with no band checks at all, so 25 -> 48
  /// picked CLKI_DIV 25, a 1 MHz PFD: a setting that looks right (it IS an
  /// exact 25:48 reduction) but is far below the PFD minimum, so the PLL
  /// never asserts LOCK on real hardware. This now does a real search and
  /// throws instead of silently clamping into a dead configuration.
  ///
  /// This is the CLKOP-only search: callers that need CLKOS too (an exact
  /// frequency the CLKOP-direct path cannot reach in band, or a second
  /// independent output) use [ecp5PllSolve] / [ecp5ClkosDiv] instead.
  static ({int clkiDiv, int clkfbDiv, int clkopDiv}) ecp5PllDividers(
    int sourceFreq,
    int targetFreq,
  ) {
    _ecp5CheckInOut(sourceFreq, targetFreq);
    final best = _ecp5SimpleSearch(sourceFreq, targetFreq);
    if (best == null) {
      throw ArgumentError(
        'No ECP5 EHXPLLL solution for $sourceFreq Hz -> $targetFreq Hz: no '
        'CLKI_DIV/CLKFB_DIV/CLKOP_DIV keeps the PFD (3.125-400 MHz) and VCO '
        '(400-800 MHz) in band.',
      );
    }
    return (
      clkiDiv: best.clkiDiv,
      clkfbDiv: best.clkfbDiv,
      clkopDiv: best.clkopDiv,
    );
  }

  /// Full ECP5 EHXPLLL divider search for a single [targetFreq] out of
  /// [sourceFreq]: tries both of ecppll.cpp's modes and keeps whichever lands
  /// closer to [targetFreq].
  ///
  ///  - simple (`calc_pll_params`): CLKOP is the real output, divider fields
  ///    are CLKI_DIV/CLKFB_DIV/CLKOP_DIV only ([clkosDiv] null).
  ///  - highres (`ecppll --highres`, `calc_pll_params_highres`): CLKOP is
  ///    feedback-only (FEEDBK_PATH "CLKOP"), CLKOS is the real output
  ///    ([clkosDiv] set). This reaches exact frequencies the simple search
  ///    cannot: 25 MHz -> 48 MHz has no in-band simple solution (its nearest
  ///    is 46.875 MHz at a 3.125 MHz PFD), but highres hits 48 MHz exactly at
  ///    a 5 MHz PFD (CLKI_DIV 5, CLKFB_DIV 2, CLKOP_DIV 48, CLKOS_DIV 10).
  ///
  /// The exact frequency always wins over a merely lower-PFD/VCO-friendly
  /// one: highres is used only when it is strictly closer to [targetFreq]
  /// than the simple result (ties keep the simpler CLKOP-direct mode, which
  /// needs no CLKOS wiring). Throws [ArgumentError] when neither mode has an
  /// in-band solution: a setting outside these bands can look plausible but
  /// never locks on hardware.
  static ({
    int clkiDiv,
    int clkfbDiv,
    int clkopDiv,
    int? clkosDiv,
    int clkopCphase,
    int? clkosCphase,
    int? clkosFphase,
    double pfd,
    double vco,
    double fout,
  })
  ecp5PllSolve(int sourceFreq, int targetFreq) {
    _ecp5CheckInOut(sourceFreq, targetFreq);
    final simple = _ecp5SimpleSearch(sourceFreq, targetFreq);
    final highres = _ecp5HighresSearch(sourceFreq, targetFreq);
    if (simple == null && highres == null) {
      throw ArgumentError(
        'No ECP5 EHXPLLL solution for $sourceFreq Hz -> $targetFreq Hz: no '
        'CLKI_DIV/CLKFB_DIV/CLKOP_DIV[/CLKOS_DIV] keeps the PFD (3.125-400 '
        'MHz), VCO (400-800 MHz) and feedback output (10-400 MHz) in band.',
      );
    }
    final simpleErr = simple == null
        ? double.infinity
        : (simple.fout - targetFreq).abs();
    final highresErr = highres == null
        ? double.infinity
        : (highres.fout - targetFreq).abs();
    if (highres != null && highresErr < simpleErr) {
      return (
        clkiDiv: highres.clkiDiv,
        clkfbDiv: highres.clkfbDiv,
        clkopDiv: highres.clkopDiv,
        clkosDiv: highres.clkosDiv,
        clkopCphase: _ecp5HighresClkopCphase,
        // Zero-phase secondary rule (see the comment above): CLKOS_CPHASE
        // takes the same value as CLKOP_CPHASE.
        clkosCphase: _ecp5HighresClkopCphase,
        clkosFphase: _ecp5HighresClkosFphase,
        pfd: highres.pfd,
        vco: highres.vco,
        fout: highres.fout,
      );
    }
    final s = simple!;
    return (
      clkiDiv: s.clkiDiv,
      clkfbDiv: s.clkfbDiv,
      clkopDiv: s.clkopDiv,
      clkosDiv: null,
      clkopCphase: s.clkopDiv ~/ 2,
      clkosCphase: null,
      clkosFphase: null,
      pfd: s.pfd,
      vco: s.vco,
      fout: s.fout,
    );
  }

  HarborClockDomain _createEcp5Pll(HarborClockConfig config, int sourceFreq) {
    final sol = ecp5PllSolve(sourceFreq, config.frequency);

    // Self-feedback: CLKFB driven by CLKOP.
    final feedback = Logic(name: '${config.name}_pll_fb');

    final pll = Ecp5Ehxplll(
      clkiDiv: sol.clkiDiv,
      clkfbDiv: sol.clkfbDiv,
      clkopDiv: sol.clkopDiv,
      clk: inputClk,
      clkfb: feedback,
      clkopCphase: sol.clkopCphase,
      clkosDiv: sol.clkosDiv,
      clkosCphase: sol.clkosCphase ?? 0,
      clkosFphase: sol.clkosFphase ?? 0,
      name: '${config.name}_pll',
    );

    feedback <= pll.output('CLKOP');
    // When the solver picked the highres/CLKOS path, CLKOP is feedback-only
    // (its frequency just keeps the VCO in band) and the real output is
    // CLKOS.
    final outClk = sol.clkosDiv != null
        ? pll.output('CLKOS')
        : pll.output('CLKOP');

    final domain = HarborClockDomain(
      config: config,
      clk: outClk,
      reset: _domainReset(
        outClk,
        ~pll.output('LOCK'),
        config.name,
        wait: HarborResetWait(lock: _lockName(pll.output('LOCK'))),
      ),
      locked: pll.output('LOCK'),
    );
    _domains.add(domain);
    return domain;
  }

  /// CLKOS divider for a secondary ECP5 output sharing CLKOP's VCO.
  ///
  /// The VCO runs at `primaryFreq * CLKOP_DIV`. CLKOS is that divided by the
  /// returned value. For 25 MHz in, 125 MHz primary (CLKOP_DIV 4 -> VCO
  /// 500 MHz), a 25 MHz secondary needs CLKOS_DIV 20.
  static int ecp5ClkosDiv(int sourceFreq, int primaryFreq, int secondaryFreq) {
    final dividers = ecp5PllDividers(sourceFreq, primaryFreq);
    final vco = primaryFreq * dividers.clkopDiv;
    return (vco / secondaryFreq).round();
  }

  /// Finds dividers for a CLKOP at [primaryFreq] and a CLKOS at
  /// [secondaryFreq] off one VCO, preferring a VCO near 600 MHz. CLKOP is the
  /// feedback, so it can only be `sourceFreq * CLKFB_DIV / CLKI_DIV`.
  ///
  /// With both tolerances 0 (the default) both outputs must be exact. Else
  /// the solution with the smallest worst error inside both tolerances wins.
  /// Throws [ArgumentError] with the best error found when none fits.
  static ({
    int clkiDiv,
    int clkfbDiv,
    int clkopDiv,
    int clkosDiv,
    double achievedPrimaryHz,
    double achievedSecondaryHz,
  })
  ecp5CoSecondaryDividers(
    int sourceFreq,
    int primaryFreq,
    int secondaryFreq, {
    int primaryTolPpm = 0,
    int secondaryTolPpm = 0,
  }) {
    _ecp5CheckInOut(sourceFreq, primaryFreq);
    _ecp5CheckInOut(sourceFreq, secondaryFreq);

    if (primaryTolPpm == 0 && secondaryTolPpm == 0) {
      final exact = _ecp5ExactGroup(sourceFreq, [primaryFreq, secondaryFreq]);
      if (exact == null) {
        final best = ecp5CoSecondaryDividers(
          sourceFreq,
          primaryFreq,
          secondaryFreq,
          primaryTolPpm: 1000000,
          secondaryTolPpm: 1000000,
        );
        String ppm(double hz, int want) =>
            ((hz - want).abs() / want * 1e6).toStringAsFixed(1);
        throw ArgumentError(
          'No ECP5 EHXPLLL solution shares one VCO exactly between a '
          '$primaryFreq Hz CLKOP primary and a $secondaryFreq Hz CLKOS '
          'secondary (tolerance 0 ppm on both). The best is '
          '${ppm(best.achievedPrimaryHz, primaryFreq)} ppm primary / '
          '${ppm(best.achievedSecondaryHz, secondaryFreq)} ppm secondary.',
        );
      }
      return (
        clkiDiv: exact.clkiDiv,
        clkfbDiv: exact.clkfbDiv,
        clkopDiv: exact.divs[0],
        clkosDiv: exact.divs[1],
        achievedPrimaryHz: primaryFreq.toDouble(),
        achievedSecondaryHz: secondaryFreq.toDouble(),
      );
    }

    // Only the dividers the VCO band allows are tried, so this stays fast.
    final primaryTol = primaryTolPpm / 1e6;
    final secondaryTol = secondaryTolPpm / 1e6;
    const tolEpsilon = 1e-9; // absorbs float noise on an exact ratio.

    int? bClkiDiv, bClkfbDiv, bClkopDiv, bClkosDiv;
    var bestWorstErr = double.infinity;
    var bestVcoDiff = double.infinity;
    var bAchievedPrimary = 0.0, bAchievedSecondary = 0.0;

    var trackedBestErr = double.infinity;
    var trackedPrimaryErr = 0.0, trackedSecondaryErr = 0.0;

    for (var clkiDiv = 1; clkiDiv <= _ecp5ClkiDivMax; clkiDiv++) {
      final pfd = sourceFreq / clkiDiv;
      if (pfd < _ecp5PfdMinHz || pfd > _ecp5PfdMaxHz) continue;
      for (var clkfbDiv = 1; clkfbDiv <= _ecp5ClkfbDivMax; clkfbDiv++) {
        final achievedPrimary = pfd * clkfbDiv;
        final primaryErr = (achievedPrimary - primaryFreq).abs() / primaryFreq;

        final opLo = (_ecp5VcoMinHz / achievedPrimary).ceil().clamp(
          1,
          _ecp5OutDivMax,
        );
        final opHi = (_ecp5VcoMaxHz / achievedPrimary).floor().clamp(
          1,
          _ecp5OutDivMax,
        );
        for (var clkopDiv = opLo; clkopDiv <= opHi; clkopDiv++) {
          final vco = achievedPrimary * clkopDiv;
          if (vco < _ecp5VcoMinHz || vco > _ecp5VcoMaxHz) continue;

          // The nearest divider is not always the rounded one, so try a
          // small window.
          final ideal = vco / secondaryFreq;
          final lo = (ideal.floor() - 2).clamp(1, _ecp5OutDivMax);
          final hi = (ideal.ceil() + 2).clamp(1, _ecp5OutDivMax);
          for (var clkosDiv = lo; clkosDiv <= hi; clkosDiv++) {
            final achievedSecondary = vco / clkosDiv;
            final secondaryErr =
                (achievedSecondary - secondaryFreq).abs() / secondaryFreq;
            final worstErr = primaryErr > secondaryErr
                ? primaryErr
                : secondaryErr;

            if (worstErr < trackedBestErr) {
              trackedBestErr = worstErr;
              trackedPrimaryErr = primaryErr;
              trackedSecondaryErr = secondaryErr;
            }

            if (primaryErr > primaryTol + tolEpsilon ||
                secondaryErr > secondaryTol + tolEpsilon) {
              continue;
            }

            final vcoDiff = (vco - 600000000).abs();
            if (worstErr < bestWorstErr ||
                (worstErr == bestWorstErr && vcoDiff < bestVcoDiff)) {
              bestWorstErr = worstErr;
              bestVcoDiff = vcoDiff;
              bClkiDiv = clkiDiv;
              bClkfbDiv = clkfbDiv;
              bClkopDiv = clkopDiv;
              bClkosDiv = clkosDiv;
              bAchievedPrimary = achievedPrimary;
              bAchievedSecondary = achievedSecondary;
            }
          }
        }
      }
    }

    if (bClkiDiv == null) {
      throw ArgumentError(
        'No ECP5 EHXPLLL solution shares one VCO within tolerance between a '
        '$primaryFreq Hz CLKOP primary (tolerance $primaryTolPpm ppm) and a '
        '$secondaryFreq Hz CLKOS secondary (tolerance $secondaryTolPpm ppm): '
        'best found was ${(trackedPrimaryErr * 1e6).toStringAsFixed(1)} ppm '
        'primary / ${(trackedSecondaryErr * 1e6).toStringAsFixed(1)} ppm '
        'secondary error.',
      );
    }
    return (
      clkiDiv: bClkiDiv,
      clkfbDiv: bClkfbDiv!,
      clkopDiv: bClkopDiv!,
      clkosDiv: bClkosDiv!,
      achievedPrimaryHz: bAchievedPrimary,
      achievedSecondaryHz: bAchievedSecondary,
    );
  }

  // Exact search for a CLKOP at rates[0] (the feedback) and one CLKOS output
  // for each later rate, off one VCO. Prefers the VCO nearest 600 MHz, and
  // the first one found on a tie. Returns null when nothing is exact in band.
  static ({int clkiDiv, int clkfbDiv, List<int> divs})? _ecp5ExactGroup(
    int sourceFreq,
    List<int> rates,
  ) {
    final primaryFreq = rates.first;
    int? bClkiDiv, bClkfbDiv;
    List<int>? bDivs;
    var bestVcoDiff = -1;
    for (var clkiDiv = 1; clkiDiv <= _ecp5ClkiDivMax; clkiDiv++) {
      final pfd = sourceFreq / clkiDiv;
      if (pfd < _ecp5PfdMinHz || pfd > _ecp5PfdMaxHz) continue;
      // Integer math, so an exact match is never lost to rounding.
      final fbNum = primaryFreq * clkiDiv;
      if (fbNum % sourceFreq != 0) continue;
      final clkfbDiv = fbNum ~/ sourceFreq;
      if (clkfbDiv < 1 || clkfbDiv > _ecp5ClkfbDivMax) continue;

      for (var clkopDiv = 1; clkopDiv <= _ecp5OutDivMax; clkopDiv++) {
        final vco = primaryFreq * clkopDiv;
        if (vco < _ecp5VcoMinHz || vco > _ecp5VcoMaxHz) continue;
        final divs = [clkopDiv];
        for (final r in rates.skip(1)) {
          if (vco % r != 0) break;
          final div = vco ~/ r;
          if (div < 1 || div > _ecp5OutDivMax) break;
          divs.add(div);
        }
        if (divs.length != rates.length) continue;
        final diff = (vco - 600000000).abs();
        if (bClkiDiv == null || diff < bestVcoDiff) {
          bestVcoDiff = diff;
          bClkiDiv = clkiDiv;
          bClkfbDiv = clkfbDiv;
          bDivs = divs;
        }
      }
    }
    if (bClkiDiv == null) return null;
    return (clkiDiv: bClkiDiv, clkfbDiv: bClkfbDiv!, divs: bDivs!);
  }

  static String _rateList(List<int> rates) => rates.join(', ');

  static int _lcm(List<int> values) =>
      values.reduce((a, b) => a ~/ a.gcd(b) * b);

  /// The number of outputs of one ECP5 EHXPLLL: CLKOP, CLKOS, CLKOS2, CLKOS3.
  static const int ecp5GroupOutputsMax = 4;

  /// Solves one ECP5 EHXPLLL for a related [group]: CLKOP at `rates[0]` is
  /// also the feedback, and CLKOS, CLKOS2 and CLKOS3 take the later rates in
  /// order. Every output is exact. [divs] holds CLKOP_DIV, then the divide of
  /// each later output.
  ///
  /// Throws [ArgumentError] that names [group], the rates and the limit hit:
  /// the number of outputs, the input or output band, the VCO band, or the
  /// divider ranges.
  static ({int clkiDiv, int clkfbDiv, List<int> divs}) ecp5GroupDividers(
    int sourceFreq,
    List<int> rates, {
    String group = 'group',
  }) {
    final head =
        'ECP5 clock group "$group" (${_rateList(rates)} Hz from '
        '$sourceFreq Hz)';
    if (rates.length > ecp5GroupOutputsMax) {
      throw ArgumentError(
        '$head: ${rates.length} outputs, but one EHXPLLL has '
        '$ecp5GroupOutputsMax (CLKOP, CLKOS, CLKOS2, CLKOS3)',
      );
    }
    try {
      for (final r in rates) {
        _ecp5CheckInOut(sourceFreq, r);
      }
    } on ArgumentError catch (e) {
      throw ArgumentError('$head: ${e.message}');
    }
    final sol = _ecp5ExactGroup(sourceFreq, rates);
    if (sol != null) return sol;
    final lcm = _lcm(rates);
    final lowest = (_ecp5VcoMinHz / lcm).ceil() * lcm;
    if (lowest > _ecp5VcoMaxHz) {
      throw ArgumentError(
        '$head: no VCO in 400-800 MHz is a whole multiple of every rate '
        '(the least common multiple is $lcm Hz), so the rates are not exact '
        'on one VCO',
      );
    }
    throw ArgumentError(
      '$head: no CLKI_DIV (1-128) and CLKFB_DIV (1-80) make CLKOP exact with '
      'the PFD in 3.125-400 MHz and a VCO in 400-800 MHz that each output '
      'divides exactly with a divide of 1-128',
    );
  }

  /// The number of outputs of one PLLE2_ADV: CLKOUT0 to CLKOUT5.
  static const int xilinxGroupOutputsMax = 6;

  // PLLE2 limits of the -1 speed grade (DS181, DS182, DS189).
  static const int _plle2VcoMinHz = 800000000;
  static const int _plle2VcoMaxHz = 1600000000;
  static const int _plle2InMaxHz = 800000000;
  static const int _plle2OutMaxHz = XilinxPlle2Adv.outMaxHz;
  static const int _plle2MultMin = 2;
  static const int _plle2MultMax = 64;
  static const int _plle2DivclkMax = 56;
  static const int _plle2OutDivMax = 128;

  /// Solves one Xilinx 7-series PLLE2_ADV for a related [group]: CLKOUTn
  /// takes `rates[n]`, and every output is exact. Prefers the highest VCO,
  /// then the smallest DIVCLK_DIVIDE.
  ///
  /// Throws [ArgumentError] that names [group], the rates and the limit hit:
  /// the number of outputs, the input or output range, the VCO band
  /// (800-1600 MHz), the PFD band (19-450 MHz) or the divider ranges. The
  /// output limit is the one of the PLLE2. The BUFG of a slow speed grade has
  /// a lower limit, and timing checks it.
  static ({int mult, int divclk, List<int> divides, int vcoHz})
  xilinxPllGroupSolve(
    int sourceFreq,
    List<int> rates, {
    String group = 'group',
  }) {
    final head =
        'Xilinx clock group "$group" (${_rateList(rates)} Hz from '
        '$sourceFreq Hz)';
    if (rates.length > xilinxGroupOutputsMax) {
      throw ArgumentError(
        '$head: ${rates.length} outputs, but one PLLE2_ADV has '
        '$xilinxGroupOutputsMax (CLKOUT0-CLKOUT5)',
      );
    }
    if (sourceFreq < xilinxPllPfdMinHz || sourceFreq > _plle2InMaxHz) {
      throw ArgumentError(
        '$head: the input is outside the PLLE2 input range of '
        '$xilinxPllPfdMinHz-$_plle2InMaxHz Hz',
      );
    }
    for (final r in rates) {
      if (r > _plle2OutMaxHz) {
        throw ArgumentError(
          '$head: $r Hz is above the PLLE2 output limit of $_plle2OutMaxHz Hz',
        );
      }
    }
    final lcm = _lcm(rates);
    final vcos = [
      for (var v = (_plle2VcoMaxHz ~/ lcm) * lcm; v >= _plle2VcoMinHz; v -= lcm)
        v,
    ];
    if (vcos.isEmpty) {
      throw ArgumentError(
        '$head: no VCO in 800-1600 MHz is a whole multiple of every rate '
        '(the least common multiple is $lcm Hz), so the rates are not exact '
        'on one VCO',
      );
    }
    var dividerHit = false;
    for (final vco in vcos) {
      final divides = [for (final r in rates) vco ~/ r];
      if (divides.any((d) => d > _plle2OutDivMax)) {
        dividerHit = true;
        continue;
      }
      for (var d = 1; d <= _plle2DivclkMax; d++) {
        if (sourceFreq < xilinxPllPfdMinHz * d) break;
        if (sourceFreq > xilinxPllPfdMaxHz * d) continue;
        if (vco * d % sourceFreq != 0) continue;
        final m = vco * d ~/ sourceFreq;
        if (m < _plle2MultMin || m > _plle2MultMax) continue;
        return (mult: m, divclk: d, divides: divides, vcoHz: vco);
      }
    }
    if (dividerHit) {
      throw ArgumentError(
        '$head: no VCO in 800-1600 MHz that is exact for every rate keeps '
        'each CLKOUT divide in 1-$_plle2OutDivMax and has a DIVCLK_DIVIDE '
        '(1-$_plle2DivclkMax) and CLKFBOUT_MULT ($_plle2MultMin-'
        '$_plle2MultMax) with the PFD in 19-450 MHz',
      );
    }
    throw ArgumentError(
      '$head: no DIVCLK_DIVIDE (1-$_plle2DivclkMax) and CLKFBOUT_MULT '
      '($_plle2MultMin-$_plle2MultMax) with the PFD in 19-450 MHz reach a '
      'VCO in 800-1600 MHz that is exact for every rate',
    );
  }

  /// Solves a Xilinx 7-series MMCME2 for two related outputs off one VCO:
  /// CLKOUT0 = primary (fractional, 0.125 steps), CLKOUT1 = secondary (integer).
  /// Searches CLKFBOUT_MULT_F (2..64, /8) x DIVCLK_DIVIDE (1..8) keeping the VCO
  /// in the 600-1200 MHz band and the PFD (fin/D) in 10-450 MHz, then picks the
  /// divide pair with the least combined relative frequency error. Throws if no
  /// in-band solution exists (bad source/target combination).
  static ({double mult, int divclk, double out0, int out1}) _mmcmDualSolve(
    int fin,
    int primary,
    int secondary,
  ) {
    var bestScore = double.infinity;
    var bMult = 0.0;
    var bDiv = 1;
    var bOut0 = 1.0;
    var bOut1 = 1;
    for (var d = 1; d <= 8; d++) {
      final pfd = fin / d;
      if (pfd < 10e6 || pfd > 450e6) continue;
      for (var m8 = 16; m8 <= 512; m8++) {
        final m = m8 / 8.0;
        final vco = fin * m / d;
        if (vco < 600e6 || vco > 1200e6) continue;
        final o0 = ((vco / primary) * 8).round() / 8.0;
        if (o0 < 1.0 || o0 > 128.0) continue;
        final o1 = (vco / secondary).round();
        if (o1 < 1 || o1 > 128) continue;
        final pErr = (vco / o0 - primary).abs() / primary;
        final sErr = (vco / o1 - secondary).abs() / secondary;
        final score = pErr + sErr;
        if (score < bestScore) {
          bestScore = score;
          bMult = m;
          bDiv = d;
          bOut0 = o0;
          bOut1 = o1;
        }
      }
    }
    if (bMult == 0.0) {
      throw StateError(
        'No MMCME2 solution for fin=$fin primary=$primary secondary=$secondary '
        '(VCO 600-1200 MHz unreachable).',
      );
    }
    return (mult: bMult, divclk: bDiv, out0: bOut0, out1: bOut1);
  }

  /// Creates a [config] clock domain plus a [secondaryFrequency] clock derived
  /// from the same PLL. On ECP5 this is one EHXPLLL driving CLKOP (primary) and
  /// CLKOS (secondary) off a shared VCO, with a single lock signal, so a design
  /// needing two related clocks (e.g. a 125 MHz pixel-serializer clock and its
  /// 25 MHz pixel clock) spends one PLL block instead of two.
  ///
  /// ECP5 only. With no target (simulation) both pass the input clock through.
  ({HarborClockDomain primary, HarborClockDomain secondary})
  createDomainWithSecondary(
    HarborClockConfig config, {
    required int secondaryFrequency,
    String? secondaryName,
    int secondaryTolerancePpm = 0,
    bool namePllClock = false,
  }) {
    final secName = secondaryName ?? '${config.name}_s';
    final secConfig = HarborClockConfig.fixed(
      name: secName,
      frequency: secondaryFrequency,
      sourceFrequency: config.sourceFrequency,
      tolerancePpm: secondaryTolerancePpm,
    );

    final t = target;
    if (t == null) {
      final p = HarborClockDomain(
        config: config,
        clk: inputClk,
        reset: _domainReset(inputClk, null, config.name),
      );
      final s = HarborClockDomain(
        config: secConfig,
        clk: inputClk,
        reset: _domainReset(inputClk, null, secName),
      );
      _domains
        ..add(p)
        ..add(s);
      return (primary: p, secondary: s);
    }

    // Xilinx 7-series: TWO separate single-output MMCMs (each CLKOUT0), one per
    // domain. A single dual-output MMCM (CLKOUT0 primary + CLKOUT1 secondary) is
    // NOT used: the open nextpnr-xilinx / prjxray FASM backend does not
    // configure the second MMCM output, so CLKOUT1 comes out dead (core held in
    // reset, silent bring-up). Two MMCMs cost more (the 7S50 has plenty) but each
    // uses the proven CLKOUT0 path from _createXilinxPll. The two domains cross
    // through a CDC anyway, so a shared VCO buys nothing here.
    if (t is HarborFpgaTarget &&
        (t.vendor == HarborFpgaVendor.vivado ||
            t.vendor == HarborFpgaVendor.openXc7)) {
      if (config.sourceFrequency == null) {
        throw ArgumentError('Clock "${config.name}" requires sourceFrequency');
      }
      final primaryX = _createXilinxPll(
        config,
        config.sourceFrequency!,
        namePllClock: namePllClock,
      );
      final secondaryX = _createXilinxPll(
        secConfig,
        secConfig.sourceFrequency!,
        namePllClock: namePllClock,
      );
      return (primary: primaryX, secondary: secondaryX);
    }

    if (t is HarborFpgaTarget && t.vendor == HarborFpgaVendor.cyclone4) {
      final sourceFreq = config.sourceFrequency;
      if (sourceFreq == null) {
        throw ArgumentError('Clock "${config.name}" requires sourceFrequency');
      }
      final both = _createCyclone4Group(
        config.name,
        [(config: config, mul: 1, div: 1), (config: secConfig, mul: 1, div: 1)],
        sourceFreq,
        namePllClock,
      );
      return (primary: both[0], secondary: both[1]);
    }

    if (t is! HarborFpgaTarget || t.vendor != HarborFpgaVendor.ecp5) {
      throw UnsupportedError(
        'createDomainWithSecondary is implemented for ECP5, Xilinx and '
        'Cyclone IV (got ${t.runtimeType}).',
      );
    }

    final sourceFreq = config.sourceFrequency;
    if (sourceFreq == null) {
      throw ArgumentError('Clock "${config.name}" requires sourceFrequency');
    }

    final sol = ecp5CoSecondaryDividers(
      sourceFreq,
      config.frequency,
      secondaryFrequency,
      primaryTolPpm: config.tolerancePpm,
      secondaryTolPpm: secondaryTolerancePpm,
    );

    final feedback = Logic(name: '${config.name}_pll_fb');
    final pll = Ecp5Ehxplll(
      clkiDiv: sol.clkiDiv,
      clkfbDiv: sol.clkfbDiv,
      clkopDiv: sol.clkopDiv,
      clk: inputClk,
      clkfb: feedback,
      clkosDiv: sol.clkosDiv,
      // CLKOS_CPHASE ~= CLKOS_DIV/2 gives a centered 50%-duty 0-degree output,
      // matching the CLKOP convention. Leaving it at the default 0 produces a
      // degenerate CLKOS edge so the secondary domain's flops never clock and
      // that whole domain is dead: the cause of the silent single-PLL bring-up.
      clkosCphase: sol.clkosDiv ~/ 2,
      name: '${config.name}_pll',
    );
    feedback <= pll.output('CLKOP');
    final lock = pll.output('LOCK');

    final tolerant = config.tolerancePpm > 0 || secondaryTolerancePpm > 0;

    final primary = HarborClockDomain(
      config: config,
      clk: pll.output('CLKOP'),
      reset: _domainReset(
        pll.output('CLKOP'),
        ~lock,
        config.name,
        wait: HarborResetWait(lock: _lockName(lock)),
      ),
      locked: lock,
      achievedFrequencyHz: tolerant ? sol.achievedPrimaryHz : null,
    );
    final secondary = HarborClockDomain(
      config: secConfig,
      clk: pll.output('CLKOS'),
      reset: _domainReset(
        pll.output('CLKOS'),
        ~lock,
        secName,
        wait: HarborResetWait(lock: _lockName(lock)),
      ),
      locked: lock,
      achievedFrequencyHz: tolerant ? sol.achievedSecondaryHz : null,
    );
    _domains
      ..add(primary)
      ..add(secondary);
    return (primary: primary, secondary: secondary);
  }

  /// Creates the domains of one related group on one PLL. [members] starts
  /// with the root of the group, and each entry has its ratio to the root.
  /// Returns the domains in the order of [members].
  ///
  /// - Xilinx: one PLLE2_ADV, CLKOUTn for member n, each on a BUFG. The reset
  ///   holds on the same lock timer as a single Xilinx PLL domain.
  /// - ECP5: one EHXPLLL, CLKOP for the root, then CLKOS, CLKOS2, CLKOS3.
  /// - iCE40 and ASIC: only a group of one rate, which shares the clock of
  ///   the root.
  /// - Simulation: the root as [createDomain] makes it, and a port for each
  ///   other member. The harness drives the ports of the group from one
  ///   schedule, see [harborRelatedHalfPeriodsPs]. A root on `clk` moves the
  ///   half period of `clk` to the one of the group.
  /// - No target: every member passes the input clock through.
  ///
  /// Throws [ArgumentError] when the target cannot make the group.
  List<HarborClockDomain> createGroup(
    List<({HarborClockConfig config, int mul, int div})> members, {
    bool namePllClock = false,
  }) {
    final root = members.first.config;
    final group = root.name;
    final rates = [for (final m in members) m.config.frequency];
    final t = target;
    if (members.length == 1) {
      return [createDomain(root, namePllClock: namePllClock)];
    }
    if (t == null) {
      return [
        for (final m in members)
          _add(
            HarborClockDomain(
              config: m.config,
              clk: inputClk,
              reset: _domainReset(inputClk, null, m.config.name),
            ),
          ),
      ];
    }
    final sourceFreq =
        root.sourceFrequency ?? (root.isPrimary ? root.frequency : null);
    if (sourceFreq == null) {
      throw ArgumentError(
        'clock group "$group" needs a sourceFrequency on its root',
      );
    }
    final oneRate = rates.every((r) => r == rates.first);
    switch (t) {
      case HarborSimTarget():
        final rootDomain = createDomain(root);
        return [
          rootDomain,
          for (final m in members.skip(1)) _createSimClock(m.config),
        ];
      case HarborAsicTarget():
      case HarborFpgaTarget(vendor: HarborFpgaVendor.ice40):
        if (!oneRate) {
          throw ArgumentError(
            'clock group "$group" (${_rateList(rates)} Hz) has more than one '
            'rate, and a ${t.name} target makes one rate per group',
          );
        }
        final rootDomain = createDomain(root);
        final lock = rootDomain.locked;
        return [
          rootDomain,
          for (final m in members.skip(1))
            _add(
              HarborClockDomain(
                config: m.config,
                clk: rootDomain.clk,
                bufferInput: rootDomain.bufferInput,
                reset: t is HarborAsicTarget
                    ? _sharedReset(rootDomain, m.config.name)
                    : _domainReset(
                        rootDomain.clk,
                        lock == null ? null : ~lock,
                        m.config.name,
                        wait: lock == null
                            ? null
                            : HarborResetWait(lock: _lockName(lock)),
                      ),
                locked: lock,
              ),
            ),
        ];
      case HarborFpgaTarget(vendor: HarborFpgaVendor.ecp5):
        return _createEcp5Group(group, members, sourceFreq);
      case HarborFpgaTarget(vendor: HarborFpgaVendor.cyclone4):
        return _createCyclone4Group(group, members, sourceFreq, namePllClock);
      case HarborFpgaTarget():
        return _createXilinxGroup(group, members, sourceFreq, namePllClock);
    }
  }

  // The reset of [root] for the domain [name] that shares it.
  Logic _sharedReset(HarborClockDomain root, String name) {
    _resetInfo[name] = _resetInfo[root.name]!;
    return root.reset;
  }

  // A lock output of a PLL as `<instance> <port>`, else the net name.
  String _lockName(Logic lock) {
    final m = lock.parentModule;
    return lock.isOutput && m != null && !identical(m, parent)
        ? '${m.name} ${lock.name}'
        : lock.name;
  }

  HarborClockDomain _add(HarborClockDomain domain) {
    _domains.add(domain);
    return domain;
  }

  List<HarborClockDomain> _createEcp5Group(
    String group,
    List<({HarborClockConfig config, int mul, int div})> members,
    int sourceFreq,
  ) {
    final sol = ecp5GroupDividers(sourceFreq, [
      for (final m in members) m.config.frequency,
    ], group: group);
    final d = sol.divs;
    final feedback = Logic(name: '${group}_pll_fb');
    final pll = Ecp5Ehxplll(
      clkiDiv: sol.clkiDiv,
      clkfbDiv: sol.clkfbDiv,
      clkopDiv: d[0],
      clk: inputClk,
      clkfb: feedback,
      // A centered 0 degree output on each CLKOS, as for a co-secondary.
      clkosDiv: d.length > 1 ? d[1] : null,
      clkosCphase: d.length > 1 ? d[1] ~/ 2 : 0,
      clkos2Div: d.length > 2 ? d[2] : null,
      clkos2Cphase: d.length > 2 ? d[2] ~/ 2 : 0,
      clkos3Div: d.length > 3 ? d[3] : null,
      clkos3Cphase: d.length > 3 ? d[3] ~/ 2 : 0,
      name: '${group}_pll',
    );
    feedback <= pll.output('CLKOP');
    final lock = pll.output('LOCK');
    const outs = ['CLKOP', 'CLKOS', 'CLKOS2', 'CLKOS3'];
    return [
      for (var i = 0; i < members.length; i++)
        _add(
          HarborClockDomain(
            config: members[i].config,
            clk: pll.output(outs[i]),
            reset: _domainReset(
              pll.output(outs[i]),
              ~lock,
              members[i].config.name,
              wait: HarborResetWait(lock: _lockName(lock)),
            ),
            locked: lock,
          ),
        ),
    ];
  }

  List<HarborClockDomain> _createXilinxGroup(
    String group,
    List<({HarborClockConfig config, int mul, int div})> members,
    int sourceFreq,
    bool namePllClock,
  ) {
    final sol = xilinxPllGroupSolve(sourceFreq, [
      for (final m in members) m.config.frequency,
    ], group: group);
    final d = sol.divides;
    int? at(int i) => i < d.length ? d[i] : null;
    // PLLE2_ADV with COMPENSATION INTERNAL and direct feedback, the form of
    // the core PLL of the DDR3 boards.
    final pll = parent.addSubModule(
      XilinxPlle2Adv(
        clkfboutMult: sol.mult,
        divclkDivide: sol.divclk,
        clkinPeriod: 1e9 / sourceFreq,
        clkout0Divide: d[0],
        clkout1Divide: at(1),
        clkout2Divide: at(2),
        clkout3Divide: at(3),
        clkout4Divide: at(4),
        clkout5Divide: at(5),
        name: '${group}_pll',
      ),
    );
    pll.input('CLKIN1').srcConnection! <= inputClk;
    pll.input('CLKIN2').srcConnection! <= Const(0);
    pll.input('CLKINSEL').srcConnection! <= Const(1);
    pll.input('CLKFBIN').srcConnection! <= pll.output('CLKFBOUT');
    pll.input('RST').srcConnection! <= Const(0);
    pll.input('PWRDWN').srcConnection! <= Const(0);

    // LOCKED does not reach the fabric on openXC7, so the reset holds on a
    // timer on the input clock, as in [_createXilinxPll].
    final lockCnt = Logic(
      name: '${group}_pllLockCnt',
      width: _lockTimerBit + 1,
    );
    Sequential(inputClk, [
      If(~lockCnt[_lockTimerBit], then: [lockCnt < lockCnt + 1]),
    ]);
    final lockHold = (~lockCnt[_lockTimerBit]).named('${group}_pllLockHold');

    return [
      for (var i = 0; i < members.length; i++)
        () {
          final config = members[i].config;
          final out = pll.output('CLKOUT$i');
          final bufg = parent.addSubModule(
            XilinxBufg(name: '${config.name}_bufg'),
          );
          bufg.input('I').srcConnection! <= out;
          final domClk = namePllClock
              ? bufg.output('O').named('${config.name}_clk')
              : bufg.output('O');
          return _add(
            HarborClockDomain(
              config: config,
              clk: domClk,
              bufferInput: out,
              reset: _domainReset(
                domClk,
                lockHold,
                config.name,
                wait: HarborResetWait(timerCycles: lockTimerCycles),
              ),
              locked: pll.output('LOCKED'),
              pllClock: namePllClock
                  ? (net: '${config.name}_clk', hz: sol.vcoHz / d[i])
                  : null,
            ),
          );
        }(),
    ];
  }

  int _cyclone4PllCount = 0;

  /// The number of outputs of one Cyclone IV E PLL: `clk[0]` to `clk[4]`.
  static const int cyclone4GroupOutputsMax = Cyclone4Pll.outputsMax;

  // EP4CE40 C8 PLL limits: VCO 600-1300 MHz and PFD 5-325 MHz (Cyclone IV
  // Device Datasheet). The counters hold 1 to 512.
  static const int _cyc4VcoMinHz = 600000000;
  static const int _cyc4VcoMaxHz = 1300000000;
  static const int _cyc4PfdMinHz = 5000000;
  static const int _cyc4PfdMaxHz = 325000000;
  static const int _cyc4CounterMax = 512;

  // The (M, N, K) settings of pack_pll in nextpnr-cyclone (working tree of
  // 2026-12-15, not yet committed). The packer uses only these settings, so a
  // ratio outside the list fails there.
  // dart format off
  static const List<(int, int, int)> _cyc4Settings = [
    (9, 1, 2), (10, 1, 2), (11, 1, 2), (12, 1, 2), (13, 1, 2), (14, 1, 2),
    (15, 1, 2), (16, 1, 2), (17, 1, 1), (17, 2, 2), (18, 1, 1), (19, 1, 1),
    (19, 2, 2), (20, 1, 1), (21, 1, 1), (21, 2, 2), (22, 1, 1), (23, 1, 1),
    (23, 2, 2), (24, 1, 1), (25, 2, 2), (26, 1, 1), (27, 2, 2), (28, 1, 1),
    (30, 1, 1), (32, 3, 2), (33, 1, 1), (34, 3, 2), (35, 3, 2), (38, 3, 2),
    (39, 4, 2), (40, 3, 2), (44, 3, 2), (45, 2, 1), (46, 3, 2), (48, 5, 2),
    (52, 3, 1), (59, 4, 2), (65, 4, 2), (66, 5, 2), (69, 5, 2), (72, 5, 2),
    (72, 7, 2), (73, 7, 2), (76, 5, 2), (76, 7, 2), (79, 6, 2), (80, 3, 1),
    (80, 7, 2), (85, 3, 1), (89, 5, 1), (91, 5, 1), (92, 3, 1), (92, 7, 2),
    (95, 3, 1), (98, 5, 1), (100, 7, 2), (103, 6, 1), (104, 5, 1),
    (107, 7, 2), (108, 5, 1), (111, 4, 1), (115, 7, 2), (117, 4, 1),
    (117, 7, 2), (121, 5, 1), (132, 5, 1), (133, 4, 1), (133, 5, 1),
    (144, 7, 1), (145, 7, 1), (151, 5, 1), (155, 6, 1), (158, 7, 1),
    (166, 5, 1), (169, 5, 1), (171, 7, 1), (174, 7, 1), (181, 7, 1),
    (205, 7, 1), (227, 7, 1), (230, 7, 1),
  ];
  // dart format on

  /// The number of output clocks that the reset of a Cyclone IV E domain
  /// stays asserted after the PLL lock rises.
  static const int cyclone4LockHoldCycles = 1 << 10;

  /// Solves one Cyclone IV E PLL for a related [group]: `clk[n]` takes
  /// `rates[n]` within `tolerancesPpm[n]` (0 means exact, and the list can be
  /// null for all exact). Every output divides the counter input
  /// `fin * m / n` by a whole counter value of 1 to 512. The setting with the
  /// smallest worst error wins, and the first setting wins a tie.
  ///
  /// An entry of [relations] that is not null ties that output to `clk[0]`
  /// with the exact ratio `mul / div`. The solver then holds `clk[0]` within
  /// its tolerance and gives the related output the exact ratio of the
  /// achieved `clk[0]`, so its own tolerance does not apply.
  ///
  /// When [referenceShared] is true, other logic uses the reference clock
  /// too. nextpnr then leaves counter C1 unused, so the group has at most
  /// four outputs.
  ///
  /// Each output comes back as the ratio `mul / div` of its achieved rate
  /// to [sourceFreq]. Throws [ArgumentError] that names [group], the rates
  /// and the limit hit.
  static ({
    int m,
    int n,
    int k,
    List<({int mul, int div})> ratios,
    List<int> counters,
    List<double> achievedHz,
  })
  cyclone4PllSolve(
    int sourceFreq,
    List<int> rates, {
    List<int>? tolerancesPpm,
    List<({int mul, int div})?>? relations,
    bool referenceShared = false,
    String group = 'group',
  }) {
    final head =
        'Cyclone IV clock group "$group" (${_rateList(rates)} Hz from '
        '$sourceFreq Hz)';
    final outputsMax = referenceShared
        ? cyclone4GroupOutputsMax - 1
        : cyclone4GroupOutputsMax;
    if (rates.isEmpty || rates.length > outputsMax) {
      final why = referenceShared
          ? ', because the reference clock also clocks logic and nextpnr '
                'then leaves counter C1 unused'
          : ' (clk[0]-clk[4])';
      throw ArgumentError(
        '$head: ${rates.length} outputs, but one cycloneive_pll has '
        '$outputsMax here$why',
      );
    }
    final tols = tolerancesPpm ?? List.filled(rates.length, 0);
    var bestErr = double.infinity;
    var bestSeen = double.infinity;
    var pfdOk = false;
    var vcoOk = false;
    ({
      int m,
      int n,
      int k,
      List<({int mul, int div})> ratios,
      List<int> counters,
      List<double> achievedHz,
    })?
    best;
    for (final (m, n, k) in _cyc4Settings) {
      if (sourceFreq < _cyc4PfdMinHz * n || sourceFreq > _cyc4PfdMaxHz * n) {
        continue;
      }
      pfdOk = true;
      if (sourceFreq * m * k < _cyc4VcoMinHz * n ||
          sourceFreq * m * k > _cyc4VcoMaxHz * n) {
        continue;
      }
      vcoOk = true;
      // Each output takes the whole counter value on one side of the ideal
      // one. A related output takes the counter that keeps its exact ratio to
      // clk[0], so clk[0] has two candidates and the others follow it.
      final low0 = (sourceFreq * m) ~/ (n * rates[0]);
      for (final c0 in [low0, low0 + 1]) {
        final counters = <int>[];
        var worst = 0.0;
        var fits = c0 >= 1 && c0 <= _cyc4CounterMax;
        var inTolerance = true;
        for (var i = 0; fits && i < rates.length; i++) {
          final rel = i == 0 ? null : relations?[i];
          if (rel != null) {
            final num = c0 * rel.div;
            if (num % rel.mul != 0 || num ~/ rel.mul > _cyc4CounterMax) {
              fits = false;
            } else {
              counters.add(num ~/ rel.mul);
            }
            continue;
          }
          final low = (sourceFreq * m) ~/ (n * rates[i]);
          var cBest = 0;
          var eBest = double.infinity;
          for (final c in i == 0 ? [c0] : [low, low + 1]) {
            if (c < 1 || c > _cyc4CounterMax) continue;
            final e =
                (sourceFreq * m - rates[i] * n * c).abs() *
                1e6 /
                (rates[i] * n * c);
            if (e < eBest) {
              eBest = e;
              cBest = c;
            }
          }
          if (cBest == 0) {
            fits = false;
            break;
          }
          counters.add(cBest);
          if (eBest > worst) worst = eBest;
          if (eBest > tols[i]) inTolerance = false;
        }
        if (!fits) continue;
        if (worst < bestSeen) bestSeen = worst;
        if (!inTolerance || worst >= bestErr) continue;
        bestErr = worst;
        final ratios = <({int mul, int div})>[];
        for (final c in counters) {
          final g = m.gcd(n * c);
          ratios.add((mul: m ~/ g, div: n * c ~/ g));
        }
        best = (
          m: m,
          n: n,
          k: k,
          ratios: ratios,
          counters: counters,
          achievedHz: [for (final c in counters) sourceFreq * m / (n * c)],
        );
      }
    }
    if (best != null) return best;
    if (!pfdOk) {
      throw ArgumentError(
        '$head: no PLL input divide reaches a PFD in 5-325 MHz from '
        '$sourceFreq Hz',
      );
    }
    if (!vcoOk) {
      throw ArgumentError(
        '$head: no PLL multiply and divide put the VCO in 600-1300 MHz '
        'from $sourceFreq Hz',
      );
    }
    final seen = bestSeen.isFinite
        ? ', the best found was ${bestSeen.toStringAsFixed(1)} ppm worst '
              'error'
        : ', and no setting gives every output a counter of 1-512';
    throw ArgumentError(
      '$head: no multiply, divide and counters give every output within its '
      'tolerance (${_rateList(tols)} ppm)$seen',
    );
  }

  /// One cycloneive_pll for a related [group]: `clk[n]` for member n, each on
  /// a `cycloneive_clkctrl`. The reset holds until `locked` is high, and for
  /// [cyclone4LockHoldCycles] clocks after that on the first output clock.
  List<HarborClockDomain> _createCyclone4Group(
    String group,
    List<({HarborClockConfig config, int mul, int div})> members,
    int sourceFreq,
    bool namePllClock,
  ) {
    // The one PLL of the part is PLL3, and its reference pin is A11. Harbor
    // does not know the pin of the input clock here, so it refuses a second
    // PLL only.
    if (_cyclone4PllCount > 0) {
      throw ArgumentError(
        'Cyclone IV clock group "$group" needs a second cycloneive_pll. '
        'EP4CE40 has one PLL in nextpnr (PLL3, fed from pin A11), so put '
        'every clock of the design in one group.',
      );
    }
    final sol = cyclone4PllSolve(
      sourceFreq,
      [for (final m in members) m.config.frequency],
      tolerancesPpm: [for (final m in members) m.config.tolerancePpm],
      relations: [
        for (final m in members)
          m.config.relation == null ? null : (mul: m.mul, div: m.div),
      ],
      // HarborSoC always clocks its reset logic from the reference.
      referenceShared: true,
      group: group,
    );
    _cyclone4PllCount++;
    final pll = parent.addSubModule(
      Cyclone4Pll(
        inputPeriodPs: (1e12 / sourceFreq).round(),
        outputs: sol.ratios,
        name: '${group}_pll',
      ),
    );
    pll.input('inclk').srcConnection! <= [Const(0), inputClk].concat();
    pll.input('fbin').srcConnection! <= Const(0);
    pll.input('clkswitch').srcConnection! <= Const(0);
    pll.input('areset').srcConnection! <= Const(0);
    pll.input('pfdena').srcConnection! <= Const(1);
    pll.input('scanclk').srcConnection! <= Const(0);
    pll.input('scandata').srcConnection! <= Const(0);
    pll.input('scanclkena').srcConnection! <= Const(0);
    pll.input('configupdate').srcConnection! <= Const(0);
    pll.input('phasecounterselect').srcConnection! <= Const(0, width: 3);
    pll.input('phaseupdown').srcConnection! <= Const(0);
    pll.input('phasestep').srcConnection! <= Const(0);

    final clocks = <Logic>[];
    final buffered = <Logic>[];
    for (var i = 0; i < members.length; i++) {
      final out = pll.output('clk')[i];
      final buf = parent.addSubModule(
        Cyclone4Clkctrl(name: '${members[i].config.name}_clkctrl'),
      );
      buf.connectClock(out);
      buffered.add(out);
      clocks.add(
        namePllClock
            ? buf.output('outclk').named('${members[i].config.name}_clk')
            : buf.output('outclk'),
      );
    }

    final lockBits = cyclone4LockHoldCycles.bitLength - 1;
    final lockSync = Logic(name: '${group}_pllLockSync', width: 2);
    Sequential(clocks.first, [
      lockSync < [lockSync[0], pll.output('locked')].concat(),
    ]);
    final lockCnt = Logic(name: '${group}_pllLockCnt', width: lockBits + 1);
    Sequential(clocks.first, [
      If(
        ~lockSync[1],
        then: [lockCnt < 0],
        orElse: [
          If(~lockCnt[lockBits], then: [lockCnt < lockCnt + 1]),
        ],
      ),
    ]);
    // The flop powers up low, so the reset is held at power-up.
    final lockOk = Logic(name: '${group}_pllLockOk');
    Sequential(clocks.first, [lockOk < (lockSync[1] & lockCnt[lockBits])]);
    final lockHold = (~lockOk).named('${group}_pllLockHold');

    return [
      for (var i = 0; i < members.length; i++)
        _add(
          HarborClockDomain(
            config: members[i].config,
            clk: clocks[i],
            bufferInput: buffered[i],
            reset: _domainReset(
              clocks[i],
              lockHold,
              members[i].config.name,
              wait: HarborResetWait(
                lock: _lockName(pll.output('locked')),
                afterLockCycles: lockSync.width + cyclone4LockHoldCycles + 1,
                afterLockClock: members.first.config.name,
              ),
            ),
            locked: pll.output('locked'),
            achievedFrequencyHz:
                sol.achievedHz[i] == members[i].config.frequency
                ? null
                : sol.achievedHz[i],
            pllClock: namePllClock
                ? (net: '${members[i].config.name}_clk', hz: sol.achievedHz[i])
                : null,
          ),
        ),
    ];
  }

  HarborClockDomain _createXilinxPll(
    HarborClockConfig config,
    int sourceFreq, {
    bool namePllClock = false,
  }) {
    final periodNs = 1e9 / sourceFreq;
    // MMCM: fout = fin * CLKFBOUT_MULT_F / (DIVCLK_DIVIDE * CLKOUT0_DIVIDE_F).
    // The VCO (fin*M/D) MUST land in 600-1200 MHz or the MMCM never locks. The
    // old `mult=ratio*10, outDiv=10` gave VCO=fout*10 (e.g. 480 MHz for 48 MHz,
    // below the 600 min), so every single-PLL Xilinx clock was silently dead.
    // Reuse the two-output solver with secondary=primary and take CLKOUT0.
    final sol = _mmcmDualSolve(sourceFreq, config.frequency, config.frequency);
    final mult = sol.mult;
    final outDiv = sol.out0;
    final divClk = sol.divclk.toDouble();

    final mmcm = parent.addSubModule(
      XilinxMmcme2Adv(
        clkfboutMult: mult,
        clkout0Divide: outDiv,
        divclkDivide: divClk,
        clkinPeriod: periodNs,
        name: '${config.name}_mmcm',
      ),
    );

    mmcm.input('CLKIN1').srcConnection! <= inputClk;
    mmcm.input('CLKIN2').srcConnection! <= Const(0);
    mmcm.input('CLKINSEL').srcConnection! <= Const(1);
    // openXC7 REQUIRES a BUFG in the feedback path (CLKFBOUT -> BUFG -> CLKFBIN),
    // NOT a direct internal feedback. Silicon-verified: with the direct feedback
    // nextpnr drops the MMCM or mis-routes CLKFBIN so it never locks (free VCO).
    // With a BUFG feedback + COMPENSATION ZHOLD it locks and divides exactly.
    final fbBufg = parent.addSubModule(
      XilinxBufg(name: '${config.name}_fbbufg'),
    );
    fbBufg.input('I').srcConnection! <= mmcm.output('CLKFBOUT');
    mmcm.input('CLKFBIN').srcConnection! <= fbBufg.output('O');
    mmcm.input('RST').srcConnection! <= Const(0);
    mmcm.input('PWRDWN').srcConnection! <= Const(0);

    final bufg = parent.addSubModule(XilinxBufg(name: '${config.name}_bufg'));
    bufg.input('I').srcConnection! <= mmcm.output('CLKOUT0');

    // openXC7 MMCM lock hold. The nextpnr-xilinx + prjxray FASM emits the MMCM
    // divider and lock/filter tables correctly, but the LOCKED status output
    // does NOT reach the fabric on silicon (it stays low), so the reset must
    // NOT gate on it. Doing so holds the core dead forever. Instead hold reset
    // with a fixed timer on the RAW input clock that comfortably exceeds the
    // 7-series MMCM lock time (~100 us): a 17-bit counter is 131072 cycles,
    // ~11 ms at 12 MHz. The core boots only after the MMCM has locked and O is
    // a clean clock. Mirrors the SoC power-on counter (no reset of its own, the
    // FPGA INIT=0 power-up value is its initializer).
    final lockCnt = Logic(
      name: '${config.name}_mmcmLockCnt',
      width: _lockTimerBit + 1,
    );
    Sequential(inputClk, [
      If(~lockCnt[_lockTimerBit], then: [lockCnt < lockCnt + 1]),
    ]);
    final lockHold = (~lockCnt[_lockTimerBit]).named(
      '${config.name}_mmcmLockHold',
    );

    // A stable name lets the generated nextpnr clock script find this net.
    final domClk = namePllClock
        ? bufg.output('O').named('${config.name}_clk')
        : bufg.output('O');
    final domain = HarborClockDomain(
      config: config,
      clk: domClk,
      bufferInput: mmcm.output('CLKOUT0'),
      reset: _domainReset(
        domClk,
        lockHold,
        config.name,
        wait: HarborResetWait(timerCycles: lockTimerCycles),
      ),
      locked: mmcm.output('LOCKED'),
      pllClock: namePllClock
          ? (
              net: '${config.name}_clk',
              hz: sourceFreq * mult / (divClk * outDiv),
            )
          : null,
    );
    _domains.add(domain);
    return domain;
  }

  HarborClockDomain _createAsicPll(HarborClockConfig config, int sourceFreq) {
    // ASIC: no specific PLL primitive, just pass through
    // The actual PLL would be an analog block from the PDK
    final soft = softReset;
    final reset = soft == null ? inputReset : (inputReset | soft);
    if (soft != null) _hardResets[reset] = inputReset;
    _directResets.add(reset);
    _inputResetDirect = true;
    _resetInfo[config.name] = HarborDomainResetInfo(
      wait: HarborResetWait.none,
      syncStages: 0,
      softReset: soft != null,
    );
    final domain = HarborClockDomain(
      config: config,
      clk: inputClk,
      reset: reset,
    );
    _domains.add(domain);
    return domain;
  }

  // iCE40 PLL (SB_PLL40_CORE/PAD, SIMPLE feedback) operating limits, from
  // icestorm's icepll.cc (https://github.com/YosysHQ/icestorm/blob/master/icepll/icepll.cc):
  // INPUT 10-133 MHz, OUTPUT 16-275 MHz, PFD 10-133 MHz, VCO 533-1066 MHz.
  // DIVQ is only valid 1-6 (icepll.cc's analyze(): `for (divq = 1; divq <= 6;
  // divq++)`); the old code looped DIVQ 0-7, which includes DIVQ 0 (bypass,
  // not a valid divide stage here) and 7 (unsupported).
  static const double _ice40InputMinHz = 10e6;
  static const double _ice40InputMaxHz = 133e6;
  static const double _ice40OutputMinHz = 16e6;
  static const double _ice40OutputMaxHz = 275e6;
  static const double _ice40PfdMinHz = 10e6;
  static const double _ice40PfdMaxHz = 133e6;
  static const double _ice40VcoMinHz = 533e6;
  static const double _ice40VcoMaxHz = 1066e6;

  /// Calculates PLL dividers for a target frequency on the iCE40 SIMPLE
  /// feedback path. A direct port of icepll.cc's `analyze()`: same loop
  /// order (DIVR outer, DIVF middle, DIVQ inner) and the same strict `<`
  /// comparison (the first candidate found at the best error wins any tie,
  /// no secondary tie-break - icepll.cc has none here).
  ///
  /// Returns (DIVR, DIVF, DIVQ) such that:
  /// fout = (fin * (DIVF + 1)) / ((DIVR + 1) * (1 << DIVQ))
  ///
  /// The old code picked the DIVF that puts `actual` closest to [fout] with
  /// no regard for the PFD or VCO bands, so an in-range-looking divider triple
  /// could still carry a PFD or VCO outside icepll.cc's bands, and the PLL
  /// would never lock. A later, closed-form fix (solving DIVF analytically
  /// per (DIVR, DIVQ) instead of scanning it) checked only that ONE DIVF's
  /// VCO and could falsely reject an input a neighboring DIVF would have
  /// solved (icepll.cc tries every DIVF, not just the one closest to
  /// [fout]'s own ratio). This now scans DIVF exhaustively like icepll.cc
  /// does, and throws instead of returning an unreachable configuration.
  static (int, int, int) calculateDividers(
    int fin,
    int fout, {
    int maxDivr = 15,
    int maxDivf = 127,
    int maxDivq = 6,
  }) {
    if (fin < _ice40InputMinHz || fin > _ice40InputMaxHz) {
      throw ArgumentError(
        'iCE40 PLL input $fin Hz is outside the 10-133 MHz input band.',
      );
    }
    if (fout < _ice40OutputMinHz || fout > _ice40OutputMaxHz) {
      throw ArgumentError(
        'iCE40 PLL output $fout Hz is outside the 16-275 MHz output band.',
      );
    }

    var bestDivr = -1;
    var bestDivf = 0;
    var bestDivq = 0;
    var bestError = double.infinity;

    for (var divr = 0; divr <= maxDivr; divr++) {
      final fpfd = fin / (divr + 1);
      if (fpfd < _ice40PfdMinHz || fpfd > _ice40PfdMaxHz) continue;
      for (var divf = 0; divf <= maxDivf; divf++) {
        final fvco = fpfd * (divf + 1);
        if (fvco < _ice40VcoMinHz || fvco > _ice40VcoMaxHz) continue;
        for (var divq = 1; divq <= maxDivq; divq++) {
          final actual = fvco / (1 << divq);
          final error = (actual - fout).abs();
          if (error < bestError) {
            bestError = error;
            bestDivr = divr;
            bestDivf = divf;
            bestDivq = divq;
          }
        }
      }
    }

    if (bestDivr < 0) {
      throw ArgumentError(
        'No iCE40 PLL solution for $fin Hz -> $fout Hz: no DIVR/DIVF/DIVQ '
        'keeps the PFD (10-133 MHz) and VCO (533-1066 MHz) in band.',
      );
    }

    return (bestDivr, bestDivf, bestDivq);
  }

  static int ice40FilterRange(int pfdFreq) {
    if (pfdFreq < 17000000) return 1;
    if (pfdFreq < 26000000) return 2;
    if (pfdFreq < 44000000) return 3;
    if (pfdFreq < 66000000) return 4;
    if (pfdFreq < 101000000) return 5;
    return 6;
  }
}

/// The clocks [Ddr3PhyEcp5] and [HarborDdr3] need off one ECP5 EHXPLLL: the
/// full-rate DDR3 CK and the CK/4 controller clock, aligned to the same VCO
/// edge. [ddrCk90], [ddrCkDqs], and [idelayRef] mirror [XilinxDdr3Clocks]'s
/// shape so a genip call site can wire either tree the same way, but
/// [Ddr3PhyEcp5] does not use any of the three: DQSBUFM makes its own write
/// strobes once DDRDLLA locks, referenced off [ddrCk] alone. All three are
/// tied to [ddrCk].
class Ecp5Ddr3Clocks {
  const Ecp5Ddr3Clocks({
    required this.ddrCk,
    required this.controllerClk,
    required this.ddrCk90,
    required this.ddrCkDqs,
    required this.idelayRef,
    required this.locked,
    required this.ddrCkMhz,
    required this.controllerClkMhz,
    required this.vcoMhz,
  });

  /// Full-rate DDR3 CK (EHXPLLL CLKOP), [Ddr3PhyEcp5]'s `ddr3Clk`.
  final Logic ddrCk;

  /// CK/4 controller clock (EHXPLLL CLKOS), [Ddr3PhyEcp5]'s `controllerClk`.
  final Logic controllerClk;

  /// Tied to [ddrCk]. [Ddr3PhyEcp5] accepts a `ddr3Clk90` port for the shared
  /// [Ddr3PhyBase] contract but does not wire it to anything.
  final Logic ddrCk90;

  /// Tied to [ddrCk]. No ECP5 use (see [ddrCk90]).
  final Logic ddrCkDqs;

  /// Tied to [ddrCk]. No ECP5 use (see [ddrCk90]).
  final Logic idelayRef;

  /// EHXPLLL LOCK.
  final Logic locked;

  /// Realised DDR CK rate.
  final double ddrCkMhz;

  /// Realised controller clock rate (= [ddrCkMhz] / 4).
  final double controllerClkMhz;

  /// Realised VCO rate.
  final double vcoMhz;
}

/// The real rate in Hz of the controller clock net of a DDR3 clock tree. The
/// tree builders set it, and the SoC reads it for the device tree.
final ddr3ControllerClockHz = Expando<double>('ddr3ControllerClockHz');

/// Builds the ECP5 DDR3 clock tree in [parent]: one EHXPLLL (CLKOP = DDR CK,
/// CLKOS = CK/4 controller clock) driven by [source] at [sourceHz]. Both
/// outputs share one VCO so their rising edges stay aligned, the contract
/// [Ddr3PhyEcp5] and [HarborDdr3] need for the write-launch regear.
///
/// Uses [HarborClockGenerator.ecp5PllSolve] as the single validated divider
/// authority. CLKOP must stay a real, directly-driven output here (it feeds
/// [Ddr3PhyEcp5]'s `ddr3Clk`), so a solve that needs the highres path
/// (`clkosDiv` set: CLKOP feedback-only, CLKOS the exact single output) is
/// rejected rather than silently taken. That path cannot also hand back
/// CLKOP as a used clock. When the solve picks its CLKOP-direct ("simple")
/// result instead, that result's `clkiDiv`/`clkfbDiv`/`clkopDiv` are the
/// same [HarborClockGenerator.ecp5PllDividers] would return for the same
/// inputs (both call the identical internal search), so this always uses
/// the one validated, in-band pair either entry point would hand back.
/// [HarborClockGenerator.ecp5ClkosDiv] then solves the CK/4 secondary off
/// that same VCO.
///
/// Throws [ArgumentError] when [ddrCkHz] does not divide evenly by 4 (no
/// exact CK/4 target), when the solver has no in-band EHXPLLL solution for
/// [sourceHz] -> [ddrCkHz], or when the only in-band solution needs the
/// highres path. A [StateError] double-checks `clkosDiv == 4 * clkopDiv`
/// after the solve: structurally this is always exact (the CLKOS divide
/// formula cancels the nominal target, so no rounding can break a clean 1:4
/// secondary), but the check makes that invariant loud if a future solver
/// change ever violates it.
///
/// [ddrCkHz] defaults to 96 MHz: the litex-boards `gsd_orangecrab.py` proven
/// setting (`sys_clk_freq=48e6` by default, both as the `BaseSoC` default
/// and the `--sys-clk-freq` CLI default; `_CRGSDRAM.pll.create_clkout(
/// cd_sys2x_i, 2*sys_clk_freq)` makes the DDR3 CK, and `ECP5DDRPHY`'s ECLK
/// runs off that same `sys2x` net). [sourceHz] is the OrangeCrab's 48 MHz
/// board oscillator (`oscillatorHz: 48000000` in Harbor's board catalog,
/// `clk48` in `gsd_orangecrab.py`).
Ecp5Ddr3Clocks buildEcp5Ddr3ClockTree(
  BridgeModule parent, {
  required Logic source,
  required int sourceHz,
  int ddrCkHz = 96000000,
  String name = 'ddr3clk',
}) {
  if (ddrCkHz % 4 != 0) {
    throw ArgumentError.value(
      ddrCkHz,
      'ddrCkHz',
      'must divide evenly by 4 for the CK/4 controller clock',
    );
  }
  final controllerHz = ddrCkHz ~/ 4;

  final sol = HarborClockGenerator.ecp5PllSolve(sourceHz, ddrCkHz);
  if (sol.clkosDiv != null) {
    throw ArgumentError(
      'ECP5 DDR3 clock tree: $sourceHz Hz -> $ddrCkHz Hz has no CLKOP-direct '
      'EHXPLLL solution (the solver only reaches it through the highres '
      'CLKOS path, which makes CLKOP feedback-only). This tree needs CLKOP '
      'as the real `ddr3Clk` output, so only a CK the CLKOP-direct search '
      'reaches is accepted.',
    );
  }

  final clkosDiv = HarborClockGenerator.ecp5ClkosDiv(
    sourceHz,
    ddrCkHz,
    controllerHz,
  );
  // CLKOS comes off the same VCO as CLKOP, and the secondary is exactly
  // CLKOP/4, so clkosDiv is always exactly 4x clkopDiv (no rounding can slip
  // this). Checked anyway so a future solver change fails elaboration loudly
  // instead of silently misaligning the controllerClk/ddrCk regear.
  if (clkosDiv != 4 * sol.clkopDiv) {
    throw StateError(
      'ECP5 DDR3 clock tree: CLKOS divide $clkosDiv is not exactly 4x the '
      'CLKOP divide ${sol.clkopDiv} (source=$sourceHz ck=$ddrCkHz). '
      'controllerClk and ddrCk would not share one VCO at an exact 1:4 '
      'ratio.',
    );
  }

  // LiteX's ECP5PLL gives every 0-degree clkout CPHASE = DIV - 1, FPHASE = 0
  // (lattice_ecp5.py do_finalize: CPHASE = (phase >> 3) + (div - 1), phase 0
  // for 0 degrees). The same formula on CLKOP and CLKOS lines up both rising
  // edges, so CK/4's edge lands on a CK edge instead of half a CK off it.
  final feedback = Logic(name: '${name}_pll_fb');
  final pll = parent.addSubModule(
    Ecp5Ehxplll(
      clkiDiv: sol.clkiDiv,
      clkfbDiv: sol.clkfbDiv,
      clkopDiv: sol.clkopDiv,
      clk: source,
      clkfb: feedback,
      clkopCphase: sol.clkopDiv - 1,
      clkosDiv: clkosDiv,
      clkosCphase: clkosDiv - 1,
      name: '${name}_pll',
    ),
  );
  feedback <= pll.output('CLKOP');

  final ddrCk = pll.output('CLKOP');
  final controllerClk = pll.output('CLKOS');
  ddr3ControllerClockHz[controllerClk] = sol.fout / 4;

  return Ecp5Ddr3Clocks(
    ddrCk: ddrCk,
    controllerClk: controllerClk,
    ddrCk90: ddrCk,
    ddrCkDqs: ddrCk,
    idelayRef: ddrCk,
    locked: pll.output('LOCK'),
    ddrCkMhz: sol.fout / 1.0e6,
    controllerClkMhz: sol.fout / 1.0e6 / 4,
    vcoMhz: sol.vco / 1.0e6,
  );
}

/// Local copies of the final release flop of a domain reset. Each of the
/// [copies] outputs comes from its own flop, and synthesis keeps each flop,
/// so each copy drives its own part of the reset fanout. A copy sets at once
/// on `reset_assert` and clears on the edge after `release_in` goes high.
/// All copies share the stage before them, so they release on the same edge.
/// On the domain reset pipe of [HarborClockGenerator], this is also the edge
/// where the domain reset releases.
class HarborRegisteredResetBranch extends BridgeModule
    implements HarborPreserveRegisters {
  /// The number of outputs.
  final int copies;

  HarborRegisteredResetBranch({required super.name, this.copies = 1})
    : super(
        copies == 1
            ? 'HarborRegisteredResetBranch'
            : 'HarborRegisteredResetBranch_x$copies',
      ) {
    if (copies < 1) {
      throw ArgumentError.value(copies, 'copies', 'must be at least 1');
    }
    createPort('clk', PortDirection.input);
    createPort('reset_assert', PortDirection.input);
    createPort('release_in', PortDirection.input);
    final flops = [
      for (var i = 0; i < copies; i++)
        Logic(name: i == 0 ? 'reset_q' : 'reset_q_$i'),
    ];
    Sequential(
      input('clk'),
      [for (final q in flops) q < ~input('release_in')],
      reset: input('reset_assert'),
      asyncReset: true,
      resetValues: {for (final q in flops) q: Const(1)},
    );
    // A ROHD flop does not see a reset that is high from time 0.
    harborSimPowerUp(input('clk'), flops, value: 1);
    for (var i = 0; i < copies; i++) {
      addOutput(outputName(i)) <= flops[i];
    }
  }

  /// The output port name of copy [i].
  static String outputName(int i) => i == 0 ? 'reset_out' : 'reset_out_$i';

  /// The outputs, one for each copy.
  List<Logic> get resetOuts => [
    for (var i = 0; i < copies; i++) output(outputName(i)),
  ];
}

/// The half periods in ps of the clocks of one related group, so that the
/// ratios between them are exact. [rootHz] is the rate of the root, and
/// [members] maps the port of each clock to its ratio to the root. The half
/// period of the root is the one nearest `1e12 / (2 * rootHz)` that makes the
/// half period of each member a whole number of ps. The harness gives each
/// clock a rising edge at time 0, so the rising edges line up at each common
/// multiple of the periods, as on the outputs of one PLL.
Map<String, int> harborRelatedHalfPeriodsPs(
  int rootHz,
  Map<String, ({int mul, int div})> members,
) {
  var step = 1;
  final reduced = <String, ({int mul, int div})>{};
  for (final e in members.entries) {
    final g = e.value.mul.gcd(e.value.div);
    final r = (mul: e.value.mul ~/ g, div: e.value.div ~/ g);
    reduced[e.key] = r;
    step = step ~/ step.gcd(r.mul) * r.mul;
  }
  final ideal = 1e12 / (2 * rootHz) / step;
  final rootHalf = (ideal.round() < 1 ? 1 : ideal.round()) * step;
  return {
    for (final e in reduced.entries)
      e.key: rootHalf ~/ e.value.mul * e.value.div,
  };
}

/// Clocks for a ROHD simulation of one related group, from one schedule. Each
/// clock in [halfPeriodsPs] rises when the group starts and toggles every
/// half period, so the ratios hold exactly and the rising edges line up at
/// each common multiple of the periods. Use [harborRelatedHalfPeriodsPs] for
/// the half periods. Make it before [Simulator.run].
class HarborSimClockGroup {
  /// The clock of each name of [halfPeriodsPs].
  final Map<String, Logic> clocks;

  final Map<String, int> _halfPs;
  late final int _step;
  late final int _start;

  HarborSimClockGroup(Map<String, int> halfPeriodsPs)
    : _halfPs = Map.of(halfPeriodsPs),
      clocks = {for (final n in halfPeriodsPs.keys) n: Logic(name: n)} {
    if (_halfPs.values.any((h) => h < 1)) {
      throw ArgumentError('every half period must be 1 ps or more');
    }
    _step = _halfPs.values.reduce((a, b) => a.gcd(b));
    for (final c in clocks.values) {
      c.put(0);
    }
    _start = Simulator.time;
    Simulator.registerAction(_start, _tick);
  }

  void _tick() {
    final now = Simulator.time;
    for (final e in _halfPs.entries) {
      if ((now - _start) % e.value == 0) {
        final c = clocks[e.key]!;
        c.put(~c.value);
      }
    }
    Simulator.registerAction(now + _step, _tick);
  }
}
