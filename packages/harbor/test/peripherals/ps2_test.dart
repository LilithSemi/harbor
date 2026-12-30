import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import 'ps2_device_model.dart';

const _ctrl = 0x08;
const _status = 0x10;
const _rxdata = 0x18;
const _txdata = 0x20;
const _irq = 0x28;

const _en = 1 << 0;
const _rxie = 1 << 1;
const _txie = 1 << 2;
const _errie = 1 << 3;
const _inhibit = 1 << 4;

const _txBusy = 1 << 16;
const _rxOvf = 1 << 24;
const _parErr = 1 << 25;
const _frmErr = 1 << 26;
const _txNak = 1 << 27;
const _txTimeout = 1 << 28;
const _txReject = 1 << 29;
const _errors = 0x3f << 24;

const _valid = 0x80000000;
const _entryPar = 1 << 30;
const _entryFrm = 1 << 29;

// One clock is 1 us, so the timeouts are 100, 15000 and 2000 clocks.
const _hz = 1000000;

class _Dut {
  final HarborPs2 ps2;
  final Logic clk;
  final RegBus bus;
  final Ps2DeviceModel dev;

  _Dut(this.ps2, this.clk, this.bus, this.dev);

  int count(String port) => ps2.output(port).value.toInt();
  int get irq => ps2.interrupt.value.toInt();

  Future<int> status() => bus.read(_status);

  Future<void> waitIdle() async {
    for (var i = 0; i < 200; i++) {
      if (await status() & _txBusy == 0) return;
      await dev.wait(100);
    }
    fail('the send does not end');
  }
}

Future<_Dut> _start({int depth = 16, int filterNs = 1000}) async {
  final ps2 = HarborPs2(
    baseAddress: 0x1000,
    clockFrequency: _hz,
    fifoDepth: depth,
    filterNs: filterNs,
  );
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  ps2.input('clk').srcConnection! <= clk;
  ps2.input('reset').srcConnection! <= reset;
  final dev = Ps2DeviceModel.attach(ps2, clk);
  final bus = RegBus.attach(ps2, clk);
  await ps2.build();
  reset.inject(1);
  dev.idle();
  bus.idle();
  Simulator.setMaxSimTime(20000000);
  unawaited(Simulator.run());
  await dev.wait(3);
  reset.inject(0);
  await dev.wait(3);
  return _Dut(ps2, clk, bus, dev);
}

void main() {
  tearDown(() async => Simulator.reset());

  test('the host receives keyboard frames in order', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    for (final b in [0x1c, 0xf0, 0x1c]) {
      await d.dev.send(b);
    }
    final st = await d.status();
    expect(st & 0x1ff, 3);
    expect(st & _errors, 0);
    expect(await d.bus.read(_rxdata), 0x8000001c);
    expect(await d.bus.read(_rxdata), 0x800000f0);
    expect(
      await d.bus.read(_rxdata, sel: 0x8) & 0xff000000,
      0x80000000,
      reason: 'byte 3',
    );
    expect(await d.bus.read(_rxdata), 0, reason: 'byte 3 pops too');
    expect(await d.status() & 0x1ff, 0);
    await Simulator.endSimulation();
  });

  test('the receiver ignores frames while EN is 0', () async {
    final d = await _start();
    await d.dev.send(0x5a);
    expect(await d.status() & (0x1ff | _errors), 0);
    await Simulator.endSimulation();
  });

  test('a parity error flags the byte and a 1 clears PARERR', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    await d.dev.send(0x55, badParity: true);
    expect(await d.status() & (0x1ff | _errors), _parErr | 1);
    expect(d.count('rx_parity_errors'), 1);
    expect(await d.bus.read(_irq), 0x5, reason: 'IRQ.RX and IRQ.ERR');
    expect(await d.bus.read(_rxdata), _valid | _entryPar | 0x55);
    await d.bus.write(_status, 0);
    expect(await d.status() & _parErr, _parErr, reason: 'a 0 has no effect');
    await d.bus.write(_status, _parErr, sel: 0x7);
    expect(await d.status() & _parErr, _parErr, reason: 'no byte 3');
    await d.bus.write(_status, _parErr);
    expect(await d.status() & _errors, 0);
    expect(await d.bus.read(_irq), 0);
    await d.dev.send(0x55);
    expect(await d.bus.read(_rxdata), _valid | 0x55);
    expect(d.count('rx_parity_errors'), 1);
    await Simulator.endSimulation();
  });

  test('a bad stop bit, a bad start bit and a cut frame set FRMERR', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    await d.dev.send(0x12, badStop: true);
    expect(await d.status() & (0x1ff | _errors), _frmErr | 1);
    expect(await d.bus.read(_rxdata), _valid | _entryFrm | 0x12);
    await d.dev.send(0x12, badStart: true, badParity: true);
    expect(
      await d.status() & (0x1ff | _errors),
      _frmErr | 1,
      reason: 'no PARERR',
    );
    expect(await d.bus.read(_rxdata), _valid | _entryFrm | 0x12);
    expect(d.count('rx_frame_errors'), 2);
    expect(d.count('rx_parity_errors'), 0);
    await d.bus.write(_status, _frmErr);
    await d.dev.send(0x12, pulses: 5);
    await d.dev.wait(1500);
    expect(await d.status() & (0x1ff | _frmErr), 0, reason: 'before 2 ms');
    await d.dev.wait(600);
    expect(
      await d.status() & (0x1ff | _errors),
      _frmErr | 1,
      reason: 'after 2 ms',
    );
    expect(await d.bus.read(_rxdata), _valid | _entryFrm, reason: 'cut');
    expect(d.count('rx_frame_errors'), 3);
    await d.dev.send(0x34);
    expect(await d.bus.read(_rxdata), _valid | 0x34, reason: 'the next frame');
    await Simulator.endSimulation();
  });

  test(
    'a frame into a full FIFO is lost and the FIFO keeps the old bytes',
    () async {
      final d = await _start(depth: 2);
      await d.bus.write(_ctrl, _en);
      await d.dev.send(0x01);
      await d.dev.send(0x02, badParity: true);
      await d.dev.send(0x03);
      expect(await d.status() & (0x1ff | _errors), _rxOvf | _parErr | 2);
      expect(d.count('rx_overflows'), 1);
      expect(await d.bus.read(_rxdata), _valid | 0x01);
      expect(await d.bus.read(_rxdata), _valid | _entryPar | 0x02);
      expect(await d.bus.read(_rxdata), 0);
      await Simulator.endSimulation();
    },
  );

  test('a read of byte 0 or byte 3 pops, byte 1 or 2 does not', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    for (final b in [0x0a, 0x0b, 0x0c]) {
      await d.dev.send(b);
    }
    await d.bus.read(_rxdata, sel: 0x6);
    expect(await d.status() & 0x1ff, 3, reason: 'bytes 1 and 2');
    await d.bus.read(_rxdata, sel: 0x8);
    expect(await d.status() & 0x1ff, 2, reason: 'byte 3');
    expect(await d.bus.read(_rxdata, sel: 0x1) & 0xff, 0x0b, reason: 'byte 0');
    expect(await d.bus.read(_rxdata), _valid | 0x0c);
    await Simulator.endSimulation();
  });

  test('enabling in the middle of a frame waits for the next frame', () async {
    final d = await _start();
    final first = d.dev.send(0x11);
    await d.dev.wait(150 + 20 + 3 * 80);
    await d.bus.write(_ctrl, _en);
    expect(await first, isTrue);
    expect(await d.status() & (0x1ff | _errors), 0, reason: 'ignored');
    await d.dev.send(0x22);
    expect(await d.status() & (0x1ff | _errors), 1);
    expect(await d.bus.read(_rxdata), _valid | 0x22);
    await Simulator.endSimulation();
  });

  test('EN 0 in the middle of a frame drops it with no error', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    final first = d.dev.send(0x55);
    await d.dev.wait(150 + 20 + 2 * 80);
    await d.bus.write(_ctrl, 0);
    await d.dev.wait(160);
    await d.bus.write(_ctrl, _en);
    expect(await first, isTrue);
    expect(await d.status() & (0x1ff | _errors), 0);
    await d.dev.send(0x66);
    expect(await d.bus.read(_rxdata), _valid | 0x66);
    expect(await d.status() & (0x1ff | _errors), 0);
    await Simulator.endSimulation();
  });

  test('INHIBIT in the middle of a frame stops it with no error', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    final first = d.dev.send(0x44);
    await d.dev.wait(150 + 20 + 4 * 80);
    await d.bus.write(_ctrl, _en | _inhibit);
    expect(await first, isFalse, reason: 'the device stops');
    await d.bus.write(_ctrl, _en);
    await d.dev.send(0x44);
    expect(await d.status() & (0x1ff | _errors), 1);
    expect(await d.bus.read(_rxdata), _valid | 0x44);
    await Simulator.endSimulation();
  });

  test('a reply 60 us after a send is received', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    final got = d.dev.receive();
    await d.bus.write(_txdata, 0xff);
    expect(await got, 0xff);
    // The model released DATA 40 us ago. With no gap, the first falling
    // edge comes 20 us later.
    expect(await d.dev.send(0xfa, gap: 0), isTrue);
    expect(await d.status() & (0x1ff | _errors), 1);
    expect(await d.bus.read(_rxdata), _valid | 0xfa);
    await Simulator.endSimulation();
  });

  test('a frame 60 us after INHIBIT goes to 0 is received', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en | _inhibit);
    await d.dev.wait(200);
    await d.bus.write(_ctrl, _en);
    expect(await d.dev.send(0x44, gap: 40), isTrue);
    expect(await d.status() & (0x1ff | _errors), 1);
    expect(await d.bus.read(_rxdata), _valid | 0x44);
    await Simulator.endSimulation();
  });

  test('a send stops a frame in progress with no error', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    final first = d.dev.send(0x33);
    await d.dev.wait(150 + 20 + 3 * 80);
    await d.bus.write(_txdata, 0xed);
    expect(await first, isFalse, reason: 'the device stops');
    expect(await d.dev.receive(), 0xed);
    await d.waitIdle();
    expect(await d.status() & (0x1ff | _errors), 0);
    await d.dev.send(0x33);
    expect(await d.bus.read(_rxdata), _valid | 0x33, reason: 'sent again');
    expect(await d.status() & _errors, 0);
    await Simulator.endSimulation();
  });

  test('a send with an ACK', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    final got = d.dev.receive();
    await d.bus.write(_txdata, 0xed);
    expect(await d.status() & _txBusy, _txBusy);
    await d.bus.write(_txdata, 0x00);
    expect(await d.status() & _txReject, _txReject, reason: 'busy');
    expect(d.count('tx_rejects'), 1);
    expect(await got, 0xed);
    expect(d.dev.lastParity, Ps2DeviceModel.oddParity(0xed));
    expect(d.dev.lastStop, 1);
    expect(d.dev.lastHold, greaterThanOrEqualTo(105));
    expect(d.dev.lastHold, lessThan(110));
    expect(d.dev.lastDataLead, greaterThanOrEqualTo(5));
    await d.waitIdle();
    expect(await d.status() & (_errors & ~_txReject), 0);
    expect(await d.bus.read(_irq), 0x6, reason: 'TX and the reject in ERR');
    await d.bus.write(_irq, 0x5);
    expect(await d.bus.read(_irq), 0x6, reason: 'RX and ERR ignore writes');
    await d.bus.write(_irq, 0x2);
    expect(await d.bus.read(_irq), 0x4);
    expect(d.ps2.output('ps2_clk_oe').value.toInt(), 0);
    expect(d.ps2.output('ps2_data_oe').value.toInt(), 0);
    expect(d.count('tx_naks') + d.count('tx_timeouts'), 0);
    await Simulator.endSimulation();
  });

  test('a send with a NAK sets TXNAK', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    final got = d.dev.receive(nak: true);
    await d.bus.write(_txdata, 0xff);
    expect(await got, 0xff);
    await d.waitIdle();
    expect(await d.status() & _errors, _txNak);
    expect(await d.bus.read(_irq), 0x6);
    expect(d.count('tx_naks'), 1);
    await Simulator.endSimulation();
  });

  test('a device that does not clock in 15 ms times out the send', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    await d.bus.write(_txdata, 0xf4);
    await d.dev.wait(14000);
    expect(await d.status() & (_txBusy | _errors), _txBusy);
    await d.dev.wait(1200);
    expect(await d.status() & (_txBusy | _errors), _txTimeout);
    expect(await d.bus.read(_irq), 0x6);
    expect(d.count('tx_timeouts'), 1);
    expect(d.ps2.output('ps2_clk_oe').value.toInt(), 0);
    expect(d.ps2.output('ps2_data_oe').value.toInt(), 0);
    await Simulator.endSimulation();
  });

  test('a frame that does not end in 2 ms times out the send', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    final got = d.dev.receive(stopAfter: 4);
    await d.bus.write(_txdata, 0xf4);
    expect(await got, isNull);
    await d.dev.wait(1200);
    expect(await d.status() & (_txBusy | _errors), _txBusy);
    await d.dev.wait(1000);
    expect(await d.status() & (_txBusy | _errors), _txTimeout);
    expect(d.ps2.output('ps2_data_oe').value.toInt(), 0);
    await Simulator.endSimulation();
  });

  test('a device that holds DATA after the ACK times out the send', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    final got = d.dev.receive(holdAck: true);
    await d.bus.write(_txdata, 0x55);
    expect(await got, 0x55);
    await d.dev.wait(900);
    expect(await d.status() & (_txBusy | _errors), _txBusy);
    await d.dev.wait(300);
    expect(await d.status() & (_txBusy | _errors), _txTimeout);
    d.dev.dataLow.inject(0);
    await Simulator.endSimulation();
  });

  test('a send while EN is 0 is rejected', () async {
    final d = await _start();
    await d.bus.write(_txdata, 0x55);
    expect(await d.status() & (_txBusy | _errors), _txReject);
    expect(d.ps2.output('ps2_clk_oe').value.toInt(), 0);
    await Simulator.endSimulation();
  });

  test('EN 0 stops a send with no status', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    await d.bus.write(_txdata, 0x55);
    await d.dev.wait(20);
    expect(d.ps2.output('ps2_clk_oe').value.toInt(), 1);
    await d.bus.write(_ctrl, 0);
    await d.dev.wait(5);
    expect(await d.status() & (_txBusy | _errors), 0);
    expect(await d.bus.read(_irq), 0);
    expect(d.ps2.output('ps2_clk_oe').value.toInt(), 0);
    await Simulator.endSimulation();
  });

  test('INHIBIT holds CLK low and the receiver ignores the lines', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en | _inhibit);
    await d.dev.wait(3);
    expect(d.ps2.output('ps2_clk_oe').value.toInt(), 1);
    expect(await d.status() & (1 << 20), 0, reason: 'STATUS.CLK');
    await d.dev.send(0x77);
    expect(await d.status() & (0x1ff | _errors), 0);
    await d.bus.write(_ctrl, _en);
    await d.dev.wait(10);
    expect(await d.status() & (3 << 20), 3 << 20, reason: 'both lines high');
    await d.dev.send(0x77);
    expect(await d.bus.read(_rxdata), 0x80000077);
    await Simulator.endSimulation();
  });

  test('the glitch filter drops pulses shorter than the filter', () async {
    // 4000 ns is 4 clocks.
    final d = await _start(filterNs: 4000);
    expect(d.ps2.filterCycles, 4);
    await d.bus.write(_ctrl, _en);
    await d.dev.wait(150);
    d.dev.dataLow.inject(1);
    for (var i = 0; i < 11; i++) {
      await d.dev.pulseClock(3);
      await d.dev.wait(50);
    }
    d.dev.dataLow.inject(0);
    await d.dev.wait(2200);
    expect(await d.status() & (0x1ff | _errors), 0, reason: 'no edge');
    await d.dev.pulseClock(5);
    await d.dev.wait(2200);
    expect(await d.status() & _errors, _frmErr, reason: 'one edge');
    expect(await d.bus.read(_rxdata), _valid | _entryFrm, reason: 'cut');
    await d.bus.write(_status, _frmErr);
    await d.dev.send(0xa5);
    expect(await d.bus.read(_rxdata), _valid | 0xa5);
    await Simulator.endSimulation();
  });

  test('the interrupt follows IRQ and the enables', () async {
    final d = await _start();
    await d.bus.write(_ctrl, _en);
    await d.dev.send(0x10);
    expect(d.irq, 0, reason: 'no enable');
    await d.bus.write(_ctrl, _en | _rxie);
    await d.dev.wait(2);
    expect(d.irq, 1, reason: 'RX');
    await d.bus.read(_rxdata);
    await d.dev.wait(2);
    expect(d.irq, 0, reason: 'empty');

    await d.bus.write(_ctrl, _en | _txie);
    final got = d.dev.receive();
    await d.bus.write(_txdata, 0xee);
    await got;
    await d.waitIdle();
    expect(d.irq, 1, reason: 'TX');
    await d.bus.write(_irq, 0x2);
    await d.dev.wait(2);
    expect(d.irq, 0, reason: 'TX cleared');

    await d.bus.write(_ctrl, _en | _errie);
    await d.dev.send(0x10, badParity: true);
    expect(d.irq, 1, reason: 'ERR');
    await d.bus.write(_ctrl, 0);
    await d.dev.wait(2);
    expect(d.irq, 0, reason: 'ERRIE 0');
    await d.bus.write(_ctrl, _errie);
    await d.dev.wait(2);
    expect(d.irq, 1, reason: 'EN does not gate it');
    await d.bus.write(_status, _parErr);
    await d.dev.wait(2);
    expect(d.irq, 0, reason: 'PARERR cleared');
    await Simulator.endSimulation();
  });

  test('check rejects bad configurations', () {
    expect(HarborPs2.issues(clockHz: 50000000), isEmpty);
    expect(HarborPs2.issues(clockHz: 0), hasLength(1));
    expect(HarborPs2.issues(clockHz: 999999), hasLength(1));
    expect(HarborPs2.issues(clockHz: _hz, fifoDepth: 12), hasLength(1));
    expect(HarborPs2.issues(clockHz: _hz, fifoDepth: 512), hasLength(1));
    expect(HarborPs2.issues(clockHz: _hz, filterNs: 5001), hasLength(1));
    expect(HarborPs2.issues(clockHz: _hz, filterNs: -1), hasLength(1));
    expect(HarborPs2.issues(clockHz: _hz, busDataWidth: 128), hasLength(1));
    expect(
      () => HarborPs2(baseAddress: 0, clockFrequency: 0),
      throwsArgumentError,
    );
  });
}
