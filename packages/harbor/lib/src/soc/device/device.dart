import 'package:rohd_bridge/rohd_bridge.dart';

import '../../bus/bus.dart' show BusAddressRange;
import '../harbor_soc.dart';
import 'device_context.dart';

enum HarborDeviceParamKind { flag, integer, size, enumeration, string, clock }

/// One key of a device. The schema drives parsing, defaults and checks.
class HarborDeviceParam {
  final String name;
  final String doc;
  final HarborDeviceParamKind kind;
  final Object? defaultValue;
  final Object? Function(HarborDeviceContext ctx)? defaultFrom;
  final List<String> allowed;
  final int? min;
  final int? max;

  /// Returns a message when the value is not valid, else null.
  final String? Function(Object value, HarborDeviceContext ctx)? validate;

  const HarborDeviceParam.flag(
    this.name, {
    required this.doc,
    bool defaultValue = false,
    this.defaultFrom,
  }) : kind = HarborDeviceParamKind.flag,
       defaultValue = defaultValue,
       allowed = const [],
       min = null,
       max = null,
       validate = null;

  const HarborDeviceParam.integer(
    this.name, {
    required this.doc,
    int? defaultValue,
    this.defaultFrom,
    this.min,
    this.max,
    this.validate,
  }) : kind = HarborDeviceParamKind.integer,
       defaultValue = defaultValue,
       allowed = const [];

  const HarborDeviceParam.size(
    this.name, {
    required this.doc,
    int? defaultValue,
    this.defaultFrom,
    this.min,
    this.max,
    this.validate,
  }) : kind = HarborDeviceParamKind.size,
       defaultValue = defaultValue,
       allowed = const [];

  const HarborDeviceParam.enumeration(
    this.name, {
    required this.doc,
    required this.allowed,
    String? defaultValue,
    this.defaultFrom,
  }) : kind = HarborDeviceParamKind.enumeration,
       defaultValue = defaultValue,
       min = null,
       max = null,
       validate = null;

  const HarborDeviceParam.string(
    this.name, {
    required this.doc,
    String? defaultValue,
    this.defaultFrom,
    this.validate,
  }) : kind = HarborDeviceParamKind.string,
       defaultValue = defaultValue,
       allowed = const [],
       min = null,
       max = null;

  /// The value is a clock domain name. The name `sys` means the fabric clock
  /// and gives null.
  const HarborDeviceParam.clock(this.name, {required this.doc})
    : kind = HarborDeviceParamKind.clock,
      defaultValue = null,
      defaultFrom = null,
      allowed = const [],
      min = null,
      max = null,
      validate = null;
}

class HarborDeviceIssue {
  final String device;
  final String? key;
  final String message;

  const HarborDeviceIssue(this.device, this.message, {this.key});

  @override
  String toString() =>
      key == null ? '$device: $message' : '$device: $key: $message';
}

/// A parsed device: name, type, address range and every param value.
class HarborDeviceSpec {
  final String name;
  final String type;
  final int? address;
  final int? size;
  final Map<String, Object?> values;

  /// Keys whose value came from a param default that reads the context. The
  /// device set computes them again when it knows every spec.
  final Set<String> derived;

  const HarborDeviceSpec({
    required this.name,
    required this.type,
    this.address,
    this.size,
    this.values = const {},
    this.derived = const {},
  });

  /// The same spec with other [values].
  HarborDeviceSpec withValues(Map<String, Object?> values) => HarborDeviceSpec(
    name: name,
    type: type,
    address: address,
    size: size,
    values: values,
    derived: derived,
  );

  T get<T>(String key) {
    if (!values.containsKey(key)) {
      throw StateError('$name: no param named $key');
    }
    return values[key] as T;
  }

  /// The value of the param named `clock`, null for the fabric clock.
  String? get clock => values['clock'] as String?;

  HarborDeviceIssue issue(String message, {String? key}) =>
      HarborDeviceIssue(name, message, key: key);
}

class HarborDevicePin {
  final String port;
  final String pad;
  const HarborDevicePin(this.port, this.pad);

  /// One pin for each of [ports], with the pad name `<device>_<port>`.
  static List<HarborDevicePin> all(
    BridgeModule m,
    List<String> ports, {
    required String device,
  }) {
    final pins = <HarborDevicePin>[];
    for (final p in ports) {
      m.port(p);
      pins.add(HarborDevicePin(p, '${device}_$p'));
    }
    return pins;
  }
}

class HarborDeviceParts {
  final BridgeModule? peripheral;
  final String? clockDomain;
  final List<HarborDeviceMaster> masters;
  final List<HarborDevicePin> pins;

  /// Runs in [HarborDeviceSet.apply] after the parts are added. For helpers
  /// that touch the SoC beyond one peripheral.
  final void Function(HarborSoC soc)? extra;

  /// Runs [extra] at the place of the spec in the list, not after all devices.
  final bool extraAtPosition;

  const HarborDeviceParts({
    this.peripheral,
    this.clockDomain,
    this.masters = const [],
    this.pins = const [],
    this.extra,
    this.extraAtPosition = false,
  });
}

abstract class HarborDevice {
  String get type;
  List<HarborDeviceParam> get params;
  bool get needsAddress => true;
  int? get defaultSize => null;

  /// Interrupt lines that the peripheral of [spec] gives to the PLIC.
  int interrupts(HarborDeviceSpec spec) => 0;

  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) => const [];

  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx);
}

/// A bus master of a device and the options [HarborSoC.addMaster] takes for
/// it. The clock domain comes from [HarborDeviceParts.clockDomain].
class HarborDeviceMaster {
  final BridgeModule module;
  final String busInterfaceName;
  final bool pipeline;
  final String channel;
  final bool? memory;
  final int? outstanding;
  final int? readChannel;
  final int? exclusiveIds;
  final bool realtime;
  final bool writeStallFree;
  final List<BusAddressRange>? targetRanges;
  final List<BusAddressRange>? burstRanges;
  final bool reachTargetsOnly;

  const HarborDeviceMaster(
    this.module, {
    this.busInterfaceName = 'dataBus',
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
  });

  /// The same master on another [module] and [busInterfaceName].
  HarborDeviceMaster withModule(
    BridgeModule module, {
    String? busInterfaceName,
  }) => HarborDeviceMaster(
    module,
    busInterfaceName: busInterfaceName ?? this.busInterfaceName,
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
  );
}

/// The `clock` param that a device takes when it runs on its own clock domain.
const harborDeviceClockParam = HarborDeviceParam.clock(
  'clock',
  doc: 'Clock domain of the device. The name sys is the fabric clock.',
);
