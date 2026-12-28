import '../../bus/port/fabric_kind.dart';
import '../../peripherals/clint.dart';
import '../../peripherals/gpio.dart';
import '../../peripherals/plic.dart';
import '../../peripherals/reset_controller.dart';
import '../../peripherals/sram.dart';
import '../../peripherals/uart.dart';
import '../../peripherals/unit_id.dart';
import '../../peripherals/watchdog.dart';
import 'device.dart';
import 'device_context.dart';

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
      defaultFrom: _plicSources,
    ),
  ];

  static int _plicSources(HarborDeviceContext ctx) {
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
  ];

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final gpio = HarborGpio(
      baseAddress: spec.address!,
      pinCount: spec.get<int>('pins'),
      busAddressWidth: ctx.busAddressWidth ?? 12,
      busDataWidth: ctx.busDataWidth ?? 32,
      fabricKind: ctx.fabric,
      name: spec.name,
    );
    return HarborDeviceParts(
      peripheral: gpio,
      pins: HarborDevicePin.all(gpio, [
        'gpio_in',
        'gpio_out',
        'gpio_dir',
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

/// Registers the simple devices through [register].
void registerSimpleDevices(void Function(HarborDevice) register) {
  register(HarborSramDevice());
  register(HarborUartDevice());
  register(HarborClintDevice());
  register(HarborPlicDevice());
  register(HarborGpioDevice());
  register(HarborResetDevice());
  register(HarborWatchdogDevice());
  register(HarborUnitIdDevice());
}
