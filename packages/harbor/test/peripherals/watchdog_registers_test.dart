import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';

const _ctrl = 0x00;
const _status = 0x08;
const _timeout = 0x10;
const _window = 0x18;
const _kick = 0x20;
const _count = 0x28;

class _Dut {
  final HarborWatchdog wdt;
  final Logic clk;
  final RegBus bus;
  _Dut(this.wdt, this.clk, this.bus);
}

HarborWatchdog _wdt(int counterWidth, {bool cross = false}) => HarborWatchdog(
  baseAddress: 0x1000,
  counterWidth: counterWidth,
  crossFabricClock: cross,
);

Future<_Dut> _start({int counterWidth = 32}) async {
  final wdt = _wdt(counterWidth);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  wdt.input('clk').srcConnection! <= clk;
  wdt.input('reset').srcConnection! <= reset;
  final bus = RegBus.attach(wdt, clk);
  await wdt.build();
  reset.inject(1);
  bus.idle();
  Simulator.setMaxSimTime(2000000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  await clk.nextPosedge;
  reset.inject(0);
  await clk.nextPosedge;
  return _Dut(wdt, clk, bus);
}

void main() {
  tearDown(() async => Simulator.reset());

  // The bus port of the watchdog is 32 bits wide on every fabric, so the walk
  // runs at 32 bits only. The walk on the decode before the register block
  // gave 2 clocks for each Wishbone access and no err.
  for (final counterWidth in [32, 16, 8]) {
    test('the watchdog matches its map with counter $counterWidth', () async {
      final wdt = _wdt(counterWidth);
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset');
      wdt.input('clk').srcConnection! <= clk;
      wdt.input('reset').srcConnection! <= reset;
      final bus = RegBus.attach(wdt, clk);
      await wdt.build();
      final walk = RegisterWalk(
        harborWatchdogRegisters(counterWidth: counterWidth),
        bus,
        clk: clk,
        skip: {'KICK'},
        liveReset: {'STATUS.RUNNING': 0, 'STATUS.EXPIRED': 0, 'COUNT.VALUE': 0},
      );
      await walk.start(reset);
      await walk.run();
      final keys = {'CTRL', 'STATUS', 'TIMEOUT', 'WINDOW', 'COUNT', 'hole'};
      for (final (what, m) in [
        ('read', walk.readLatencies),
        ('write', walk.writeLatencies),
      ]) {
        expect(m.keys.toSet(), keys, reason: '$what keys');
        m.forEach((k, v) => expect(v, {2}, reason: '$what latency of $k'));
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

  test('the widest configurations build', () async {
    for (final (kind, width, cross) in [
      (HarborFabricKind.wishbone, 32, false),
      (HarborFabricKind.axi4, 32, true),
      (HarborFabricKind.tilelink, 32, false),
      (HarborFabricKind.wishbone, 1, false),
    ]) {
      final wdt = HarborWatchdog(
        baseAddress: 0x1000,
        counterWidth: width,
        fabricKind: kind,
        crossFabricClock: cross,
      );
      await wdt.build();
      expect(wdt.hasBuilt, isTrue);
      await Simulator.reset();
    }
  });

  group('watchdog side effects', () {
    test('only the magic value kicks', () async {
      final d = await _start();
      await d.bus.write(_timeout, 1000);
      await d.bus.write(_ctrl, 0x1);
      for (var i = 0; i < 60; i++) {
        await d.clk.nextPosedge;
      }
      expect(await d.bus.read(_count), greaterThan(50));
      await d.bus.write(_kick, 0x4B494C);
      expect(await d.bus.read(_count), greaterThan(50), reason: 'no kick');
      await d.bus.write(_kick, HarborWatchdog.kickMagic);
      expect(await d.bus.read(_count), lessThan(10), reason: 'kick');
      await Simulator.endSimulation();
    });

    test('a kick needs lanes 0 to 2 all selected', () async {
      final d = await _start();
      await d.bus.write(_timeout, 1000);
      await d.bus.write(_ctrl, 0x1);
      for (var i = 0; i < 60; i++) {
        await d.clk.nextPosedge;
      }
      for (final sel in [0x1, 0x2, 0x4, 0x8, 0x3, 0x6, 0x5, 0xc]) {
        await d.bus.write(_kick, 0x4B494B, sel: sel);
        expect(await d.bus.read(_count), greaterThan(50), reason: 'sel $sel');
      }
      await d.bus.write(_kick, 0x4B494B, sel: 0x7);
      expect(await d.bus.read(_count), lessThan(10), reason: 'lanes 0 to 2');
      for (var i = 0; i < 60; i++) {
        await d.clk.nextPosedge;
      }
      await d.bus.write(_kick, 0x4B494B);
      expect(await d.bus.read(_count), lessThan(10), reason: 'all lanes');
      await Simulator.endSimulation();
    });

    test('a timeout sets EXPIRED and a good kick clears it', () async {
      final d = await _start();
      var rose = false;
      d.wdt.resetOut.glitch.listen((e) {
        if (e.newValue.isValid && e.newValue.toInt() == 1) rose = true;
      });
      await d.bus.write(_timeout, 5);
      await d.bus.write(_ctrl, 0x3);
      for (var i = 0; i < 30; i++) {
        await d.clk.nextPosedge;
      }
      expect(await d.bus.read(_status), 0x3, reason: 'running and expired');
      expect(rose, isTrue, reason: 'reset output');
      await d.bus.write(_kick, 0x4B494C);
      expect(await d.bus.read(_status), 0x3, reason: 'bad key');
      await d.bus.write(_kick, HarborWatchdog.kickMagic);
      expect(await d.bus.read(_status) & 0x2, 0);
      await Simulator.endSimulation();
    });

    test('a kick before WINDOW is a fault', () async {
      final d = await _start();
      await d.bus.write(_timeout, 1000);
      await d.bus.write(_window, 500);
      await d.bus.write(_ctrl, 0x9);
      for (var i = 0; i < 30; i++) {
        await d.clk.nextPosedge;
      }
      final before = await d.bus.read(_count);
      expect(before, greaterThan(20));
      await d.bus.write(_kick, HarborWatchdog.kickMagic);
      expect(await d.bus.read(_status) & 0x2, 0x2, reason: 'early kick');
      expect(
        await d.bus.read(_count),
        greaterThanOrEqualTo(before),
        reason: 'the early kick does not reload the counter',
      );
      await Simulator.endSimulation();
    });
  });
}
