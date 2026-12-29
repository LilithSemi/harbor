import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';

const _ctrl = 0x00;
const _status = 0x08;
const _data = 0x10;
const _addr = 0x18;
const _prescale = 0x20;
const _cmd = 0x28;
const _arb = 0x30;

class _Dut {
  final HarborI2cController i2c;
  final Logic clk;
  final Logic reset;
  final RegBus bus;
  final Logic sda;
  int cycles = 0;

  _Dut(this.i2c, this.clk, this.reset, this.bus, this.sda);

  Logic sig(String name) => i2c.signals.firstWhere((s) => s.name == name);
}

HarborI2cController _i2c(
  HarborFabricKind kind,
  int width,
  bool arbitrated, {
  bool cross = false,
}) => HarborI2cController(
  baseAddress: 0x1000,
  busDataWidth: width,
  fabricKind: kind,
  arbitrated: arbitrated,
  crossFabricClock: cross,
);

void _tie(
  HarborI2cController i2c,
  Logic clk,
  Logic reset,
  Logic sda, {
  Logic? grant,
}) {
  i2c.input('clk').srcConnection! <= clk;
  i2c.input('reset').srcConnection! <= reset;
  i2c.input('scl_in').srcConnection! <= Const(1);
  i2c.input('sda_in').srcConnection! <= sda;
  if (i2c.arbitrated) {
    i2c.input('i2c_grant').srcConnection! <= (grant ?? Const(1));
    i2c.input('arb_status').srcConnection! <= Const(0x1234, width: 16);
  }
}

Future<_Dut> _start({
  HarborFabricKind kind = HarborFabricKind.wishbone,
  int width = 32,
  bool arbitrated = false,
  Logic? grant,
}) async {
  final i2c = _i2c(kind, width, arbitrated);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final sda = Logic(name: 'sda');
  _tie(i2c, clk, reset, sda, grant: grant);
  final bus = RegBus.attach(i2c, clk);
  await i2c.build();
  final d = _Dut(i2c, clk, reset, bus, sda);
  clk.posedge.listen((_) => d.cycles++);
  reset.inject(1);
  sda.inject(1);
  bus.idle();
  Simulator.setMaxSimTime(2000000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  await clk.nextPosedge;
  reset.inject(0);
  await clk.nextPosedge;
  return d;
}

Future<void> _idle(_Dut d, int n) async {
  for (var i = 0; i < n; i++) {
    await d.clk.nextPosedge;
  }
}

Future<void> _runIdle(_Dut d) async {
  var st = await d.bus.read(_status);
  for (var i = 0; i < 4000 && st & 1 != 0; i++) {
    st = await d.bus.read(_status);
  }
  expect(st & 1, 0, reason: 'the command ends');
}

// The clock count of each rise of [s].
List<int> _rises(_Dut d, Logic s) {
  final out = <int>[];
  s.glitch.listen((e) {
    if (e.newValue.isValid && e.newValue.toInt() == 1) out.add(d.cycles);
  });
  return out;
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final (kind, width, arbitrated) in [
    (HarborFabricKind.wishbone, 32, false),
    (HarborFabricKind.wishbone, 64, true),
  ]) {
    test('the i2c matches its map on ${kind.name} $width '
        'arbitrated $arbitrated', () async {
      final i2c = _i2c(kind, width, arbitrated);
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset');
      _tie(i2c, clk, reset, Const(1));
      final bus = RegBus.attach(i2c, clk);
      await i2c.build();
      final walk = RegisterWalk(
        harborI2cRegisters(arbitrated: arbitrated),
        bus,
        clk: clk,
        skip: {'CMD', 'TXDATA'},
        liveReset: {
          'STATUS.BUSY': 0,
          'STATUS.ACK': 0,
          'STATUS.ARB_LOST': 0,
          'STATUS.RX_READY': 0,
          'STATUS.CMD_DONE': 0,
          'STATUS.CMD_REJECTED': 0,
          'STATUS.ABORT_DONE': 0,
          'STATUS.BUS_STUCK': 0,
          if (arbitrated) ...{
            'STATUS.GRANT_WAIT': 0,
            'STATUS.GRANTED': 0,
            'ARB_STATUS.STATUS': 0x1234,
          },
          'RXDATA.DATA': 0,
        },
      );
      await walk.start(reset);
      await walk.run();
      // The walk on the decode before the register block gave 2 clocks for
      // each Wishbone access and no err.
      final keys = {
        'CTRL',
        'STATUS',
        'RXDATA',
        'ADDR',
        'PRESCALE',
        if (arbitrated) 'ARB_STATUS',
        'hole',
      };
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
    for (final (kind, width, arbitrated, cross) in [
      (HarborFabricKind.wishbone, 64, true, false),
      (HarborFabricKind.wishbone, 32, false, false),
      (HarborFabricKind.axi4, 64, true, true),
      (HarborFabricKind.tilelink, 64, true, false),
    ]) {
      final i2c = _i2c(kind, width, arbitrated, cross: cross);
      await i2c.build();
      expect(i2c.hasBuilt, isTrue);
      await Simulator.reset();
    }
  });

  group('i2c side effects', () {
    test('a CMD write runs a byte and sets CMD_DONE', () async {
      final d = await _start();
      await d.bus.write(_prescale, 1);
      await d.bus.write(_ctrl, 0x1);
      await d.bus.write(_data, 0x55);
      await d.bus.write(_cmd, 0x7);
      expect(await d.bus.read(_status) & 0x1, 1, reason: 'busy');
      await _runIdle(d);
      expect(await d.bus.read(_status) & 0x62, 0x20, reason: 'done, no ack');
      await Simulator.endSimulation();
    });

    test('a CMD write before enable or while busy is rejected', () async {
      final d = await _start();
      await d.bus.write(_cmd, 0x7);
      await d.bus.write(_status, 0);
      expect(await d.bus.read(_status), 0x0);
      await d.bus.write(_cmd, 0x7, sel: 0x2);
      expect(await d.bus.read(_status), 0x0, reason: 'no lane 0');
      expect(await d.bus.read(_status), 0x0);
      await d.bus.write(_ctrl, 0x1);
      await d.bus.write(_prescale, 1);
      await d.bus.write(_cmd, 0x7, sel: 0x2);
      expect(await d.bus.read(_status) & 0x1, 0, reason: 'no lane 0');
      await d.bus.write(_cmd, 0x7);
      await d.bus.write(_cmd, 0x7);
      expect(await d.bus.read(_status) & 0x41, 0x41);
      await _runIdle(d);
      await Simulator.endSimulation();
    });

    test('a STATUS write clears CMD_DONE on lane 0 only', () async {
      final d = await _start();
      await d.bus.write(_prescale, 1);
      await d.bus.write(_ctrl, 0x1);
      await d.bus.write(_cmd, 0x2);
      await _runIdle(d);
      expect(await d.bus.read(_status) & 0x20, 0x20);
      await d.bus.write(_status, 0x0, sel: 0x2);
      expect(await d.bus.read(_status) & 0x20, 0x20, reason: 'lane 1 only');
      await d.bus.write(_status, 0x0, sel: 0x0);
      expect(await d.bus.read(_status) & 0x20, 0x20, reason: 'no lane');
      await d.bus.write(_status, 0x0);
      expect(await d.bus.read(_status) & 0x20, 0x0, reason: 'any value');
      await Simulator.endSimulation();
    });

    test('RXDATA gives a received byte and a lane 0 read clears '
        'RX_READY', () async {
      final d = await _start();
      await d.bus.write(_prescale, 1);
      await d.bus.write(_ctrl, 0x1);
      await d.bus.write(_cmd, 0x1b);
      await _runIdle(d);
      expect(await d.bus.read(_status) & 0x10, 0x10);
      await d.bus.write(_data, 0x55);
      expect(await d.bus.read(_status) & 0x10, 0x10, reason: 'TXDATA write');
      await d.bus.read(_data, sel: 0x2);
      expect(await d.bus.read(_status) & 0x10, 0x10, reason: 'lane 1');
      await d.bus.read(_data, sel: 0x0);
      expect(await d.bus.read(_status) & 0x10, 0x10, reason: 'no lane');
      expect(await d.bus.read(_data), 0xff);
      expect(await d.bus.read(_status) & 0x10, 0x0);
      expect(await d.bus.read(_data), 0xff, reason: 'the byte stays');
      await Simulator.endSimulation();
    });

    test('ABORT sets ABORT_DONE and only a 1 clears it', () async {
      final d = await _start();
      await d.bus.write(_prescale, 1);
      await d.bus.write(_ctrl, 0x1);
      await d.bus.write(_cmd, 0x20);
      await _runIdle(d);
      expect(await d.bus.read(_status) & 0x180, 0x80);
      await d.bus.write(_status, 0x7f);
      expect(await d.bus.read(_status) & 0x80, 0x80, reason: 'bit 7 was 0');
      await d.bus.write(_status, 0x80, sel: 0x2);
      expect(await d.bus.read(_status) & 0x80, 0x80, reason: 'lane 1 only');
      await d.bus.write(_status, 0x80);
      expect(await d.bus.read(_status) & 0x80, 0x0);
      await Simulator.endSimulation();
    });

    test('BUS_STUCK sets when SDA stays low and clears from lane 1', () async {
      final d = await _start();
      d.sda.inject(0);
      await d.bus.write(_prescale, 1);
      await d.bus.write(_ctrl, 0x1);
      await d.bus.write(_cmd, 0x20);
      await _runIdle(d);
      expect(await d.bus.read(_status) & 0x180, 0x180);
      await d.bus.write(_status, 0x100, sel: 0x1);
      expect(await d.bus.read(_status) & 0x100, 0x100, reason: 'lane 0');
      await d.bus.write(_status, 0x100, sel: 0x2);
      expect(await d.bus.read(_status) & 0x100, 0x0);
      await Simulator.endSimulation();
    });

    test('CTRL clears BUSY and the interrupt follows IE', () async {
      final d = await _start();
      await d.bus.write(_prescale, 1);
      await d.bus.write(_ctrl, 0x3);
      await d.bus.write(_cmd, 0x2);
      await _runIdle(d);
      await _idle(d, 3);
      expect(d.i2c.interrupt.value.toInt(), 1);
      await d.bus.write(_status, 0);
      await _idle(d, 3);
      expect(d.i2c.interrupt.value.toInt(), 0);
      await d.bus.write(_cmd, 0x7);
      await d.bus.write(_ctrl, 0x2);
      expect(await d.bus.read(_status) & 0x1, 0);
      await Simulator.endSimulation();
    });

    test('the arbiter request waits for the grant', () async {
      final grant = Logic(name: 'grant');
      final d = await _start(arbitrated: true, grant: grant);
      grant.inject(0);
      await d.bus.write(_prescale, 1);
      await d.bus.write(_ctrl, 0x1);
      expect(await d.bus.read(_status) & 0x600, 0);
      expect(d.i2c.output('i2c_request').value.toInt(), 0);
      await d.bus.write(_cmd, 0x7);
      expect(await d.bus.read(_status) & 0x600, 0x200, reason: 'wait');
      expect(d.i2c.output('i2c_request').value.toInt(), 1);
      await _idle(d, 40);
      expect(await d.bus.read(_status) & 0x1, 1, reason: 'no grant, busy');
      grant.inject(1);
      expect(await d.bus.read(_status) & 0x600, 0x400, reason: 'granted');
      await _runIdle(d);
      expect(await d.bus.read(_status) & 0x600, 0, reason: 'STOP ends it');
      await d.bus.write(_ctrl, 0x5);
      expect(await d.bus.read(_ctrl), 0x5);
      expect(await d.bus.read(_status) & 0x600, 0x400, reason: 'hold');
      expect(await d.bus.read(_arb), 0x1234);
      await d.bus.write(_ctrl, 0x1);
      expect(await d.bus.read(_status) & 0x600, 0);
      await Simulator.endSimulation();
    });

    test('HOLD and ARB_STATUS are holes without arbitration', () async {
      final d = await _start();
      await d.bus.write(_ctrl, 0x7);
      expect(await d.bus.read(_ctrl), 0x3);
      expect(await d.bus.read(_arb), 0);
      await Simulator.endSimulation();
    });

    test('ADDR and PRESCALE keep their bits', () async {
      final d = await _start(width: 64);
      expect(await d.bus.read(_prescale), 24);
      await d.bus.write(_addr, 0xff);
      expect(await d.bus.read(_addr), 0x7f);
      await d.bus.write(_prescale, 0xabcd);
      await d.bus.write(_prescale, 0x1200, sel: 0x2);
      expect(await d.bus.read(_prescale), 0x12cd);
      await Simulator.endSimulation();
    });
  });

  // The first run finds the clocks from the CMD write to the rise of
  // [event]. The second run aims a write or a read at the clock of that
  // rise, one clock before or after it, and compares the clocks of the two
  // events.
  for (final late in [-1, 0, 1]) {
    test('a CMD_DONE set and a STATUS clear write $late clocks '
        'apart', () async {
      final d = await _start();
      final done = _rises(d, d.sig('cmd_done'));
      final acks = _rises(d, d.i2c.output('bus_ACK'));
      Future<void> until(int c) async {
        while (d.cycles < c) {
          await d.clk.nextPosedge;
        }
      }

      await d.bus.write(_prescale, 1);
      await d.bus.write(_ctrl, 0x1);
      await d.clk.nextPosedge;
      final i0 = d.cycles;
      await d.bus.write(_cmd, 0x2);
      await _idle(d, 400);
      final n = done.single - i0;
      await d.bus.write(_status, 0);
      await _idle(d, 10);
      acks.clear();
      final s0 = d.cycles;
      await d.bus.write(_status, 0);
      final k = acks.single - s0;
      await _idle(d, 10);

      done.clear();
      await d.clk.nextPosedge;
      final i1 = d.cycles;
      await d.bus.write(_cmd, 0x2);
      acks.clear();
      final t = i1 + n + late - k + 1;
      await until(t);
      await d.bus.write(_status, 0);
      await _idle(d, 400);
      expect(done, hasLength(1));
      expect(acks.first - done.single, late, reason: 'clock distance');
      expect(
        await d.bus.read(_status) & 0x20,
        late == 1 ? 0 : 0x20,
        reason: late == 0
            ? 'the set wins over the clear'
            : late == 1
            ? 'the clear lands after the set'
            : 'the clear lands before the set',
      );
      await Simulator.endSimulation();
    });
  }

  // The last bit of a READ sets RX_READY. A RXDATA read in the same clock
  // returns the old word and RX_READY stays set.
  for (final late in [-1, 0, 1]) {
    test('an RX_READY set and a RXDATA read $late clocks apart', () async {
      final d = await _start();
      final ready = _rises(d, d.sig('rx_ready'));
      final acks = _rises(d, d.i2c.output('bus_ACK'));
      Future<void> until(int c) async {
        while (d.cycles < c) {
          await d.clk.nextPosedge;
        }
      }

      await d.bus.write(_prescale, 1);
      await d.bus.write(_ctrl, 0x1);
      await d.clk.nextPosedge;
      final i0 = d.cycles;
      await d.bus.write(_cmd, 0x9);
      await _idle(d, 400);
      final n = ready.single - i0;
      acks.clear();
      final s0 = d.cycles;
      await d.bus.read(_data);
      final k = acks.single - s0;
      await _idle(d, 10);

      ready.clear();
      await d.clk.nextPosedge;
      final i1 = d.cycles;
      await d.bus.write(_cmd, 0x9);
      acks.clear();
      await until(i1 + n + late - k + 1);
      await d.bus.read(_data);
      await _idle(d, 400);
      expect(ready, hasLength(1));
      expect(acks.first - ready.single, late, reason: 'clock distance');
      expect(
        await d.bus.read(_status) & 0x10,
        late == 1 ? 0 : 0x10,
        reason: late == 0
            ? 'the set wins over the read'
            : late == 1
            ? 'the read lands after the set'
            : 'the read lands before the set',
      );
      if (late == 0) {
        await d.bus.read(_data);
        expect(await d.bus.read(_status) & 0x10, 0, reason: 'the next read');
      }
      await Simulator.endSimulation();
    });
  }
}
