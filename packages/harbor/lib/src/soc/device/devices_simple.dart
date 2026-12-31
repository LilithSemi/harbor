import 'dart:math' as math;

import '../../bus/port/fabric_kind.dart';
import '../../peripherals/clint.dart';
import '../../peripherals/gpio.dart';
import '../../peripherals/noise_ring.dart';
import '../../peripherals/pinmux_controller.dart';
import '../../peripherals/registers/gpio_registers.dart'
    show harborGpioFuncOffset;
import '../../peripherals/plic.dart';
import '../../peripherals/reset_controller.dart';
import '../../peripherals/sram.dart';
import '../../peripherals/trng.dart';
import '../../peripherals/uart.dart';
import '../../peripherals/unit_id.dart';
import '../../peripherals/watchdog.dart';
import '../board.dart';
import '../target.dart';
import 'device.dart';
import 'device_context.dart';
import 'pinmux_grammar.dart';

class HarborSramDevice extends HarborDevice {
  @override
  String get type => 'sram';
  @override
  List<HarborDeviceParam> get params => const [];

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) => [if (spec.size == null) spec.issue('needs a size', key: 'size')];

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    return HarborDeviceParts(
      peripheral: HarborSram(
        baseAddress: spec.address!,
        size: spec.size!,
        dataWidth: ctx.busDataWidth ?? 32,
        busAddressWidth: ctx.busAddressWidth,
        target: ctx.target,
        name: spec.name,
        protocol: ctx.fabric,
        idWidth: ctx.memoryIdWidth,
        exclusive: ctx.memoryExclusive,
      ),
    );
  }
}

class HarborUartDevice extends HarborDevice {
  @override
  String get type => 'uart';
  @override
  int? get defaultSize => 0x1000;
  @override
  List<HarborDeviceParam> get params => const [harborDeviceClockParam];
  @override
  int interrupts(HarborDeviceSpec spec) => 1;
  @override
  List<HarborPinSource> pinSources(HarborDeviceSpec spec) => const [
    HarborPinSource.output('tx'),
    HarborPinSource.input('rx', idle: 1),
  ];

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final uart = HarborUart(
      baseAddress: spec.address!,
      clockFrequency: ctx.clockHz(spec.clock),
      busAddressWidth: ctx.busAddressWidth,
      busDataWidth: ctx.busDataWidth,
      // An AXI4 read has no byte strobes, so each register needs its own word.
      regShift: ctx.fabric == HarborFabricKind.axi4 ? 2 : 0,
      fabricKind: ctx.fabric,
      crossFabricClock: spec.clock != null,
      name: spec.name,
    );
    return HarborDeviceParts(
      peripheral: uart,
      clockDomain: spec.clock,
      pins: HarborDevicePin.all(uart, ['tx', 'rx'], device: spec.name),
      pinSources: {
        'tx': (signal: uart.tx, oe: null),
        'rx': (signal: uart.input('rx').srcConnection!, oe: null),
      },
    );
  }
}

class HarborClintDevice extends HarborDevice {
  @override
  String get type => 'clint';
  @override
  int? get defaultSize => 0x10000;
  @override
  List<HarborDeviceParam> get params => const [harborDeviceClockParam];

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    return HarborDeviceParts(
      peripheral: HarborClint(
        baseAddress: spec.address!,
        hartCount: ctx.hartCount,
        busAddressWidth: ctx.busAddressWidth,
        busDataWidth: ctx.busDataWidth,
        fabricKind: ctx.fabric,
        crossFabricClock: spec.clock != null,
        name: spec.name,
      ),
      clockDomain: spec.clock,
    );
  }
}

class HarborPlicDevice extends HarborDevice {
  @override
  String get type => 'plic';
  @override
  int? get defaultSize => 0x4000000;
  @override
  List<HarborDeviceParam> get params => [
    harborDeviceClockParam,
    HarborDeviceParam.integer(
      'sources',
      doc: 'Number of interrupt sources, with source 0 reserved.',
      min: 1,
      max: 1023,
      defaultFrom: sourcesFor,
    ),
  ];

  /// Source 0 and one source for each interrupt line of the context devices,
  /// or 31 with no devices.
  static int sourcesFor(HarborDeviceContext ctx) {
    if (ctx.devices.isEmpty) return 31;
    var count = 1;
    for (final d in ctx.devices) {
      final device = ctx.deviceFor(d.type);
      if (device != null) count += device.interrupts(d);
    }
    return count;
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    return HarborDeviceParts(
      peripheral: HarborPlic(
        baseAddress: spec.address!,
        sources: spec.get<int>('sources'),
        contexts: ctx.interruptContexts,
        busAddressWidth: ctx.busAddressWidth,
        busDataWidth: ctx.busDataWidth,
        fabricKind: ctx.fabric,
        crossFabricClock: spec.clock != null,
        name: spec.name,
      ),
      clockDomain: spec.clock,
    );
  }
}

class HarborGpioDevice extends HarborDevice {
  @override
  String get type => 'gpio';
  @override
  int? get defaultSize => 0x1000;
  @override
  int interrupts(HarborDeviceSpec spec) => 1;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.integer(
      'pins',
      doc: 'Number of pins.',
      defaultValue: 8,
      min: 1,
      max: 32,
    ),
    HarborDeviceParam.string(
      'banks',
      doc:
          'Pad count of each pinmux bank, joined by +, for example 8+24. The '
          'banks take the pins in order from pin 0. One bank of all pins '
          'when not given.',
      validate: harborBanksValid,
    ),
    HarborDeviceParam.string(
      'mux',
      doc:
          'Pinmux functions, joined by +. Each is '
          '[b<bank>.]<pad>[-<pad>]@<device>.<port>, for example '
          '24-31@geyser.out+8@uart1.tx. The bank prefix is needed with more '
          'than one bank. A muxed output also keeps its own pad. A muxed '
          'input has no pad of its own, because the pinmux drives it.',
    ),
    HarborDeviceParam.string(
      'header',
      doc:
          'Board header whose free balls take pins 0 and up, in header '
          'order. The other pins are tied off.',
    ),
    HarborDeviceParam.string(
      'balls',
      doc:
          'Board header balls for pins 0 and up, joined by +, for example '
          'B10+B9. The other pins are tied off.',
    ),
  ];

  /// The `"SITE [IO_TYPE]"` entries of the balls that [spec] binds, in bit
  /// order, or null when it binds none. Throws [ArgumentError] when the
  /// header or a ball is not on [board].
  static List<String>? _balls(HarborDeviceSpec spec, HarborBoard board) {
    final header = spec.get<String?>('header');
    final balls = spec.get<String?>('balls');
    if (header != null) {
      final list = board.gpioHeaders[header];
      if (list == null) {
        throw ArgumentError(
          'board ${board.name} has no header $header, known: '
          '${board.gpioHeaders.keys.join(', ')}',
        );
      }
      return list;
    }
    if (balls == null) return null;
    final bySite = {
      for (final list in board.gpioHeaders.values)
        for (final e in list) _site(e): e,
    };
    return [
      for (final b in balls.split('+'))
        bySite[b] ??
            (throw ArgumentError(
              'board ${board.name} has no header ball $b, known: '
              '${bySite.keys.join(', ')}',
            )),
    ];
  }

  static String _site(String pin) => pin.trim().split(RegExp(r'\s+')).first;

  /// The pin map entries of the balls that [spec] binds on [board], keyed
  /// `<name>_io[k]`. Pass them in the `extraPins` of
  /// [HarborBoard.fpgaTarget]. Empty when [spec] binds no balls.
  static Map<String, String> boardPins(
    HarborDeviceSpec spec,
    HarborBoard board,
  ) => {
    for (final (k, e) in (_balls(spec, board) ?? const <String>[]).indexed)
      '${spec.name}_io[$k]': e,
  };

  List<HarborDeviceIssue> _ballIssues(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final bound =
        spec.get<String?>('header') != null ||
        spec.get<String?>('balls') != null;
    if (!bound) return const [];
    if (spec.get<String?>('header') != null &&
        spec.get<String?>('balls') != null) {
      return [spec.issue('give header or balls, not both', key: 'balls')];
    }
    final board = ctx.board;
    if (board == null) return [spec.issue('board balls need a board')];
    if (ctx.target is HarborAsicTarget) {
      return [spec.issue('an asic target has no board balls')];
    }
    final List<String> entries;
    try {
      entries = _balls(spec, board)!;
    } on ArgumentError catch (e) {
      return [spec.issue('${e.message}')];
    }
    final sites = entries.map(_site).toList();
    final issues = <HarborDeviceIssue>[];
    final t0 = ctx.target;
    final vendor = t0 is HarborFpgaTarget ? t0.vendor : board.vendor;
    // No route has shown a Cyclone IV tristate pad yet.
    if (vendor == HarborFpgaVendor.cyclone4) {
      issues.add(spec.issue('cyclone4 has no gpio ball pads yet'));
    }
    final mux = spec.get<String?>('mux');
    if (mux != null) {
      final sizes = _bankSizes(spec);
      for (final e in harborParseMux(mux, bankCount: sizes.length).$1) {
        if (e.bank >= sizes.length) continue;
        final pin = sizes.take(e.bank).fold(0, (n, s) => n + s) + e.last;
        if (pin >= sites.length) {
          issues.add(
            spec.issue(
              'mux ${e.text} is on pin $pin, which has no ball',
              key: 'mux',
            ),
          );
        }
      }
    }
    final pins = spec.get<int>('pins');
    if (sites.length > pins) {
      issues.add(
        spec.issue(
          '${sites.length} balls do not fit the $pins pins',
          key: 'balls',
        ),
      );
    }
    if (sites.toSet().length != sites.length) {
      issues.add(spec.issue('a ball is given twice', key: 'balls'));
    }
    // A ball that another device or another pin of the target takes.
    final used = <String, String>{};
    for (final d in ctx.devices) {
      if (d.name == spec.name) continue;
      final iface = d.values['iface'];
      if (iface is String) {
        for (final e in board.interfaces[iface]?.values ?? const <String>[]) {
          used[_site(e)] = d.name;
        }
      }
      if (d.type == type) {
        try {
          for (final e in _balls(d, board) ?? const <String>[]) {
            used[_site(e)] = d.name;
          }
        } on ArgumentError {
          // The other gpio gives its own issue.
        }
      }
    }
    final t = ctx.target;
    if (t is HarborFpgaTarget) {
      for (final MapEntry(:key, :value) in t.pinMap.entries) {
        if (key.startsWith('${spec.name}_io[')) continue;
        used.putIfAbsent(_site(value), () => 'the pin $key');
      }
    }
    for (final site in sites) {
      if (used[site] case final owner?) {
        issues.add(spec.issue('ball $site is also on $owner', key: 'balls'));
      }
    }
    if (t is HarborFpgaTarget) {
      final missing = t.missingPins({'${spec.name}_io': sites.length});
      if (missing.isNotEmpty) {
        issues.add(
          spec.issue(
            'the pin map has no pin for ${missing.join(', ')}. Add the '
            'HarborGpioDevice.boardPins to the pins',
          ),
        );
      }
    }
    return issues;
  }

  static List<int> _bankSizes(HarborDeviceSpec spec) {
    final text = spec.get<String?>('banks');
    return text == null ? [spec.get<int>('pins')] : harborParseBanks(text)!;
  }

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final sizes = _bankSizes(spec);
    final pads = sizes.fold(0, (n, s) => n + s);
    final pins = spec.get<int>('pins');
    final mux = spec.get<String?>('mux');
    return [
      if (pads > pins)
        spec.issue(
          'the banks have $pads pads, the gpio has $pins',
          key: 'banks',
        ),
      if (mux != null && pads <= pins)
        ...harborMuxIssues(
          spec,
          ctx,
          mux: mux,
          bankSizes: sizes,
          funcRegisters: math.max(
            0,
            ((spec.size ?? defaultSize!) - harborGpioFuncOffset) ~/ 8,
          ),
        ),
      ..._ballIssues(spec, ctx),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final sizes = _bankSizes(spec);
    final mux = spec.get<String?>('mux');
    final entries = mux == null
        ? const <HarborMuxEntry>[]
        : harborParseMux(mux, bankCount: sizes.length).$1;
    final plan = harborMuxBanks(entries, sizes, ctx);
    final board = ctx.board;
    final balls = board == null ? null : _balls(spec, board);
    final t = ctx.target;
    final gpio = HarborGpio(
      baseAddress: spec.address!,
      pinCount: spec.get<int>('pins'),
      busAddressWidth: ctx.busAddressWidth ?? 12,
      busDataWidth: ctx.busDataWidth ?? 32,
      fabricKind: ctx.fabric,
      banks: plan.banks,
      padCount: balls?.length ?? 0,
      padVendor: t is HarborFpgaTarget ? t.vendor : board?.vendor,
      name: spec.name,
    );
    return HarborDeviceParts(
      peripheral: gpio,
      pinmux: harborPinmuxLinks(gpio, gpio.pinSignals, plan.bits),
      pins: balls == null
          ? HarborDevicePin.all(gpio, [
              'gpio_in',
              'gpio_out',
              'gpio_dir',
            ], device: spec.name)
          : [HarborDevicePin('gpio_io', '${spec.name}_io')],
    );
  }
}

class HarborPinmuxDevice extends HarborDevice {
  @override
  String get type => 'pinmux';
  @override
  int? get defaultSize => 0x1000;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.string(
      'banks',
      doc:
          'Pad count of each bank, joined by +, for example 4+8. The banks '
          'take the pads in order from pad 0.',
      validate: harborBanksValid,
    ),
    HarborDeviceParam.string(
      'mux',
      doc:
          'Pad functions, joined by +, with the grammar of the gpio mux key. '
          'Every pad needs a function. FUNC 0 is the first function of a '
          'pad. A muxed output also keeps its own pad. A muxed input has no '
          'pad of its own, because the pinmux drives it.',
    ),
  ];

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final banks = spec.get<String?>('banks');
    final mux = spec.get<String?>('mux');
    if (banks == null) return [spec.issue('needs banks', key: 'banks')];
    if (mux == null) return [spec.issue('needs a mux', key: 'mux')];
    final size = spec.size ?? defaultSize!;
    if (size & (size - 1) != 0) {
      return [spec.issue('size $size is not a power of two', key: 'size')];
    }
    return harborMuxIssues(
      spec,
      ctx,
      mux: mux,
      bankSizes: harborParseBanks(banks)!,
      funcRegisters: (spec.size ?? defaultSize!) ~/ 8,
      hosted: false,
    );
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final sizes = harborParseBanks(spec.get<String>('banks'))!;
    final entries = harborParseMux(
      spec.get<String>('mux'),
      bankCount: sizes.length,
    ).$1;
    final plan = harborMuxBanks(entries, sizes, ctx, hosted: false);
    final pinmux = HarborPinmux(
      baseAddress: spec.address!,
      banks: plan.banks,
      size: spec.size ?? defaultSize!,
      busAddressWidth: ctx.busAddressWidth ?? 12,
      busDataWidth: ctx.busDataWidth ?? 32,
      fabricKind: ctx.fabric,
      name: spec.name,
    );
    return HarborDeviceParts(
      peripheral: pinmux,
      pinmux: harborPinmuxLinks(pinmux, pinmux.pinSignals, plan.bits),
      pins: HarborDevicePin.all(pinmux, [
        'pad_in',
        'pad_out',
        'pad_oe',
      ], device: spec.name),
    );
  }
}

class HarborResetDevice extends HarborDevice {
  @override
  String get type => 'reset';
  @override
  int? get defaultSize => 0x1000;
  @override
  List<HarborDeviceParam> get params => const [];

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final first = ctx.devices.where((d) => d.type == type).firstOrNull;
    if (first == null || identical(first, spec) || first.name == spec.name) {
      return const [];
    }
    return [spec.issue('a SoC takes one reset device, ${first.name} is first')];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final wdt = ctx.devices.where((d) => d.type == 'watchdog').firstOrNull;
    return HarborDeviceParts(
      extra: (soc) {
        final watchdog = wdt == null
            ? null
            : soc.peripherals.whereType<HarborWatchdog>().firstWhere(
                (m) => m.name == wdt.name,
              );
        soc.addResetController(
          HarborResetController(
            baseAddress: spec.address!,
            fabricKind: ctx.fabric,
            name: spec.name,
          ),
          watchdog: watchdog?.resetOut,
        );
      },
    );
  }
}

class HarborWatchdogDevice extends HarborDevice {
  @override
  String get type => 'watchdog';
  @override
  int? get defaultSize => 0x1000;
  @override
  int interrupts(HarborDeviceSpec spec) => 1;
  @override
  List<HarborDeviceParam> get params => const [];

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    if (ctx.devices.isEmpty) return const [];
    final first = ctx.devices.where((d) => d.type == type).firstOrNull;
    return [
      if (!ctx.devices.any((d) => d.type == 'reset'))
        spec.issue('needs a reset device, so an expiry resets the SoC'),
      if (first != null && first.name != spec.name)
        spec.issue('a SoC takes one watchdog'),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    return HarborDeviceParts(
      peripheral: HarborWatchdog(
        baseAddress: spec.address!,
        fabricKind: ctx.fabric,
        name: spec.name,
      ),
    );
  }
}

class HarborUnitIdDevice extends HarborDevice {
  @override
  String get type => 'unit-id';
  @override
  int? get defaultSize => 0x1000;
  @override
  List<HarborDeviceParam> get params => const [];

  HarborUnitId? _make(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final target = ctx.target;
    if (target == null) return null;
    return HarborUnitId.fromTarget(
      baseAddress: spec.address!,
      target: target,
      busClockHz: ctx.clockHz(null),
      fabricKind: ctx.fabric,
      busAddressWidth: ctx.busAddressWidth,
      busDataWidth: ctx.busDataWidth,
      name: spec.name,
    );
  }

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final target = ctx.target;
    return [
      if (target == null || !HarborUnitId.hasSource(target))
        spec.issue(
          'the target has no unit ID source, only a Xilinx 7-series target '
          'has one',
        ),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final unit = _make(spec, ctx);
    if (unit == null) {
      throw StateError('${spec.name}: the target has no unit ID source');
    }
    return HarborDeviceParts(peripheral: unit);
  }
}

/// The [HarborTrng] noise source. The rings are inside, so it has no pins.
/// With [testNoise] the samples come from the pin `noise`, for simulation
/// only.
class HarborTrngDevice extends HarborDevice {
  final bool testNoise;

  HarborTrngDevice({this.testNoise = false});

  @override
  String get type => 'trng';
  @override
  int? get defaultSize => HarborTrng.size;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.integer(
      'interval',
      doc: 'Cycles between two samples of a ring.',
      defaultValue: 256,
      min: 8,
      max: 1024,
    ),
  ];

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) => [
    if (spec.size != HarborTrng.size)
      spec.issue('must be ${HarborTrng.size}', key: 'size'),
    if (spec.address! % HarborTrng.size != 0)
      spec.issue('must be a multiple of the size', key: 'address'),
    if (!testNoise && !HarborNoiseRing.supports(ctx.target))
      spec.issue(
        'needs a target with ring cells: Xilinx 7-series, ECP5, iCE40, '
        'GF180MCU or Sky130',
      ),
  ];

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) =>
      HarborDeviceParts(
        peripheral: HarborTrng(
          target: testNoise ? null : ctx.target,
          testNoise: testNoise,
          interval: spec.get<int>('interval'),
          baseAddress: spec.address!,
          fabricKind: ctx.fabric,
          busAddressWidth: ctx.busAddressWidth,
          name: spec.name,
        ),
        pins: [if (testNoise) HarborDevicePin('noise', '${spec.name}_noise')],
      );
}

/// Registers the simple devices through [register].
void registerSimpleDevices(void Function(HarborDevice) register) {
  register(HarborSramDevice());
  register(HarborUartDevice());
  register(HarborClintDevice());
  register(HarborPlicDevice());
  register(HarborGpioDevice());
  register(HarborPinmuxDevice());
  register(HarborResetDevice());
  register(HarborWatchdogDevice());
  register(HarborUnitIdDevice());
  register(HarborTrngDevice());
}
