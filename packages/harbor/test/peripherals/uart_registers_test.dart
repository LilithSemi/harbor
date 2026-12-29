import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';
import '../util/uart_dut.dart';

Future<RegisterWalk> _walk(
  BridgeModule dut,
  HarborRegisterMap map, {
  required Map<String, int> liveReset,
  required Set<String> skip,
}) async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  dut.input('clk').srcConnection! <= clk;
  dut.input('reset').srcConnection! <= reset;
  final bus = RegBus.attach(dut, clk);
  await dut.build();
  final walk = RegisterWalk(
    map,
    bus,
    clk: clk,
    liveReset: liveReset,
    skip: skip,
  );
  await walk.start(reset);
  return walk;
}

const _cases = [
  (HarborFabricKind.wishbone, 0, 8),
  (HarborFabricKind.wishbone, 2, 32),
  (HarborFabricKind.wishbone, 2, 64),
  (HarborFabricKind.axi4, 2, 32),
];

// The walk on the decode before the register block gave 2 clocks for each
// Wishbone access and 6 for each AXI4 access, and no access gave err.
void _expectOldTiming(RegisterWalk walk, HarborFabricKind kind) {
  final clocks = kind == HarborFabricKind.axi4 ? 6 : 2;
  const keys = {
    'RBR',
    'DLL',
    'IER',
    'DLM',
    'IIR',
    'LCR',
    'MCR',
    'LSR',
    'MSR',
    'SCR',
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
}

Future<(Logic, RegBus)> _start(BridgeModule dut, {Logic? rx}) async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  dut.input('clk').srcConnection! <= clk;
  dut.input('reset').srcConnection! <= reset;
  if (rx != null) dut.input('rx').srcConnection! <= rx;
  final bus = RegBus.attach(dut, clk);
  await dut.build();
  reset.inject(1);
  bus.idle();
  rx?.inject(1);
  Simulator.setMaxSimTime(400000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  await clk.nextPosedge;
  reset.inject(0);
  await clk.nextPosedge;
  return (clk, bus);
}

void main() {
  tearDown(() async => Simulator.reset());

  const uartReset = {
    'IIR.IID': 1,
    'IIR.FIFOS': 0,
    'LSR.DR': 0,
    'LSR.OE': 0,
    'LSR.THRE': 1,
    'LSR.TEMT': 1,
    'MSR.CTS': 1,
    'MSR.DSR': 1,
    'MSR.RI': 0,
    'MSR.DCD': 1,
    'RBR.DATA': 0,
  };
  for (final (kind, shift, width) in [
    ..._cases,
    (HarborFabricKind.wishbone, 0, 32),
    (HarborFabricKind.wishbone, 0, 64),
  ]) {
    test(
      'the uart matches its map on ${kind.name} $width, shift $shift',
      () async {
        final uart = HarborUart(
          baseAddress: 0x1000,
          regShift: shift,
          busDataWidth: width,
          fabricKind: kind,
        );
        uart.input('rx').srcConnection! <= Const(1);
        final walk = await _walk(
          uart,
          harborUartRegisters(regShift: shift, dataWidth: width),
          liveReset: uartReset,
          skip: {'THR', 'FCR'},
        );
        await walk.run();
        _expectOldTiming(walk, kind);
        await Simulator.endSimulation();
      },
    );
  }

  const jtagReset = {
    'IIR.IID': 1,
    'IIR.FIFOS': 0,
    'LSR.DR': 0,
    'LSR.THRE': 1,
    'LSR.TEMT': 1,
    'MSR.CTS': 1,
    'MSR.DSR': 0,
    'MSR.DCD': 1,
    'RBR.DATA': 0,
  };
  for (final (kind, shift, width) in _cases) {
    test(
      'the jtag uart matches its map on ${kind.name} $width, shift $shift',
      () async {
        final uart = HarborJtagUart(
          baseAddress: 0x1000,
          hostTimeoutCycles: 1000,
          regShift: shift,
          busDataWidth: width,
          fabricKind: kind,
        );
        for (final p in uart.inputs.keys.where((k) => k.startsWith('fe_'))) {
          uart.input(p).srcConnection! <= Const(0, width: uart.input(p).width);
        }
        final walk = await _walk(
          uart,
          harborJtagUartRegisters(regShift: shift),
          liveReset: jtagReset,
          skip: {'THR', 'FCR'},
        );
        await walk.run();
        _expectOldTiming(walk, kind);
        await Simulator.endSimulation();
      },
    );
  }

  group('uart side effects', () {
    test('an RBR read pops the byte', () async {
      final d = await UartDut.start();
      await d.sendByte(0xa5);
      expect(await d.read(5) & 1, 1);
      expect(await d.read(0), 0xa5);
      expect(await d.read(5) & 1, 0);
      await Simulator.endSimulation();
    });

    test('an IIR read that gives THRE clears it', () async {
      final d = await UartDut.start();
      await d.write(1, 0x02);
      expect(await d.read(2), 0x02);
      expect(await d.read(2), 0x01);
      await Simulator.endSimulation();
    });

    test('an LSR read clears OE', () async {
      final d = await UartDut.start();
      // With the FIFOs off the RX side holds one byte.
      await d.sendByte(0x11);
      await d.sendByte(0x22);
      expect(await d.read(5), 0x63);
      expect(await d.read(5), 0x61);
      expect(await d.read(0), 0x11);
      await Simulator.endSimulation();
    });

    test('a THR write sends the byte', () async {
      final d = await UartDut.start();
      final got = d.collectTx(1);
      await d.write(0, 0x5a);
      expect(await got, [0x5a]);
      await Simulator.endSimulation();
    });

    test('FCR clears the FIFOs', () async {
      final d = await UartDut.start();
      await d.write(2, 0x01);
      await d.sendByte(0x01);
      await d.sendByte(0x02);
      expect(await d.read(5) & 1, 1);
      await d.write(2, 0x03);
      expect(await d.read(5) & 1, 0, reason: 'RXCLR');

      // The first byte goes to the shift register, the rest stay queued.
      for (var b = 1; b <= 4; b++) {
        await d.write(0, b);
      }
      await d.write(2, 0x05);
      expect(await d.read(5) & 0x60, 0x20, reason: 'TXCLR');

      await d.sendByte(0x03);
      expect(await d.read(5) & 1, 1);
      await d.write(2, 0x00);
      expect(await d.read(5) & 1, 0, reason: 'a FIFOEN change');
      await Simulator.endSimulation();
    });

    test(
      'a packed word read across RBR and IIR fails and pops nothing',
      () async {
        final uart = HarborUart(baseAddress: 0x1000, busDataWidth: 32);
        final rx = Logic(name: 'rx');
        final (clk, bus) = await _start(uart, rx: rx);
        final d = UartDut(uart, clk, bus, rx);
        await d.sendByte(0x5c);
        // IER is lane 1 of word 0. ETBEI with an empty TX FIFO sets THRE.
        await bus.write(0x0, 0x02 << 8, sel: 0x2);
        final r = await bus.access(0x0, write: false);
        expect(r.err, isTrue);
        // IIR is lane 2 of word 0. The failed read left THRE pending.
        expect((await bus.read(0x0, sel: 0x4) >> 16) & 0xff, 0x02);
        // LSR is lane 1 of word 4.
        expect((await bus.read(0x4, sel: 0x2) >> 8) & 1, 1);
        expect(await bus.read(0x0, sel: 0x1) & 0xff, 0x5c);
        expect((await bus.read(0x4, sel: 0x2) >> 8) & 1, 0);

        // MSR is read only, so a write of MSR and SCR writes only SCR.
        final w = await bus.access(
          0x4,
          data: 0xa5ff0000,
          sel: 0xc,
          write: true,
        );
        expect(w.err, isFalse);
        expect((await bus.read(0x4, sel: 0x8) >> 24) & 0xff, 0xa5);
        await Simulator.endSimulation();
      },
    );
  });

  test('a jtag uart IIR read that gives THRE clears it', () async {
    final uart = HarborJtagUart(baseAddress: 0x1000, hostTimeoutCycles: 1000);
    for (final p in uart.inputs.keys.where((k) => k.startsWith('fe_'))) {
      uart.input(p).srcConnection! <= Const(0, width: uart.input(p).width);
    }
    final (_, bus) = await _start(uart);
    await bus.write(1, 0x02);
    expect(await bus.read(2), 0x02);
    expect(await bus.read(2), 0x01);
    await Simulator.endSimulation();
  });
}
