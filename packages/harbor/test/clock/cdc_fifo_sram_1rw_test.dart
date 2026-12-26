/// Tests of [HarborCdcFifo] with `blockRam` on a PDK that has only single
/// port SRAM macros, where [HarborCdcFifo.sramClock] names the macro clock.
library;

import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import 'cdc_fifo_sram_1rw_harness.dart';

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('selection', () {
    test('gf180 without sramClock refuses and names the option', () {
      expect(
        () => HarborCdcFifo(
          dataWidth: 8,
          depth: 2048,
          target: gf180,
          blockRam: true,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('needs sramClock'),
              contains('one clock pin'),
              contains('8x64 1rw, 8x128 1rw, 8x256 1rw, 8x512 1rw'),
            ),
          ),
        ),
      );
    });

    test('gf180 8x2048 packs 4 entries in four 8x512 macros', () {
      final f = HarborCdcFifo(
        dataWidth: 8,
        depth: 2048,
        target: gf180,
        blockRam: true,
        sramClock: HarborCdcSramClock.write,
      );
      expect(f.usesBlockRam, isTrue);
      expect(f.sramMacro.toString(), '8x512 1rw');
      expect(f.sramPack, 4);
      expect(f.sramMacroCount, 4);
      expect(
        f.definitionName,
        'HarborCdcFifo_8w2048d_sram_1rw_write_m1_gf180mcu_fd_ip_sram',
      );
    });

    test('the margin changes the definition name', () {
      HarborCdcFifo make(int margin) => HarborCdcFifo(
        dataWidth: 8,
        depth: 2048,
        almostFullMargin: margin,
        target: gf180,
        blockRam: true,
        sramClock: HarborCdcSramClock.write,
      );
      expect(make(128).definitionName, isNot(make(1).definitionName));
      expect(make(2048).definitionName, endsWith('_m2048_gf180mcu_fd_ip_sram'));
    });

    test('gf180 32x128 keeps 1 entry in four 8x128 macros', () {
      final f = HarborCdcFifo(
        dataWidth: 32,
        depth: 128,
        target: gf180,
        blockRam: true,
        sramClock: HarborCdcSramClock.read,
      );
      expect(f.sramMacro.toString(), '8x128 1rw');
      expect(f.sramPack, 1);
      expect(f.sramMacroCount, 4);
    });

    test('sky130 ignores sramClock', () {
      final f = HarborCdcFifo(
        dataWidth: 8,
        depth: 2048,
        target: sky130,
        blockRam: true,
        sramClock: HarborCdcSramClock.read,
      );
      expect(f.sramMacro.toString(), '8x1024 1rw1r');
      expect(f.sramPack, 1);
      expect(f.definitionName, 'HarborCdcFifo_8w2048d_sram');
    });

    test('8x2048 emits four macro leaves with the bit write mask', () async {
      final f = HarborCdcFifo(
        dataWidth: 8,
        depth: 2048,
        target: gf180,
        blockRam: true,
        sramClock: HarborCdcSramClock.write,
      );
      final sv = await emitSv(f);
      final leaves = [
        for (final m in f.subModules)
          if (m is BridgeModule && m.isSystemVerilogLeaf) m.definitionName,
      ];
      expect(leaves, List.filled(4, 'gf180mcu_fd_ip_sram__sram512x8m8wm1'));
      for (var c = 0; c < 4; c++) {
        expect(
          sv,
          contains('gf180mcu_fd_ip_sram__sram512x8m8wm1  storage_0_$c'),
        );
      }
      expect(sv, contains('.WEN('));
      expect(sv, contains('.GWEN('));
      expect(sv, isNot(contains('module gf180mcu_fd_ip_sram')));
    });
  });

  group('pinned output of the other storage kinds', () {
    final asic = Sky130Provider(pdkRoot: '/pdk/sky130A');
    const ecp5 = HarborFpgaTarget.ecp5(
      device: 'lfe5u-25f',
      package: 'CABGA381',
    );
    final cases = <String, (String, HarborCdcFifo Function())>{
      'sky130 8x2048': (
        '4b62b25d0765516c',
        () => HarborCdcFifo(
          dataWidth: 8,
          depth: 2048,
          blockRam: true,
          target: HarborAsicTarget(provider: asic, topCell: 'top'),
        ),
      ),
      'sky130 8x2048 with sramClock': (
        '4b62b25d0765516c',
        () => HarborCdcFifo(
          dataWidth: 8,
          depth: 2048,
          blockRam: true,
          sramClock: HarborCdcSramClock.write,
          target: HarborAsicTarget(provider: asic, topCell: 'top'),
        ),
      ),
      'sky130 40x32': (
        '1b4b3a047d9ba2cb',
        () => HarborCdcFifo(
          dataWidth: 40,
          depth: 32,
          blockRam: true,
          target: HarborAsicTarget(provider: asic, topCell: 'top'),
        ),
      ),
      'ecp5 block RAM 32x128': (
        'd1b22e396343f2ce',
        () => HarborCdcFifo(
          dataWidth: 32,
          depth: 128,
          blockRam: true,
          target: ecp5,
        ),
      ),
      'ecp5 flops 32x8': (
        'a8ed5fdb4a852ad9',
        () => HarborCdcFifo(dataWidth: 32, depth: 8, target: ecp5),
      ),
      'gf180 flops 8x16': (
        '0a6920f9fd27d3d1',
        () => HarborCdcFifo(dataWidth: 8, depth: 16, target: gf180),
      ),
      'no target 32x8': (
        'a8ed5fdb4a852ad9',
        () => HarborCdcFifo(dataWidth: 32, depth: 8),
      ),
      'no target with blockRam 8x16': (
        '0a6920f9fd27d3d1',
        () => HarborCdcFifo(dataWidth: 8, depth: 16, blockRam: true),
      ),
    };
    for (final MapEntry(key: name, value: (want, make)) in cases.entries) {
      test(name, () async {
        expect(svHash(await emitSv(make())), want);
      });
    }
  });

  for (final (clock, w, d) in [
    (HarborCdcSramClock.write, 8, 2048),
    (HarborCdcSramClock.read, 32, 128),
  ]) {
    group('$w x $d macros on ${clock.name}', () {
      for (final (wr, rd) in [
        (mhz48, mhz50),
        (mhz50, mhz48),
        (1000, 2618),
        (2618, 1000),
        (1300, 1300),
      ]) {
        test('random traffic wr $wr rd $rd', () async {
          final dut = await buildDut(
            dataWidth: w,
            depth: d,
            clock: clock,
            wrPeriod: wr,
            rdPeriod: rd,
          );
          await startSim(200000000);
          await resetDut(dut);
          final s = CdcStream(dut);
          final rng = Random(wr * 7 + rd + w);
          for (var burst = 0; burst < 3; burst++) {
            await Future.wait([
              s.write(250, rate: 0.2 + rng.nextDouble() * 0.8, rng: rng),
              s.read(250, rate: 0.2 + rng.nextDouble() * 0.8, rng: rng),
            ]);
          }
          s.check();
          await Simulator.endSimulation();
        });
      }

      test('fills, refuses, and drains in order', () async {
        final dut = await buildDut(dataWidth: w, depth: d, clock: clock);
        await startSim(200000000);
        await resetDut(dut);
        final s = CdcStream(dut);
        await s.write(d + 400, tries: d + 600);
        expect(s.words.length, greaterThanOrEqualTo(d));
        expect(dut.full, isTrue);
        expect(dut.almostFull, isTrue);
        await s.read(s.words.length);
        s.check();
        await cycles(dut.wrClk, 8);
        expect(dut.empty, isTrue);
        expect(dut.full, isFalse);
        await Simulator.endSimulation();
      });

      test('a 400 kHz read clock', () async {
        final dut = await buildDut(
          dataWidth: w,
          depth: d,
          clock: clock,
          rdPeriod: 250000,
        );
        await startSim(400000000);
        await resetDut(dut);
        final s = CdcStream(dut);
        final rng = Random(400);
        await Future.wait([
          s.write(60, rate: 0.5, rng: rng),
          s.read(60, rate: 0.7, rng: rng, idleLimit: 40),
        ]);
        s.check();
        await Simulator.endSimulation();
      });

      test('the other clock stops mid stream and starts again', () async {
        final dut = await buildDut(dataWidth: w, depth: d, clock: clock);
        final other = clock == HarborCdcSramClock.write
            ? (dut.rdFree, dut.rdRun)
            : (dut.wrFree, dut.wrRun);
        await startSim(400000000);
        await resetDut(dut);
        final s = CdcStream(dut);
        final rng = Random(9);
        var stop = true;
        Future<void> toggler() async {
          for (var i = 0; i < 12 && stop; i++) {
            await cycles(dut.wrFree, 37 + rng.nextInt(200));
            await gateClock(other.$1, other.$2, false);
            await cycles(dut.wrFree, 20 + rng.nextInt(300));
            await gateClock(other.$1, other.$2, true);
          }
        }

        await Future.wait([
          toggler(),
          s.write(800, rate: 0.9, rng: rng),
          s.read(800, rate: 0.9, rng: rng, idleLimit: 4000),
        ]);
        stop = false;
        s.check();
        await Simulator.endSimulation();
      });

      test('the other side resets while the macro side runs', () async {
        final dut = await buildDut(dataWidth: w, depth: d, clock: clock);
        await startSim(400000000);
        await resetDut(dut);
        final s = CdcStream(dut);
        await Future.wait([s.write(200), s.read(100)]);
        s.check();

        // Reset the other side while the writer pushes when it can.
        final otherReset = clock == HarborCdcSramClock.write
            ? dut.rdReset
            : dut.wrReset;
        final otherClk = clock == HarborCdcSramClock.write
            ? dut.rdClk
            : dut.wrClk;
        final kept = <int>[];
        var resetting = true;
        var sawBlock = false;
        var n = 0;
        Future<void> writer() async {
          while (resetting || kept.length < 100) {
            await dut.wrClk.nextNegedge;
            final full = dut.full;
            if (resetting && full) {
              sawBlock = true;
              kept.clear();
            }
            final v = (n * 2654435761 + 7) & dut.mask;
            dut.wrData.inject(v);
            dut.wrEn.inject(1);
            await dut.wrClk.nextPosedge;
            if (!full) {
              kept.add(v);
              n++;
            }
          }
          await dut.wrClk.nextNegedge;
          dut.wrEn.inject(0);
        }

        Future<void> resetter() async {
          await cycles(otherClk, 5);
          await otherClk.nextNegedge;
          otherReset.inject(1);
          await cycles(otherClk, 40);
          await otherClk.nextNegedge;
          otherReset.inject(0);
          await waitUntil(dut.wrClk, () => !dut.full, 'the end of the reset');
          resetting = false;
        }

        await Future.wait([writer(), resetter()]);
        expect(sawBlock, isTrue);
        // The reader takes every kept word in order, and no other word.
        final got = <int>[];
        var idle = 0;
        while (got.length < kept.length && idle < 400) {
          await dut.rdClk.nextNegedge;
          if (dut.empty) {
            dut.rdEn.inject(0);
            idle++;
          } else {
            idle = 0;
            got.add(dut.fifo.output('rd_data').value.toInt());
            dut.rdEn.inject(1);
          }
          await dut.rdClk.nextPosedge;
        }
        await dut.rdClk.nextNegedge;
        dut.rdEn.inject(0);
        expect(got, kept);
        await cycles(dut.rdClk, 20);
        expect(dut.empty, isTrue);
        await Simulator.endSimulation();
      });

      test('the macro side resets, no old word comes out after', () async {
        final dut = await buildDut(dataWidth: w, depth: d, clock: clock);
        final onWrite = clock == HarborCdcSramClock.write;
        final (mClk, mReset) = onWrite
            ? (dut.wrClk, dut.wrReset)
            : (dut.rdClk, dut.rdReset);
        await startSim(400000000);
        await resetDut(dut);
        final old = CdcStream(dut);
        await old.write(40);
        await cycles(dut.rdClk, 30);
        await mClk.nextNegedge;
        mReset.inject(1);
        await cycles(mClk, 10);
        await mClk.nextNegedge;
        mReset.inject(0);
        await waitUntil(dut.wrClk, () => !dut.full, 'the end of the reset');
        await cycles(dut.rdClk, 20);
        expect(dut.empty, isTrue);
        final s = CdcStream(dut, seed: 77);
        await Future.wait([
          s.write(200, rate: 0.7, rng: Random(3)),
          s.read(200),
        ]);
        s.check();
        await Simulator.endSimulation();
      });

      test('the macro side resets while the other clock is stopped', () async {
        final dut = await buildDut(dataWidth: w, depth: d, clock: clock);
        final onWrite = clock == HarborCdcSramClock.write;
        final (mClk, mReset) = onWrite
            ? (dut.wrClk, dut.wrReset)
            : (dut.rdClk, dut.rdReset);
        final (oFree, oRun) = onWrite
            ? (dut.rdFree, dut.rdRun)
            : (dut.wrFree, dut.wrRun);
        await startSim(400000000);
        await resetDut(dut);
        await CdcStream(dut).write(30);
        await cycles(dut.rdClk, 30);
        await gateClock(oFree, oRun, false);
        await mClk.nextNegedge;
        mReset.inject(1);
        await cycles(mClk, 10);
        await mClk.nextNegedge;
        mReset.inject(0);
        // The macro side stays blocked while the other clock is stopped.
        await cycles(mClk, 60);
        expect(onWrite ? dut.full : dut.empty, isTrue);
        await gateClock(oFree, oRun, true);
        await waitUntil(dut.wrClk, () => !dut.full, 'the end of the reset');
        await cycles(dut.rdClk, 20);
        expect(dut.empty, isTrue);
        final s = CdcStream(dut, seed: 91);
        await Future.wait([s.write(150), s.read(150)]);
        s.check();
        await Simulator.endSimulation();
      });

      test('the other side resets while its clock is stopped', () async {
        final dut = await buildDut(dataWidth: w, depth: d, clock: clock);
        final onWrite = clock == HarborCdcSramClock.write;
        final (oClk, oFree, oRun, oReset) = onWrite
            ? (dut.rdClk, dut.rdFree, dut.rdRun, dut.rdReset)
            : (dut.wrClk, dut.wrFree, dut.wrRun, dut.wrReset);
        await startSim(400000000);
        await resetDut(dut);
        await CdcStream(dut).write(30);
        await cycles(dut.rdClk, 30);
        await gateClock(oFree, oRun, false);
        oReset.inject(1);
        await cycles(dut.wrFree, 80);
        await gateClock(oFree, oRun, true);
        await cycles(oClk, 10);
        await oClk.nextNegedge;
        oReset.inject(0);
        await waitUntil(dut.wrClk, () => !dut.full, 'the end of the reset');
        await cycles(dut.rdClk, 20);
        expect(dut.empty, isTrue);
        final s = CdcStream(dut, seed: 55);
        await Future.wait([s.write(150), s.read(150)]);
        s.check();
        await Simulator.endSimulation();
      });
    });
  }
}
