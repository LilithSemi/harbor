import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

class _Probe extends HarborDevice {
  @override
  String get type => 'probe';
  @override
  int? get defaultSize => 0x1000;
  @override
  List<HarborDeviceParam> get params => const [];
  @override
  HarborDeviceParts build(HarborDeviceSpec s, HarborDeviceContext c) =>
      const HarborDeviceParts();
}

class _UartDevice extends HarborDevice {
  @override
  String get type => 'uart';
  @override
  int? get defaultSize => 0x1000;
  @override
  List<HarborDeviceParam> get params => const [];
  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final uart = HarborUart(
      baseAddress: spec.address!,
      clockFrequency: ctx.clockHz(spec.clock),
      fabricKind: ctx.fabric,
      name: spec.name,
    );
    return HarborDeviceParts(
      peripheral: uart,
      pins: HarborDevicePin.all(uart, ['tx', 'rx'], device: spec.name),
    );
  }
}

class _Cpu extends BridgeModule {
  _Cpu([String name = 'cpu']) : super('DeviceSetCpu', name: name) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final i = addInterface(
      WishboneInterface(
        const WishboneConfig(addressWidth: 32, dataWidth: 32, useErr: true),
      ),
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final e in i.getPorts([PairDirection.fromProvider]).entries) {
      final w = e.value.width;
      e.value <= addInput('p_${e.key}', Logic(width: w), width: w);
    }
    for (final e in i.getPorts([PairDirection.fromConsumer]).entries) {
      addOutput('p_${e.key}', width: e.value.width) <= e.value;
    }
  }
}

class _Needs extends HarborDevice {
  @override
  String get type => 'needs';
  @override
  int? get defaultSize => 0x10;
  @override
  List<HarborDeviceParam> get params => const [];
  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) => ctx.devices.any((d) => d.type == 'probe')
      ? const []
      : [spec.issue('needs a probe')];
  @override
  HarborDeviceParts build(HarborDeviceSpec s, HarborDeviceContext c) =>
      const HarborDeviceParts();
}

class _NoAddr extends HarborDevice {
  @override
  String get type => 'noaddr';
  @override
  bool get needsAddress => false;
  @override
  List<HarborDeviceParam> get params => const [];
  @override
  HarborDeviceParts build(HarborDeviceSpec s, HarborDeviceContext c) =>
      const HarborDeviceParts();
}

class _Extra extends HarborDevice {
  _Extra(this.log);
  final List<String> log;
  @override
  String get type => 'extra';
  @override
  int? get defaultSize => 0x10;
  @override
  List<HarborDeviceParam> get params => const [];
  @override
  HarborDeviceParts build(HarborDeviceSpec s, HarborDeviceContext c) {
    final uart = HarborUart(baseAddress: s.address!, name: s.name);
    return HarborDeviceParts(
      peripheral: uart,
      masters: [HarborDeviceMaster(_Cpu())],
      extra: (soc) => log.add(soc.name),
    );
  }
}

class _Clocked extends HarborDevice {
  @override
  String get type => 'clocked';
  @override
  int? get defaultSize => 0x10;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.clock('clock', doc: 'Clock domain.'),
  ];
  @override
  HarborDeviceParts build(HarborDeviceSpec s, HarborDeviceContext c) =>
      const HarborDeviceParts();
}

class _Params extends HarborDevice {
  _Params(this.names);
  final List<String> names;
  @override
  String get type => 'params';
  @override
  List<HarborDeviceParam> get params => [
    for (final n in names) HarborDeviceParam.flag(n, doc: 'Flag.'),
  ];
  @override
  HarborDeviceParts build(HarborDeviceSpec s, HarborDeviceContext c) =>
      const HarborDeviceParts();
}

class _PinsOnly extends HarborDevice {
  @override
  String get type => 'pinsonly';
  @override
  int? get defaultSize => 0x10;
  @override
  List<HarborDeviceParam> get params => const [];
  @override
  HarborDeviceParts build(HarborDeviceSpec s, HarborDeviceContext c) =>
      const HarborDeviceParts(pins: [HarborDevicePin('tx', 'x_tx')]);
}

void main() {
  final ctx = HarborDeviceContext.fromValues(fabricHz: 50000000);

  HarborDeviceSet probes() => HarborDeviceSet()..register(_Probe());

  List<HarborDeviceSpec> parseAll(HarborDeviceSet s, List<String> t) {
    final issues = <HarborDeviceIssue>[];
    final specs = s.parseAll(t, ctx, issues);
    expect(issues, isEmpty);
    return specs;
  }

  test('duplicate register throws', () {
    expect(() => probes().register(_Probe()), throwsArgumentError);
  });

  test('standard set builds', () {
    expect(HarborDeviceSet.standard().devices, isNotEmpty);
  });

  test('default names count by type', () {
    final specs = parseAll(probes(), ['probe:0x0', 'probe:0x2000']);
    expect([for (final s in specs) s.name], ['probe0', 'probe1']);
  });

  test('same name gives an issue', () {
    final s = probes();
    final specs = parseAll(s, ['a=probe:0x0', 'a=probe:0x2000']);
    expect(s.check(specs, ctx).single.message, contains('duplicate name'));
  });

  test('overlapping ranges give an issue', () {
    final s = probes();
    final specs = parseAll(s, ['probe:0x1000:4K', 'probe:0x1800']);
    expect(s.check(specs, ctx).single.message, contains('overlaps'));
  });

  test('touching ranges are fine', () {
    final s = probes();
    final specs = parseAll(s, ['probe:0x1000:4K', 'probe:0x2000']);
    expect(s.check(specs, ctx), isEmpty);
  });

  test('board and a different oscillator throw', () {
    final board = HarborBoard.get('ulx3s-85f');
    expect(
      () => HarborDeviceContext.fromValues(
        board: board,
        fabricHz: 50000000,
        oscillatorHz: board.oscillatorHz + 1,
      ),
      throwsArgumentError,
    );
    expect(
      HarborDeviceContext.fromValues(
        board: board,
        fabricHz: 50000000,
      ).oscillatorHz,
      board.oscillatorHz,
    );
  });

  test('unknown clock throws', () {
    expect(() => ctx.clockHz('nosuch'), throwsArgumentError);
    expect(ctx.clockHz(null), 50000000);
  });

  test('apply with issues throws', () {
    final s = probes();
    final specs = parseAll(s, ['a=probe:0x0', 'a=probe:0x2000']);
    final soc = HarborSoC(name: 't', compatible: 't');
    expect(() => s.apply(soc, specs, ctx), throwsStateError);
  });

  test('apply adds the peripheral and the pins', () {
    final s = HarborDeviceSet()..register(_UartDevice());
    final specs = parseAll(s, ['uart:0x10000000']);
    final soc = HarborSoC(name: 't', compatible: 't');
    s.apply(soc, specs, ctx);
    expect(soc.peripherals, hasLength(1));
    expect(soc.exposedPinsOf(soc.peripherals.single)['tx'], 'uart0_tx');
  });

  test('check gives each device the specs as ctx.devices', () {
    final s = probes()..register(_Needs());
    final empty = HarborDeviceContext.fromValues(fabricHz: 1);
    final issues = <HarborDeviceIssue>[];
    final alone = s.parseAll(['needs:0x0'], empty, issues);
    expect(s.check(alone, empty).single.message, 'needs a probe');
    final both = s.parseAll(['needs:0x0', 'probe:0x1000'], empty, issues);
    expect(s.check(both, empty), isEmpty);
  });

  test('check reports an unregistered type', () {
    final s = probes();
    const spec = HarborDeviceSpec(name: 'x0', type: 'gone');
    expect(s.check([spec], ctx).single.message, contains('unknown type'));
  });

  test('named specs do not take a default index', () {
    final s = probes();
    final specs = parseAll(s, [
      'probe1=probe:0x0',
      'probe:0x1000',
      'probe:0x2000',
    ]);
    expect([for (final x in specs) x.name], ['probe1', 'probe0', 'probe1']);
    expect(s.check(specs, ctx).single.message, contains('duplicate name'));
  });

  test('clock=sys gives null', () {
    final s = HarborDeviceSet()..register(_Clocked());
    final specs = parseAll(s, ['clocked:0x0:clock=sys']);
    expect(specs.single.clock, isNull);
  });

  test('takes no address', () {
    final s = HarborDeviceSet()..register(_NoAddr());
    final (spec, issues) = s.parse('noaddr:0x10', ctx);
    expect(spec, isNull);
    expect(issues.single.message, contains('takes no address'));
    expect(s.parse('noaddr', ctx).$1, isNotNull);
  });

  test('bad numbers are rejected', () {
    final s = probes();
    for (final t in [
      'probe: 0x10',
      'probe:0x10 ',
      'probe:-1',
      'probe:+1',
      'probe:0x10:0',
      'probe:0x10:-4K',
      'probe:0x10:99999999999G',
      'probe:0xFFFFFFFFFFFFFFFFF',
    ]) {
      expect(s.parse(t, ctx).$1, isNull, reason: t);
    }
  });

  test('register rejects bad and repeated param names', () {
    expect(
      () => HarborDeviceSet().register(_Params(['Bad'])),
      throwsArgumentError,
    );
    expect(
      () => HarborDeviceSet().register(_Params(['a', 'a'])),
      throwsArgumentError,
    );
  });

  test('apply joins masters and runs extra', () {
    final log = <String>[];
    final s = HarborDeviceSet()..register(_Extra(log));
    final specs = parseAll(s, ['extra:0x10000000']);
    final soc = HarborSoC(name: 't', compatible: 't');
    s.apply(soc, specs, ctx);
    expect(soc.masters.single.name, 'cpu');
    expect(log, ['t']);
  });

  test('apply throws before the SoC changes when pins have no peripheral', () {
    final s = HarborDeviceSet()..register(_PinsOnly());
    final specs = parseAll(s, ['pinsonly:0x0']);
    final soc = HarborSoC(name: 't', compatible: 't');
    expect(() => s.apply(soc, specs, ctx), throwsStateError);
    expect(soc.peripherals, isEmpty);
  });

  test('pins on a missing port throw', () {
    final uart = HarborUart(baseAddress: 0, name: 'u');
    expect(
      () => HarborDevicePin.all(uart, ['nosuch'], device: 'u'),
      throwsA(anything),
    );
  });

  test('spec.clock is the param named clock', () {
    const spec = HarborDeviceSpec(
      name: 'x',
      type: 'x',
      values: {'tx-clock': 'a', 'clock': 'b'},
    );
    expect(spec.clock, 'b');
    const none = HarborDeviceSpec(
      name: 'x',
      type: 'x',
      values: {'tx-clock': 'a'},
    );
    expect(none.clock, isNull);
  });

}
