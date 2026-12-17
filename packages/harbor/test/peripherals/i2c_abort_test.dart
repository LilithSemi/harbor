import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

const _ctrl = 0x00;
const _status = 0x08;
const _data = 0x10;
const _prescale = 0x20;
const _cmd = 0x28;

const _cmdStart = 0x01;
const _cmdStop = 0x02;
const _cmdWrite = 0x04;
const _cmdRead = 0x08;
const _cmdAbort = 0x20;

const _stBusy = 0x01;
const _stAck = 0x02;
const _stCmdDone = 0x20;
const _stCmdRejected = 0x40;
const _stAbortDone = 0x80;
const _stBusStuck = 0x100;

const _slaveAddr = 0x50;

/// Bit-level I2C slave that answers reads at [_slaveAddr].
///
/// It looks at the lines on each falling edge of clk. It changes SDA only
/// after an SCL fall, [tvd] clk cycles later (tVD;DAT). It counts SCL
/// rises, START and STOP conditions.
class _Slave {
  final Logic scl;
  final Logic sda;
  final Logic drive;
  final List<int> bytes;
  final int tvd;

  var state = 'idle';
  var starts = 0;
  var stops = 0;
  var rises = 0;

  var _prevScl = 1;
  var _prevSda = 1;
  var _shift = 0;
  var _bit = 0;
  var _byte = 0;
  var _read = false;
  var _ack = false;
  var _wait = 0;
  var _next = 0;
  late final StreamSubscription<void> _sub;

  _Slave({
    required Logic clk,
    required this.scl,
    required this.sda,
    required this.drive,
    required this.bytes,
    this.tvd = 0,
  }) {
    _sub = clk.negedge.listen((_) => _step());
  }

  void cancel() => _sub.cancel();

  void _set(bool low, {bool now = false}) {
    if (now || tvd == 0) {
      _wait = 0;
      drive.inject(low ? 1 : 0);
    } else {
      _wait = tvd;
      _next = low ? 1 : 0;
    }
  }

  void _sendBit() => _set((bytes[_byte % bytes.length] >> (7 - _bit)) & 1 == 0);

  void _step() {
    if (_wait > 0 && --_wait == 0) drive.inject(_next);
    final s = scl.value.toInt();
    final d = sda.value.toInt();
    if (s == 1 && _prevScl == 1 && d != _prevSda) {
      if (d == 0) {
        starts++;
        state = 'addr';
        _bit = 0;
        _shift = 0;
      } else {
        stops++;
        state = 'idle';
      }
      _set(false, now: true);
    } else if (s == 1 && _prevScl == 0) {
      rises++;
      if (state == 'addr') {
        _shift = _shift << 1 | d;
        _bit++;
      } else if (state == 'txAck') {
        _ack = d == 0;
      }
    } else if (s == 0 && _prevScl == 1) {
      switch (state) {
        case 'addr' when _bit == 8:
          if (_shift >> 1 == _slaveAddr) {
            _read = _shift & 1 == 1;
            state = 'addrAck';
            _set(true);
          } else {
            state = 'idle';
          }
        case 'addrAck':
          if (_read) {
            state = 'tx';
            _bit = 0;
            _byte = 0;
            _sendBit();
          } else {
            state = 'idle';
            _set(false);
          }
        case 'tx':
          if (_bit < 7) {
            _bit++;
            _sendBit();
          } else {
            state = 'txAck';
            _set(false);
          }
        case 'txAck':
          if (_ack) {
            state = 'tx';
            _bit = 0;
            _byte++;
            _sendBit();
          } else {
            state = 'idle';
          }
      }
    }
    _prevScl = s;
    _prevSda = d;
  }
}

void main() {
  for (final kind in HarborFabricKind.values) {
    _abortTests(kind);
  }
}

void _abortTests(HarborFabricKind kind) {
  group('HarborI2cController abort and disable (${kind.name})', () {
    late HarborI2cController i2c;
    late Logic clk, reset, sclHold, sdaHold, slaveDrive, sclLine, sdaLine;
    late RegBus bus;

    // Open-drain bus: a line reads low when the controller, the slave
    // model or a test hold pulls it low.
    Future<void> setUpDut({int prescale = 2, int dataWidth = 32}) async {
      i2c = HarborI2cController(
        baseAddress: 0x10003000,
        fabricKind: kind,
        busDataWidth: dataWidth,
      );
      clk = SimpleClockGenerator(10).clk;
      reset = Logic(name: 'reset');
      sclHold = Logic(name: 'scl_hold');
      sdaHold = Logic(name: 'sda_hold');
      slaveDrive = Logic(name: 'slave_drive');
      sclLine = ~i2c.output('scl_oe') & ~sclHold;
      sdaLine = ~i2c.output('sda_oe') & ~sdaHold & ~slaveDrive;
      i2c.input('clk').srcConnection! <= clk;
      i2c.input('reset').srcConnection! <= reset;
      i2c.input('scl_in').srcConnection! <= sclLine;
      i2c.input('sda_in').srcConnection! <= sdaLine;
      bus = RegBus.attach(i2c, clk);
      await i2c.build();

      reset.inject(1);
      sclHold.inject(0);
      sdaHold.inject(0);
      slaveDrive.inject(0);
      bus.idle();
      Simulator.setMaxSimTime(4000000);
      unawaited(Simulator.run());
      await clk.nextPosedge;
      await clk.nextPosedge;
      reset.inject(0);
      await clk.nextPosedge;
      await bus.write(_ctrl, 0x3); // enable, irq enable
      await bus.write(_prescale, prescale);
    }

    tearDown(() async => Simulator.reset());

    Future<int> waitIdle({int reads = 3000}) async {
      var st = await bus.read(_status);
      for (var i = 0; i < reads && st & _stBusy != 0; i++) {
        st = await bus.read(_status);
      }
      return st;
    }

    Future<void> cycles(int n) async {
      for (var i = 0; i < n; i++) {
        await clk.nextPosedge;
      }
    }

    // Both lines must read high and stay high: a free bus.
    Future<void> expectBusFree() async {
      for (var i = 0; i < 50; i++) {
        await clk.nextPosedge;
        expect(sclLine.value.toInt(), equals(1), reason: 'SCL low at $i');
        expect(sdaLine.value.toInt(), equals(1), reason: 'SDA low at $i');
      }
    }

    void expectReleased() {
      expect(i2c.output('scl_oe').value.toInt(), equals(0));
      expect(i2c.output('sda_oe').value.toInt(), equals(0));
    }

    // Counts SCL rises and STOP conditions. [onFall] gets the rise count
    // each time SCL falls.
    ({int Function() rises, int Function() stops, void Function() cancel})
    watchLines({void Function(int rises)? onFall}) {
      var prevScl = sclLine.value.toInt();
      var prevSda = sdaLine.value.toInt();
      var rises = 0;
      var stops = 0;
      final sub = clk.negedge.listen((_) {
        final scl = sclLine.value.toInt();
        final sda = sdaLine.value.toInt();
        if (scl == 0 && prevScl == 1) onFall?.call(rises);
        if (scl == 1 && prevScl == 0) rises++;
        if (scl == 1 && prevScl == 1 && sda == 1 && prevSda == 0) stops++;
        prevScl = scl;
        prevSda = sda;
      });
      return (rises: () => rises, stops: () => stops, cancel: sub.cancel);
    }

    _Slave slave(List<int> bytes, {int tvd = 0}) => _Slave(
      clk: clk,
      scl: sclLine,
      sda: sdaLine,
      drive: slaveDrive,
      bytes: bytes,
      tvd: tvd,
    );

    test('abort stops a write in flight and ends with a STOP', () async {
      await setUpDut();
      final s = slave(const [0]);
      await bus.write(_data, _slaveAddr << 1);
      await bus.write(_cmd, _cmdStart | _cmdStop | _cmdWrite);

      // Let a few address bits go out.
      await cycles(60);
      expect(await bus.read(_status) & _stBusy, equals(_stBusy));

      final starts = s.starts;
      final lines = watchLines();
      await bus.write(_cmd, _cmdAbort);
      final st = await waitIdle();
      lines.cancel();

      expect(st & _stBusy, equals(0));
      expect(st & _stAbortDone, equals(_stAbortDone));
      expect(st & _stBusStuck, equals(0));
      expect(st & _stCmdDone, equals(0), reason: 'the write did not finish');
      expect(lines.stops(), equals(1), reason: 'abort ends with a STOP');
      expect(s.starts, equals(starts), reason: 'abort makes no START');
      expect(s.state, equals('idle'));
      expect(i2c.interrupt.value.toInt(), equals(1));
      expectReleased();
      await expectBusFree();

      // Bit 7 is write-1-to-clear. A write of 0 keeps it.
      await bus.write(_status, 0);
      expect(await bus.read(_status) & _stAbortDone, equals(_stAbortDone));
      await bus.write(_status, _stAbortDone);
      expect(await bus.read(_status) & _stAbortDone, equals(0));

      // A new transaction runs and the slave ACKs its address.
      await bus.write(_data, _slaveAddr << 1 | 1);
      await bus.write(_cmd, _cmdStart | _cmdWrite);
      final done = await waitIdle();
      expect(done & (_stCmdDone | _stAck), equals(_stCmdDone | _stAck));
      s.cancel();
      await Simulator.endSimulation();
    });

    for (final prescale in [0, 8]) {
      test('abort clocks SCL until a slave lets SDA go '
          '(PRESCALE $prescale)', () async {
        await setUpDut(prescale: prescale);
        sdaHold.inject(1);
        final lines = watchLines(
          onFall: (r) {
            if (r == 3) sdaHold.inject(0);
          },
        );
        await bus.write(_cmd, _cmdAbort);
        final st = await waitIdle();
        lines.cancel();

        expect(st & _stAbortDone, equals(_stAbortDone));
        expect(st & _stBusStuck, equals(0));
        // SDA is low at the first 3 rises and high at the 4th. The STOP
        // gives the 5th. The count is the same at every PRESCALE.
        expect(lines.rises(), equals(5));
        expect(lines.stops(), equals(1));
        expectReleased();
        await expectBusFree();
        await Simulator.endSimulation();
      });
    }

    test('abort gives up after 9 pulses when SDA stays low', () async {
      await setUpDut();
      sdaHold.inject(1);
      final lines = watchLines();
      await bus.write(_cmd, _cmdAbort);
      final st = await waitIdle();
      lines.cancel();

      expect(st & _stAbortDone, equals(_stAbortDone));
      expect(st & _stBusStuck, equals(_stBusStuck));
      // SDA reads low in the high half of 9 pulses. SCL stays released.
      expect(lines.rises(), equals(9));
      expectReleased();

      // Bit 8 is write-1-to-clear, in byte 1 of STATUS.
      await bus.write(_status, _stAbortDone);
      expect(await bus.read(_status) & 0x180, equals(_stBusStuck));
      await bus.write(_status, _stBusStuck);
      expect(await bus.read(_status) & 0x180, equals(0));
      await Simulator.endSimulation();
    });

    test('abort ends with bus_stuck when a slave holds SCL low', () async {
      await setUpDut();
      await bus.write(_data, 0xaa);
      await bus.write(_cmd, _cmdStart | _cmdWrite);
      await cycles(40);
      sclHold.inject(1);
      await bus.write(_cmd, _cmdAbort);
      final st = await waitIdle(reads: 20000);

      expect(st & _stBusy, equals(0), reason: 'abort must end');
      expect(st & _stAbortDone, equals(_stAbortDone));
      expect(st & _stBusStuck, equals(_stBusStuck));
      expectReleased();
      await Simulator.endSimulation();
    });

    test('abort reports bus_stuck when the STOP does not free SDA', () async {
      await setUpDut();
      // A device holds SDA low from the moment the STOP pulls it low, so
      // the STOP cannot free the bus.
      final sdaOe = i2c.output('sda_oe');
      final grab = clk.negedge.listen((_) {
        if (sdaOe.value.toInt() == 1 && sclLine.value.toInt() == 0) {
          sdaHold.inject(1);
        }
      });
      await bus.write(_cmd, _cmdAbort);
      final st = await waitIdle();
      await grab.cancel();

      expect(st & _stAbortDone, equals(_stAbortDone));
      expect(st & _stBusStuck, equals(_stBusStuck));
      expectReleased();
      await Simulator.endSimulation();
    });

    for (final (prescale, tvd) in [(1, 2), (4, 7)]) {
      for (final byte in [0x00, 0x40, 0xb5]) {
        test('abort frees a slave in the middle of a read of '
            '0x${byte.toRadixString(16)} (PRESCALE $prescale, '
            'tVD $tvd)', () async {
          await setUpDut(prescale: prescale);
          final s = slave([byte], tvd: tvd);
          await bus.write(_data, _slaveAddr << 1 | 1);
          await bus.write(_cmd, _cmdStart | _cmdWrite);
          var st = await waitIdle();
          expect(st & _stAck, equals(_stAck), reason: 'address ACK');
          await bus.write(_cmd, _cmdRead);
          await cycles(12 * (prescale + 1));
          expect(s.state, equals('tx'));

          final starts = s.starts;
          await bus.write(_cmd, _cmdAbort);
          st = await waitIdle();

          expect(st & _stAbortDone, equals(_stAbortDone));
          expect(st & _stBusStuck, equals(0));
          expect(s.starts, equals(starts), reason: 'abort makes no START');
          expect(s.state, equals('idle'));
          expectReleased();
          await expectBusFree();
          s.cancel();
          await Simulator.endSimulation();
        });
      }
    }

    test('abort while idle with SCL parked low', () async {
      await setUpDut();
      final s = slave(const [0x00]);
      await bus.write(_data, _slaveAddr << 1 | 1);
      await bus.write(_cmd, _cmdStart | _cmdWrite);
      var st = await waitIdle();
      expect(st & (_stBusy | _stAck), equals(_stAck));
      // SCL is parked low and the slave drives bit 7 of its byte.
      expect(i2c.output('scl_oe').value.toInt(), equals(1));
      expect(s.state, equals('tx'));

      final starts = s.starts;
      final stops = s.stops;
      await bus.write(_cmd, _cmdAbort);
      st = await waitIdle();

      expect(st & _stAbortDone, equals(_stAbortDone));
      expect(st & _stBusStuck, equals(0));
      expect(s.starts, equals(starts));
      expect(s.stops, greaterThan(stops));
      expect(s.state, equals('idle'));
      expectReleased();
      await expectBusFree();
      s.cancel();
      await Simulator.endSimulation();
    });

    test('bus_stuck reads and clears in byte 1 on a 64-bit fabric', () async {
      await setUpDut(dataWidth: 64);
      sdaHold.inject(1);
      await bus.write(_cmd, _cmdAbort);
      final st = await waitIdle();
      expect(st & 0x180, equals(_stAbortDone | _stBusStuck));
      // A store to byte 0 only does not touch bit 8.
      await bus.write(_status, _stBusStuck | _stAbortDone, sel: 0x01);
      expect(await bus.read(_status) & 0x180, equals(_stBusStuck));
      await bus.write(_status, _stBusStuck, sel: 0x02);
      expect(await bus.read(_status) & 0x180, equals(0));
      await Simulator.endSimulation();
    });

    test('ABORT is rejected while enable is 0', () async {
      await setUpDut();
      await bus.write(_ctrl, 0x0);
      await bus.write(_cmd, _cmdAbort);
      final st = await bus.read(_status);
      expect(st & _stCmdRejected, equals(_stCmdRejected));
      expect(st & (_stBusy | _stAbortDone), equals(0));
      await cycles(50);
      expect(await bus.read(_status) & _stAbortDone, equals(0));
      expectReleased();
      await Simulator.endSimulation();
    });

    test('enable 0 during an abort ends it without abort_done', () async {
      await setUpDut(prescale: 8);
      sdaHold.inject(1);
      await bus.write(_cmd, _cmdAbort);
      await cycles(60);
      expect(await bus.read(_status) & _stBusy, equals(_stBusy));
      await bus.write(_ctrl, 0x0);
      await cycles(2);
      for (var i = 0; i < 400; i++) {
        await clk.nextPosedge;
        expect(i2c.output('scl_oe').value.toInt(), equals(0));
        expect(i2c.output('sda_oe').value.toInt(), equals(0));
      }
      final st = await bus.read(_status);
      expect(st & (_stBusy | _stAbortDone | _stBusStuck), equals(0));
      await Simulator.endSimulation();
    });

    test('enable 0 in the middle of a byte releases both lines', () async {
      await setUpDut();
      await bus.write(_data, 0x00); // every data bit pulls SDA low
      await bus.write(_cmd, _cmdStart | _cmdWrite);
      final sclOe = i2c.output('scl_oe');
      final sdaOe = i2c.output('sda_oe');
      for (var i = 0; i < 200; i++) {
        await clk.nextPosedge;
        if (sclOe.value.toInt() == 1 && sdaOe.value.toInt() == 1) break;
      }
      expect(sclOe.value.toInt() & sdaOe.value.toInt(), equals(1));

      await bus.write(_ctrl, 0x0);
      for (var i = 0; i < 200; i++) {
        await clk.nextPosedge;
        expect(sclOe.value.toInt(), equals(0), reason: 'SCL held at $i');
        expect(sdaOe.value.toInt(), equals(0), reason: 'SDA held at $i');
      }
      expect(await bus.read(_status) & _stBusy, equals(0));
      await Simulator.endSimulation();
    });
  });
}
