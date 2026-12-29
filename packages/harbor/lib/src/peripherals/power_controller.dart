import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../clock/cdc.dart' show harborInterruptFlop;
import 'reset_controller.dart';
import '../soc/acpi.dart';
import '../soc/board.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import '../soc/target.dart';

/// A sleep state that the controller can enter.
enum HarborSleepState {
  /// Standby: the hart clock stops and the memory keeps running.
  s1,

  /// Suspend to RAM.
  s3,

  /// Hibernate. Software saves the memory, then the board powers off.
  s4,

  /// Soft off.
  s5,
}

/// How the target does a cold reset, which starts everything as at power-on.
enum HarborColdReset {
  /// No cold reset.
  none,

  /// Load IPROG through the Xilinx ICAPE2. It reloads the default image.
  xilinxIcap,

  /// Pull the ECP5 PROGRAMN pin low.
  ecp5Programn,
}

/// Which level of the power key pin means pressed.
enum HarborKeyPolarity { activeLow, activeHigh }

/// The build options of a [HarborPowerController].
class HarborPowerControllerConfig {
  /// The sleep states that SLEEP_CONTROL accepts.
  final Set<HarborSleepState> states;

  /// Whether reboot level 0, a warm reset, is present.
  final bool warm;

  /// How a cold reset, reboot level 1, is done on the target, or none.
  final HarborColdReset cold;

  /// Whether the board has a power key pin.
  final bool powerKey;

  /// Whether a press of the power key wakes the system.
  final bool wakeKey;

  /// Whether the wake timer is present.
  final bool wakeTimer;

  /// The names of the wake interrupt lines, in order.
  final List<String> wakeIrqs;

  /// The number of 32-bit scratch words.
  final int scratchWords;

  /// The time in milliseconds that a key level must hold to count.
  final int debounceMs;

  /// The time in milliseconds that a held key forces the board action.
  final int forceOffMs;

  /// The pin level that means pressed.
  final HarborKeyPolarity keyPolarity;

  /// The frequency of the always-on clock in Hz.
  final int clockHz;

  /// Whether the board has a `shutdown` pin that removes the power.
  final bool shutdownPin;

  /// The value of an 8-bit write to RESET that starts a reboot.
  final int resetValue;

  /// The SLP_TYP value of each state in [states].
  final Map<HarborSleepState, int> sleepTypes;

  /// The wake source count that fits in CAPS and the wake registers.
  static const maxWakeSources = 16;

  /// The most scratch words that fit in the register window.
  static const maxScratchWords = 64;

  /// The time in milliseconds that `shutdown` stays high.
  static const shutdownHoldMs = 600;

  /// The most that the ICAPE2 clock can run at, in Hz.
  static const maxIcapHz = 70000000;

  /// The wake source index of the power key.
  static const keySource = 0;

  /// The wake source index of the wake timer.
  static const timerSource = 1;

  /// The wake source index of the first wake interrupt line.
  static const irqSourceBase = 2;

  static const _defaultSleepTypes = {
    HarborSleepState.s1: 1,
    HarborSleepState.s3: 3,
    HarborSleepState.s4: 4,
    HarborSleepState.s5: 5,
  };

  HarborPowerControllerConfig({
    this.states = const {},
    this.warm = true,
    this.cold = HarborColdReset.none,
    this.powerKey = true,
    this.wakeKey = true,
    this.wakeTimer = true,
    this.wakeIrqs = const [],
    this.scratchWords = 4,
    this.debounceMs = 20,
    this.forceOffMs = 4000,
    this.keyPolarity = HarborKeyPolarity.activeHigh,
    required this.clockHz,
    this.shutdownPin = false,
    this.resetValue = 0xA5,
    Map<HarborSleepState, int>? sleepTypes,
  }) : sleepTypes = {
         for (final s in states)
           s: (sleepTypes ?? _defaultSleepTypes)[s] ?? _defaultSleepTypes[s]!,
       } {
    if (clockHz < 1000 || clockHz % 1000 != 0) {
      throw ArgumentError.value(
        clockHz,
        'clockHz',
        'must be a multiple of 1000, so a millisecond is a whole number of '
            'clock cycles',
      );
    }
    if (debounceMs < 1) {
      throw ArgumentError.value(debounceMs, 'debounceMs', 'must be 1 or more');
    }
    if (forceOffMs <= debounceMs) {
      throw ArgumentError.value(
        forceOffMs,
        'forceOffMs',
        'must be more than debounceMs',
      );
    }
    if (scratchWords < 0 || scratchWords > maxScratchWords) {
      throw ArgumentError.value(
        scratchWords,
        'scratchWords',
        'must be 0 to $maxScratchWords',
      );
    }
    if (resetValue < 0 || resetValue > 0xFF) {
      throw ArgumentError.value(resetValue, 'resetValue', 'must be 8 bits');
    }
    if (!warm && cold == HarborColdReset.none) {
      throw ArgumentError('a reboot level needs warm or a cold reset');
    }
    if (wakeKey && !powerKey) {
      throw ArgumentError('wakeKey needs powerKey');
    }
    if (irqSourceBase + wakeIrqs.length > maxWakeSources) {
      throw ArgumentError.value(
        wakeIrqs.length,
        'wakeIrqs',
        'at most ${maxWakeSources - irqSourceBase} lines fit',
      );
    }
    if (wakeIrqs.toSet().length != wakeIrqs.length ||
        wakeIrqs.any((n) => !RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(n))) {
      throw ArgumentError.value(
        wakeIrqs,
        'wakeIrqs',
        'names must be unique and use a-z, 0-9 and _',
      );
    }
    for (final e in this.sleepTypes.entries) {
      if (e.value < 0 || e.value > 7) {
        throw ArgumentError.value(
          e.value,
          'sleepTypes',
          'SLP_TYP of ${e.key.name} must be 0 to 7',
        );
      }
    }
    if (this.sleepTypes.values.toSet().length != this.sleepTypes.length) {
      throw ArgumentError.value(
        this.sleepTypes,
        'sleepTypes',
        'two states have one SLP_TYP',
      );
    }
    final needsWake = states.any(
      (s) =>
          !((s == HarborSleepState.s5 || s == HarborSleepState.s4) &&
              shutdownPin),
    );
    if (needsWake && wakeMask == 0) {
      throw ArgumentError(
        'a sleep state needs a wake source: the power key, the wake timer '
        'or a wake line',
      );
    }
    if (cold == HarborColdReset.xilinxIcap && clockHz > maxIcapHz) {
      throw ArgumentError.value(
        clockHz,
        'clockHz',
        'the ICAPE2 clock is the controller clock and must be $maxIcapHz Hz '
            'or less',
      );
    }
  }

  /// The states of [states] in the order of [HarborSleepState].
  List<HarborSleepState> get orderedStates => [
    for (final s in HarborSleepState.values)
      if (states.contains(s)) s,
  ];

  /// The clock cycles in one millisecond.
  int get tickCycles => clockHz ~/ 1000;

  /// Whether the controller can wake from the power key.
  bool get hasKeyWake => powerKey && wakeKey;

  /// The wake sources that are present, one bit per source.
  int get wakeMask =>
      (hasKeyWake ? 1 << keySource : 0) |
      (wakeTimer ? 1 << timerSource : 0) |
      (((1 << wakeIrqs.length) - 1) << irqSourceBase);

  /// The reset value of REBOOT_MODE: 0 is warm, 1 is cold.
  int get defaultRebootMode => warm ? 0 : 1;

  /// A description of the options that is safe in a module name.
  String get nameToken => [
    orderedStates.map((s) => s.name).join(),
    warm ? 'w' : 'nw',
    cold.name,
    powerKey ? 'k' : 'nk',
    wakeKey ? 'wk' : 'nwk',
    wakeTimer ? 'wt' : 'nwt',
    wakeIrqs.join('-'),
    's$scratchWords',
    'db$debounceMs',
    'fo$forceOffMs',
    keyPolarity.name,
    'c$clockHz',
    shutdownPin ? 'sd' : 'nsd',
    'rv$resetValue',
    sleepTypes.entries.map((e) => '${e.key.name}${e.value}').join(),
  ].join('_');

  /// Throws when the options do not fit the [target], the [board] or the
  /// memory controller.
  ///
  /// [memorySelfRefresh] says whether the memory controller has a
  /// self-refresh port. Suspend to RAM needs it.
  void check({
    HarborFpgaTarget? target,
    HarborBoard? board,
    required bool memorySelfRefresh,
  }) {
    if (states.contains(HarborSleepState.s3) && !memorySelfRefresh) {
      throw StateError(
        'the s3 state needs a memory controller with self-refresh',
      );
    }
    if (target != null) {
      final vendor = target.vendor;
      final ok = switch (cold) {
        HarborColdReset.none => true,
        HarborColdReset.xilinxIcap =>
          vendor == HarborFpgaVendor.vivado ||
              vendor == HarborFpgaVendor.openXc7,
        HarborColdReset.ecp5Programn => vendor == HarborFpgaVendor.ecp5,
      };
      if (!ok) {
        throw StateError(
          'cold reset ${cold.name} does not fit a ${vendor.name} '
          'target',
        );
      }
    }
    if (board != null) {
      if (shutdownPin && !board.pins.containsKey('shutdown')) {
        throw StateError('board ${board.name} has no shutdown pin');
      }
      if (cold == HarborColdReset.ecp5Programn &&
          !board.pins.containsKey('programn')) {
        throw StateError('board ${board.name} has no programn pin');
      }
      if (powerKey && !board.pins.containsKey('power_key')) {
        throw StateError('board ${board.name} has no power_key pin');
      }
    }
  }

  @override
  String toString() => 'HarborPowerControllerConfig($nameToken)';
}

/// Always-on power controller.
///
/// It runs on a clock that is never gated and resets only on the power-on
/// reset or the reset pin. It holds the sleep state, the wake sources, the
/// reboot request and the power key.
///
/// Register map (each register in its own 64-bit-aligned slot):
/// - 0x00: CAPS (RO). Bit 0 warm, 1 cold, 2 power off, 3 s1, 4 s3,
///   5 s5, 6 s4, 7 power key. Bits 15:8 scratch words, bits 31:16 wake
///   sources present.
/// - 0x08: RESET. A write of [HarborPowerControllerConfig.resetValue] starts
///   a reboot. A read gives 0.
/// - 0x10: REBOOT_MODE. 0 is warm, 1 is cold.
/// - 0x20: SLEEP_CONTROL. SLP_TYP in bits 4:2, SLP_EN in bit 5.
/// - 0x28: SLEEP_STATUS. Bit 7 WAK_STS (W1C). Bit 0 s1, 1 s3, 2 s5 active.
/// - 0x30: WAKE_EN. Bit 0 power key, 1 timer, 2 and up the wake lines.
/// - 0x38: WAKE_STATUS (W1C), the same bits.
/// - 0x40: WAKE_TIMER low, 0x48: WAKE_TIMER high. A down counter in ms.
/// - 0x50: RESET_CAUSE (W1C). Bit 0 power-on, 1 external, 2 warm reboot,
///   3 watchdog, 4 resume from s1, 5 resume from s3, 6 wake from soft off,
///   7 forced.
/// - 0x58: KEY_STATUS. Bit 0 pressed, bit 1 press event (W1C), bit 2 release
///   event (W1C).
/// - 0x60: IRQ_ENABLE. Bit 0 press event, bit 1 release event.
/// - 0x80 + 8 * n: SCRATCH[n].
///
/// A press of the key while the system runs sets the press event. A press
/// while a sleep state is active is a wake source. A hold of
/// `forceOffMs` forces the board action with no software step: `shutdown`
/// on a board with a real power off, otherwise a request for a system reset.
class HarborPowerController extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborNarrowSlaveOk {
  /// The build options.
  final HarborPowerControllerConfig config;

  /// Base address in the SoC memory map.
  final int baseAddress;

  /// Bus slave port.
  late final BusSlavePort bus;

  /// Byte offsets of the registers.
  static const capsOffset = 0x00;
  static const resetOffset = 0x08;
  static const rebootModeOffset = 0x10;
  static const sleepControlOffset = 0x20;
  static const sleepStatusOffset = 0x28;
  static const wakeEnOffset = 0x30;
  static const wakeStatusOffset = 0x38;
  static const wakeTimerLoOffset = 0x40;
  static const wakeTimerHiOffset = 0x48;
  static const resetCauseOffset = 0x50;
  static const keyStatusOffset = 0x58;
  static const irqEnableOffset = 0x60;
  static const scratchOffset = 0x80;

  /// The bits of RESET_CAUSE.
  static const causePor = 1 << 0;
  static const causeExternal = 1 << 1;
  static const causeWarm = 1 << 2;
  static const causeWatchdog = 1 << 3;
  static const causeResumeS1 = 1 << 4;
  static const causeResumeS3 = 1 << 5;
  static const causeSoftOff = 1 << 6;
  static const causeForced = 1 << 7;

  /// Interrupt output, for the key events.
  Logic get interrupt => output('interrupt');

  /// A one-cycle request for a system reset.
  Logic get resetRequest => output('reset_request');

  /// High while the board must remove the power.
  Logic get shutdown => output('shutdown');

  /// High while the hart clock must be gated for s1.
  Logic get s1Gate => output('s1_gate');

  /// High while s3 is active.
  Logic get s3Active => output('s3_active');

  /// High while s5 or s4 is active.
  Logic get s5Active => output('s5_active');

  /// Active low pulse that reloads an ECP5 from its flash.
  Logic get programn => output('programn');

  HarborPowerController({
    required this.config,
    required this.baseAddress,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborPowerController', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: 12,
             dataWidth: 32,
             cross: crossFabricClock,
           ),
           config.nameToken,
         ]),
         name: name ?? 'power',
       ) {
    final cfg = config;
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('ext_reset', PortDirection.input);
    createPort('reset_start', PortDirection.input);
    createPort('reset_source', PortDirection.input, width: 3);
    if (cfg.powerKey) createPort('power_key', PortDirection.input);
    if (cfg.wakeIrqs.isNotEmpty) {
      createPort('wake_irq', PortDirection.input, width: cfg.wakeIrqs.length);
    }
    addOutput('interrupt');
    addOutput('reset_request');
    addOutput('s1_gate');
    addOutput('s3_active');
    addOutput('s5_active');
    if (cfg.shutdownPin) addOutput('shutdown');
    if (cfg.cold == HarborColdReset.ecp5Programn) {
      addOutput('programn');
    }
    if (cfg.cold == HarborColdReset.xilinxIcap) {
      addOutput('icap_csib');
      addOutput('icap_rdwrb');
      addOutput('icap_i', width: 32);
    }

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: 12,
      dataWidth: 32,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );

    final clk = input('clk');
    final reset = input('reset');
    final busReset = bus.reset;
    final hasIcap = cfg.cold == HarborColdReset.xilinxIcap;
    final hasProgn = cfg.cold == HarborColdReset.ecp5Programn;
    final hasCold = cfg.cold != HarborColdReset.none;

    Logic zero() => Const(0);
    Logic c(int v, int w) => Const(v, width: w);

    // The millisecond tick.
    final preW = cfg.tickCycles.bitLength;
    final prescale = Logic(name: 'prescale', width: preW);
    final tick = prescale.eq(c(cfg.tickCycles - 1, preW)).named('tick');

    // The key, synchronised and debounced.
    final keySync = Logic(name: 'key_sync', width: 2);
    final keyStable = Logic(name: 'key_stable');
    final debW = cfg.debounceMs.bitLength;
    final debCount = Logic(name: 'deb_count', width: debW);
    final holdW = cfg.forceOffMs.bitLength;
    final holdCount = Logic(name: 'hold_count', width: holdW);
    final forcedDone = Logic(name: 'forced_done');
    final keyArmed = Logic(name: 'key_armed');
    final keyWakeHeld = Logic(name: 'key_wake_held');
    Logic pressPulse = zero();
    Logic releasePulse = zero();
    Logic releaseAccept = zero();
    Logic forcedEv = zero();
    final keyLevel = Logic(name: 'key_level');
    if (cfg.powerKey) {
      keyLevel <=
          (cfg.keyPolarity == HarborKeyPolarity.activeLow
                  ? ~keySync[1]
                  : keySync[1])
              .named('key_pressed');
      final accept =
          (keyLevel ^ keyStable) & tick & debCount.eq(c(cfg.debounceMs, debW));
      pressPulse = (accept & keyLevel & keyArmed).named('press_pulse');
      releaseAccept = (accept & ~keyLevel).named('release_accept');
      releasePulse = (releaseAccept & keyArmed).named('release_pulse');
      forcedEv =
          (keyStable &
                  keyArmed &
                  tick &
                  ~forcedDone &
                  holdCount.eq(c(cfg.forceOffMs, holdW)))
              .named('forced_ev');
    } else {
      keyLevel <= zero();
    }

    // Sleep state: 0 run, 1 s1, 2 s3, 3 s5 or s4.
    final sleepState = Logic(name: 'sleep_state', width: 2);
    final asleep = sleepState.neq(c(0, 2)).named('asleep');
    final slpTyp = Logic(name: 'slp_typ', width: 3);
    final wakSts = Logic(name: 'wak_sts');

    // Wake sources.
    final wakeEn = Logic(name: 'wake_en', width: 16);
    final wakeStatus = Logic(name: 'wake_status', width: 16);
    final timerBits = 64;
    final timer = Logic(name: 'wake_timer', width: timerBits);
    final irqCount = cfg.wakeIrqs.length;
    final irqSync0 = Logic(
      name: 'irq_sync0',
      width: irqCount == 0 ? 1 : irqCount,
    );
    final irqSync1 = Logic(
      name: 'irq_sync1',
      width: irqCount == 0 ? 1 : irqCount,
    );
    final timerExpire =
        (cfg.wakeTimer ? tick & timer.eq(c(1, timerBits)) : zero()).named(
          'timer_expire',
        );
    final wakeSetBits = <Logic>[
      for (var i = 0; i < 16; i++)
        if (i == HarborPowerControllerConfig.keySource && cfg.hasKeyWake)
          pressPulse & wakeEn[i]
        else if (i == HarborPowerControllerConfig.timerSource && cfg.wakeTimer)
          timerExpire & wakeEn[i]
        else if (i >= HarborPowerControllerConfig.irqSourceBase &&
            i - HarborPowerControllerConfig.irqSourceBase < irqCount)
          irqSync1[i - HarborPowerControllerConfig.irqSourceBase] & wakeEn[i]
        else
          zero(),
    ];
    final wakeSet = mux(
      asleep,
      wakeSetBits.rconcat(),
      c(0, 16),
    ).named('wake_set');
    final resumeEv = (asleep & (wakeStatus & wakeEn).or()).named('resume_ev');

    // The bus decode.
    final access = (bus.stb & ~bus.ack & ~busReset).named('access');
    final window = bus.windowAddr(0x1000);
    Logic hit(int offset) => window.eq(c(offset, 12));
    Logic wrAt(int offset) => access & bus.we & hit(offset);
    Logic wrByte(int offset) => wrAt(offset) & bus.selAny(offset, 1);

    final resetWr =
        (wrByte(resetOffset) &
                bus.dataIn.getRange(0, 8).eq(c(cfg.resetValue, 8)))
            .named('reset_wr');
    final sleepEnter = (wrByte(sleepControlOffset) & bus.dataIn[5] & ~asleep)
        .named('sleep_enter');
    final enterTyp = bus.dataIn.getRange(2, 5);
    Logic enterState(HarborSleepState s) => cfg.states.contains(s)
        ? sleepEnter & enterTyp.eq(c(cfg.sleepTypes[s]!, 3))
        : zero();
    final enterS1 = enterState(HarborSleepState.s1);
    final enterS3 = enterState(HarborSleepState.s3);
    final enterOff =
        enterState(HarborSleepState.s4) | enterState(HarborSleepState.s5);

    final rebootMode = Logic(name: 'reboot_mode');
    final resumeFromOff = resumeEv & sleepState.eq(c(3, 2));
    final rebootEv = (resetWr | resumeFromOff).named('reboot_ev');
    final modeWarm = cfg.warm ? (hasCold ? ~rebootMode : Const(1)) : zero();
    final modeCold = hasCold ? (cfg.warm ? rebootMode : Const(1)) : zero();

    final wakeClear = mux(
      wrAt(wakeStatusOffset),
      bus.selMasked(wakeStatusOffset, 16),
      c(0, 16),
    );
    final causeClear = mux(
      wrAt(resetCauseOffset),
      bus.selMasked(resetCauseOffset, 8),
      c(0, 8),
    );
    final keyWr = wrByte(keyStatusOffset);

    // A reset that the reset controller starts. One that this block asked
    // for is not a second cause.
    final ownPending = Logic(name: 'own_pending');
    final start = input('reset_start');
    final source = input('reset_source');
    Logic isSource(HarborResetSource r) => start & source.eq(c(r.index, 3));
    final syscon = isSource(HarborResetSource.software) & ~ownPending;

    // The cause bits to set this cycle.
    final causeSet = [
      zero(), // power-on, set by reset
      isSource(HarborResetSource.external_) | isSource(HarborResetSource.debug),
      (rebootEv & modeWarm) | syscon,
      isSource(HarborResetSource.watchdog),
      resumeEv & sleepState.eq(c(1, 2)),
      resumeEv & sleepState.eq(c(2, 2)),
      resumeFromOff,
      forcedEv,
    ].rconcat().named('cause_set');

    final cause = Logic(name: 'cause', width: 8);
    final scratch = [
      for (var i = 0; i < cfg.scratchWords; i++)
        Logic(name: 'scratch$i', width: 32),
    ];
    final keyPressEv = Logic(name: 'key_press_ev');
    final keyReleaseEv = Logic(name: 'key_release_ev');
    final irqEn = Logic(name: 'irq_en', width: 2);
    final resetReqReg = Logic(name: 'reset_req');
    final shutdownReg = Logic(name: 'shutdown_reg');
    final shutdownCount = Logic(name: 'shutdown_count', width: 10);
    final progActive = Logic(name: 'prog_active');
    final progCount = Logic(name: 'prog_count', width: 2);
    final icapIdx = Logic(name: 'icap_idx', width: 4);
    final icapCsib = Logic(name: 'icap_csib_reg');
    final icapData = Logic(name: 'icap_data', width: 32);

    interrupt <=
        harborInterruptFlop(
          clk,
          reset,
          (keyPressEv & irqEn[0]) | (keyReleaseEv & irqEn[1]),
          cross: crossFabricClock,
        );
    resetRequest <= resetReqReg;
    s1Gate <= sleepState.eq(c(1, 2));
    s3Active <= sleepState.eq(c(2, 2));
    s5Active <= sleepState.eq(c(3, 2));
    if (cfg.shutdownPin) shutdown <= shutdownReg;
    if (hasProgn) programn <= ~progActive;
    if (hasIcap) {
      output('icap_csib') <= icapCsib;
      output('icap_rdwrb') <= Const(0);
      output('icap_i') <= icapData;
    }

    // The IPROG words, bit-swapped in each byte (UG470 Table 7-1).
    final icapWords = <Logic>[
      c(0xFFFFFFFF, 32),
      c(0x5599AA66, 32),
      c(0x04000000, 32),
      c(0x0C400080, 32),
      c(0x00000000, 32),
      c(0x04000000, 32),
      c(0x0C000180, 32),
      c(0x000000F0, 32),
      c(0x04000000, 32),
      c(0x04000000, 32),
    ];

    // The key synchroniser also runs in reset, so a key held at power-on reads
    // as pressed when the reset ends. The reset needs 2 clock cycles.
    Sequential(clk, [
      if (cfg.powerKey) keySync < [keySync[0], input('power_key')].concat(),
    ]);

    Sequential(clk, [
      If(
        reset,
        then: [
          prescale < c(0, preW),
          keyStable < Const(1),
          debCount < c(0, debW),
          holdCount < c(0, holdW),
          forcedDone < zero(),
          keyArmed < zero(),
          keyWakeHeld < zero(),
          sleepState < c(0, 2),
          slpTyp < c(0, 3),
          wakSts < zero(),
          wakeEn < c(0, 16),
          wakeStatus < c(0, 16),
          timer < c(0, timerBits),
          irqSync0 < c(0, irqSync0.width),
          irqSync1 < c(0, irqSync1.width),
          rebootMode < Const(cfg.defaultRebootMode),
          cause <
              mux(
                input('ext_reset'),
                c(HarborPowerController.causeExternal, 8),
                c(HarborPowerController.causePor, 8),
              ),
          for (final s in scratch) s < c(0, 32),
          keyPressEv < zero(),
          keyReleaseEv < zero(),
          irqEn < c(0, 2),
          resetReqReg < zero(),
          ownPending < zero(),
          shutdownReg < zero(),
          shutdownCount < c(0, 10),
          progActive < zero(),
          progCount < c(0, 2),
          icapIdx < c(0, 4),
          icapCsib < Const(1),
          icapData < c(0, 32),
        ],
        orElse: [
          // The millisecond tick.
          If(
            tick,
            then: [prescale < c(0, preW)],
            orElse: [prescale < prescale + 1],
          ),
          if (irqCount > 0) ...[
            irqSync0 < input('wake_irq'),
            irqSync1 < irqSync0,
          ],

          // Debounce, then the hold timer for the forced action.
          if (cfg.powerKey) ...[
            If(
              keyLevel.neq(keyStable),
              then: [
                If(
                  tick,
                  then: [
                    If(
                      debCount.eq(c(cfg.debounceMs, debW)),
                      then: [keyStable < keyLevel, debCount < c(0, debW)],
                      orElse: [debCount < debCount + 1],
                    ),
                  ],
                ),
              ],
              orElse: [debCount < c(0, debW)],
            ),
            If(releaseAccept, then: [keyArmed < Const(1)]),
            If(pressPulse & asleep, then: [keyWakeHeld < Const(1)]),
            If(releasePulse, then: [keyWakeHeld < zero()]),
            If(
              keyStable,
              then: [
                If(
                  tick & keyArmed & holdCount.lt(c(cfg.forceOffMs, holdW)),
                  then: [holdCount < holdCount + 1],
                ),
                If(forcedEv, then: [forcedDone < Const(1)]),
              ],
              orElse: [holdCount < c(0, holdW), forcedDone < zero()],
            ),
          ],

          // The wake timer counts down in milliseconds.
          if (cfg.wakeTimer)
            If(tick & timer.neq(c(0, timerBits)), then: [timer < timer - 1]),

          // Sleep entry and wake.
          If(enterS1, then: [sleepState < c(1, 2), slpTyp < enterTyp]),
          If(enterS3, then: [sleepState < c(2, 2), slpTyp < enterTyp]),
          If(enterOff, then: [sleepState < c(3, 2), slpTyp < enterTyp]),
          If(resumeEv, then: [sleepState < c(0, 2), wakSts < Const(1)]),
          If(forcedEv | (rebootEv & modeWarm), then: [sleepState < c(0, 2)]),
          If(
            wrByte(sleepStatusOffset) & bus.dataIn[7],
            then: [wakSts < zero()],
          ),

          // The reboot and forced actions.
          resetReqReg < zero(),
          If(resetReqReg, then: [ownPending < Const(1)]),
          If(start, then: [ownPending < zero()]),
          If(
            (rebootEv & modeWarm) | (cfg.shutdownPin ? zero() : forcedEv),
            then: [resetReqReg < Const(1)],
          ),
          if (cfg.shutdownPin) ...[
            If(
              shutdownReg & tick,
              then: [
                If(
                  shutdownCount.eq(
                    c(HarborPowerControllerConfig.shutdownHoldMs, 10),
                  ),
                  then: [shutdownReg < zero(), shutdownCount < c(0, 10)],
                  orElse: [shutdownCount < shutdownCount + 1],
                ),
              ],
            ),
            If(
              enterOff | forcedEv,
              then: [shutdownReg < Const(1), shutdownCount < c(0, 10)],
            ),
          ],
          if (hasProgn) ...[
            If(
              progActive & tick,
              then: [
                If(
                  progCount.eq(c(2, 2)),
                  then: [progActive < zero(), progCount < c(0, 2)],
                  orElse: [progCount < progCount + 1],
                ),
              ],
            ),
            If(
              rebootEv & modeCold,
              then: [progActive < Const(1), progCount < c(0, 2)],
            ),
          ],
          if (hasIcap) ...[
            icapCsib < Const(1),
            If(
              icapIdx.neq(c(0, 4)),
              then: [
                icapCsib < zero(),
                Case(icapIdx, [
                  for (var i = 0; i < icapWords.length; i++)
                    CaseItem(c(i + 1, 4), [icapData < icapWords[i]]),
                ]),
                If(
                  icapIdx.eq(c(icapWords.length, 4)),
                  then: [icapIdx < c(0, 4)],
                  orElse: [icapIdx < icapIdx + 1],
                ),
              ],
            ),
            If(rebootEv & modeCold, then: [icapIdx < c(1, 4)]),
          ],

          // Bus writes.
          if (cfg.warm && hasCold)
            If(wrByte(rebootModeOffset), then: [rebootMode < bus.dataIn[0]]),
          If(
            wrAt(wakeEnOffset),
            then: [
              wakeEn <
                  (bus.selMerge(wakeEn, wakeEnOffset) & c(cfg.wakeMask, 16)),
            ],
          ),
          wakeStatus < ((wakeStatus & ~wakeClear) | wakeSet),
          if (cfg.wakeTimer) ...[
            If(
              wrAt(wakeTimerLoOffset),
              then: [
                timer <
                    [
                      timer.getRange(32, timerBits),
                      bus.selMerge(timer.getRange(0, 32), wakeTimerLoOffset),
                    ].concat(),
              ],
            ),
            If(
              wrAt(wakeTimerHiOffset),
              then: [
                timer <
                    [
                      bus.selMerge(
                        timer.getRange(32, timerBits),
                        wakeTimerHiOffset,
                      ),
                      timer.getRange(0, 32),
                    ].concat(),
              ],
            ),
          ],
          cause < ((cause & ~causeClear) | causeSet),
          if (cfg.powerKey) ...[
            If(
              wrByte(irqEnableOffset),
              then: [irqEn < bus.dataIn.getRange(0, 2)],
            ),
            keyPressEv <
                ((keyPressEv & ~(keyWr & bus.dataIn[1])) |
                    (pressPulse & ~asleep)),
            keyReleaseEv <
                ((keyReleaseEv & ~(keyWr & bus.dataIn[2])) |
                    (releasePulse & ~asleep & ~keyWakeHeld)),
          ],
          for (var i = 0; i < scratch.length; i++)
            If(
              wrAt(scratchOffset + 8 * i),
              then: [
                scratch[i] < bus.selMerge(scratch[i], scratchOffset + 8 * i),
              ],
            ),
        ],
      ),
    ]);

    // The bus port resets with the fabric reset, and the state above does not.
    Sequential(clk, [
      If(
        busReset,
        then: [bus.ack < zero(), bus.dataOut < c(0, 32)],
        orElse: [
          bus.ack < zero(),
          bus.dataOut < c(0, 32),
          If(
            access,
            then: [
              bus.ack < Const(1),
              If(
                ~bus.we,
                then: [
                  Case(window, [
                    CaseItem(c(capsOffset, 12), [
                      bus.dataOut < c(_caps(cfg), 32),
                    ]),
                    CaseItem(c(rebootModeOffset, 12), [
                      bus.dataOut < rebootMode.zeroExtend(32),
                    ]),
                    CaseItem(c(sleepControlOffset, 12), [
                      bus.dataOut <
                          (slpTyp.zeroExtend(32) << Const(2, width: 32)),
                    ]),
                    CaseItem(c(sleepStatusOffset, 12), [
                      bus.dataOut <
                          [
                            wakSts,
                            c(0, 4),
                            sleepState.eq(c(3, 2)),
                            sleepState.eq(c(2, 2)),
                            sleepState.eq(c(1, 2)),
                          ].concat().zeroExtend(32),
                    ]),
                    CaseItem(c(wakeEnOffset, 12), [
                      bus.dataOut < wakeEn.zeroExtend(32),
                    ]),
                    CaseItem(c(wakeStatusOffset, 12), [
                      bus.dataOut < wakeStatus.zeroExtend(32),
                    ]),
                    if (cfg.wakeTimer) ...[
                      CaseItem(c(wakeTimerLoOffset, 12), [
                        bus.dataOut < timer.getRange(0, 32),
                      ]),
                      CaseItem(c(wakeTimerHiOffset, 12), [
                        bus.dataOut < timer.getRange(32, timerBits),
                      ]),
                    ],
                    CaseItem(c(resetCauseOffset, 12), [
                      bus.dataOut < cause.zeroExtend(32),
                    ]),
                    if (cfg.powerKey) ...[
                      CaseItem(c(keyStatusOffset, 12), [
                        bus.dataOut <
                            [
                              keyReleaseEv,
                              keyPressEv,
                              keyStable,
                            ].concat().zeroExtend(32),
                      ]),
                      CaseItem(c(irqEnableOffset, 12), [
                        bus.dataOut < irqEn.zeroExtend(32),
                      ]),
                    ],
                    for (var i = 0; i < scratch.length; i++)
                      CaseItem(c(scratchOffset + 8 * i, 12), [
                        bus.dataOut < scratch[i],
                      ]),
                  ]),
                ],
              ),
            ],
          ),
        ],
      ),
    ]);
  }

  static int _caps(HarborPowerControllerConfig cfg) =>
      (cfg.warm ? 1 << 0 : 0) |
      (cfg.cold != HarborColdReset.none ? 1 << 1 : 0) |
      (cfg.shutdownPin ? 1 << 2 : 0) |
      (cfg.states.contains(HarborSleepState.s1) ? 1 << 3 : 0) |
      (cfg.states.contains(HarborSleepState.s3) ? 1 << 4 : 0) |
      (cfg.states.contains(HarborSleepState.s5) ? 1 << 5 : 0) |
      (cfg.states.contains(HarborSleepState.s4) ? 1 << 6 : 0) |
      (cfg.powerKey ? 1 << 7 : 0) |
      (cfg.scratchWords << 8) |
      (cfg.wakeMask << 16);

  Map<String, Object> get _properties => {
    if (config.states.isNotEmpty) ...{
      'sleep-states': [for (final s in config.orderedStates) s.name],
      'sleep-types': [
        for (final s in config.orderedStates) config.sleepTypes[s]!,
      ],
    },
    if (config.wakeMask != 0)
      'wake-sources': [
        if (config.hasKeyWake) 'power-key',
        if (config.wakeTimer) 'timer',
        ...config.wakeIrqs,
      ],
    if (config.warm || config.cold != HarborColdReset.none)
      'reboot-levels': [
        if (config.warm) 'warm',
        if (config.cold != HarborColdReset.none) 'cold',
      ],
    'reset-value': config.resetValue,
    'scratch-count': config.scratchWords,
    if (config.powerKey) ...{
      'debounce-ms': config.debounceMs,
      'force-off-ms': config.forceOffMs,
      'linux,code': 116,
    },
    if (config.shutdownPin) 'power-off': true,
  };

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['harbor,power-controller'],
    reg: BusAddressRange(baseAddress, 0x1000),
    properties: _properties,
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, 0x1000)],
    properties: {
      'compatible': ['harbor,power-controller'],
      ..._properties,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'POWER',
    groupName: 'POWER',
    description: 'Power controller',
    baseAddress: baseAddress,
    size: 0x1000,
  );
}
