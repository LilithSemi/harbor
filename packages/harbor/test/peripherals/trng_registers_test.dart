import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';

const _seed = 0xC0FFEE;

int _next(int state) {
  var x = state & 0xFFFFFFFF;
  x ^= (x << 13) & 0xFFFFFFFF;
  x ^= x >> 17;
  x ^= (x << 5) & 0xFFFFFFFF;
  return x & 0xFFFFFFFF;
}

class _Dut {
  final HarborTrng trng;
  final Logic clk;
  final Logic reset;
  final RegBus bus;
  _Dut(this.trng, this.clk, this.reset, this.bus);
}

// The bench drives noise from a bit that flips on every clock, so the health
// tests stay quiet. A constant noise bit makes them fail.
Future<_Dut> _build(int width, {bool stuck = false}) async {
  final trng = HarborTrng(
    const HarborTrngConfig(baseAddress: 0x40000000, seed: _seed),
    busDataWidth: width,
  );
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  trng.input('clk').srcConnection! <= clk;
  trng.input('reset').srcConnection! <= reset;
  final toggle = Logic(name: 'toggle');
  toggle <= flop(clk, ~toggle, reset: reset, resetValue: 0);
  trng.input('noise').srcConnection! <= (stuck ? Const(0) : toggle);
  final bus = RegBus.attach(trng, clk);
  await trng.build();
  return _Dut(trng, clk, reset, bus);
}

Future<_Dut> _start(int width, {bool stuck = false}) async {
  final d = await _build(width, stuck: stuck);
  d.reset.inject(1);
  d.bus.idle();
  Simulator.setMaxSimTime(2000000);
  unawaited(Simulator.run());
  await d.clk.nextPosedge;
  await d.clk.nextPosedge;
  d.reset.inject(0);
  await d.clk.nextPosedge;
  return d;
}

void main() {
  tearDown(() async => Simulator.reset());

  // The port is 32 bits of register data on a 32-bit or a 64-bit bus, so the
  // walk runs on both widths. The walk on the decode before the register
  // block gave 2 clocks for each Wishbone access and no err.
  for (final width in [32, 64]) {
    test('the trng matches its map on a $width-bit bus', () async {
      final d = await _build(width);
      final walk = RegisterWalk(
        harborTrngRegisters(dataWidth: width),
        d.bus,
        clk: d.clk,
        skip: {'RAND'},
        liveReset: {'STATUS.READY': 1, 'STATUS.HEALTH_FAIL': 0},
      );
      await walk.start(d.reset);
      await walk.run();
      final keys = {'STATUS', 'hole'};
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

  for (final width in [32, 64]) {
    final status = width == 64 ? 0x08 : 0x04;
    group('trng side effects on a $width-bit bus', () {
      test('RAND reads the seed stream and each read advances it', () async {
        final d = await _start(width);
        var golden = _seed;
        final seen = <int>{};
        for (var i = 0; i < 6; i++) {
          final v = await d.bus.read(0x00);
          expect(v, golden, reason: 'word $i');
          seen.add(v);
          golden = _next(golden);
        }
        expect(seen.length, 6);
        await Simulator.endSimulation();
      });

      test('a read of STATUS does not advance RAND', () async {
        final d = await _start(width);
        await d.bus.read(status);
        await d.bus.read(status);
        expect(await d.bus.read(0x00), _seed);
        await Simulator.endSimulation();
      });

      test('a write to RAND does not advance it', () async {
        final d = await _start(width);
        await d.bus.write(0x00, 0xffffffff);
        await d.bus.write(0x00, 0x12345678, sel: 0x0);
        expect(await d.bus.read(0x00), _seed);
        expect(await d.bus.read(0x00), _next(_seed));
        await Simulator.endSimulation();
      });

      test('a read with no byte selected does not advance RAND', () async {
        final d = await _start(width);
        await d.bus.read(0x00, sel: 0x0);
        expect(await d.bus.read(0x00), _seed);
        await Simulator.endSimulation();
      });

      test('every lane of RAND advances and returns the word', () async {
        final d = await _start(width);
        var golden = _seed;
        for (final sel in [0x1, 0x2, 0x4, 0x8, 0xf]) {
          final v = await d.bus.read(0x00, sel: sel);
          expect(v, golden, reason: 'sel $sel');
          golden = _next(golden);
        }
        await Simulator.endSimulation();
      });

      test('STATUS reads READY and sets HEALTH_FAIL for stuck noise', () async {
        final good = await _start(width);
        for (var i = 0; i < 1100; i++) {
          await good.clk.nextPosedge;
        }
        expect(await good.bus.read(status), 0x1);
        await Simulator.endSimulation();
        await Simulator.reset();
        final bad = await _start(width, stuck: true);
        for (var i = 0; i < 1100; i++) {
          await bad.clk.nextPosedge;
        }
        expect(await bad.bus.read(status), 0x3);
        await Simulator.endSimulation();
      });
    });
  }

  test(
    'a read of the padding lane does not advance RAND on a 64-bit bus',
    () async {
      final d = await _start(64);
      final before = await d.bus.read(0x00, sel: 0x0f);
      final pad = await d.bus.read(0x00, sel: 0xf0);
      expect(pad, _next(before), reason: 'the data is the current word');
      expect(await d.bus.read(0x00, sel: 0x0f), _next(before));
      await Simulator.endSimulation();
    },
  );

  rejectTests();

  test('the map moves STATUS with the bus width', () {
    expect(harborTrngRegisters(dataWidth: 32).register('STATUS').offset, 0x4);
    expect(harborTrngRegisters(dataWidth: 64).register('STATUS').offset, 0x8);
    for (final w in [32, 64]) {
      expect(harborTrngRegisters(dataWidth: w).check(), isEmpty);
    }
  });

  group('trng svd', () {
    test('the peripheral carries the register map', () {
      for (final w in [32, 64]) {
        final trng = HarborTrng(
          const HarborTrngConfig(baseAddress: 0x40000000, seed: _seed),
          busDataWidth: w,
        );
        final svd = trng.svdPeripheral;
        expect(svd.name, 'TRNG');
        expect(svd.baseAddress, 0x40000000);
        expect(svd.size, 0x1000);
        expect(svd.registers!.registers.map((r) => r.name), ['RAND', 'STATUS']);
        expect(svd.registers!.register('STATUS').offset, w == 64 ? 8 : 4);
      }
    });

    test('a SoC with a TRNG lists it in the SVD', () {
      final soc = HarborSoC(name: 'TestSoC', compatible: 'test,soc-v1');
      soc.addPeripheral(
        HarborTrng(const HarborTrngConfig(baseAddress: 0x40000000)),
      );
      final svd = soc.generateSvd();
      expect(svd, contains('<name>TRNG</name>'));
      expect(svd, contains('<baseAddress>0x40000000</baseAddress>'));
      for (final n in ['RAND', 'STATUS', 'VALUE', 'READY', 'HEALTH_FAIL']) {
        expect(svd, contains('<name>$n</name>'), reason: n);
      }
    });
  });
}

void rejectTests() {
  test('a bus that is not 32 or 64 bits wide is rejected', () {
    for (final width in [16, 48, 128]) {
      expect(
        () => HarborTrng(
          const HarborTrngConfig(baseAddress: 0x40000000),
          busDataWidth: width,
        ),
        throwsArgumentError,
      );
    }
  });
}
