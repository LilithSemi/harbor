import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import 'i2c_eeprom_test.dart' show I2cEepromModel;

const _ctrl = 0x00;
const _status = 0x08;
const _data = 0x10;
const _prescale = 0x20;
const _cmd = 0x28;
const _arb = HarborI2cController.arbStatusOffset;

const _cmdStart = 0x01;
const _cmdStop = 0x02;
const _cmdWrite = 0x04;
const _cmdRead = 0x08;
const _cmdNack = 0x10;

const _stBusy = 0x001;
const _stAck = 0x002;
const _stDone = 0x020;
const _stWait = 0x200;
const _stGranted = 0x400;

int _v(Logic l) => l.value.isValid ? l.value.toInt() : -1;

/// One START to STOP segment seen on the lines, with the arbiter owner at
/// its START and at its STOP.
class _Txn {
  final int owner;
  int stopOwner = -1;
  final bytes = <int>[];
  _Txn(this.owner);
}

/// Decodes the bus lines at each falling clock edge. The pad lags the
/// master by the drive flop of the arbiter, so an edge belongs to the owner
/// of one clock before.
class _Monitor {
  final txns = <_Txn>[];
  bool _scl = true, _sda = true;
  int _owner = -1;
  _Txn? _open;
  int _bits = 0, _shift = 0;

  void step(bool scl, bool sda, int ownerNow) {
    final owner = _owner;
    _owner = ownerNow;
    if (scl && _scl && _sda && !sda) {
      if (_open != null) _open!.stopOwner = owner;
      _open = _Txn(owner);
      txns.add(_open!);
      _bits = 0;
      _shift = 0;
    } else if (scl && _scl && !_sda && sda) {
      _open?.stopOwner = owner;
      _open = null;
    } else if (_open != null && scl && !_scl) {
      if (_bits < 8) _shift = (_shift << 1) | (sda ? 1 : 0);
      _bits++;
      if (_bits == 9) {
        _open!.bytes.add(_shift);
        _bits = 0;
        _shift = 0;
      }
    }
    _scl = scl;
    _sda = sda;
  }
}

class _Bench {
  late Logic clk, reset;
  late HarborI2cArbiter arb;
  late HarborI2cController i2c;
  late RegBus bus;
  late I2cEepromModel slave;
  HarborAdv7511Initializer? init;
  final monitor = _Monitor();

  /// Dart driven master 0, used when there is no initializer.
  final req0 = Logic(name: 'req0');
  final scl0 = Logic(name: 'scl0');
  final sda0 = Logic(name: 'sda0');

  Future<void> start({
    bool withInitializer = false,
    List<int> pattern = const [0x11, 0x22, 0x33, 0x44],
    int maxTime = 4000000,
  }) async {
    clk = SimpleClockGenerator(10).clk;
    reset = Logic(name: 'reset');
    final sclLine = Logic(name: 'scl_line');
    final sdaLine = Logic(name: 'sda_line');

    arb = HarborI2cArbiter(
      masterCount: 2,
      clockFrequency: 1600000,
      busFreeCycles: 8,
      pads: false,
    );
    arb.input('clk').srcConnection! <= clk;
    arb.input('reset').srcConnection! <= reset;
    arb.input('bus_scl_in').srcConnection! <= sclLine;
    arb.input('bus_sda_in').srcConnection! <= sdaLine;

    i2c = HarborI2cController(baseAddress: 0x6000, arbitrated: true);
    i2c.input('clk').srcConnection! <= clk;
    i2c.input('reset').srcConnection! <= reset;
    i2c.input('scl_in').srcConnection! <= arb.sclIn;
    i2c.input('sda_in').srcConnection! <= arb.sdaIn;
    i2c.input('i2c_grant').srcConnection! <= arb.grantOf(1);
    i2c.input('arb_status').srcConnection! <= arb.status;
    arb.input('m1_request').srcConnection! <= i2c.output('i2c_request');
    arb.input('m1_scl_oe').srcConnection! <= i2c.output('scl_oe');
    arb.input('m1_sda_oe').srcConnection! <= i2c.output('sda_oe');
    bus = RegBus.attach(i2c, clk);

    if (withInitializer) {
      final adv = HarborAdv7511Initializer(
        clk: clk,
        reset: reset,
        sclIn: arb.sclIn,
        sdaIn: arb.sdaIn,
        grant: arb.grantOf(0),
        clockFrequency: 1600000,
        i2cFrequency: 400000,
        repeatCycles: 3000,
      );
      init = adv;
      arb.input('m0_request').srcConnection! <= adv.output('request');
      arb.input('m0_scl_oe').srcConnection! <= adv.sclOe;
      arb.input('m0_sda_oe').srcConnection! <= adv.sdaOe;
    } else {
      arb.input('m0_request').srcConnection! <= req0;
      arb.input('m0_scl_oe').srcConnection! <= scl0;
      arb.input('m0_sda_oe').srcConnection! <= sda0;
    }

    await arb.build();
    await i2c.build();
    if (init != null) await init!.build();
    slave = I2cEepromModel(
      clk: clk,
      reset: reset,
      sclLine: sclLine,
      sdaLine: sdaLine,
      pattern: pattern,
    );
    await slave.build();
    sclLine <= ~(arb.output('bus_scl_oe') | slave.sclOe);
    sdaLine <= ~(arb.output('bus_sda_oe') | slave.sdaOe);

    clk.negedge.listen((_) {
      final s = _v(arb.status);
      monitor.step(
        _v(sclLine) == 1,
        _v(sdaLine) == 1,
        s >= 0 && s & 0x80 != 0 ? s & 0xf : -1,
      );
    });

    req0.inject(0);
    scl0.inject(0);
    sda0.inject(0);
    reset.inject(1);
    bus.idle();
    Simulator.setMaxSimTime(maxTime);
    unawaited(Simulator.run());
    addTearDown(_endIfRunning);
    await cycles(2);
    reset.inject(0);
    await cycles(1);
    await bus.write(_prescale, 4);
    await bus.write(_ctrl, 1);
  }

  Future<void> cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  /// Writes CMD and polls STATUS until cmd_done, then clears it. Returns
  /// the STATUS with cmd_done and the STATUS values seen while busy.
  Future<({int status, List<int> seen})> cmd(int c) async {
    await bus.write(_cmd, c);
    final seen = <int>[];
    for (var polls = 0; polls < 200000; polls++) {
      final s = await bus.read(_status);
      if (s & _stDone != 0) {
        await bus.write(_status, _stDone);
        return (status: s, seen: seen);
      }
      seen.add(s);
    }
    fail('CMD 0x${c.toRadixString(16)} did not end');
  }

  /// Reads [n] bytes from the EEPROM model at 0x50.
  Future<List<int>> readEeprom(int n) async {
    await bus.write(_data, 0xA1);
    final a = await cmd(_cmdStart | _cmdWrite);
    expect(a.status & _stAck, _stAck, reason: 'the EEPROM ACKs its address');
    final out = <int>[];
    for (var i = 0; i < n; i++) {
      final last = i == n - 1;
      await cmd(_cmdRead | (last ? _cmdNack | _cmdStop : 0));
      out.add(await bus.read(_data));
    }
    return out;
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  group('HarborI2cArbiter', () {
    test('grants by priority, holds a grant, and waits for the bus free '
        'time', () async {
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset');
      final arb = HarborI2cArbiter(
        masterCount: 3,
        clockFrequency: 1000000,
        busFreeCycles: 5,
        pads: false,
      );
      final req = [for (var i = 0; i < 3; i++) Logic(name: 'r$i')];
      final scl = [for (var i = 0; i < 3; i++) Logic(name: 's$i')];
      arb.input('clk').srcConnection! <= clk;
      arb.input('reset').srcConnection! <= reset;
      arb.input('bus_scl_in').srcConnection! <= Const(1);
      arb.input('bus_sda_in').srcConnection! <= Const(1);
      for (var i = 0; i < 3; i++) {
        arb.input('m${i}_request').srcConnection! <= req[i];
        arb.input('m${i}_scl_oe').srcConnection! <= scl[i];
        arb.input('m${i}_sda_oe').srcConnection! <= Const(0);
      }
      await arb.build();
      for (final l in [...req, ...scl]) {
        l.inject(0);
      }
      reset.inject(1);
      Simulator.setMaxSimTime(100000);
      unawaited(Simulator.run());
      addTearDown(_endIfRunning);
      Future<void> step([int n = 1]) async {
        for (var i = 0; i < n; i++) {
          await clk.nextPosedge;
        }
        await clk.nextNegedge;
      }

      int grants() => [
        for (var i = 0; i < 3; i++) _v(arb.grantOf(i)) << i,
      ].reduce((a, b) => a | b);

      await step(2);
      reset.inject(0);
      expect(_v(arb.output('m0_grant')), 0);

      req[1].inject(1);
      req[2].inject(1);
      await step();
      expect(grants(), 0x2, reason: 'master 1 wins over master 2');
      expect(_v(arb.status), 0x0400 | 0x80 | 1);

      // A higher priority request does not take the bus away.
      req[0].inject(1);
      await step(3);
      expect(grants(), 0x2);
      expect(_v(arb.status), 0x0500 | 0x80 | 1);

      // Only the master with the grant reaches the line, one clock late.
      scl[2].inject(1);
      await step(2);
      expect(_v(arb.output('bus_scl_oe')), 0);
      scl[2].inject(0);
      scl[1].inject(1);
      await step();
      expect(_v(arb.output('bus_scl_oe')), 1);
      scl[1].inject(0);

      req[1].inject(0);
      await step();
      expect(grants(), 0);
      await step(4);
      expect(grants(), 0, reason: 'the bus free time is 5 clocks');
      await step(2);
      expect(grants(), 0x1, reason: 'master 0 is first after the release');
      expect(_v(arb.status), 0x0400 | 0x80 | 0);
      await Simulator.endSimulation();
    });

    test('rejects a bad master count', () {
      expect(
        () => HarborI2cArbiter(masterCount: 9, clockFrequency: 1000000),
        throwsArgumentError,
      );
    });
  });

  group('HarborI2cController with an arbiter', () {
    test('holds before START until the grant and shows the wait', () async {
      final b = _Bench();
      await b.start();

      b.req0.inject(1);
      await b.cycles(2);
      await b.bus.write(_data, 0xA0);
      await b.bus.write(_cmd, _cmdStart | _cmdWrite);
      await b.cycles(200);
      final s = await b.bus.read(_status);
      expect(s & (_stBusy | _stWait | _stGranted), _stBusy | _stWait);
      // Owner 0 has the grant and master 1 waits.
      expect(await b.bus.read(_arb), 0x0200 | 0x80 | 0);
      expect(b.monitor.txns, isEmpty, reason: 'no START without the grant');

      b.req0.inject(0);
      var polls = 0;
      while ((await b.bus.read(_status)) & _stDone == 0) {
        expect(polls++, lessThan(100000));
      }
      final done = await b.bus.read(_status);
      expect(done & _stAck, _stAck);
      expect(done & _stGranted, _stGranted, reason: 'the transaction is open');
      await b.bus.write(_status, _stDone);
      await b.cmd(_cmdStop);
      expect((await b.bus.read(_status)) & (_stWait | _stGranted), 0);
      await b.cycles(4);
      expect(await b.bus.read(_arb), 0);
      expect(b.monitor.txns.single.owner, 1);
      expect(b.monitor.txns.single.stopOwner, 1);
      expect(b.monitor.txns.single.bytes, [0xA0]);
      await Simulator.endSimulation();
    });

    test('hold keeps the grant between two transactions', () async {
      final b = _Bench();
      await b.start();
      await b.bus.write(_ctrl, 0x5);
      expect(await b.bus.read(_ctrl), 0x5);
      await b.cycles(4);
      expect(await b.bus.read(_arb), 0x80 | 1);
      expect(await b.readEeprom(2), [0x11, 0x22]);
      b.req0.inject(1);
      await b.cycles(40);
      expect(await b.bus.read(_arb), 0x0100 | 0x80 | 1);
      expect(_v(b.arb.grantOf(0)), 0);
      await b.bus.write(_ctrl, 0x1);
      await b.cycles(20);
      expect(_v(b.arb.grantOf(0)), 1);
      await Simulator.endSimulation();
    });

    test('races the ADV7511 initializer and both stay whole, and each pass '
        'leaves the mux at 0', () async {
      final b = _Bench();
      await b.start(withInitializer: true, maxTime: 8000000);
      final init = b.init!;
      // The first pass starts 3000 clocks after the reset.
      while (_v(init.output('request')) != 1) {
        await b.cycles(10);
      }
      await b.cycles(500);
      expect(_v(b.arb.grantOf(0)), 1);

      await b.bus.write(_data, 0xA1);
      final a = await b.cmd(_cmdStart | _cmdWrite);
      expect(
        a.seen.where((s) => s & _stWait != 0),
        isNotEmpty,
        reason: 'the controller waits for the pass',
      );
      expect(a.status & _stAck, _stAck);
      final got = <int>[];
      for (var i = 0; i < 4; i++) {
        await b.cmd(_cmdRead | (i == 3 ? _cmdNack | _cmdStop : 0));
        got.add(await b.bus.read(_data));
      }
      expect(got, [0x11, 0x22, 0x33, 0x44]);

      while (_v(init.passes) < 2) {
        await b.cycles(100);
      }
      await b.cycles(50);
      await Simulator.endSimulation();

      final txns = b.monitor.txns;
      for (final t in txns) {
        expect(t.owner, isNot(-1), reason: 'each START has an owner');
        expect(t.stopOwner, t.owner, reason: 'one owner for each segment');
      }
      // Group the segments of each grant.
      final groups = <List<_Txn>>[];
      for (final t in txns) {
        if (groups.isEmpty || groups.last.last.owner != t.owner) {
          groups.add([t]);
        } else {
          groups.last.add(t);
        }
      }
      final passes = groups.where((g) => g.first.owner == 0).toList();
      final reads = groups.where((g) => g.first.owner == 1).toList();
      expect(passes.length, 2);
      expect(reads.length, 1);
      expect(
        groups.indexOf(reads.single),
        1,
        reason: 'the controller gets the bus between the two passes',
      );
      final ops = HarborAdv7511Initializer.opList(releaseMux: true);
      final starts = ops
          .where((o) => o.$1 == HarborAdv7511Initializer.opStart)
          .length;
      for (final p in passes) {
        expect(p.length, starts);
        expect(p.first.bytes, [0xE8, 0x20]);
        expect(p.last.bytes, [0xE8, 0x00], reason: 'the mux is left at 0');
      }
      expect(reads.single.single.bytes, [0xA1, 0x11, 0x22, 0x33, 0x44]);
    });
  });

  test('the op list ends with the mux release only when shared', () {
    final plain = HarborAdv7511Initializer.ops;
    final shared = HarborAdv7511Initializer.opList(releaseMux: true);
    expect(shared.sublist(0, plain.length), plain);
    expect(shared.sublist(plain.length), [
      (HarborAdv7511Initializer.opStart, 0),
      (HarborAdv7511Initializer.opWrite, 0xE8),
      (HarborAdv7511Initializer.opWrite, 0x00),
      (HarborAdv7511Initializer.opStop, 0),
    ]);
  });
}

/// Ends a running simulation, so a failed test does not leave it going.
Future<void> _endIfRunning() async {
  if (!Simulator.simulationHasEnded) await Simulator.endSimulation();
}
