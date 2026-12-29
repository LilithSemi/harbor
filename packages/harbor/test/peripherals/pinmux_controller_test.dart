import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';

// Bank 0: pad 0 takes a.x, a.y (with oe) or the input a.z. Pads 1 to 3 take
// one output each. Bank 1: eight pads, pads 3 and 5 take the input rx first.
final _banks = [
  const HarborPinmuxBank(
    4,
    hosted: false,
    functions: [
      HarborPinFunction.output(0, 'a.x'),
      HarborPinFunction.output(0, 'a.y', hasOe: true),
      HarborPinFunction.input(0, 'a.z'),
      HarborPinFunction.output(1, 'b.o[0]'),
      HarborPinFunction.output(2, 'b.o[1]'),
      HarborPinFunction.output(3, 'b.o[2]'),
    ],
  ),
  HarborPinmuxBank(
    8,
    hosted: false,
    functions: [
      for (var j = 0; j < 8; j++)
        if (j == 3 || j == 5)
          HarborPinFunction.input(j, 'u.rx', idle: 1)
        else
          HarborPinFunction.output(j, 'c.o[$j]'),
      const HarborPinFunction.output(3, 'c.o[3]'),
      const HarborPinFunction.output(5, 'c.o[5]'),
    ],
  ),
];

class _Dut {
  final HarborPinmux pm;
  final Logic clk;
  final Logic pads;
  final RegBus bus;
  final Map<String, Logic> outs;
  _Dut(this.pm, this.clk, this.pads, this.bus, this.outs);

  int get out => pm.output('pad_out').value.toInt();
  int get oe => pm.output('pad_oe').value.toInt();
  Logic input(String name) =>
      pm.output('fn_in_${pm.pinSignals.indexWhere((s) => s.name == name)}');
}

Future<_Dut> _start({int width = 32}) async {
  final pm = HarborPinmux(
    baseAddress: 0x4000,
    banks: _banks,
    busDataWidth: width,
  );
  final pads = Logic(name: 'pads', width: 12);
  pm.input('pad_in').srcConnection! <= pads;
  final outs = <String, Logic>{};
  for (final (k, s) in pm.pinSignals.indexed) {
    if (s.isInput) continue;
    final l = Logic(name: 'o$k');
    pm.input('fn_out_$k').srcConnection! <= l;
    outs[s.name] = l;
    if (s.hasOe) {
      final e = Logic(name: 'e$k');
      pm.input('fn_oe_$k').srcConnection! <= e;
      outs['${s.name}.oe'] = e;
    }
  }
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  pm.input('clk').srcConnection! <= clk;
  pm.input('reset').srcConnection! <= reset;
  final bus = RegBus.attach(pm, clk);
  await pm.build();
  reset.inject(1);
  bus.idle();
  pads.inject(0);
  for (final l in outs.values) {
    l.inject(0);
  }
  Simulator.setMaxSimTime(400000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  await clk.nextPosedge;
  reset.inject(0);
  await clk.nextPosedge;
  return _Dut(pm, clk, pads, bus, outs);
}

void main() {
  tearDown(() async => Simulator.reset());

  test('the controller refuses hosted banks and pads with no function', () {
    expect(
      () => HarborPinmux(baseAddress: 0, banks: const [HarborPinmuxBank(4)]),
      throwsArgumentError,
    );
    expect(
      () => HarborPinmux(
        baseAddress: 0,
        banks: const [
          HarborPinmuxBank(
            2,
            hosted: false,
            functions: [HarborPinFunction.output(0, 'x')],
          ),
        ],
      ),
      throwsArgumentError,
    );
    expect(
      () => HarborPinmux(baseAddress: 0, banks: const []),
      throwsArgumentError,
    );
  });

  test('the map has only FUNC registers from 0x00', () {
    final map = harborPinmuxMap(_banks);
    expect(map.check(), isEmpty);
    expect(map.registers.map((r) => (r.name, r.offset, r.width)), [
      ('B0_FUNC0', 0x00, 32),
      ('B1_FUNC0', 0x08, 32),
    ]);
    expect(map.registers[0].fields.map((f) => (f.name, f.bit, f.width)), [
      for (var j = 0; j < 4; j++) ('PAD$j', 2 * j, 2),
    ]);
    expect(map.registers[1].fields.map((f) => (f.name, f.bit, f.width)), [
      for (var j = 0; j < 8; j++) ('PAD$j', j, 1),
    ]);
    expect(
      map.registers[0].fields[0].description,
      'Function of pad 0: 0 is a.x, 1 is a.y, 2 is a.z. A write of a value '
      'above 2 is not stored.',
    );
  });

  for (final width in [32, 64]) {
    test('the controller matches its map on a $width-bit bus', () async {
      final pm = HarborPinmux(
        baseAddress: 0x4000,
        banks: _banks,
        busDataWidth: width,
      );
      pm.input('pad_in').srcConnection! <= Const(0, width: 12);
      for (final (k, s) in pm.pinSignals.indexed) {
        if (s.isInput) continue;
        pm.input('fn_out_$k').srcConnection! <= Const(0);
        if (s.hasOe) pm.input('fn_oe_$k').srcConnection! <= Const(0);
      }
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset');
      pm.input('clk').srcConnection! <= clk;
      pm.input('reset').srcConnection! <= reset;
      final bus = RegBus.attach(pm, clk);
      await pm.build();
      final walk = RegisterWalk(
        harborPinmuxMap(_banks),
        bus,
        clk: clk,
        liveReset: {
          for (var j = 0; j < 4; j++) 'B0_FUNC0.PAD$j': 0,
          for (var j = 0; j < 8; j++) 'B1_FUNC0.PAD$j': 0,
        },
      );
      await walk.start(reset);
      await walk.run();
      const keys = {'B0_FUNC0', 'B1_FUNC0', 'hole'};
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
  }

  test('reset selects the first function of each pad', () async {
    final d = await _start();
    d.outs['a.x']!.inject(1);
    d.outs['b.o[1]']!.inject(1);
    d.outs['c.o[0]']!.inject(1);
    await d.clk.nextPosedge;
    expect(await d.bus.read(0x00), 0);
    expect(await d.bus.read(0x08), 0);
    expect(d.out, 1 << 0 | 1 << 2 | 1 << 4);
    // Pads 7 and 9 (bank 1 pads 3 and 5) select the input u.rx after reset.
    expect(d.oe, 0xfff & ~(1 << 7 | 1 << 9));
    await Simulator.endSimulation();
  });

  test('a FUNC value of the function count or more is not stored', () async {
    final d = await _start();
    await d.bus.write(0x00, 0xff);
    expect(
      await d.bus.read(0x00),
      0,
      reason: 'pad 0 refuses 3, pads 1-3 refuse 3',
    );
    await d.bus.write(0x00, 2 | 1 << 2);
    expect(await d.bus.read(0x00), 2, reason: 'pad 1 has one function');
    await d.bus.write(0x08, 0xff);
    expect(await d.bus.read(0x08), 1 << 3 | 1 << 5);
    await d.bus.write(0x00, 0, sel: 0x2);
    expect(await d.bus.read(0x00), 2, reason: 'lane 1 holds no field bit');
    await Simulator.endSimulation();
  });

  test('outputs, output enables and inputs follow FUNC', () async {
    final d = await _start();
    final rx = d.input('u.rx');
    final z = d.input('a.z');
    expect(rx.value.toInt(), 0, reason: 'pads 7 and 9 select rx at 0');
    d.pads.inject(1 << 9);
    await d.clk.nextPosedge;
    expect(rx.value.toInt(), 0, reason: 'pad 7 is lower and is 0');
    d.pads.inject(1 << 7);
    await d.clk.nextPosedge;
    expect(rx.value.toInt(), 1);
    await d.bus.write(0x08, 1 << 3);
    d.pads.inject(1 << 7);
    await d.clk.nextPosedge;
    expect(rx.value.toInt(), 0, reason: 'only pad 9 selects rx, and it is 0');
    await d.bus.write(0x08, 1 << 3 | 1 << 5);
    await d.clk.nextPosedge;
    expect(rx.value.toInt(), 1, reason: 'no pad selects rx, idle 1');
    d.outs['c.o[3]']!.inject(1);
    await d.clk.nextPosedge;
    expect((d.out >> 7) & 1, 1);
    expect((d.oe >> 7) & 1, 1);

    d.outs['a.y']!.inject(1);
    d.outs['a.y.oe']!.inject(0);
    await d.bus.write(0x00, 1);
    await d.clk.nextPosedge;
    expect(d.out & 1, 1);
    expect(d.oe & 1, 0, reason: 'a.y drives oe 0');
    d.outs['a.y.oe']!.inject(1);
    await d.clk.nextPosedge;
    expect(d.oe & 1, 1);

    await d.bus.write(0x00, 2);
    d.pads.inject(1);
    await d.clk.nextPosedge;
    expect(z.value.toInt(), 1);
    expect((d.out & 1, d.oe & 1), (0, 0), reason: 'an input pad');
    await Simulator.endSimulation();
  });

  test('the window size sets the map, DT and SVD sizes', () {
    final pm = HarborPinmux(baseAddress: 0x4000, banks: _banks, size: 0x100);
    expect(harborPinmuxMap(_banks, size: 0x100).size, 0x100);
    expect(pm.dtNode.reg.size, 0x100);
    expect(pm.svdPeripheral.size, 0x100);
    expect(pm.svdPeripheral.registers!.size, 0x100);
    expect(
      pm.definitionName,
      isNot(HarborPinmux(baseAddress: 0x4000, banks: _banks).definitionName),
    );
  });
}
