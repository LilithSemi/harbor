import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';

// Pins 24 to 31 take geyser.out, even bits with an output enable. Pin 8
// takes uart1.tx.
final _geyser = [
  HarborPinmuxBank(
    32,
    functions: [
      for (var i = 0; i < 8; i++)
        HarborPinFunction.output(24 + i, 'geyser.out[$i]', hasOe: i.isEven),
      const HarborPinFunction.output(8, 'uart1.tx'),
    ],
  ),
];

// Bank 0 has pins 0 to 7, pin 2 has three functions and pin 3 has one. Bank 1
// has pins 8 to 31 and an input on pads 3 and 5.
const _two = [
  HarborPinmuxBank(
    8,
    functions: [
      HarborPinFunction.output(2, 'a.x'),
      HarborPinFunction.output(2, 'a.y', hasOe: true),
      HarborPinFunction.input(2, 'a.z'),
      HarborPinFunction.output(3, 'a.x'),
    ],
  ),
  HarborPinmuxBank(
    24,
    functions: [
      HarborPinFunction.input(3, 'uart1.rx', idle: 1),
      HarborPinFunction.input(5, 'uart1.rx', idle: 1),
    ],
  ),
];

class _Dut {
  final HarborGpio gpio;
  final Logic clk;
  final Logic pins;
  final RegBus bus;
  _Dut(this.gpio, this.clk, this.pins, this.bus);

  int get out => gpio.gpioOut.value.toInt();
  int get dir => gpio.gpioDir.value.toInt();
}

Future<_Dut> _start(
  List<HarborPinmuxBank> banks, {
  void Function(HarborGpio gpio)? tie,
}) async {
  final gpio = HarborGpio(baseAddress: 0x2000, pinCount: 32, banks: banks);
  final pins = Logic(name: 'pins', width: 32);
  gpio.input('gpio_in').srcConnection! <= pins;
  tie?.call(gpio);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  gpio.input('clk').srcConnection! <= clk;
  gpio.input('reset').srcConnection! <= reset;
  final bus = RegBus.attach(gpio, clk);
  await gpio.build();
  reset.inject(1);
  bus.idle();
  pins.inject(0);
  Simulator.setMaxSimTime(400000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  await clk.nextPosedge;
  reset.inject(0);
  await clk.nextPosedge;
  return _Dut(gpio, clk, pins, bus);
}

void _tieAll(HarborGpio gpio) {
  for (final (k, s) in gpio.pinSignals.indexed) {
    if (s.isInput) continue;
    gpio.input('fn_out_$k').srcConnection! <= Const(0);
    if (s.hasOe) gpio.input('fn_oe_$k').srcConnection! <= Const(0);
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  test('the bank check refuses bad pads, repeats and shapes', () {
    HarborGpio make(List<HarborPinmuxBank> banks, {int pins = 16}) =>
        HarborGpio(baseAddress: 0, pinCount: pins, banks: banks);
    expect(
      () => make(const [
        HarborPinmuxBank(8, functions: [HarborPinFunction.output(8, 'x')]),
      ]),
      throwsArgumentError,
    );
    expect(
      () => make(const [
        HarborPinmuxBank(
          8,
          functions: [
            HarborPinFunction.output(3, 'x'),
            HarborPinFunction.output(3, 'x'),
          ],
        ),
      ]),
      throwsArgumentError,
    );
    expect(
      () => make(const [
        HarborPinmuxBank(
          8,
          functions: [
            HarborPinFunction.output(3, 'x'),
            HarborPinFunction.input(4, 'x'),
          ],
        ),
      ]),
      throwsArgumentError,
    );
    expect(
      () => make(const [HarborPinmuxBank(8), HarborPinmuxBank(9)]),
      throwsArgumentError,
    );
    expect(() => make(const [HarborPinmuxBank(16)]), returnsNormally);
  });

  test('the map has FUNC registers after IRQ_FALL', () {
    final none = harborGpioRegisters(pinCount: 32);
    expect(none.registers.map((r) => r.name), isNot(contains('FUNC0')));
    expect(
      harborGpioRegisters(
        pinCount: 32,
        banks: const [HarborPinmuxBank(32)],
      ).registers.length,
      none.registers.length,
    );

    final one = harborGpioRegisters(pinCount: 32, banks: _geyser);
    expect(one.check(), isEmpty);
    final f0 = one.register('FUNC0');
    expect((f0.offset, f0.width), (0x38, 32));
    expect(f0.fields.map((f) => (f.name, f.bit, f.width)), [
      for (var j = 0; j < 32; j++) ('PAD$j', j, 1),
    ]);
    expect(
      f0.fields[8].description,
      'Function of pin 8: 0 is GPIO, 1 is uart1.tx. A write of a value above '
      '1 is not stored.',
    );

    final two = harborGpioRegisters(pinCount: 32, banks: _two);
    expect(two.check(), isEmpty);
    final func = two.registers.skip(7).toList();
    expect(func.map((r) => (r.name, r.offset)), [
      ('B0_FUNC0', 0x38),
      ('B1_FUNC0', 0x40),
    ]);
    expect(func[0].fields.map((f) => (f.name, f.bit, f.width)), [
      for (var j = 0; j < 8; j++) ('PAD$j', 2 * j, 2),
    ]);
    expect(func[1].fields.map((f) => (f.name, f.bit, f.width)), [
      for (var j = 0; j < 24; j++) ('PAD$j', j, 1),
    ]);
    expect(func[1].fields[3].description, contains('pin 11'));
  });

  test('a wide field packs ten pads per register', () {
    final bank = HarborPinmuxBank(
      12,
      functions: [
        for (var k = 0; k < 4; k++) HarborPinFunction.output(0, 'f.o[$k]'),
      ],
    );
    final map = harborGpioRegisters(pinCount: 12, banks: [bank]);
    expect(map.check(), isEmpty);
    expect(map.register('FUNC0').fields.last.bit, 27);
    expect(map.register('FUNC1').offset, 0x40);
    expect(map.register('FUNC1').fields.map((f) => f.name), ['PAD10', 'PAD11']);
  });

  test('the gpio with banks matches its map', () async {
    final gpio = HarborGpio(
      baseAddress: 0x2000,
      pinCount: 32,
      banks: _two,
      busDataWidth: 64,
    );
    gpio.input('gpio_in').srcConnection! <= Const(0, width: 32);
    _tieAll(gpio);
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset');
    gpio.input('clk').srcConnection! <= clk;
    gpio.input('reset').srcConnection! <= reset;
    final bus = RegBus.attach(gpio, clk);
    await gpio.build();
    final map = harborGpioRegisters(pinCount: 32, banks: _two);
    final walk = RegisterWalk(
      map,
      bus,
      clk: clk,
      liveReset: {
        'INPUT.PINS': 0,
        for (var j = 0; j < 8; j++) 'B0_FUNC0.PAD$j': 0,
        for (var j = 0; j < 24; j++) 'B1_FUNC0.PAD$j': 0,
      },
    );
    await walk.start(reset);
    await walk.run();
    const keys = {
      'INPUT',
      'OUTPUT',
      'DIR',
      'IRQ_EN',
      'IRQ_STATUS',
      'IRQ_EDGE',
      'IRQ_FALL',
      'B0_FUNC0',
      'B1_FUNC0',
      'hole',
    };
    for (final m in [walk.readLatencies, walk.writeLatencies]) {
      expect(m.keys.toSet(), keys);
      m.forEach((k, v) => expect(v, {2}, reason: 'latency of $k'));
    }
    for (final m in [walk.readErrors, walk.writeErrors]) {
      expect(m.keys.toSet(), keys);
      m.forEach((k, v) => expect(v, {false}, reason: 'err of $k'));
    }
    await Simulator.endSimulation();
  });

  test('a FUNC value above the function count is not stored', () async {
    final d = await _start(_two, tie: _tieAll);
    // Pad 2 takes 0 to 3, pad 3 takes 0 and 1, the other pads take only 0.
    await d.bus.write(0x38, 0xffff);
    expect(await d.bus.read(0x38), 0x3 << 4);
    await d.bus.write(0x38, 0x2 << 4 | 0x1 << 6);
    expect(await d.bus.read(0x38), 0x2 << 4 | 0x1 << 6);
    await d.bus.write(0x38, 0x3 << 6 | 0x1 << 4);
    expect(
      await d.bus.read(0x38),
      0x1 << 4 | 0x1 << 6,
      reason: 'pad 3 keeps 1',
    );
    await d.bus.write(0x38, 0, sel: 0x2);
    expect(await d.bus.read(0x38), 0x1 << 4 | 0x1 << 6, reason: 'lane 0 only');
    await d.bus.write(0x40, 0xffffff);
    expect(await d.bus.read(0x40), 1 << 3 | 1 << 5);
    await Simulator.endSimulation();
  });

  test('a field over two byte lanes follows the byte selects', () async {
    // Pad 2 has bits 6 to 8 and takes 0 to 7, pad 5 takes 0 to 4.
    final bank = HarborPinmuxBank(
      8,
      functions: [
        for (var k = 0; k < 7; k++) HarborPinFunction.output(2, 'f.o[$k]'),
        for (var k = 0; k < 4; k++) HarborPinFunction.output(5, 'f.p[$k]'),
      ],
    );
    final d = await _start([bank], tie: _tieAll);
    await d.bus.write(0x38, 7 << 6);
    expect(await d.bus.read(0x38), 7 << 6);
    await d.bus.write(0x38, 0, sel: 0x1);
    expect(await d.bus.read(0x38), 4 << 6, reason: 'bit 8 is in lane 1');
    await d.bus.write(0x38, 5 << 15 | 4 << 6);
    expect(await d.bus.read(0x38), 4 << 6, reason: 'pad 5 refuses 5');
    await d.bus.write(0x38, 4 << 15 | 4 << 6);
    expect(await d.bus.read(0x38), 4 << 15 | 4 << 6);
    await Simulator.endSimulation();
  });

  test('FUNC moves pins 24 to 31 to geyser.out', () async {
    final outs = [for (var i = 0; i < 9; i++) Logic(name: 'fo$i')];
    final d = await _start(
      _geyser,
      tie: (gpio) {
        expect(gpio.definitionName, contains('_mux'));
        for (final (k, s) in gpio.pinSignals.indexed) {
          gpio.input('fn_out_$k').srcConnection! <= outs[k];
          if (s.hasOe) gpio.input('fn_oe_$k').srcConnection! <= Const(1);
        }
      },
    );
    for (final (i, l) in outs.indexed) {
      l.inject(i.isOdd ? 1 : 0);
    }
    await d.bus.write(0x08, 0x00ffffff);
    await d.bus.write(0x10, 0);
    expect(d.out >> 24, 0, reason: 'FUNC is 0 after reset');
    await d.bus.write(0x38, 0xff000000);
    await d.clk.nextPosedge;
    expect(d.out >> 24, 0xaa);
    expect(d.out & 0xffffff, 0xffffff);
    expect(d.dir >> 24, 0xff, reason: 'odd pins have no output enable');
    expect(d.dir & 0xffffff, 0);
    await d.bus.write(0x08, 0xffffffff);
    await d.clk.nextPosedge;
    expect(d.out >> 24, 0xaa, reason: 'OUTPUT has no effect on muxed pins');
    expect(d.out & 0xffffff, 0xffffff);
    await d.bus.write(0x38, 0xff000100);
    await d.clk.nextPosedge;
    expect((d.out >> 8) & 1, 0, reason: 'uart1.tx is 0');
    expect((d.dir >> 8) & 1, 1);
    await d.bus.write(0x38, 0);
    await d.clk.nextPosedge;
    expect(d.out >> 24, 0xff, reason: 'OUTPUT has the pins again');
    expect(d.dir, 0);
    await Simulator.endSimulation();
  });

  test('a function output enable drives the pad direction', () async {
    final oes = <Logic>[];
    final d = await _start(
      _geyser,
      tie: (gpio) {
        for (final (k, s) in gpio.pinSignals.indexed) {
          gpio.input('fn_out_$k').srcConnection! <= Const(1);
          if (s.hasOe) {
            final l = Logic(name: 'oe$k');
            gpio.input('fn_oe_$k').srcConnection! <= l;
            oes.add(l);
          }
        }
      },
    );
    for (final l in oes) {
      l.inject(0);
    }
    await d.bus.write(0x10, 0xffffffff);
    await d.bus.write(0x38, 0xff000000);
    await d.clk.nextPosedge;
    expect(d.dir >> 24, 0xaa, reason: 'even pins take fn_oe 0');
    oes[1].inject(1);
    await d.clk.nextPosedge;
    expect(d.dir >> 24, 0xae);
    await d.bus.write(0x10, 0);
    await d.clk.nextPosedge;
    expect(d.dir >> 24, 0xae, reason: 'DIR has no effect');
    await Simulator.endSimulation();
  });

  test('an input takes the lowest selecting pad or its idle value', () async {
    final d = await _start(_two, tie: _tieAll);
    final gpio = d.gpio;
    final rx = gpio.output(
      'fn_in_${gpio.pinSignals.indexWhere((s) => s.name == 'uart1.rx')}',
    );
    final z = gpio.output(
      'fn_in_${gpio.pinSignals.indexWhere((s) => s.name == 'a.z')}',
    );
    expect(rx.value.toInt(), 1, reason: 'idle');
    expect(z.value.toInt(), 0, reason: 'idle');
    await d.bus.write(0x10, 0xffffffff);
    // Pin 13 is pad 5 of bank 1, pin 11 is pad 3.
    await d.bus.write(0x40, 1 << 5);
    d.pins.inject(0);
    await d.clk.nextPosedge;
    expect(rx.value.toInt(), 0);
    expect((d.dir >> 13) & 1, 0, reason: 'an input pad is an input');
    d.pins.inject(1 << 13);
    await d.clk.nextPosedge;
    expect(rx.value.toInt(), 1);
    await d.bus.write(0x40, 1 << 5 | 1 << 3);
    await d.clk.nextPosedge;
    expect(rx.value.toInt(), 0, reason: 'pad 3 is lower and is 0');
    d.pins.inject(1 << 11);
    await d.clk.nextPosedge;
    expect(rx.value.toInt(), 1);
    expect(await d.bus.read(0x00), 1 << 11, reason: 'INPUT shows the pad');
    await d.bus.write(0x38, 3 << 4);
    d.pins.inject(1 << 2);
    await d.clk.nextPosedge;
    expect(z.value.toInt(), 1);
    await Simulator.endSimulation();
  });

  test('a pin on an input function still raises its interrupt', () async {
    final d = await _start(_two, tie: _tieAll);
    await d.bus.write(0x40, 1 << 3);
    d.pins.inject(1 << 11);
    await d.clk.nextPosedge;
    await d.clk.nextPosedge;
    expect(await d.bus.read(0x20), 1 << 11);
    await Simulator.endSimulation();
  });
}
