import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';

const _msip = 0x0000;
const _cmp = 0x4000;
const _mtime = 0xbff8;

HarborClint _clint(int width, int harts) =>
    HarborClint(baseAddress: 0x02000000, hartCount: harts, busDataWidth: width);

class _Dut {
  final HarborClint clint;
  final Logic clk;
  final RegBus bus;
  int cycles = 0;
  int base = 0;
  final List<String> trace = [];
  _Dut(this.clint, this.clk, this.bus);

  Future<void> idle(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  int get mtime => clint.output('mtime_val').value.toInt();

  // Records each change of [name] with the clock count since the start.
  void watch(String name) {
    clint.output(name).glitch.listen((e) {
      if (e.newValue.isValid) {
        trace.add('$name=${e.newValue.toInt()}@${cycles - base}');
      }
    });
  }

  Future<void> write(int addr, int data, {int? sel, String? tag}) async {
    await bus.write(addr, data, sel: sel);
    if (tag != null) trace.add('$tag@${cycles - base}');
  }
}

Future<_Dut> _start(int width, {int harts = 1}) async {
  final clint = _clint(width, harts);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  clint.input('clk').srcConnection! <= clk;
  clint.input('reset').srcConnection! <= reset;
  final bus = RegBus.attach(clint, clk);
  await clint.build();
  final d = _Dut(clint, clk, bus);
  clk.posedge.listen((_) => d.cycles++);
  reset.inject(1);
  bus.idle();
  Simulator.setMaxSimTime(2000000);
  unawaited(Simulator.run());
  await d.idle(2);
  reset.inject(0);
  await d.idle(1);
  d.base = d.cycles;
  for (var h = 0; h < harts; h++) {
    d.watch('timer_irq_$h');
    d.watch('sw_irq_$h');
  }
  return d;
}

void main() {
  tearDown(() async => Simulator.reset());

  // The walk on the decode before the register block gave 2 clocks for each
  // Wishbone access and no err. That decode wrote the whole word of MSIP and
  // MTIMECMP on any selected byte, so its walk ran with lanes off.
  for (final (width, harts) in [(32, 1), (64, 2), (32, 3)]) {
    test(
      'the clint matches its map with $width bits and $harts harts',
      () async {
        final clint = _clint(width, harts);
        final clk = SimpleClockGenerator(10).clk;
        final reset = Logic(name: 'reset');
        clint.input('clk').srcConnection! <= clk;
        clint.input('reset').srcConnection! <= reset;
        final bus = RegBus.attach(clint, clk);
        await clint.build();
        final map = harborClintRegisters(hartCount: harts);
        final walk = RegisterWalk(map, bus, clk: clk, holeLimit: 64);
        await walk.start(reset);
        await walk.run();
        final keys = {
          for (final r in map.registers)
            for (var i = 0; i < r.count; i++) map.keyOf(r, i),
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
      },
    );
  }

  group('clint side effects', () {
    test('mtime counts one in each clock and ignores a write', () async {
      final d = await _start(32);
      final k = d.mtime - d.cycles;
      expect(k, -2);
      await d.idle(50);
      expect(d.mtime - d.cycles, k);
      await d.write(_mtime, 0);
      await d.write(_mtime + 4, 0);
      await d.idle(5);
      expect(d.mtime - d.cycles, k);
      expect(d.mtime, greaterThan(50));
      await Simulator.endSimulation();
    });

    test('mtimecmp moves the timer interrupt on the clocks of the old '
        'decode, 32-bit bus', () async {
      final d = await _start(32);
      // High word first: the compare is 0x0_ffffffff and mtime is far below.
      await d.write(_cmp + 4, 0, tag: 'hi0');
      await d.idle(3);
      // Low word to 0 then raises the interrupt.
      await d.write(_cmp, 0, tag: 'lo0');
      await d.idle(3);
      await d.write(_cmp + 4, 1, tag: 'hi1');
      await d.idle(3);
      await d.write(_cmp, 0xffffffff, tag: 'lof');
      await d.idle(3);
      await d.write(_cmp + 4, 0, tag: 'hi0');
      await d.idle(3);
      await d.write(_cmp, 0x100, tag: 'lo100');
      await d.idle(3);
      expect(d.trace, [
        'hi0@2',
        'timer_irq_0=1@6',
        'lo0@7',
        'timer_irq_0=0@11',
        'hi1@12',
        'lof@17',
        'hi0@22',
        'lo100@27',
      ]);
      await Simulator.endSimulation();
    });

    test('mtimecmp moves the timer interrupt on the clocks of the old '
        'decode, 64-bit bus', () async {
      final d = await _start(64, harts: 2);
      await d.write(_cmp, 1, tag: 'dw0');
      await d.idle(3);
      await d.write(_cmp + 8, 2, tag: 'dw1');
      await d.idle(3);
      await d.write(_cmp, 0x10000000000, tag: 'dw0far');
      await d.idle(3);
      await d.write(_cmp, 4, sel: 0xf, tag: 'lo0');
      await d.idle(3);
      await d.write(_cmp, 0, sel: 0xf0, tag: 'hi0');
      await d.idle(3);
      expect(d.trace, [
        'timer_irq_0=1@1',
        'dw0@2',
        'timer_irq_1=1@6',
        'dw1@7',
        'timer_irq_0=0@11',
        'dw0far@12',
        'lo0@17',
        'timer_irq_0=1@21',
        'hi0@22',
      ]);
      await Simulator.endSimulation();
    });

    test('msip moves the software interrupt on the clocks of the old '
        'decode', () async {
      final d = await _start(64, harts: 2);
      await d.write(_msip, 1, tag: 'w0');
      await d.idle(3);
      await d.write(_msip, 1 << 32, sel: 0xf0, tag: 'w1');
      await d.idle(3);
      await d.write(_msip, 0, tag: 'c0');
      await d.idle(3);
      await d.write(_msip, 0, tag: 'c1');
      await d.idle(3);
      expect(d.trace, [
        'sw_irq_0=1@0',
        'w0@2',
        'sw_irq_1=1@5',
        'w1@7',
        'sw_irq_0=0@10',
        'sw_irq_1=0@10',
        'c0@12',
        'c1@17',
      ]);
      await Simulator.endSimulation();
    });
    // The decode before the register block wrote the whole word of these
    // registers when any byte was selected. Now a write follows the byte
    // selects.
    test('a byte write to MSIP changes only the byte it selects', () async {
      final d = await _start(32);
      await d.write(_msip, 0x101, sel: 0x2);
      await d.idle(2);
      expect(d.clint.output('sw_irq_0').value.toInt(), 0);
      await d.write(_msip, 0x101, sel: 0x1);
      await d.idle(2);
      expect(d.clint.output('sw_irq_0').value.toInt(), 1);
      await d.write(_msip, 0x100, sel: 0x2);
      await d.idle(2);
      expect(d.clint.output('sw_irq_0').value.toInt(), 1);
      await Simulator.endSimulation();
    });

    test('a byte write to MTIMECMP changes only the byte it selects', () async {
      final d = await _start(32);
      await d.write(_cmp, 0x12345678);
      await d.write(_cmp, 0xaabbccdd, sel: 0x4);
      expect(await d.bus.read(_cmp), 0x12bb5678);
      await d.write(_cmp + 4, 0, sel: 0x8);
      expect(await d.bus.read(_cmp + 4), 0x00ffffff);
      await Simulator.endSimulation();
    });
  });
}
