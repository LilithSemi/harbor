import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

/// A Wishbone master with its port pins on plain ports.
class _Core extends BridgeModule {
  _Core() : super('BoardGpioCore', name: 'core') {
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

const _gpioBase = 0x10002000;
const _input = 0x00;
const _output = 0x08;
const _dir = 0x10;

final _kc705 = HarborBoard.get('kc705');

HarborSoC _soc() =>
    HarborSoC(name: 'BoardGpioSoc', compatible: 'test,board-gpio');

HarborGpio _gpio(HarborSoC soc, {int pinCount = 32, String name = 'gpio'}) =>
    soc.addPeripheral(
      HarborGpio(
        baseAddress: _gpioBase,
        pinCount: pinCount,
        busAddressWidth: 32,
        dtLabel: name,
        name: name,
      ),
    );

void main() {
  tearDown(Simulator.reset);

  test('the kc705 bits go to the documented balls', () {
    final balls = <int, String>{};
    for (final MapEntry(key: group, value: g) in _kc705.gpioGroups.entries) {
      for (final (i, pin) in g.pins.indexed) {
        balls[group.firstBit + i] = _kc705.pins[pin]!.split(' ').first;
      }
    }
    expect(balls, {
      0: 'G12', // btn_c
      1: 'AA12', // btn_n
      2: 'AB12', // btn_s
      3: 'AC6', // btn_w
      4: 'AG5', // btn_e
      8: 'Y29', // dip[0]
      9: 'W29',
      10: 'AA28',
      11: 'Y28',
      16: 'AB8', // led[0]
      17: 'AA8',
      18: 'AC9',
      19: 'AB9',
      20: 'AE26',
      21: 'G19',
      22: 'E18',
      23: 'F16', // led[7]
    });
  });

  test('the binder makes the top ports and the line names', () {
    final soc = _soc();
    final gpio = _gpio(soc);
    soc.bindBoardGpio(gpio, _kc705);
    for (final p in ['btn_c', 'btn_n', 'btn_s', 'btn_w', 'btn_e']) {
      expect(soc.input(p).width, 1, reason: p);
    }
    expect(soc.input('dip').width, 4);
    expect(soc.output('led').width, 8);
    expect(gpio.lineNames, hasLength(32));
    expect(gpio.lineNames!.sublist(0, 6), [
      'btn_c',
      'btn_n',
      'btn_s',
      'btn_w',
      'btn_e',
      '',
    ]);
    expect(gpio.lineNames![10], 'dip[2]');
    expect(gpio.lineNames![23], 'led[7]');
    expect(
      soc.generateDts(),
      contains(
        'gpio-line-names = "btn_c", "btn_n", "btn_s", "btn_w", "btn_e", "", '
        '"", "", "dip[0]", "dip[1]", "dip[2]", "dip[3]", "", "", "", "", '
        '"led[0]", "led[1]", "led[2]", "led[3]", "led[4]", "led[5]", '
        '"led[6]", "led[7]", "", "", "", "", "", "", "", "";',
      ),
    );
  });

  test('a subset of groups keeps the bits of each group', () {
    final soc = _soc();
    final gpio = _gpio(soc);
    soc.bindBoardGpio(gpio, _kc705, groups: [HarborBoardGpioGroup.leds]);
    expect(soc.tryInput('dip'), isNull);
    expect(gpio.lineNames![16], 'led[0]');
    expect(gpio.lineNames!.where((n) => n.isNotEmpty), hasLength(8));
  });

  test('a master reads the pins and drives the LEDs', () async {
    final soc = _soc();
    soc.addMaster(_Core()).pullUp(soc);
    final gpio = _gpio(soc);
    soc.bindBoardGpio(gpio, _kc705);
    soc.buildFabric();
    await soc.build();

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
    final buttons = [
      for (final p in ['btn_c', 'btn_n', 'btn_s', 'btn_w', 'btn_e'])
        Logic(name: 'drv_$p')..inject(0),
    ];
    for (final (i, p) in [
      'btn_c',
      'btn_n',
      'btn_s',
      'btn_w',
      'btn_e',
    ].indexed) {
      soc.input(p).srcConnection! <= buttons[i];
    }
    final dips = Logic(name: 'drv_dip', width: 4)..inject(0);
    soc.input('dip').srcConnection! <= dips;
    bus.idle();
    Simulator.setMaxSimTime(1000000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    await clk.nextPosedge;
    reset.inject(0);
    await clk.nextPosedge;

    expect(soc.output('led').value.toInt(), 0, reason: 'LEDs are off');
    buttons[3].inject(1);
    dips.inject(0x5);
    await clk.nextPosedge;
    expect(
      gpio.gpioIn.value.toInt(),
      0,
      reason: 'the synchronizer holds the pins for 2 cycles',
    );
    await clk.nextPosedge;
    await clk.nextPosedge;
    expect(await bus.read(_gpioBase + _input), 1 << 3 | 0x5 << 8);

    await bus.write(_gpioBase + _output, 0x00a50000);
    expect(soc.output('led').value.toInt(), 0, reason: 'direction is input');
    await bus.write(_gpioBase + _dir, 0x00ff0000);
    expect(soc.output('led').value.toInt(), 0xa5);
    expect(
      await bus.read(_gpioBase + _input),
      0xa5 << 16 | 1 << 3 | 0x5 << 8,
      reason: 'INPUT reads the LEDs back',
    );
    await Simulator.endSimulation();
  });

  test('a pin that is already a top port is refused', () {
    final soc = _soc();
    soc.bindBoardGpio(_gpio(soc), _kc705, groups: [HarborBoardGpioGroup.leds]);
    final second = soc.addPeripheral(
      HarborGpio(baseAddress: 0x10003000, name: 'gpio2', dtLabel: 'gpio2'),
    );
    expect(
      () => soc.bindBoardGpio(
        second,
        _kc705,
        groups: [HarborBoardGpioGroup.leds],
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('led[0]'),
        ),
      ),
    );
  });

  test('a GPIO is bound once', () {
    final soc = _soc();
    final gpio = _gpio(soc);
    soc.bindBoardGpio(gpio, _kc705, groups: [HarborBoardGpioGroup.buttons]);
    expect(
      () =>
          soc.bindBoardGpio(gpio, _kc705, groups: [HarborBoardGpioGroup.dips]),
      throwsStateError,
    );
  });

  test('a GPIO that is not a peripheral yet is refused', () {
    final soc = _soc();
    expect(
      () => soc.bindBoardGpio(HarborGpio(baseAddress: _gpioBase), _kc705),
      throwsStateError,
    );
  });

  test('a group that does not fit the GPIO is refused', () {
    final soc = _soc();
    expect(
      () => soc.bindBoardGpio(_gpio(soc, pinCount: 16), _kc705),
      throwsArgumentError,
    );
  });

  test('a board with no pins for a group is refused', () {
    final soc = _soc();
    expect(
      () => soc.bindBoardGpio(_gpio(soc), HarborBoard.get('arty-s7-50')),
      throwsArgumentError,
    );
  });

  test('a pin listed twice in one group is refused', () {
    const board = HarborBoard(
      name: 'twice',
      vendor: HarborFpgaVendor.openXc7,
      device: 'xc7k325t',
      package: 'ffg900',
      oscillatorHz: 100000000,
      pins: {'led[0]': 'AB8', 'led[1]': 'AA8'},
      gpioGroups: {
        HarborBoardGpioGroup.leds: HarborBoardGpioPins(['led[0]', 'led[0]']),
      },
    );
    final soc = _soc();
    expect(
      () => soc.bindBoardGpio(
        _gpio(soc),
        board,
        groups: [HarborBoardGpioGroup.leds],
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('led[0] is used twice'),
        ),
      ),
    );
  });

  test('a pin that the FPGA target does not have is refused', () {
    final target = _kc705.fpgaTarget(pins: ['clk', 'clk_n', 'btn_c']);
    final soc = HarborSoC(
      name: 'BoardGpioTarget',
      compatible: 'test,board-gpio',
      target: target,
    );
    expect(
      () => soc.bindBoardGpio(_gpio(soc), _kc705),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('has no btn_n'),
        ),
      ),
    );
  });

  test('the LEDs are off after reset', () async {
    final soc = _soc();
    soc.addMaster(_Core()).pullUp(soc);
    final gpio = _gpio(soc);
    soc.bindBoardGpio(gpio, _kc705, groups: [HarborBoardGpioGroup.leds]);
    soc.buildFabric();
    await soc.build();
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
    bus.idle();
    Simulator.setMaxSimTime(1000000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    await clk.nextPosedge;
    reset.inject(0);
    await clk.nextPosedge;
    expect(soc.output('led').value.toInt(), 0);
    await bus.write(_gpioBase + _output, 0x00ff0000);
    await bus.write(_gpioBase + _dir, 0x00ff0000);
    expect(soc.output('led').value.toInt(), 0xff);
    reset.inject(1);
    await clk.nextPosedge;
    await clk.nextPosedge;
    expect(soc.output('led').value.toInt(), 0, reason: 'reset clears LEDs');
    await Simulator.endSimulation();
  });
}
