import 'package:rohd/rohd.dart';

import '../../bus/axi4/axi4_exclusive.dart' show HarborAxi4Exclusive;
import '../../bus/bus.dart' show BusAddressRange;
import '../../bus/port/fabric_kind.dart';
import '../../bus/port/port_cdc.dart' show harborCrossedPorts;
import '../board.dart';
import '../target.dart';
import '../harbor_soc.dart';
import 'device.dart';
import 'device_context.dart';
import 'devices_aia.dart';
import 'devices_display_pcie.dart';
import 'devices_io.dart';
import 'devices_memory.dart';
import 'devices_simple.dart';

final _nameRe = RegExp('^$harborDeviceNamePattern\$');
final _keyRe = RegExp(r'^[a-z][a-z0-9-]*$');
final _numberRe = RegExp(r'^[0-9]');

/// The registered device types and the `[name=]type[:addr][:size][:k=v,...]`
/// grammar that selects them.
class HarborDeviceSet {
  final Map<String, HarborDevice> _devices = {};

  HarborDeviceSet();

  /// Every built-in Harbor device.
  factory HarborDeviceSet.standard() {
    final set = HarborDeviceSet();
    registerSimpleDevices(set.register);
    registerAiaDevices(set.register);
    registerIoDevices(set.register);
    registerMemoryDevices(set.register);
    registerDisplayPcieDevices(set.register);
    return set;
  }

  void register(HarborDevice d) {
    final seen = <String>{};
    for (final p in d.params) {
      if (!_keyRe.hasMatch(p.name)) {
        throw ArgumentError.value(
          p.name,
          'param',
          'must match [a-z][a-z0-9-]*',
        );
      }
      if (!seen.add(p.name)) {
        throw ArgumentError.value(p.name, 'param', 'param name already exists');
      }
    }
    if (_devices.containsKey(d.type)) {
      throw ArgumentError.value(d.type, 'type', 'device type already exists');
    }
    _devices[d.type] = d;
  }

  Iterable<HarborDevice> get devices => _devices.values;

  /// Parses one device text. The spec is null when an issue stops it.
  (HarborDeviceSpec?, List<HarborDeviceIssue>) parse(
    String text,
    HarborDeviceContext ctx, {
    int index = 0,
  }) {
    final (given, rest) = _splitName(text);
    final tokens = rest.split(':');
    final type = tokens.first;
    final label = given ?? type;
    if (given != null && !_nameRe.hasMatch(given)) {
      return (
        null,
        [HarborDeviceIssue(given, 'name must match [a-z][a-z0-9_]*')],
      );
    }
    final device = _devices[type];
    if (device == null) {
      final known = (_devices.keys.toList()..sort()).join(', ');
      return (
        null,
        [
          HarborDeviceIssue(
            label,
            "unknown type '$type' (known types: $known)",
          ),
        ],
      );
    }
    final pctx = _SpecsContext(ctx, ctx.devices, _devices);
    final name = given ?? '${type.replaceAll('-', '_')}$index';
    final issues = <HarborDeviceIssue>[];
    HarborDeviceIssue issue(String m, {String? key}) =>
        HarborDeviceIssue(name, m, key: key);

    int? address;
    int? size;
    String? paramsToken;
    var numbers = 0;
    for (final t in tokens.skip(1)) {
      if (paramsToken == null && _numberRe.hasMatch(t) && numbers < 2) {
        if (numbers == 0) {
          address = _parseNumber(t, suffix: false);
          if (address == null) {
            issues.add(issue("bad address '$t'", key: 'address'));
          }
        } else {
          size = _parseNumber(t, suffix: true, positive: true);
          if (size == null) {
            issues.add(issue("bad size '$t'", key: 'size'));
          }
        }
        numbers++;
      } else if (paramsToken == null && t.contains('=')) {
        paramsToken = t;
      } else {
        issues.add(
          issue(
            "unexpected token '$t' (address and size are numbers, other "
            'values are key=value)',
          ),
        );
      }
    }

    final addressGiven = numbers > 0;
    if (device.needsAddress && !addressGiven) {
      issues.add(issue('needs an address'));
    } else if (!device.needsAddress && addressGiven) {
      issues.add(issue('takes no address', key: 'address'));
    }

    final givenValues = <String, String>{};
    if (paramsToken != null) {
      final known = {for (final p in device.params) p.name: p};
      for (final pair in paramsToken.split(',')) {
        final eq = pair.indexOf('=');
        if (eq < 0) {
          issues.add(issue("expected key=value, got '$pair'"));
          continue;
        }
        final key = pair.substring(0, eq);
        if (!_keyRe.hasMatch(key) || !known.containsKey(key)) {
          final keys = (known.keys.toList()..sort()).join(', ');
          issues.add(issue("unknown key '$key' (known keys: $keys)", key: key));
          continue;
        }
        if (givenValues.containsKey(key)) {
          issues.add(issue('duplicate key', key: key));
          continue;
        }
        givenValues[key] = pair.substring(eq + 1);
      }
    }

    final values = <String, Object?>{};
    final derived = <String>{};
    for (final p in device.params) {
      Object? v;
      final raw = givenValues[p.name];
      if (raw != null) {
        final (parsed, msg) = _parseValue(p, raw);
        if (msg != null) {
          issues.add(issue(msg, key: p.name));
          continue;
        }
        v = parsed;
      } else {
        if (p.defaultFrom != null) derived.add(p.name);
        v = p.defaultFrom != null ? p.defaultFrom!(pctx) : p.defaultValue;
      }
      if (v != null) {
        final msg = _checkRange(p, v, pctx);
        if (msg != null) {
          issues.add(issue(msg, key: p.name));
          continue;
        }
      }
      values[p.name] = v;
    }

    if (issues.isNotEmpty) return (null, issues);
    if (numbers < 2) size ??= device.sizeFor(values, pctx);
    return (
      HarborDeviceSpec(
        name: name,
        type: type,
        address: address,
        size: size,
        values: values,
        derived: derived,
      ),
      const [],
    );
  }

  /// Parses every text. Issues go to [issues]. Default names count by type
  /// over the unnamed texts.
  List<HarborDeviceSpec> parseAll(
    Iterable<String> texts,
    HarborDeviceContext ctx,
    List<HarborDeviceIssue> issues,
  ) {
    final counts = <String, int>{};
    final specs = <HarborDeviceSpec>[];
    for (final t in texts) {
      final (given, rest) = _splitName(t);
      final type = rest.split(':').first;
      var index = 0;
      if (given == null) {
        index = counts[type] ?? 0;
        counts[type] = index + 1;
      }
      final (spec, found) = parse(t, ctx, index: index);
      issues.addAll(found);
      if (spec != null) specs.add(spec);
    }
    return _resolveDefaults(
      specs,
      ctx,
      issues,
      visible: [...ctx.devices, ...specs],
    );
  }

  /// Computes the defaults that read the context again with every spec in
  /// `ctx.devices`. A single parse sees no other device. [visible] is the
  /// list of specs that the defaults see, [specs] when it is null.
  List<HarborDeviceSpec> _resolveDefaults(
    List<HarborDeviceSpec> specs,
    HarborDeviceContext ctx,
    List<HarborDeviceIssue> issues, {
    Iterable<HarborDeviceSpec>? visible,
  }) {
    final sctx = _SpecsContext(ctx, visible ?? specs, _devices);
    return [
      for (final s in specs)
        if (s.derived.isEmpty || !_devices.containsKey(s.type))
          s
        else
          _resolveSpec(s, sctx, issues),
    ];
  }

  HarborDeviceSpec _resolveSpec(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
    List<HarborDeviceIssue> issues,
  ) {
    final values = {...spec.values};
    for (final p in _devices[spec.type]!.params) {
      if (!spec.derived.contains(p.name)) continue;
      final v = p.defaultFrom!(ctx);
      final msg = v == null ? null : _checkRange(p, v, ctx);
      if (msg != null) {
        issues.add(spec.issue(msg, key: p.name));
      } else {
        values[p.name] = v;
      }
    }
    return spec.withValues(values);
  }

  /// Checks every spec. Each device sees the specs as `ctx.devices`. A default
  /// that reads the context is computed again over all of [specs].
  List<HarborDeviceIssue> check(
    List<HarborDeviceSpec> specs,
    HarborDeviceContext ctx,
  ) {
    final issues = <HarborDeviceIssue>[];
    final resolved = _resolveDefaults(specs, ctx, issues);
    return [...issues, ..._check(resolved, ctx)];
  }

  List<HarborDeviceIssue> _check(
    List<HarborDeviceSpec> specs,
    HarborDeviceContext ctx,
  ) {
    final sctx = _SpecsContext(ctx, specs, _devices);
    final issues = <HarborDeviceIssue>[];
    final names = <String>{};
    for (final s in specs) {
      if (!names.add(s.name)) issues.add(s.issue('duplicate name'));
      final d = _devices[s.type];
      if (d == null) {
        issues.add(s.issue("unknown type '${s.type}'"));
      } else {
        final bad = _clockIssues(d, s, ctx);
        issues.addAll(bad.isEmpty ? d.check(s, sctx) : bad);
      }
    }
    for (var i = 0; i < specs.length; i++) {
      final a = specs[i];
      final aSize = a.size;
      if (a.address == null || aSize == null) continue;
      for (var j = i + 1; j < specs.length; j++) {
        final b = specs[j];
        final bSize = b.size;
        if (b.address == null || bSize == null) continue;
        if (a.address! < b.address! + bSize &&
            b.address! < a.address! + aSize) {
          issues.add(
            b.issue('address range overlaps ${a.name}', key: 'address'),
          );
        }
      }
    }
    return issues;
  }

  /// One issue for each clock param that names a domain the context lacks.
  static List<HarborDeviceIssue> _clockIssues(
    HarborDevice device,
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final issues = <HarborDeviceIssue>[];
    for (final p in device.params) {
      if (p.kind != HarborDeviceParamKind.clock) continue;
      final name = spec.values[p.name] as String?;
      if (name == null) continue;
      try {
        ctx.clockHz(name);
      } on ArgumentError {
        issues.add(spec.issue("unknown clock domain '$name'", key: p.name));
      }
    }
    return issues;
  }

  /// Adds the parts of every spec to [soc]. Throws [StateError] when [check]
  /// finds an issue or a device has pins and no peripheral. All parts are
  /// built before the first call on [soc]. An `extra` with `extraAtPosition`
  /// runs at its place in [specs].
  /// Any other `extra` runs after all devices are added.
  ///
  /// [masterStage] runs once, after all parts are built and before the first
  /// call on [soc]. It gets every device master with its spec, in the order of
  /// [specs], and returns the masters that join through [HarborSoC.addMaster]
  /// in the same order. Returning an input element keeps the device master. A
  /// list of another length is a [StateError]. The caller wires the stage to
  /// the device masters.
  ///
  /// A stage master gets the clock of the device port that it takes. When the
  /// device port crosses to the fabric clock, the stage master is on the
  /// fabric clock. Otherwise it is on the clock domain of the device.
  HarborSoC apply(
    HarborSoC soc,
    List<HarborDeviceSpec> allSpecs,
    HarborDeviceContext ctx, {
    List<HarborDeviceMaster> Function(
      List<(HarborDeviceSpec, HarborDeviceMaster)> masters,
    )?
    masterStage,
  }) {
    final issues = <HarborDeviceIssue>[];
    final specs = _resolveDefaults(allSpecs, ctx, issues);
    issues.addAll(_check(specs, ctx));
    if (issues.isNotEmpty) {
      throw StateError('device issues:\n${issues.join('\n')}');
    }
    final sctx = _SpecsContext(ctx, specs, _devices);
    final built = [
      for (final s in specs) (s, _devices[s.type]!.build(s, sctx)),
    ];
    for (final (s, parts) in built) {
      if (parts.pins.isNotEmpty && parts.peripheral == null) {
        throw StateError('${s.name}: pins need a peripheral');
      }
    }
    final deviceMasters = [
      for (final (s, parts) in built)
        for (final m in parts.masters) (s, m),
    ];
    final joined =
        masterStage?.call(deviceMasters) ??
        [for (final (_, m) in deviceMasters) m];
    if (joined.length != deviceMasters.length) {
      throw StateError(
        'masterStage gave ${joined.length} masters for '
        '${deviceMasters.length}',
      );
    }
    // A muxed input has no pad of its own, because the pinmux drives it. A
    // muxed output keeps its pad.
    final inputs = {
      for (final s in specs)
        for (final d in _devices[s.type]!.pinSources(s))
          if (d.isInput) '${s.name}.${d.port}',
    };
    final muxed = {
      for (final (_, parts) in built)
        for (final l in parts.pinmux)
          if (inputs.contains('${l.device}.${l.port}')) '${l.device}.${l.port}',
    };
    _checkPads(soc, built, muxed);
    var next = 0;
    for (final (s, parts) in built) {
      final p = parts.peripheral;
      if (p != null) soc.addPeripheral(p, clockDomainName: parts.clockDomain);
      for (final device in parts.masters) {
        final m = joined[next++];
        final staged =
            !identical(m.module, device.module) ||
            m.busInterfaceName != device.busInterfaceName;
        final crossed =
            harborCrossedPorts(device.module)[device.busInterfaceName] != null;
        soc.addMaster(
          m.module,
          busInterfaceName: m.busInterfaceName,
          clockDomainName: staged && crossed ? null : parts.clockDomain,
          pipeline: m.pipeline,
          channel: m.channel,
          memory: m.memory,
          outstanding: m.outstanding,
          readChannel: m.readChannel,
          exclusiveIds: m.exclusiveIds,
          realtime: m.realtime,
          writeStallFree: m.writeStallFree,
          targetRanges: m.targetRanges,
          burstRanges: m.burstRanges,
          reachTargetsOnly: m.reachTargetsOnly,
        );
      }
      for (final pin in parts.pins) {
        if (muxed.contains('${s.name}.${pin.port}')) continue;
        soc.exposePin(p!, pin.port, externalName: pin.pad);
      }
      if (parts.extraAtPosition) parts.extra?.call(soc);
    }
    for (final (_, parts) in built) {
      if (!parts.extraAtPosition) parts.extra?.call(soc);
    }
    _joinPinmux(built);
    return soc;
  }

  /// Throws [StateError] when two devices, or a device and a port that the SoC
  /// has before [apply], give one top port name.
  static void _checkPads(
    HarborSoC soc,
    List<(HarborDeviceSpec, HarborDeviceParts)> built,
    Set<String> muxed,
  ) {
    final owners = <String, String>{};
    final issues = <HarborDeviceIssue>[];
    for (final (s, parts) in built) {
      final pads = {
        for (final pin in parts.pins)
          if (!muxed.contains('${s.name}.${pin.port}')) pin.pad,
        ...parts.extraPorts,
      };
      for (final pad in pads) {
        final onSoc =
            soc.inputs.containsKey(pad) ||
            soc.outputs.containsKey(pad) ||
            soc.inOuts.containsKey(pad);
        final other = owners[pad] ?? (onSoc ? 'a port of the SoC' : null);
        if (other != null) {
          issues.add(s.issue('the pad $pad is also on $other'));
        } else {
          owners[pad] = s.name;
        }
      }
    }
    if (issues.isNotEmpty) {
      throw StateError('device issues:\n${issues.join('\n')}');
    }
  }

  /// Checks the pin source nets of every device against its declaration and
  /// joins each pinmux signal to its source.
  void _joinPinmux(List<(HarborDeviceSpec, HarborDeviceParts)> built) {
    final nets = <String, (HarborPinSource, ({Logic signal, Logic? oe}))>{};
    for (final (s, parts) in built) {
      final declared = _devices[s.type]!.pinSources(s);
      for (final key in parts.pinSources.keys) {
        if (!declared.any((d) => d.port == key)) {
          throw StateError('${s.name}: pin source $key is not declared');
        }
      }
      for (final d in declared) {
        final net = parts.pinSources[d.port];
        if (net == null) {
          throw StateError('${s.name}: pin source ${d.port} is not driven');
        }
        if (net.signal.width != d.width ||
            (net.oe != null && net.oe!.width != d.width)) {
          throw StateError(
            '${s.name}: pin source ${d.port} is ${net.signal.width} bits, '
            'the declaration has ${d.width}',
          );
        }
        if ((net.oe != null) != d.hasOe) {
          throw StateError(
            '${s.name}: pin source ${d.port} '
            '${d.hasOe ? 'has no' : 'has an'} output enable, the declaration '
            '${d.hasOe ? 'has one' : 'has none'}',
          );
        }
        nets['${s.name}.${d.port}'] = (d, net);
      }
    }
    final inputs = <String, Map<int, Logic>>{};
    for (final (_, parts) in built) {
      for (final l in parts.pinmux) {
        final key = '${l.device}.${l.port}';
        final (d, net) =
            nets[key] ?? (throw StateError('no pin source named $key'));
        if (d.isInput) {
          inputs.putIfAbsent(key, () => {})[l.bit] = l.host;
        } else {
          Logic bit(Logic v) => v.width == 1 ? v : v[l.bit];
          l.host <= bit(net.signal);
          if (l.hostOe case final oe?) oe <= bit(net.oe!);
        }
      }
    }
    inputs.forEach((key, bits) {
      final (d, net) = nets[key]!;
      final v = [
        for (var i = 0; i < d.width; i++) bits[i] ?? Const((d.idle >> i) & 1),
      ];
      net.signal <= (v.length == 1 ? v.single : v.rconcat());
    });
  }

  static (String?, String) _splitName(String text) {
    final eq = text.indexOf('=');
    final colon = text.indexOf(':');
    if (eq >= 0 && (colon < 0 || eq < colon)) {
      return (text.substring(0, eq), text.substring(eq + 1));
    }
    return (null, text);
  }

  static final _decimalRe = RegExp(r'^[0-9]+$');
  static final _hexRe = RegExp(r'^0x[0-9a-fA-F]+$');

  static int? _parseNumber(
    String t, {
    required bool suffix,
    bool positive = false,
  }) {
    var body = t;
    var shift = 0;
    if (suffix && t.length > 1) {
      final k = 'KMG'.indexOf(t[t.length - 1]);
      if (k >= 0) {
        body = t.substring(0, t.length - 1);
        shift = 10 * (k + 1);
      }
    }
    final int? n;
    if (_hexRe.hasMatch(body)) {
      n = int.tryParse(body.substring(2), radix: 16);
    } else if (_decimalRe.hasMatch(body)) {
      n = int.tryParse(body);
    } else {
      return null;
    }
    if (n == null || n < 0 || n > (0x7fffffffffffffff >> shift)) return null;
    final v = n << shift;
    if (positive && v == 0) return null;
    return v;
  }

  static (Object?, String?) _parseValue(HarborDeviceParam p, String raw) {
    switch (p.kind) {
      case HarborDeviceParamKind.flag:
        return switch (raw) {
          'true' || '1' => (true, null),
          'false' || '0' => (false, null),
          _ => (null, "'$raw' is not true, false, 1 or 0"),
        };
      case HarborDeviceParamKind.integer:
        final n = _parseNumber(raw, suffix: false);
        return n == null ? (null, "'$raw' is not a number") : (n, null);
      case HarborDeviceParamKind.size:
        final n = _parseNumber(raw, suffix: true, positive: true);
        return n == null ? (null, "'$raw' is not a size") : (n, null);
      case HarborDeviceParamKind.enumeration:
        return p.allowed.contains(raw)
            ? (raw, null)
            : (null, "'$raw' is not one of ${p.allowed.join(', ')}");
      case HarborDeviceParamKind.string:
        return (raw, null);
      case HarborDeviceParamKind.clock:
        if (!_nameRe.hasMatch(raw)) {
          return (null, "'$raw' is not a clock domain name");
        }
        return (raw == 'sys' ? null : raw, null);
    }
  }

  static String? _checkRange(
    HarborDeviceParam p,
    Object v,
    HarborDeviceContext ctx,
  ) {
    if (v is int) {
      if (p.max != null && v > p.max!) return '$v is above ${p.max}';
      if (p.min != null && v < p.min!) return '$v is below ${p.min}';
    }
    return p.validate?.call(v, ctx);
  }
}

class _SpecsContext implements HarborDeviceContext {
  final HarborDeviceContext _inner;
  final Map<String, HarborDevice> _devices;
  @override
  final Iterable<HarborDeviceSpec> devices;

  _SpecsContext(this._inner, this.devices, this._devices);

  @override
  HarborBoard? get board => _inner.board;
  @override
  HarborDeviceTarget? get target => _inner.target;
  @override
  int clockHz(String? domain) => _inner.clockHz(domain);
  @override
  int get oscillatorHz => _inner.oscillatorHz;
  @override
  HarborFabricKind get fabric => _inner.fabric;
  @override
  int? get busAddressWidth => _inner.busAddressWidth;
  @override
  int? get busDataWidth => _inner.busDataWidth;
  @override
  int get hartCount => _inner.hartCount;
  @override
  int get interruptContexts => _inner.interruptContexts;
  @override
  int get memoryIdWidth => _inner.memoryIdWidth;
  @override
  HarborAxi4Exclusive? get memoryExclusive => _inner.memoryExclusive;
  @override
  int get dmaOutstanding => _inner.dmaOutstanding;
  @override
  int get dmaBurstBeats => _inner.dmaBurstBeats;
  @override
  List<BusAddressRange>? get dmaTargetRanges => _inner.dmaTargetRanges;
  @override
  HarborDevice? deviceFor(String type) => _devices[type];
}
