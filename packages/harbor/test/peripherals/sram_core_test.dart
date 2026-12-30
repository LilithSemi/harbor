import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/sram_core.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

final _gf180 = Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD');
final _sky130 = Sky130Provider(pdkRoot: '/pdk/sky130A');

final _targets = <String, HarborDeviceTarget?>{
  'generic': null,
  'ecp5': const HarborFpgaTarget.ecp5(device: '85f', package: 'CABGA381'),
  'gf180': HarborAsicTarget(provider: _gf180, topCell: 'top'),
  'sky130': HarborAsicTarget(provider: _sky130, topCell: 'top'),
};

/// Drives a [HarborSramCore] one cycle at a time. The inputs change on the
/// falling edge, as from flops on the rising edge.
class _Bench {
  final HarborSramCore core;
  final Logic clk = SimpleClockGenerator(10).clk;
  late final Future<void> done;

  _Bench(this.core);

  Future<void> start() async {
    core.input('clk').srcConnection! <= clk;
    for (final p in ['addr', 'wrData', 'wrMask', 'write', 'read']) {
      core.input(p).srcConnection!.put(0);
    }
    await core.build();
    Simulator.setMaxSimTime(10000000);
    done = Simulator.run();
    await clk.nextNegedge;
  }

  /// Runs one cycle, then gives `rdData` of the cycle after.
  Future<LogicValue> step({
    int addr = 0,
    int? write,
    int mask = 0xf,
    bool read = false,
  }) async {
    core.input('addr').srcConnection!.put(addr);
    core.input('wrData').srcConnection!.put(write ?? 0);
    core.input('wrMask').srcConnection!.put(mask);
    core.input('write').srcConnection!.put(write != null);
    core.input('read').srcConnection!.put(read);
    await clk.nextNegedge;
    return core.output('rdData').value;
  }

  Future<int> read(int addr) async =>
      (await step(addr: addr, read: true)).toInt();

  Future<int> idle() async => (await step()).toInt();

  Future<void> stop() async {
    await Simulator.endSimulation();
    await done;
  }
}

Future<_Bench> _bench(HarborDeviceTarget? target, int words) async {
  final b = _Bench(HarborSramCore(target, words: words, dataWidth: 32));
  await b.start();
  return b;
}

void main() {
  tearDown(Simulator.reset);

  for (final MapEntry(key: tag, value: target) in _targets.entries) {
    for (final words in [256, 1024, 16384]) {
      test('$tag $words x 32: one cycle reads that hold through writes and '
          'idle cycles', () async {
        final b = await _bench(target, words);
        final addrs = [0, 1, words ~/ 2 + 3, words - 1];
        for (final a in addrs) {
          await b.step(addr: a, write: 0x5a000000 | a);
        }
        for (final a in addrs) {
          expect(await b.read(a), 0x5a000000 | a, reason: 'read of $a');
          expect(await b.idle(), 0x5a000000 | a, reason: 'idle after $a');
          // A write to an other row and to the same word leaves rdData.
          await b.step(addr: addrs.first, write: 0x11111111);
          await b.step(addr: a, write: 0x22222222);
          expect(await b.idle(), 0x5a000000 | a, reason: 'writes after $a');
          await b.step(addr: a, write: 0x5a000000 | a);
          await b.step(addr: addrs.first, write: 0x5a000000);
        }
        await b.stop();
      });
    }

    test('$tag: masked writes change only the selected lanes', () async {
      final b = await _bench(target, 1024);
      await b.step(addr: 600, write: 0x11223344);
      await b.step(addr: 600, write: 0xaabbccdd, mask: 0x5);
      expect(await b.read(600), 0x11bb33dd);
      await b.step(addr: 600, write: 0xffffffff, mask: 0);
      expect(await b.read(600), 0x11bb33dd, reason: 'mask 0 writes nothing');
      await b.step(addr: 600, write: 0x99000000, mask: 0x8);
      expect(await b.read(600), 0x99bb33dd);
      await b.stop();
    });

    test(
      '$tag: an address past the size reads 0 and drops the write',
      () async {
        final b = await _bench(target, 1000);
        await b.step(addr: 999, write: 0x0000abcd);
        await b.step(addr: 1000, write: 0x12345678);
        await b.step(addr: 1023, write: 0x87654321);
        expect(await b.read(999), 0xabcd);
        expect(await b.read(1000), 0);
        expect(await b.idle(), 0, reason: 'the 0 holds');
        expect(await b.read(1023), 0);
        expect(await b.read(999), 0xabcd);
        await b.stop();
      },
    );

    test('$tag: a read and a write in the same cycle is an error', () async {
      final b = _Bench(HarborSramCore(target, words: 256, dataWidth: 32));
      await b.start();
      b.core.input('read').srcConnection!.put(1);
      b.core.input('write').srcConnection!.put(1);
      await expectLater(b.done, throwsException);
    });
  }

  test('sky130 macro dout is X after an idle clock, and the capture holds '
      'rdData', () async {
    final b = await _bench(_targets['sky130'], 1024);
    final macros = b.core.subModules.whereType<HarborPdkSramMacro>().toList();
    expect(macros.map((m) => m.holdsOutput), everyElement(isFalse));
    final dout = macros.first.output('dout0');
    await b.step(addr: 5, write: 0xcafe0005);
    expect(await b.read(5), 0xcafe0005);
    expect(dout.value.toInt(), 0xcafe0005, reason: 'data on the read cycle');
    expect(await b.idle(), 0xcafe0005);
    expect(dout.value.isValid, isFalse, reason: 'the PDK model gives X');
    expect(await b.idle(), 0xcafe0005);
    await b.step(addr: 5, write: 0);
    expect(await b.idle(), 0xcafe0005);
    await b.stop();
  });

  test('gf180 macros hold Q, so no capture register', () async {
    final core = HarborSramCore(_targets['gf180'], words: 256, dataWidth: 32);
    await core.build();
    final macros = core.subModules.whereType<HarborPdkSramMacro>();
    expect(macros.map((m) => m.holdsOutput), everyElement(isTrue));
    expect(
      core.internalSignals.map((s) => s.name),
      isNot(contains('sram_held')),
    );
  });

  test('the macro rows for the Mimic sizes', () {
    String cells(PdkProvider pdk, int words) {
      final rows = HarborSramCore.asicSramMacroRows(pdk, words, 32);
      final cols = 32 ~/ rows.first.width;
      return '${rows.length}x$cols ${rows.first}';
    }

    expect(cells(_gf180, 256), '1x4 8x256 1rw');
    expect(cells(_gf180, 1024), '2x4 8x512 1rw');
    expect(cells(_gf180, 16384), '32x4 8x512 1rw');
    expect(cells(_sky130, 256), '1x1 32x256 1rw1r');
    expect(cells(_sky130, 1024), '2x1 32x512 1rw1r');
    expect(cells(_sky130, 16384), '32x1 32x512 1rw1r');
  });

  for (final words in [256, 1000, 1024, 16384]) {
    test(
      'sim target: a behavioral leaf of $words words that holds rdData',
      () async {
        const target = HarborSimTarget(topCell: 'soc', frequency: 25000000);
        final core = HarborSramCore(target, words: words, dataWidth: 32);
        await core.build();
        final array = core.subModules.whereType<HarborSramSimArray>().single;
        expect(array.words, words);
        final rtl = array.simRtl;
        expect(rtl, contains('mem [0:${words - 1}]'));
        expect(rtl, contains(r'if (write && read) $error('));
        expect(rtl, isNot(contains("rdData <= '0;")), reason: 'no idle clear');
        if (words == 1000) {
          expect(rtl, contains('if (write && addr < 1000) begin'));
          expect(
            rtl,
            contains("if (read) rdData <= addr < 1000 ? mem[addr] : '0;"),
          );
        } else {
          expect(rtl, contains('if (write) begin'));
          expect(rtl, contains('if (read) rdData <= mem[addr];'));
        }
      },
    );
  }

  for (final words in [1000, 1024]) {
    test('the model SV of $words words is the block RAM template', () {
      final model = HarborSramModel(
        clk: Logic(),
        addr: Logic(width: 10),
        wrData: Logic(width: 32),
        wrMask: Logic(width: 4),
        write: Logic(),
        read: Logic(),
        words: words,
        laneWidth: 8,
      );
      final sv = model.definitionVerilog(model.definitionName)!;
      expect(sv, contains('module ${model.definitionName} ('));
      expect(sv, contains('logic [31:0] mem [0:${words - 1}];'));
      expect(sv, isNot(contains('initial')));
      expect(sv, isNot(contains(r'$error')));
      expect(
        sv,
        contains('if (wrMask[b]) mem[addr][b*8 +: 8] <= wrData[b*8 +: 8];'),
      );
      if (words == 1000) {
        expect(sv, contains('if (write && addr < 1000) begin'));
        expect(
          sv,
          contains("if (read) rdData <= addr < 1000 ? mem[addr] : '0;"),
        );
      } else {
        expect(sv, contains('if (write) begin'));
        expect(sv, contains('if (read) rdData <= mem[addr];'));
      }
    });
  }

  test(
    'model: inputs from posedge flops read with latency 1 and hold',
    () async {
      final clk = SimpleClockGenerator(10).clk;
      final d = {
        'addr': Logic(width: 8),
        'wrData': Logic(width: 32),
        'write': Logic(),
        'read': Logic(),
      };
      final q = {for (final k in d.keys) k: Logic(width: d[k]!.width)};
      Sequential(clk, [for (final k in d.keys) q[k]! < d[k]!]);
      final core = HarborSramCore(null, words: 256, dataWidth: 32);
      core.input('clk').srcConnection! <= clk;
      core.input('wrMask').srcConnection!.put(0xf);
      for (final k in d.keys) {
        core.input(k).srcConnection! <= q[k]!;
        d[k]!.put(0);
      }
      await core.build();
      Simulator.setMaxSimTime(100000);
      final done = Simulator.run();
      final rd = core.output('rdData');

      // Puts the flop inputs on a falling edge, then gives rdData after each
      // of the next falling edges. The flops load on the first rising edge.
      Future<List<LogicValue>> cycle(
        Map<String, int> v, {
        int edges = 1,
      }) async {
        for (final k in d.keys) {
          d[k]!.put(v[k] ?? 0);
        }
        return [
          for (var i = 0; i < edges; i++)
            await clk.nextNegedge.then((_) => rd.value),
        ];
      }

      await clk.nextNegedge;
      await cycle({'addr': 7, 'wrData': 0x700, 'write': 1});
      await cycle({'addr': 9, 'wrData': 0x900, 'write': 1});
      final load = await cycle({'addr': 7, 'read': 1});
      expect(load[0].isValid, isFalse, reason: 'no data on the flop edge');
      final first = await cycle({}, edges: 2);
      expect(first[0].toInt(), 0x700, reason: 'one cycle after the flop edge');
      expect(first[1].toInt(), 0x700, reason: 'held on an idle cycle');
      await cycle({'addr': 7, 'wrData': 0x777, 'write': 1});
      final second = await cycle({'addr': 9, 'read': 1}, edges: 2);
      expect(second[0].toInt(), 0x700, reason: 'held through the write');
      expect(second[1].toInt(), 0x900, reason: 'latency 1 from the flops');
      await Simulator.endSimulation();
      await done;
    },
  );
}
