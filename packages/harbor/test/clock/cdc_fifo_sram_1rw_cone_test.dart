/// Late inputs and the reset handshake of [HarborCdcFifo] on single port SRAM
/// macros get to the flops through short paths.
library;

import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/clock/cdc_sram_1rw.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'cdc_fifo_sram_1rw_harness.dart';

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  const shapes = [
    (HarborCdcSramClock.write, 8, 2048),
    (HarborCdcSramClock.write, 8, 256),
    (HarborCdcSramClock.read, 32, 128),
  ];

  for (final (clock, w, d) in shapes) {
    test('the pop only selects the next rd_push_left, $w x $d on '
        '${clock.name}', () async {
      final dut = await buildDut(dataWidth: w, depth: d, clock: clock);
      final f = dut.fifo;
      for (final name in ['rd_push_left_hold', 'rd_push_left_pop']) {
        expect(coneSources(f, fifoSignal(f, name)), {
          'rd_push_seen',
          'rd_pop_count',
        }, reason: name);
      }
      // The two results go into AND gates with the pop, then into an OR.
      final next = fifoSignal(f, 'rd_push_left_next');
      expect(next.srcConnection!.parentModule, isA<Or2Gate>());
    });

    test('the reset handshake gets to the macro side through two flops, '
        '$w x $d on ${clock.name}', () async {
      final dut = await buildDut(dataWidth: w, depth: d, clock: clock);
      final f = dut.fifo;
      final mReset = clock == HarborCdcSramClock.write
          ? 'wr_reset'
          : 'rd_reset';
      for (final side in ['sram', 'peer']) {
        expect(coneSources(f, fifoSignal(f, '${side}_clear')), {
          '${side}_clear',
        });
      }
      expect(coneSources(f, fifoSignal(f, 'sram_block')), {
        mReset,
        'sram_block_reg',
      });
      const handshake = {
        'sram_rst_req',
        'sram_rst_ack_sync',
        'sram_rst_peer_sync',
        'sram_clear',
      };
      for (final name in ['sram_fetch', 'sram_flush', 'rd_fall']) {
        expect(
          coneSources(f, fifoSignal(f, name)).intersection(handshake),
          isEmpty,
          reason: name,
        );
      }
      // Only the reset input goes from the blocked state to the decisions.
      for (final name in ['sram_fetch', 'sram_flush', 'sram_bypass_n']) {
        expect(
          coneSources(f, fifoSignal(f, name)),
          isNot(contains('sram_block_reg')),
          reason: name,
        );
      }
      if (clock == HarborCdcSramClock.write) {
        expect(coneSources(f, fifoSignal(f, 'sram_room_ok0')), {
          'sram_room_idle0',
          'sram_room_step0',
          'sram_bypass_q0',
          'sram_land_mask1',
          'wr_reset',
        });
      }
    });
  }

  test('the cross lanes give the macros a flop for each lane with entries, '
      'macros on read', () async {
    final dut = await buildDut(
      dataWidth: 32,
      depth: 128,
      clock: HarborCdcSramClock.read,
    );
    final f = dut.fifo;
    var k = 0;
    while (f.signals.any((s) => s.name == 'sram_in_ok_reg$k')) {
      expect(coneSources(f, fifoSignal(f, 'sram_in_ok$k')), {
        'sram_in_ok_reg$k',
        'rd_reset',
      });
      k++;
    }
    expect(k, greaterThan(0));

    // The flop has the value of the compare less the blocked state on each
    // read clock.
    await startSim(1 << 50);
    await resetDut(dut);
    final rng = Random(5);
    final errors = <String>[];
    var high = 0;
    for (var i = 0; i < 4000 && errors.length < 4; i++) {
      await dut.rdClk.nextNegedge;
      if (i % 500 == 0) {
        dut.wrEn.inject(rng.nextInt(2));
        dut.rdEn.inject(rng.nextInt(2));
      }
      dut.wrData.inject(rng.nextInt(1 << 30));
      if (rng.nextInt(800) == 0) {
        dut.rdReset.inject(1);
      } else {
        dut.rdReset.inject(0);
      }
      for (var j = 0; j < k; j++) {
        final any = fifoSignal(f, 'sram_in_ok_reg$j').value.toInt();
        final count = fifoSignal(f, 'cross${j}_rcount').value.toInt();
        final block = fifoSignal(f, 'sram_block_reg').value.toInt();
        if (any != (count != 0 && block == 0 ? 1 : 0)) {
          errors.add(
            'read clock $i lane $j: in_ok $any, count $count, block $block',
          );
        }
        high += any;
      }
    }
    await Simulator.endSimulation();
    expect(errors, isEmpty);
    expect(high, greaterThan(100), reason: 'the lanes never fill');
  });

  for (final (wrPeriod, rdPeriod) in [
    (mhz48, mhz50),
    (mhz50, 3 * mhz48),
    (3 * mhz50, mhz48),
  ]) {
    test('the room flops give the compare less the blocked state on each '
        'write clock, $wrPeriod and $rdPeriod, macros on write', () async {
      final dut = await buildDut(
        dataWidth: 8,
        depth: 256,
        clock: HarborCdcSramClock.write,
        wrPeriod: wrPeriod,
        rdPeriod: rdPeriod,
      );
      final f = dut.fifo;
      var k = 0;
      while (f.signals.any((s) => s.name == 'sram_room_idle$k')) {
        k++;
      }
      expect(k, greaterThan(0));
      final (laneDepth, _) = HarborCdcSram1rw.laneDepths(
        pack: k,
        macroOnWrite: true,
      );

      await startSim(1 << 50);
      await resetDut(dut);
      final rng = Random(wrPeriod);
      final errors = <String>[];
      var blocked = 0;
      var open = 0;
      var full = 0;
      final idle = List.filled(k, 0);
      final step = List.filled(k, 0);
      int sig(String name) => fifoSignal(f, name).value.toInt();
      for (var i = 0; i < 3000 && errors.length < 4; i++) {
        await dut.wrClk.nextNegedge;
        final clear = sig('sram_clear');
        final block = sig('sram_block_reg');
        final reset = dut.wrReset.value.toInt();
        for (var j = 0; j < k; j++) {
          // The room before the change was the compare of the same clock
          // less the reset and the blocked state.
          final pick =
              sig('sram_bypass_q$j') | (sig('sram_land_mask1') >> j & 1);
          final want = (pick == 1 ? step[j] : idle[j]) & ~reset & ~block & 1;
          final got = sig('sram_room_ok$j');
          if (i > 0 && got != want) {
            errors.add(
              'write clock $i lane $j: room_ok $got, want $want, '
              'block $block, reset $reset',
            );
          }
          blocked += block;
          open += got;
          final held = sig('sram_held$j');
          full += held >= laneDepth ? 1 : 0;
          idle[j] = clear == 0 && held < laneDepth ? 1 : 0;
          step[j] = clear == 0 && held < laneDepth - 1 ? 1 : 0;
        }
        if (i % 400 == 0) {
          dut.wrEn.inject(rng.nextInt(4) == 0 ? 0 : 1);
          dut.rdEn.inject(rng.nextInt(2));
        }
        dut.wrData.inject(rng.nextInt(256));
        dut.wrReset.inject(rng.nextInt(700) == 0 ? 1 : 0);
        dut.rdReset.inject(rng.nextInt(900) == 0 ? 1 : 0);
      }
      await Simulator.endSimulation();
      expect(errors, isEmpty);
      expect(blocked, greaterThan(0), reason: 'the reset never blocks');
      expect(open, greaterThan(100), reason: 'the lanes never take data');
      expect(full, greaterThan(0), reason: 'the lanes never fill');
    });
  }
}
