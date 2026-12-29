import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';

const _ctrl = 0x00;
const _status = 0x08;
const _hold = 0x10;
const _domain = 0x18;
const _wdogEn = 0x28;
const _key = 0x30;

class _Dut {
  final HarborResetController rc;
  final Logic clk;
  final Logic por;
  final Logic wdog;
  final Logic ext;
  final RegBus bus;
  int cycles = 0;
  _Dut(this.rc, this.clk, this.por, this.wdog, this.ext, this.bus);

  Future<void> idle(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  Future<void> until(int c) async {
    while (cycles < c) {
      await clk.nextPosedge;
    }
  }

  List<int> rises(Logic s) {
    final out = <int>[];
    s.glitch.listen((e) {
      if (e.newValue.isValid && e.newValue.toInt() == 1) out.add(cycles);
    });
    return out;
  }
}

HarborResetController _rc(
  int domains,
  int hold, {
  HarborFabricKind kind = HarborFabricKind.wishbone,
  bool cross = false,
}) => HarborResetController(
  baseAddress: 0x1000,
  domainCount: domains,
  minHoldCycles: hold,
  fabricKind: kind,
  crossFabricClock: cross,
);

({Logic clk, Logic por, Logic wdog, Logic ext}) _tie(
  HarborResetController rc, {
  int wired = 1,
}) {
  final clk = SimpleClockGenerator(10).clk;
  final por = Logic(name: 'por');
  final wdog = Logic(name: 'wdog')..inject(0);
  final ext = Logic(name: 'ext')..inject(0);
  rc.input('clk').srcConnection! <= clk;
  rc.input('por').srcConnection! <= por;
  rc.input('ext_reset').srcConnection! <= ext;
  rc.input('wdog_reset').srcConnection! <= wdog;
  rc.input('watchdog_wired').srcConnection! <= Const(wired);
  rc.input('debug_reset').srcConnection! <= Const(0);
  rc.input('soft_reset').srcConnection! <= Const(0);
  return (clk: clk, por: por, wdog: wdog, ext: ext);
}

Future<_Dut> _start({int domains = 4, int hold = 16, int wired = 1}) async {
  final rc = _rc(domains, hold);
  final t = _tie(rc, wired: wired);
  final bus = RegBus.attach(rc, t.clk);
  await rc.build();
  final d = _Dut(rc, t.clk, t.por, t.wdog, t.ext, bus);
  t.clk.posedge.listen((_) => d.cycles++);
  t.por.inject(1);
  t.wdog.inject(0);
  bus.idle();
  Simulator.setMaxSimTime(5000000);
  unawaited(Simulator.run());
  await d.idle(2);
  t.por.inject(0);
  await d.idle(300);
  return d;
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final (domains, hold) in [(4, 16), (32, 256), (1, 1)]) {
    test('the reset controller matches its map with $domains domains and '
        'hold $hold', () async {
      final rc = _rc(domains, hold);
      final t = _tie(rc);
      final bus = RegBus.attach(rc, t.clk);
      await rc.build();
      final walk = RegisterWalk(
        harborResetControllerRegisters(
          domainCount: domains,
          minHoldCycles: hold,
        ),
        bus,
        clk: t.clk,
        skip: {'CTRL', 'SW_RST_KEY'},
        liveReset: {
          'STATUS.CAUSE': HarborResetSource.por.index,
          'STATUS.ACTIVE': 0,
          'HOLD_TIME.CYCLES': 256,
          'WDOG_RST_EN.EN': 1,
        },
      );
      await walk.start(t.por);
      for (var i = 0; i < 300; i++) {
        await t.clk.nextPosedge;
      }
      await walk.run();
      // The walk on the decode before the register block gave 2 clocks for
      // each Wishbone access and no err.
      final keys = {'STATUS', 'HOLD_TIME', 'DOMAIN_RST', 'WDOG_RST_EN', 'hole'};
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
    for (final (kind, domains, hold, cross) in [
      (HarborFabricKind.wishbone, 32, 256, false),
      (HarborFabricKind.wishbone, 1, 1, false),
      (HarborFabricKind.axi4, 32, 256, true),
      (HarborFabricKind.tilelink, 8, 16, false),
    ]) {
      final rc = _rc(domains, hold, kind: kind, cross: cross);
      await rc.build();
      expect(rc.hasBuilt, isTrue);
      await Simulator.reset();
    }
  });

  group('reset controller side effects', () {
    test('HOLD_TIME clamps to the minimum and keeps 16 bits', () async {
      final d = await _start();
      await d.bus.write(_hold, 1);
      expect(await d.bus.read(_hold), 16);
      await d.bus.write(_hold, 0x12345678);
      expect(await d.bus.read(_hold), 0x5678);
      await d.bus.write(_hold, 0x900, sel: 0x2);
      expect(await d.bus.read(_hold), 0x0978);
      await d.bus.write(_hold, 0, sel: 0x0);
      expect(await d.bus.read(_hold), 0x0978);
      await Simulator.endSimulation();
    });

    test('the key starts a software reset and CAUSE_CLR clears the '
        'cause', () async {
      final d = await _start();
      await d.bus.write(_key, 0xdeae);
      await d.bus.write(_key, 0xdead, sel: 0x4);
      for (final sel in [0x1, 0x2]) {
        await d.bus.write(_key, 0xdead, sel: sel);
        await d.idle(5);
        expect(d.rc.systemReset.value.toInt(), 0, reason: 'sel $sel');
      }
      await d.bus.write(_key, 0xdead, sel: 0x0);
      await d.idle(5);
      expect(await d.bus.read(_status), 0, reason: 'no reset');
      await d.bus.write(_key, 0xdead);
      await d.idle(5);
      expect(d.rc.systemReset.value.toInt(), 1);
      await d.idle(300);
      expect(await d.bus.read(_status), HarborResetSource.software.index);
      await d.bus.write(_ctrl, 0x10, sel: 0x2);
      expect(await d.bus.read(_status), 4, reason: 'lane 1');
      await d.bus.write(_ctrl, 0x10);
      expect(await d.bus.read(_status), 0);
      await d.bus.write(_ctrl, 0x1);
      await d.idle(5);
      expect(d.rc.systemReset.value.toInt(), 1, reason: 'global reset');
      await Simulator.endSimulation();
    });

    test('WDOG_RST_EN takes the watchdog_wired input at power on', () async {
      var d = await _start(wired: 0);
      expect(await d.bus.read(_wdogEn), 0);
      await Simulator.endSimulation();
      await Simulator.reset();
      d = await _start(wired: 1);
      expect(await d.bus.read(_wdogEn), 1);
      await Simulator.endSimulation();
    });

    test('DOMAIN_RST holds a domain in reset', () async {
      final d = await _start();
      await d.bus.write(_domain, 0x5);
      expect(d.rc.domainResets.value.toInt(), 0x5);
      await d.bus.write(_wdogEn, 0);
      expect(await d.bus.read(_wdogEn), 0);
      await Simulator.endSimulation();
    });
  });

  // A watchdog reset sets the cause. A CAUSE_CLR write in the same clock
  // leaves the new cause. The first run finds the clocks from the wdog_reset
  // injection to the rise of reset_start and from the start of a write to its
  // ack. The second run aims the write at the clock of that rise, one clock
  // before or after it.
  for (final (source, late) in [
    for (final s in ['watchdog', 'external'])
      for (final l in [-1, 0, 1]) (s, l),
  ]) {
    test(
      'a $source cause set and a CAUSE_CLR write $late clocks apart',
      () async {
        final d = await _start();
        final start = d.rises(d.rc.output('reset_start'));
        final acks = d.rises(d.rc.output('bus_ACK'));
        final pin = source == 'watchdog' ? d.wdog : d.ext;
        final cause = source == 'watchdog'
            ? HarborResetSource.watchdog
            : HarborResetSource.external_;

        Future<void> pulse(int at) async {
          await d.until(at);
          pin.inject(1);
          await d.clk.nextPosedge;
          pin.inject(0);
        }

        await d.clk.nextPosedge;
        final w0 = d.cycles;
        unawaited(pulse(w0));
        await d.idle(400);
        final n = start.single - w0;
        await d.bus.write(_ctrl, 0x10);
        await d.idle(10);
        acks.clear();
        final s0 = d.cycles;
        await d.bus.write(_ctrl, 0x10);
        final k = acks.single - s0;
        expect(await d.bus.read(_status), 0, reason: 'cleared');

        start.clear();
        acks.clear();
        await d.clk.nextPosedge;
        final s1 = d.cycles + 10;
        unawaited(pulse(s1 + k - late - n));
        await d.until(s1);
        await d.bus.write(_ctrl, 0x10);
        await d.idle(400);
        expect(start, hasLength(1));
        expect(acks.first - start.single, late, reason: 'clock distance');
        expect(
          await d.bus.read(_status),
          late == 1 ? 0 : cause.index,
          reason: late == 0
              ? 'the set wins over the clear'
              : late == 1
              ? 'the clear lands after the set'
              : 'the clear lands before the set',
        );
        await Simulator.endSimulation();
      },
    );
  }
}
