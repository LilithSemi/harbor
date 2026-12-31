import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../../util/reg_bus.dart';

/// A Wishbone master with its port pins on plain ports.
class _Core extends BridgeModule {
  _Core() : super('GpioBallsCore', name: 'core') {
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

  void pullUp(HarborSoC soc) {
    for (final n in [...inputs.keys, ...outputs.keys]) {
      if (!n.startsWith('p_')) continue;
      soc.pullUpPort(port(n), newPortName: 'cpu_${n.substring(2)}');
    }
  }
}

const _base = 0x10001000;
const _feather = [
  'B10',
  'B9',
  'C8',
  'A8',
  'H2',
  'J2',
  'L4',
  'N3',
  'N4',
  'H4',
  'G4',
  'T17',
];

final _crab = HarborBoard.get('orangecrab-25f');
final _set = HarborDeviceSet.standard();

HarborDeviceContext _ctx(HarborBoard? board, HarborDeviceTarget? target) =>
    HarborDeviceContext.fromValues(
      board: board,
      target: target,
      fabricHz: 48000000,
      busAddressWidth: 32,
      busDataWidth: 32,
    );

List<HarborDeviceSpec> _parse(List<String> texts, HarborDeviceContext ctx) {
  final issues = <HarborDeviceIssue>[];
  final specs = _set.parseAll(texts, ctx, issues);
  expect(issues, isEmpty);
  return specs;
}

List<HarborDeviceIssue> _issues(List<String> texts, HarborDeviceContext ctx) {
  final issues = <HarborDeviceIssue>[];
  final specs = _set.parseAll(texts, ctx, issues);
  return [...issues, ..._set.check(specs, ctx)];
}

/// The orangecrab target with the pins of every gpio in [texts].
HarborFpgaTarget _target(List<String> texts, {List<String> pins = const []}) {
  final specs = _parse(texts, _ctx(_crab, null));
  return _crab.fpgaTarget(
    pins: ['clk', ...pins],
    frequency: 48000000,
    extraPins: {
      for (final s in specs)
        if (s.type == 'gpio') ...HarborGpioDevice.boardPins(s, _crab),
      for (final s in specs)
        if (s.values['iface'] case final String iface)
          for (final MapEntry(key: role, value: site)
              in _crab.interfaces[iface]!.entries)
            '${s.name}_$role': site,
    },
  );
}

Future<HarborSoC> _build(List<String> texts, {_Core? core}) async {
  final target = _target(texts);
  final soc = HarborSoC(
    name: 'GpioBallsSoc',
    compatible: 'test,gpio-balls',
    target: target,
  );
  if (core != null) soc.addMaster(core).pullUp(soc);
  final ctx = _ctx(_crab, target);
  _set.apply(soc, _parse(texts, ctx), ctx);
  if (core != null) soc.buildFabric();
  await soc.build();
  return soc;
}

void main() {
  tearDown(Simulator.reset);
  _tristateTests();

  test('header feather takes the free balls in order', () {
    final spec = _parse([
      'gpio=gpio:$_base:pins=32,header=feather',
    ], _ctx(_crab, null)).single;
    final pins = HarborGpioDevice.boardPins(spec, _crab);
    expect(pins.keys, [for (var k = 0; k < 12; k++) 'gpio_io[$k]']);
    expect(pins.values.map((v) => v.split(' ').first), _feather);
    expect(pins.values.every((v) => v.endsWith(' LVCMOS33')), isTrue);
    final explicit = _parse([
      'gpio=gpio:$_base:pins=32,balls=T17+B10',
    ], _ctx(_crab, null)).single;
    expect(HarborGpioDevice.boardPins(explicit, _crab), {
      'gpio_io[0]': 'T17 LVCMOS33',
      'gpio_io[1]': 'B10 LVCMOS33',
    });
  });

  test('a 32-pin gpio on 12 balls makes 12 BB pads', () async {
    const texts = ['gpio=gpio:$_base:pins=32,header=feather'];
    final soc = await _build(texts, core: _Core());
    expect(soc.inOuts['gpio_io']!.width, 12);
    for (final p in ['gpio_gpio_in', 'gpio_gpio_out', 'gpio_gpio_dir']) {
      expect(soc.inputs.keys, isNot(contains(p)));
      expect(soc.outputs.keys, isNot(contains(p)));
    }
    final gpio = soc.peripherals.whereType<HarborGpio>().single;
    final bbs = gpio.subModules.whereType<Ecp5Bb>().toList();
    expect(bbs, hasLength(12));
    expect(gpio.subModules.whereType<TriStateBuffer>(), isEmpty);
    final ports = {...soc.inputs.keys, ...soc.outputs.keys, ...soc.inOuts.keys};
    final lpf = (soc.target! as HarborFpgaTarget).generateConstraints(
      knownPorts: ports,
    );
    for (final (k, site) in _feather.indexed) {
      expect(lpf, contains('LOCATE COMP "gpio_io[$k]" SITE "$site";'));
      expect(lpf, contains('IOBUF PORT "gpio_io[$k]" IO_TYPE=LVCMOS33;'));
    }
    expect(gpio.dtNode.properties['ngpios'], 32);
    expect(gpio.dtNode.properties.containsKey('gpio-line-names'), isFalse);
    final docPads = soc.docFacts().pads.where(
      (p) => p.signal.startsWith('gpio_io['),
    );
    expect(docPads.map((p) => p.site), _feather);
    expect(docPads.every((p) => p.type == 'inout'), isTrue);
  });

  test('the bound bits drive and read their balls, the rest read 0', () async {
    final core = _Core();
    final soc = await _build([
      'gpio=gpio:$_base:pins=32,header=feather',
    ], core: core);
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset')..inject(1);
    final bus = RegBus.attach(
      soc,
      clk,
      name: 'cpu',
      kind: HarborFabricKind.wishbone,
    );
    soc.input('clk').srcConnection! <= clk;
    soc.input('reset').srcConnection! <= reset;
    // The board drives balls 8 to 11 while bits 0 to 7 are outputs.
    final ext = Logic(name: 'ext', width: 12)..inject(0);
    final extOn = Logic(name: 'ext_on')..inject(0);
    final io = soc.inOut('gpio_io');
    for (var k = 8; k < 12; k++) {
      io[k] <= TriStateBuffer(ext[k], enable: extOn, name: 'ext_$k').out;
    }
    bus.idle();
    Simulator.setMaxSimTime(1000000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    await clk.nextPosedge;
    reset.inject(0);
    await clk.nextPosedge;

    await bus.write(_base + 0x08, 0xffffffa5);
    await bus.write(_base + 0x10, 0xffff00ff);
    expect(io.value.getRange(0, 8).toInt(), 0xa5);
    ext.inject(0xa00);
    extOn.inject(1);
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
    }
    expect(
      await bus.read(_base + 0x00),
      0xa00 | 0xa5,
      reason: 'the 20 tied-off bits read 0 with OUTPUT and DIR set',
    );
    await Simulator.endSimulation();
  });

  group('the balls are strict', () {
    late final target = _target(['gpio=gpio:$_base:pins=32,header=feather']);
    late final ctx = _ctx(_crab, target);

    Matcher issue(String text) => contains(
      isA<HarborDeviceIssue>().having(
        (i) => i.toString(),
        'issue',
        contains(text),
      ),
    );

    test('an unknown ball or header', () {
      expect(
        _issues(['gpio=gpio:$_base:balls=B10+Z99'], _ctx(_crab, null)),
        issue('no header ball Z99'),
      );
      expect(
        _issues(['gpio=gpio:$_base:header=pmod'], _ctx(_crab, null)),
        issue('no header pmod'),
      );
    });

    test('more balls than pins', () {
      expect(
        _issues(['gpio=gpio:$_base:pins=8,header=feather'], _ctx(_crab, null)),
        issue('12 balls do not fit the 8 pins'),
      );
    });

    test('a ball twice, or header and balls together', () {
      expect(
        _issues(['gpio=gpio:$_base:balls=B10+B10'], _ctx(_crab, null)),
        issue('a ball is given twice'),
      );
      expect(
        _issues([
          'gpio=gpio:$_base:header=feather,balls=B10',
        ], _ctx(_crab, null)),
        issue('not both'),
      );
    });

    test('a ball that another device or pin has', () {
      expect(
        _issues([
          'gpio=gpio:$_base:pins=32,header=feather',
          'gpio2=gpio:0x10003000:balls=T17',
        ], _ctx(_crab, null)),
        issue('ball T17 is also on gpio'),
      );
      final spi = _target([
        'spi1=spi:0x10002000:iface=feather',
        'gpio=gpio:$_base:balls=B10',
      ]);
      expect(
        _issues([
          'spi1=spi:0x10002000:iface=feather',
          'gpio=gpio:$_base:balls=B10',
        ], _ctx(_crab, spi)),
        isEmpty,
      );
      expect(
        _issues(['gpio3=gpio:$_base:balls=B10'], ctx),
        issue('ball B10 is also on the pin gpio_io[0]'),
      );
    });

    test('a mux entry on a pin with no ball', () {
      const uart = 'uart1=uart:0x10004000';
      expect(
        _issues([
          uart,
          'gpio=gpio:$_base:pins=32,header=feather,mux=12@uart1.tx',
        ], _ctx(_crab, null)),
        issue('mux 12@uart1.tx is on pin 12, which has no ball'),
      );
      expect(
        _issues([
          uart,
          'gpio=gpio:$_base:pins=32,header=feather,mux=11@uart1.tx',
        ], _ctx(_crab, null)),
        isEmpty,
      );
    });

    test('a cyclone4 board has no ball pads yet', () {
      const board = HarborBoard(
        name: 'c4-test',
        vendor: HarborFpgaVendor.cyclone4,
        device: 'ep4ce40',
        package: 'F484',
        oscillatorHz: 38400000,
        pins: {},
        gpioHeaders: {
          'h': ['A1'],
        },
      );
      expect(
        _issues(['gpio=gpio:$_base:header=h'], _ctx(board, null)),
        issue('cyclone4 has no gpio ball pads yet'),
      );
    });

    test('no board, an asic, or no pins in the pin map', () {
      expect(
        _issues(['gpio=gpio:$_base:header=feather'], _ctx(null, null)),
        issue('need a board'),
      );
      expect(
        _issues([
          'gpio=gpio:$_base:pins=32,header=feather',
        ], _ctx(_crab, _crab.fpgaTarget(pins: const ['clk']))),
        issue('no pin for gpio_io[0]'),
      );
    });
  });

  test('an arty gpio with no balls keeps its raw ports', () async {
    final board = HarborBoard.get('arty-s7-50');
    final target = board.fpgaTarget(pins: const [], frequency: 12000000);
    final soc = HarborSoC(
      name: 'ArtyGpioSoc',
      compatible: 'test,arty-gpio',
      target: target,
    );
    final ctx = HarborDeviceContext.fromValues(
      board: board,
      target: target,
      fabricHz: 12000000,
      busAddressWidth: 32,
      busDataWidth: 32,
    );
    _set.apply(soc, _parse(['gpio=gpio:$_base:pins=32'], ctx), ctx);
    await soc.build();
    expect(soc.inputs['gpio_gpio_in']!.width, 32);
    expect(soc.outputs['gpio_gpio_out']!.width, 32);
    expect(soc.outputs['gpio_gpio_dir']!.width, 32);
    expect(soc.inOuts, isNot(contains('gpio_io')));
    final gpio = soc.peripherals.whereType<HarborGpio>().single;
    expect(gpio.padCount, 0);
  });
}

void _tristateTests() {
  test('an ice40 gpio gets a tristate buffer per pad', () async {
    final gpio = HarborGpio(
      baseAddress: _base,
      pinCount: 8,
      padCount: 2,
      padVendor: HarborFpgaVendor.ice40,
    );
    await gpio.build();
    expect(gpio.inOut('gpio_io').width, 2);
    expect(gpio.subModules.whereType<TriStateBuffer>(), hasLength(2));
  });
}
