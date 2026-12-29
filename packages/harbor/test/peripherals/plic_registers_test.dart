import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';

HarborPlic _plic(int width, int sources, int contexts) => HarborPlic(
  baseAddress: 0x0C000000,
  sources: sources,
  contexts: contexts,
  busDataWidth: width,
);

const _pri = 0x000000;
const _pend = 0x001000;
const _en = 0x002000;
const _thr = 0x200000;
const _claim = 0x200004;

class _Dut {
  final HarborPlic plic;
  final Logic clk;
  final RegBus bus;
  final List<Logic> srcs;
  int cycles = 0;
  final List<String> trace = [];
  _Dut(this.plic, this.clk, this.bus, this.srcs);

  Future<void> idle(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  int irq(int ctx) => plic.output('ext_irq_$ctx').value.toInt();

  void watch(int ctx) {
    plic.output('ext_irq_$ctx').glitch.listen((e) {
      if (e.newValue.isValid) {
        trace.add('irq$ctx=${e.newValue.toInt()}@$cycles');
      }
    });
  }

  int get _bytes => bus.dataWidth ~/ 8;

  // A 32-bit register access: the address, data and byte selects of a register
  // at a byte address go to the lane of that address.
  Future<void> write(int addr, int data, {int sel = 0xf}) {
    final lane = addr % _bytes;
    return bus.write(
      addr - lane,
      (data & 0xffffffff) << (lane * 8),
      sel: sel << lane,
    );
  }

  Future<int> read(int addr, {int sel = 0xf}) async {
    final lane = addr % _bytes;
    final r = await bus.access(addr - lane, sel: sel << lane, write: false);
    return (r.data >> (lane * 8)) & 0xffffffff;
  }

  // Runs [access] with source [src] high for one sampled clock. The pulse is
  // sampled [off] clocks after the clock that samples the access.
  Future<int> withPulse(Future<int> Function() access, int src, int off) async {
    Future<int>? f;
    for (var t = -1; t <= 2; t++) {
      await clk.nextPosedge;
      if (t == off) srcs[src].inject(1);
      if (t == off + 1) srcs[src].inject(0);
      if (t == 0) f = access();
    }
    return f!;
  }
}

Future<_Dut> _start(int width, int sources, int contexts) async {
  final plic = _plic(width, sources, contexts);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final srcs = [for (var i = 0; i < sources; i++) Logic(name: 'src_$i')];
  plic.input('clk').srcConnection! <= clk;
  plic.input('reset').srcConnection! <= reset;
  for (var i = 0; i < sources; i++) {
    plic.input('src_irq_$i').srcConnection! <= srcs[i];
  }
  final bus = RegBus.attach(plic, clk);
  await plic.build();
  final d = _Dut(plic, clk, bus, srcs);
  clk.posedge.listen((_) => d.cycles++);
  reset.inject(1);
  bus.idle();
  for (final s in srcs) {
    s.inject(0);
  }
  Simulator.setMaxSimTime(3000000);
  unawaited(Simulator.run());
  await d.idle(2);
  reset.inject(0);
  await d.idle(1);
  for (var c = 0; c < contexts; c++) {
    d.watch(c);
  }
  return d;
}

void main() {
  tearDown(() async => Simulator.reset());

  // The walk on the decode before the register block gave 2 clocks for each
  // Wishbone access and no err.
  for (final (width, sources, contexts) in [
    (32, 8, 2),
    (64, 32, 2),
    (64, 40, 1),
  ]) {
    test('the plic matches its map with $width bits, $sources sources and '
        '$contexts contexts', () async {
      final plic = _plic(width, sources, contexts);
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset');
      plic.input('clk').srcConnection! <= clk;
      plic.input('reset').srcConnection! <= reset;
      for (var i = 0; i < sources; i++) {
        plic.input('src_irq_$i').srcConnection! <= Const(0);
      }
      final bus = RegBus.attach(plic, clk);
      await plic.build();
      final map = harborPlicRegisters(
        sources: sources,
        contexts: contexts,
        priorityBits: 3,
      );
      final pending = map.register('PENDING');
      final walk = RegisterWalk(
        map,
        bus,
        clk: clk,
        skip: {'CLAIM'},
        liveReset: {
          for (var w = 0; w < pending.count; w++)
            '${map.keyOf(pending, w)}.PENDING': 0,
        },
        holeLimit: 64,
      );
      await walk.start(reset);
      await walk.run();
      final keys = {
        for (final r in map.registers)
          if (r.name != 'CLAIM')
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
    });
  }
  group('plic map', () {
    test('only source 0 has no priority register', () async {
      final map = harborPlicRegisters(sources: 1, contexts: 1, priorityBits: 3);
      expect(map.registers.map((r) => r.name), isNot(contains('PRIORITY')));
      final plic = HarborPlic(baseAddress: 0x0C000000, sources: 1);
      await plic.build();
    });

    for (final (sources, last) in [(8, false), (32, false), (40, true)]) {
      test('enable names with $sources sources', () {
        final map = harborPlicRegisters(
          sources: sources,
          contexts: 2,
          priorityBits: 3,
        );
        final names = map.registers.map((r) => r.name).toSet();
        expect(names.contains('ENABLE_C0'), isTrue);
        expect(names.contains('ENABLE_C1'), isTrue);
        expect(names.contains('ENABLE_C0_LAST'), last);
        expect(names.contains('ENABLE_C1_LAST'), last);
      });
    }

    test('priority starts at source 1', () {
      final map = harborPlicRegisters(sources: 8, contexts: 1, priorityBits: 3);
      final pri = map.register('PRIORITY');
      expect(pri.offset, 0x4);
      expect(pri.count, 7);
    });

    test('the address of source 0 reads 0 and ignores a write', () async {
      final d = await _start(32, 8, 1);
      await d.write(_pri, 7);
      expect(await d.read(_pri), 0);
      await Simulator.endSimulation();
    });
  });
  group('plic side effects', () {
    test('a source is claimed, completed and pending again', () async {
      final d = await _start(32, 8, 2);
      await d.write(_pri + 3 * 4, 1);
      await d.write(_en, 1 << 3);
      d.srcs[3].inject(1);
      await d.idle(3);
      expect(d.irq(0), 1);
      expect(await d.read(_claim), 3);
      expect(await d.read(_claim), 0);
      await d.idle(2);
      expect(d.irq(0), 0);
      await d.write(_claim, 3);
      await d.idle(3);
      expect(d.irq(0), 1);
      expect(await d.read(_claim), 3);
      expect(d.trace, ['irq0=1@8', 'irq0=0@11', 'irq0=1@18', 'irq0=0@22']);
      await Simulator.endSimulation();
    });

    for (final width in [32, 64]) {
      test('a read of any byte of CLAIM claims, $width bits', () async {
        final d = await _start(width, 8, 1);
        await d.write(_pri + 3 * 4, 1);
        await d.write(_en, 1 << 3);
        for (final sel in [0x1, 0x2, 0x4, 0x8, 0x6]) {
          d.srcs[3].inject(1);
          await d.idle(3);
          expect(d.irq(0), 1, reason: 'pending before sel $sel');
          // A read of the threshold word is not a claim.
          await d.read(_thr);
          await d.idle(2);
          expect(d.irq(0), 1, reason: 'threshold read before sel $sel');
          await d.read(_claim, sel: sel);
          await d.idle(3);
          expect(d.irq(0), 0, reason: 'claim read of sel $sel');
          d.srcs[3].inject(0);
          await d.write(_claim, 3);
          await d.idle(2);
        }
        await Simulator.endSimulation();
      });
    }

    test('a complete of a pending source that is not claimed keeps it '
        'pending', () async {
      final d = await _start(32, 8, 1);
      await d.write(_pri + 2 * 4, 1);
      await d.write(_en, 1 << 2);
      d.srcs[2].inject(1);
      await d.idle(1);
      d.srcs[2].inject(0);
      await d.idle(3);
      expect(d.irq(0), 1);
      expect(await d.read(_pend), 1 << 2);
      await d.write(_claim, 2);
      expect(await d.read(_pend), 1 << 2);
      await d.idle(3);
      expect(d.irq(0), 1);
      expect(await d.read(_claim), 2);
      await Simulator.endSimulation();
    });

    test('a claim clears pending even when the source is still high', () async {
      final d = await _start(32, 8, 1);
      await d.write(_pri + 2 * 4, 1);
      await d.write(_en, 1 << 2);
      d.srcs[2].inject(1);
      await d.idle(3);
      expect(await d.read(_pend), 1 << 2);
      expect(await d.read(_claim), 2);
      expect(await d.read(_pend), 0);
      await d.idle(3);
      expect(await d.read(_pend), 0);
      await d.write(_claim, 2);
      await d.idle(3);
      expect(await d.read(_pend), 1 << 2, reason: 'level is still high');
      await Simulator.endSimulation();
    });

    for (final (name, ctxAddr, id) in [
      ('a context with the source disabled', 0x1000, 3),
      ('ID 0', 0, 0),
      ('the ID after the last source', 0, 8),
      ('an ID that wraps to the source', 0, 0x103),
      ('an ID with a high bit set', 0, 0x80000003),
    ]) {
      test('a complete from $name does nothing', () async {
        final d = await _start(32, 8, 2);
        await d.write(_pri + 3 * 4, 1);
        await d.write(_en, 1 << 3);
        d.srcs[3].inject(1);
        await d.idle(3);
        expect(await d.read(_claim), 3);
        await d.write(_claim + ctxAddr, id);
        await d.idle(4);
        expect(await d.read(_claim), 0);
        await d.write(_claim, 3);
        await d.idle(3);
        expect(await d.read(_claim), 3, reason: 'the real complete works');
        await Simulator.endSimulation();
      });
    }

    test('source 0 is never pending', () async {
      final d = await _start(32, 8, 1);
      await d.write(_pri, 7);
      await d.write(_en, 1);
      d.srcs[0].inject(1);
      await d.idle(4);
      expect(await d.read(_pend), 0);
      expect(d.irq(0), 0);
      expect(await d.read(_claim), 0);
      await Simulator.endSimulation();
    });

    test('a complete needs a selected byte of the source ID', () async {
      final d = await _start(32, 8, 1);
      await d.write(_pri + 3 * 4, 1);
      await d.write(_en, 1 << 3);
      d.srcs[3].inject(1);
      await d.idle(3);
      expect(await d.read(_claim), 3);
      await d.write(_claim, 3, sel: 0xe);
      await d.idle(3);
      expect(await d.read(_pend), 0, reason: 'still claimed');
      await d.write(_claim, 3, sel: 0x1);
      await d.idle(3);
      expect(await d.read(_pend), 1 << 3);
      await Simulator.endSimulation();
    });

    test('each context has its own threshold and enable', () async {
      final d = await _start(32, 8, 2);
      await d.write(_pri + 1 * 4, 2);
      await d.write(_pri + 2 * 4, 5);
      await d.write(_en, 0x6);
      await d.write(_en + 0x80, 0x6);
      await d.write(_thr + 0x1000, 3);
      d.srcs[1].inject(1);
      d.srcs[2].inject(1);
      await d.idle(3);
      expect(await d.read(_claim + 0x1000), 2);
      expect(await d.read(_claim + 0x1000), 0);
      expect(await d.read(_claim), 1, reason: 'source 2 is already claimed');
      expect(await d.read(_claim), 0);
      await Simulator.endSimulation();
    });

    test(
      'the timing of ext_irq with a claim, a complete and a threshold',
      () async {
        final d = await _start(32, 8, 1);
        await d.write(_pri + 1 * 4, 2);
        await d.write(_en, 0x2);
        d.srcs[1].inject(1);
        await d.idle(1);
        d.srcs[1].inject(0);
        await d.idle(3);
        await d.write(_thr, 2);
        await d.idle(3);
        await d.write(_thr, 0);
        await d.idle(3);
        await d.read(_claim);
        await d.idle(3);
        await d.write(_claim, 1);
        await d.idle(3);
        d.srcs[1].inject(1);
        await d.idle(1);
        d.srcs[1].inject(0);
        await d.idle(3);
        await d.write(_en, 0);
        await d.idle(3);
        await d.write(_en, 2);
        await d.idle(3);
        await d.write(_pri + 1 * 4, 0);
        await d.idle(3);
        expect(d.trace, [
          'irq0=1@8',
          'irq0=0@12',
          'irq0=1@17',
          'irq0=0@22',
          'irq0=1@32',
          'irq0=0@36',
          'irq0=1@41',
          'irq0=0@46',
        ]);
        await Simulator.endSimulation();
      },
    );

    for (final off in [-1, 0, 1]) {
      test('a pulse $off clocks from a claim read', () async {
        final d = await _start(32, 8, 1);
        await d.write(_pri + 4 * 4, 1);
        await d.write(_en, 1 << 4);
        final id = await d.withPulse(() => d.read(_claim), 4, off);
        await d.idle(3);
        final next = await d.read(_claim);
        final want = {
          -1: ('4 then 0', ['irq0=1@9', 'irq0=0@10']),
          0: ('0 then 4', ['irq0=1@10', 'irq0=0@15']),
          1: ('0 then 4', ['irq0=1@11', 'irq0=0@15']),
        }[off]!;
        expect('$id then $next', want.$1);
        expect(d.trace, want.$2);
        await Simulator.endSimulation();
      });

      test('a pulse $off clocks from a complete', () async {
        final d = await _start(32, 8, 1);
        await d.write(_pri + 3 * 4, 1);
        await d.write(_en, 1 << 3);
        d.srcs[3].inject(1);
        await d.idle(1);
        d.srcs[3].inject(0);
        await d.idle(3);
        expect(await d.read(_claim), 3);
        await d.idle(3);
        await d.withPulse(
          () async {
            await d.write(_claim, 3);
            return 0;
          },
          3,
          off,
        );
        await d.idle(3);
        final id = await d.read(_claim);
        // A pulse sampled on or before the complete clock reaches a source
        // that is still claimed and is not kept.
        final want = {
          -1: (0, ['irq0=1@8', 'irq0=0@12']),
          0: (0, ['irq0=1@8', 'irq0=0@12']),
          1: (3, ['irq0=1@8', 'irq0=0@12', 'irq0=1@20', 'irq0=0@24']),
        }[off]!;
        expect(id, want.$1);
        expect(d.trace, want.$2);
        await Simulator.endSimulation();
      });

      test('a pulse $off clocks from a complete that is not claimed', () async {
        final d = await _start(32, 8, 1);
        await d.write(_pri + 3 * 4, 1);
        await d.write(_en, 1 << 3);
        await d.withPulse(
          () async {
            await d.write(_claim, 3);
            return 0;
          },
          3,
          off,
        );
        await d.idle(3);
        final id = await d.read(_claim);
        final want = {
          -1: (3, ['irq0=1@9', 'irq0=0@15']),
          0: (3, ['irq0=1@10', 'irq0=0@15']),
          1: (3, ['irq0=1@11', 'irq0=0@15']),
        }[off]!;
        expect(id, want.$1);
        expect(d.trace, want.$2);
        await Simulator.endSimulation();
      });
    }

    test('a source above 31 is enabled, pending and claimed', () async {
      final d = await _start(32, 40, 1);
      await d.write(_pri + 35 * 4, 1);
      await d.write(_en + 4, 1 << 3);
      expect(await d.read(_en + 4), 1 << 3);
      await d.write(_en + 4, 0xffffffff);
      expect(await d.read(_en + 4), 0xff, reason: 'only sources 32 to 39');
      await d.write(_en + 4, 1 << 3);
      d.srcs[35].inject(1);
      await d.idle(3);
      expect(await d.read(_pend + 4), 1 << 3);
      expect(await d.read(_pend), 0);
      expect(d.irq(0), 1);
      expect(await d.read(_claim), 35);
      expect(await d.read(_claim), 0);
      expect(await d.read(_pend + 4), 0);
      await d.write(_claim, 35);
      await d.idle(3);
      expect(await d.read(_pend + 4), 1 << 3, reason: 'the level is high');
      expect(await d.read(_claim), 35);
      await Simulator.endSimulation();
    });

    test('a complete of a source in the second full word re-arms it', () async {
      final d = await _start(32, 64, 1);
      await d.write(_pri + 60 * 4, 1);
      await d.write(_en + 4, 1 << 28);
      d.srcs[60].inject(1);
      await d.idle(3);
      expect(await d.read(_claim), 60);
      expect(await d.read(_pend + 4), 0);
      await d.write(_claim, 60);
      await d.idle(3);
      expect(await d.read(_pend + 4), 1 << 28);
      expect(await d.read(_claim), 60);
      await Simulator.endSimulation();
    });
  });
}
