import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';

Future<RegisterWalk> _walk(
  BridgeModule dut,
  HarborRegisterMap map, {
  required Map<String, int> liveReset,
}) async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  dut.input('clk').srcConnection! <= clk;
  dut.input('reset').srcConnection! <= reset;
  final bus = RegBus.attach(dut, clk);
  await dut.build();
  final walk = RegisterWalk(map, bus, clk: clk, liveReset: liveReset);
  await walk.start(reset);
  return walk;
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final (kind, width) in [
    (HarborFabricKind.wishbone, 32),
    (HarborFabricKind.wishbone, 64),
    (HarborFabricKind.tilelink, 64),
  ]) {
    test('the gpio matches its map on ${kind.name} $width', () async {
      final gpio = HarborGpio(
        baseAddress: 0x2000,
        pinCount: 16,
        busDataWidth: width,
        fabricKind: kind,
      );
      gpio.input('gpio_in').srcConnection! <= Const(0, width: 16);
      final walk = await _walk(
        gpio,
        harborGpioRegisters(pinCount: 16),
        liveReset: {'INPUT.PINS': 0},
      );
      await walk.run();
      // The walk on the decode before the register block gave 2 clocks for
      // each Wishbone access and 5 for each TileLink access, and no err.
      final clocks = kind == HarborFabricKind.tilelink ? 5 : 2;
      const keys = {
        'INPUT',
        'OUTPUT',
        'DIR',
        'IRQ_EN',
        'IRQ_STATUS',
        'IRQ_EDGE',
        'IRQ_FALL',
        'hole',
      };
      for (final (what, m) in [
        ('read', walk.readLatencies),
        ('write', walk.writeLatencies),
      ]) {
        expect(m.keys.toSet(), keys, reason: '$what keys');
        m.forEach((k, v) => expect(v, {clocks}, reason: '$what latency of $k'));
      }
      for (final (what, m) in [
        ('read', walk.readErrors),
        ('write', walk.writeErrors),
      ]) {
        expect(m.keys.toSet(), keys, reason: '$what err keys');
        m.forEach((k, v) => expect(v, {false}, reason: '$what err of $k'));
      }
      await Simulator.endSimulation();
    });
  }

  group('gpio side effects', () {
    Future<(Logic, Logic, RegBus)> start({int width = 32}) async {
      final gpio = HarborGpio(
        baseAddress: 0x2000,
        pinCount: 16,
        busDataWidth: width,
      );
      final pins = Logic(name: 'pins', width: 16);
      gpio.input('gpio_in').srcConnection! <= pins;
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
      return (clk, pins, bus);
    }

    test('a status write clears only the bits written as 1', () async {
      final (clk, pins, bus) = await start();
      pins.inject(0x00f0);
      await clk.nextPosedge;
      await clk.nextPosedge;
      expect(await bus.read(0x20), 0x00f0);
      pins.inject(0);
      await clk.nextPosedge;
      await bus.write(0x20, 0x0030);
      expect(await bus.read(0x20), 0x00c0);
      await Simulator.endSimulation();
    });

    test(
      'a status write byte lane that is not selected clears nothing',
      () async {
        final (clk, pins, bus) = await start();
        pins.inject(0xffff);
        await clk.nextPosedge;
        await clk.nextPosedge;
        pins.inject(0);
        await clk.nextPosedge;
        await bus.write(0x20, 0xffff, sel: 0x1);
        expect(await bus.read(0x20), 0xff00);
        await Simulator.endSimulation();
      },
    );

    test('a pin that rises in the clock of a clear stays set', () async {
      final (clk, pins, bus) = await start();
      await bus.write(0x28, 0xffff);
      pins.inject(0x1);
      await clk.nextPosedge;
      await clk.nextPosedge;
      pins.inject(0);
      await clk.nextPosedge;
      await clk.nextPosedge;
      expect(await bus.read(0x20), 0x1);
      // The pin rises in the same clock that the clear write is accepted.
      final w = bus.write(0x20, 0x1);
      pins.inject(0x1);
      await w;
      await clk.nextPosedge;
      expect(await bus.read(0x20), 0x1, reason: 'the hardware set wins');
      await Simulator.endSimulation();
    });

    test('a clear on the second lane of a 64-bit bus', () async {
      final (clk, pins, bus) = await start(width: 64);
      pins.inject(0xffff);
      await clk.nextPosedge;
      await clk.nextPosedge;
      pins.inject(0);
      await clk.nextPosedge;
      await bus.write(0x20, 0xffff, sel: 0x2);
      expect(await bus.read(0x20), 0x00ff);
      await Simulator.endSimulation();
    });

    test('40 pins on a 64-bit bus walk clean', () async {
      final gpio = HarborGpio(
        baseAddress: 0x2000,
        pinCount: 40,
        busDataWidth: 64,
      );
      gpio.input('gpio_in').srcConnection! <= Const(0, width: 40);
      final walk = await _walk(
        gpio,
        harborGpioRegisters(pinCount: 40),
        liveReset: {'INPUT.PINS': 0},
      );
      await walk.run();
      for (final m in [walk.readLatencies, walk.writeLatencies]) {
        m.forEach((k, v) => expect(v, {2}, reason: 'latency of $k'));
      }
      for (final m in [walk.readErrors, walk.writeErrors]) {
        m.forEach((k, v) => expect(v, {false}, reason: 'err of $k'));
      }
      await Simulator.endSimulation();
    });

    test('64 pins walk clean on a 64-bit bus', () async {
      final gpio = HarborGpio(
        baseAddress: 0x2000,
        pinCount: 64,
        busDataWidth: 64,
      );
      gpio.input('gpio_in').srcConnection! <= Const(0, width: 64);
      final walk = await _walk(
        gpio,
        harborGpioRegisters(pinCount: 64),
        liveReset: {'INPUT.PINS': 0},
      );
      await walk.run();
      await Simulator.endSimulation();
    });

    test('65 pins on a 128-bit bus and 40 pins on 32 bits are refused', () {
      expect(
        () => HarborGpio(baseAddress: 0x2000, pinCount: 64, busDataWidth: 64),
        returnsNormally,
      );
      expect(
        () => HarborGpio(baseAddress: 0x2000, pinCount: 40),
        throwsArgumentError,
      );
      expect(
        () => HarborGpio(baseAddress: 0x2000, pinCount: 65, busDataWidth: 128),
        throwsArgumentError,
      );
    });

    test('a pin count above the bus width is refused', () {
      expect(
        () => HarborGpio(baseAddress: 0x2000, pinCount: 33),
        throwsArgumentError,
      );
      expect(
        () => HarborGpio(baseAddress: 0x2000, pinCount: 32),
        returnsNormally,
      );
    });

    test('the interrupt follows status and enable', () async {
      final (clk, pins, bus) = await start();
      final irq = (bus.dut as HarborGpio).interrupt;
      pins.inject(0x4);
      await clk.nextPosedge;
      await clk.nextPosedge;
      await clk.nextPosedge;
      expect(irq.value.toInt(), 0);
      await bus.write(0x18, 0x4);
      await clk.nextPosedge;
      await clk.nextPosedge;
      expect(irq.value.toInt(), 1);
      await Simulator.endSimulation();
    });
  });
}
