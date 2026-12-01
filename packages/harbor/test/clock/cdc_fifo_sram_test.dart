/// Tests of [HarborCdcFifo] with `blockRam` on an ASIC target, where PDK SRAM
/// macros hold the storage. The write port writes on `wr_clk` and the read
/// port reads on `rd_clk`.
library;

import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

final _sky130 = HarborAsicTarget(
  provider: Sky130Provider(pdkRoot: '/pdk/sky130A'),
  topCell: 'top',
);

final _gf180 = HarborAsicTarget(
  provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
  topCell: 'top',
);

class _Dut {
  final HarborCdcFifo fifo;
  final Logic wrClk;
  final Logic rdClk;
  final Logic wrReset;
  final Logic rdReset;
  final Logic wrData;
  final Logic wrEn;
  final Logic rdEn;

  _Dut(
    this.fifo,
    this.wrClk,
    this.rdClk,
    this.wrReset,
    this.rdReset,
    this.wrData,
    this.wrEn,
    this.rdEn,
  );

  bool get empty => fifo.output('rd_empty').value.toInt() == 1;
  bool get full => fifo.output('wr_full').value.toInt() == 1;
  bool get almostFull => fifo.output('wr_almost_full').value.toInt() == 1;
}

Future<_Dut> _build({
  required int dataWidth,
  required int depth,
  int almostFullMargin = 1,
  int wrPeriod = 10,
  int rdPeriod = 14,
}) async {
  final fifo = HarborCdcFifo(
    dataWidth: dataWidth,
    depth: depth,
    almostFullMargin: almostFullMargin,
    target: _sky130,
    blockRam: true,
    name: 'fifo_sram',
  );
  final dut = _Dut(
    fifo,
    SimpleClockGenerator(wrPeriod + (wrPeriod & 1)).clk,
    SimpleClockGenerator(rdPeriod + (rdPeriod & 1)).clk,
    Logic(name: 'wr_reset_in'),
    Logic(name: 'rd_reset_in'),
    Logic(name: 'wr_data_in', width: dataWidth),
    Logic(name: 'wr_en_in'),
    Logic(name: 'rd_en_in'),
  );
  fifo.input('wr_clk').srcConnection! <= dut.wrClk;
  fifo.input('wr_reset').srcConnection! <= dut.wrReset;
  fifo.input('wr_data').srcConnection! <= dut.wrData;
  fifo.input('wr_en').srcConnection! <= dut.wrEn;
  fifo.input('rd_clk').srcConnection! <= dut.rdClk;
  fifo.input('rd_reset').srcConnection! <= dut.rdReset;
  fifo.input('rd_en').srcConnection! <= dut.rdEn;
  await fifo.build();
  return dut;
}

Future<void> _reset(_Dut d) async {
  d.wrReset.inject(1);
  d.rdReset.inject(1);
  d.wrEn.inject(0);
  d.rdEn.inject(0);
  d.wrData.inject(0);
  for (var i = 0; i < 4; i++) {
    await d.wrClk.nextPosedge;
    await d.rdClk.nextPosedge;
  }
  await d.wrClk.nextNegedge;
  d.wrReset.inject(0);
  await d.rdClk.nextNegedge;
  d.rdReset.inject(0);
}

/// Random push and pop against a reference queue. Inputs change on the
/// falling edge and the flops take them on the rising edge.
Future<void> _random(
  _Dut d, {
  required int items,
  required int seed,
  bool almostFullGated = false,
}) async {
  final depth = d.fifo.depth;
  final margin = d.fifo.almostFullMargin;
  final mask = (1 << d.fifo.dataWidth) - 1;
  final rng = Random(seed);
  final model = <int>[];
  var pushed = 0;
  var popped = 0;
  final errors = <String>[];

  Future<void> writer() async {
    final pushRate = 0.5 + rng.nextDouble() * 0.5;
    while (pushed < items && errors.isEmpty) {
      await d.wrClk.nextNegedge;
      final full = d.full;
      if (!d.almostFull && pushed - popped > depth - margin) {
        errors.add('almost full low with ${pushed - popped} held');
      }
      if (full && !d.almostFull) errors.add('full but not almost full');
      var want = rng.nextDouble() < pushRate;
      if (almostFullGated) want = want && !d.almostFull;
      final value = (pushed * 0x9e3779b1 + seed) & mask;
      d.wrData.inject(value);
      d.wrEn.inject(want ? 1 : 0);
      final take = want && !full;
      if (take && pushed - popped >= depth) {
        errors.add('push $pushed taken while full');
      }
      await d.wrClk.nextPosedge;
      if (take) {
        model.add(value);
        pushed++;
      }
    }
    await d.wrClk.nextNegedge;
    d.wrEn.inject(0);
  }

  Future<void> reader() async {
    final popRate = 0.5 + rng.nextDouble() * 0.5;
    var idle = 0;
    while (popped < items && errors.isEmpty) {
      await d.rdClk.nextNegedge;
      final empty = d.empty;
      final want = rng.nextDouble() < popRate;
      d.rdEn.inject(want ? 1 : 0);
      if (!empty) {
        idle = 0;
        if (model.isEmpty) {
          errors.add('rd_empty low with no word committed (pop $popped)');
          break;
        }
        final v = d.fifo.output('rd_data').value;
        if (!v.isValid || v.toInt() != model.first) {
          errors.add('pop $popped got $v, want ${model.first}');
          break;
        }
      } else if (model.isNotEmpty && ++idle > 64) {
        errors.add('rd_empty stuck high with ${model.length} words held');
        break;
      }
      await d.rdClk.nextPosedge;
      if (want && !empty) {
        model.removeAt(0);
        popped++;
      }
    }
    await d.rdClk.nextNegedge;
    d.rdEn.inject(0);
  }

  await Future.wait([writer(), reader()]);
  expect(errors, isEmpty);
  expect(pushed, items);
  expect(popped, items);
}

Future<void> _start(int maxTime) async {
  Simulator.setMaxSimTime(maxTime);
  unawaited(Simulator.run());
}

/// Pushes until full with the reader idle, and returns the words taken.
Future<List<int>> _fill(_Dut d, int limit) async {
  final taken = <int>[];
  while (taken.length < limit) {
    await d.wrClk.nextNegedge;
    if (d.full) break;
    final v = (taken.length * 37 + 5) & ((1 << d.fifo.dataWidth) - 1);
    d.wrData.inject(v);
    d.wrEn.inject(1);
    await d.wrClk.nextPosedge;
    taken.add(v);
  }
  await d.wrClk.nextNegedge;
  d.wrEn.inject(0);
  return taken;
}

/// Pops [count] words, one for each read cycle when the FIFO shows one.
Future<List<int>> _drain(_Dut d, int count) async {
  final got = <int>[];
  var idle = 0;
  while (got.length < count && idle < 64) {
    await d.rdClk.nextNegedge;
    if (d.empty) {
      d.rdEn.inject(0);
      idle++;
    } else {
      idle = 0;
      final v = d.fifo.output('rd_data').value;
      expect(v.isValid, isTrue, reason: 'rd_data of word ${got.length}');
      got.add(v.toInt());
      d.rdEn.inject(1);
    }
    await d.rdClk.nextPosedge;
  }
  await d.rdClk.nextNegedge;
  d.rdEn.inject(0);
  return got;
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('HarborCdcFifo SRAM macro selection', () {
    test('sky130 8x2048 takes two 8x1024 macros', () {
      final fifo = HarborCdcFifo(
        dataWidth: 8,
        depth: 2048,
        target: _sky130,
        blockRam: true,
      );
      expect(fifo.usesBlockRam, isTrue);
      expect(fifo.sramMacro.toString(), '8x1024 1rw1r');
      expect(fifo.sramMacroCount, 2);
      expect(fifo.definitionName, 'HarborCdcFifo_8w2048d_sram');
    });

    test('sky130 32x2048 takes four 32x512 macros', () {
      final fifo = HarborCdcFifo(
        dataWidth: 32,
        depth: 2048,
        target: _sky130,
        blockRam: true,
      );
      expect(fifo.sramMacro.toString(), '32x512 1rw1r');
      expect(fifo.sramMacroCount, 4);
    });

    test('sky130 40x32 takes two 32x256 macros, the least waste', () {
      final fifo = HarborCdcFifo(
        dataWidth: 40,
        depth: 32,
        target: _sky130,
        blockRam: true,
      );
      expect(fifo.sramMacro.toString(), '32x256 1rw1r');
      expect(fifo.sramMacroCount, 2);
    });

    test('gf180 has no read port macro and refuses', () {
      expect(
        () => HarborCdcFifo(
          dataWidth: 8,
          depth: 2048,
          target: _gf180,
          blockRam: true,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('depth 2048'),
              contains('width 8'),
              contains('8x64 1rw, 8x128 1rw, 8x256 1rw, 8x512 1rw'),
            ),
          ),
        ),
      );
    });

    test('an ASIC target without blockRam keeps the flop array', () {
      final fifo = HarborCdcFifo(dataWidth: 8, depth: 16, target: _gf180);
      expect(fifo.usesBlockRam, isFalse);
      expect(fifo.sramMacro, isNull);
      expect(fifo.definitionName, 'HarborCdcFifo_8w16d');
    });

    test('sky130 macro names match the PDK files', () {
      final pdk = Sky130Provider(pdkRoot: '/pdk/sky130A');
      expect(
        [
          for (final s in pdk.sramMacroShapes)
            pdk.sramMacro(words: s.words, width: s.width)!.properties['name'],
        ],
        [
          'sky130_sram_1kbyte_1rw1r_8x1024_8',
          'sky130_sram_1kbyte_1rw1r_32x256_8',
          'sky130_sram_2kbyte_1rw1r_32x512_8',
        ],
      );
    });
  });

  test('8x2048 emits two macro leaves and no flop array', () async {
    final d = await _build(dataWidth: 8, depth: 2048);
    final leaves = [
      for (final m in d.fifo.subModules)
        if (m is BridgeModule && m.isSystemVerilogLeaf) m,
    ];
    expect(leaves.map((m) => m.definitionName), [
      'sky130_sram_1kbyte_1rw1r_8x1024_8',
      'sky130_sram_1kbyte_1rw1r_8x1024_8',
    ]);
    final sv = d.fifo.dumpSystemVerilog();
    expect(sv, contains('sky130_sram_1kbyte_1rw1r_8x1024_8  storage_0_0'));
    expect(sv, contains('sky130_sram_1kbyte_1rw1r_8x1024_8  storage_1_0'));
    expect(sv, isNot(contains('module sky130_sram')));
    expect(sv, isNot(contains('mem_0')));
  });

  group('HarborCdcFifo SRAM random traffic', () {
    const ratios = [(10, 10), (10, 14), (14, 10), (10, 26), (26, 10)];
    for (final (wr, rd) in ratios) {
      test('8x16 wr $wr rd $rd', () async {
        final d = await _build(
          dataWidth: 8,
          depth: 16,
          wrPeriod: wr,
          rdPeriod: rd,
        );
        await _start(4000000);
        await _reset(d);
        await _random(d, items: 1500, seed: wr * 100 + rd);
        await Simulator.endSimulation();
      });
    }

    test('40x32 over two macro columns', () async {
      final d = await _build(dataWidth: 40, depth: 32, rdPeriod: 18);
      await _start(4000000);
      await _reset(d);
      await _random(d, items: 1500, seed: 40);
      await Simulator.endSimulation();
    });

    test('almost full margin 4 gates the producer', () async {
      final d = await _build(
        dataWidth: 8,
        depth: 16,
        almostFullMargin: 4,
        rdPeriod: 22,
      );
      await _start(4000000);
      await _reset(d);
      await _random(d, items: 1500, seed: 4, almostFullGated: true);
      await Simulator.endSimulation();
    });

    test('8x2048 streams through both macro rows', () async {
      final d = await _build(dataWidth: 8, depth: 2048, rdPeriod: 12);
      await _start(20000000);
      await _reset(d);
      await _random(d, items: 5000, seed: 2048);
      await Simulator.endSimulation();
    });
  });

  test(
    '8x2048 holds 2048 words, refuses the next and drains in order',
    () async {
      final d = await _build(dataWidth: 8, depth: 2048);
      await _start(20000000);
      await _reset(d);
      final taken = await _fill(d, 4096);
      expect(taken.length, 2048);
      expect(d.full, isTrue);
      expect(d.almostFull, isTrue);
      final got = await _drain(d, 2048);
      expect(got, taken);
      for (var i = 0; i < 4; i++) {
        await d.wrClk.nextPosedge;
      }
      expect(d.empty, isTrue);
      expect(d.full, isFalse);
      await Simulator.endSimulation();
    },
  );

  test('8x16 holds 16 words, refuses the next and drains in order', () async {
    final d = await _build(dataWidth: 8, depth: 16);
    await _start(4000000);
    await _reset(d);
    final taken = await _fill(d, 32);
    expect(taken.length, 16);
    expect(d.almostFull, isTrue);
    expect(await _drain(d, 16), taken);
    await Simulator.endSimulation();
  });

  test('a reset in the middle of traffic empties the FIFO', () async {
    final d = await _build(dataWidth: 8, depth: 16);
    await _start(4000000);
    await _reset(d);
    await _fill(d, 10);
    expect(await _drain(d, 3), hasLength(3));
    await _reset(d);
    expect(d.empty, isTrue);
    expect(d.full, isFalse);
    expect(d.almostFull, isFalse);
    final taken = await _fill(d, 5);
    expect(await _drain(d, 5), taken);
    await Simulator.endSimulation();
  });
}
