/// Late inputs and the reset handshake of [HarborCdcFifo] on single port SRAM
/// macros get to the flops through short paths.
library;

import 'dart:math';

import 'package:harbor/harbor.dart';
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
    while (f.signals.any((s) => s.name == 'cross${k}_rd_any')) {
      expect(coneSources(f, fifoSignal(f, 'sram_in_ok$k')), {
        'cross${k}_rd_any',
        'sram_block_reg',
        'rd_reset',
      });
      k++;
    }
    expect(k, greaterThan(0));

    // The flop has the value of the compare on each read clock.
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
        final any = fifoSignal(f, 'cross${j}_rd_any').value.toInt();
        final count = fifoSignal(f, 'cross${j}_rcount').value.toInt();
        if (any != (count == 0 ? 0 : 1)) {
          errors.add('read clock $i lane $j: rd_any $any, count $count');
        }
        high += any;
      }
    }
    await Simulator.endSimulation();
    expect(errors, isEmpty);
    expect(high, greaterThan(100), reason: 'the lanes never fill');
  });
}
