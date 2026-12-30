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
  'ice40': const HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
  'openxc7': const HarborFpgaTarget.spartan7(
    device: 'xc7s50',
    package: 'csga324',
    useOpenXc7: true,
  ),
  'vivado': const HarborFpgaTarget.kintex7(
    device: 'xc7k325t',
    package: 'ffg900',
  ),
  'cyclone4': const HarborFpgaTarget.cyclone4e(),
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

    if (tag case 'ecp5' || 'openxc7' || 'vivado') {
      test('$tag: past the size of 3000 words in more than one bank', () async {
        final b = await _bench(target, 3000);
        await b.step(addr: 5, write: 0x00000005);
        await b.step(addr: 2999, write: 0x00000bb7);
        await b.step(addr: 3000, write: 0x12345678);
        await b.step(addr: 4095, write: 0x87654321);
        expect(await b.read(2999), 0xbb7);
        expect(await b.read(3000), 0);
        expect(await b.idle(), 0, reason: 'the 0 holds');
        expect(await b.read(5), 5);
        expect(await b.read(4095), 0);
        expect(await b.read(2999), 0xbb7);
        expect(await b.idle(), 0xbb7);
        await b.stop();
      });
    }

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

  group('fpga block RAM', () {
    Future<String> sv(String tag, int words) async {
      final core = HarborSramCore(_targets[tag], words: words, dataWidth: 32);
      await core.build();
      return SystemVerilogService(core, register: false).allContents;
    }

    int count(String sv, String pattern) =>
        RegExp(pattern).allMatches(sv).length;

    for (final words in [256, 1024, 16384]) {
      final banks = (words + 2047) ~/ 2048;
      test('ecp5 $words x 32: x9 DP16KD blocks with the read on CEA', () async {
        final s = await sv('ecp5', words);
        expect(count(s, r'DP16KD #\('), 4 * banks);
        expect(s, contains('.CEA(bram_0_0_ce)'));
        expect(
          s,
          contains('assign bram_0_0_ce = (bram_bank0 & read) | bram_0_0_we;'),
        );
        expect(
          s,
          contains('assign bram_0_0_we = (write & bram_bank0) & (wrMask[0]);'),
        );
        expect(count(s, RegExp.escape(".OCEA(1'h0)")), 4 * banks);
        expect(s, isNot(contains('REGMODE_A')), reason: 'NOREG');
        expect(s, isNot(contains('WRITEMODE_A')), reason: 'NORMAL');
        expect(s.contains('sram_read_bank'), banks > 1);
      });

      final xilinxBanks = (words + 1023) ~/ 1024;
      for (final tag in ['openxc7', 'vivado']) {
        test(
          '$tag $words x 32: RAMB36E1 NO_CHANGE with the read on ENARDEN',
          () async {
            final s = await sv(tag, words);
            expect(count(s, r'RAMB36E1 #\('), xilinxBanks);
            expect(count(s, r'\.WRITE_MODE_A\("NO_CHANGE"\)'), xilinxBanks);
            expect(s, contains('.ENARDEN(bram_0_0_en)'));
            expect(
              s,
              contains('assign bram_0_0_en = (bram_bank0 & read) | (|WEA);'),
            );
            expect(
              s,
              contains('(_write_and_bram_bank0 & (wrMask[3])), /* 3 */'),
            );
            expect(s, contains('.REGCEAREGCE(1\'h0)'));
            expect(s.contains('sram_read_bank'), xilinxBanks > 1);
          },
        );
      }

      test('ice40 $words x 32: two SPRAM blocks with the read on CHIPSELECT '
          'and a capture register', () async {
        final s = await sv('ice40', words);
        expect(count(s, r'SB_SPRAM256KA\s+spram_'), 2);
        expect(count(s, r'\.CHIPSELECT\(spram_0_cs\)'), 2);
        expect(
          s,
          contains('assign spram_0_cs = spram_bank0 & (read | write);'),
        );
        // Each byte mask drives two nibbles, high nibble first.
        final flat = s.replaceAll(RegExp(r'/\*[^*]*\*/|\s'), '');
        expect(
          flat,
          contains(
            '.MASKWREN(({(wrMask[1]),wrMask[1:0],(wrMask[0])})),.WREN(write)',
          ),
        );
        expect(
          flat,
          contains(
            '.MASKWREN(({(wrMask[3]),wrMask[3:2],(wrMask[2])})),.WREN(write)',
          ),
        );
        expect(s, contains('sram_held'));
      });

      test(
        'cyclone4 $words x 32: one M9K memory per lane, loaded on read',
        () async {
          final s = await sv('cyclone4', words);
          expect(count(s, r'HarborSramModel_\d+x8_l8\s+m9k_lane\d'), 4);
          expect(s, contains('logic [7:0] mem [0:${words - 1}];'));
          expect(s, contains('if (read) rdData <= mem[addr];'));
          expect(count(s, r'\.read\(read\)'), 4);
        },
      );
    }

    test('the block counts past the device limits throw', () {
      expect(
        () => HarborSramCore(_targets['ice40'], words: 65536, dataWidth: 32),
        throwsArgumentError,
      );
      expect(
        () => HarborSramCore(_targets['cyclone4'], words: 32768, dataWidth: 32),
        throwsArgumentError,
      );
      expect(
        () => HarborSramCore(_targets['ecp5'], words: 65536, dataWidth: 32),
        throwsArgumentError,
      );
      expect(
        () => HarborSramCore(_targets['openxc7'], words: 131072, dataWidth: 32),
        throwsArgumentError,
      );
    });

    test(
      'ice40 spram DATAOUT is X after a write, and the capture holds rdData',
      () async {
        final b = await _bench(_targets['ice40'], 1024);
        final dout = b.core.subModules
            .whereType<Ice40SbSpram256ka>()
            .first
            .output('DATAOUT');
        await b.step(addr: 5, write: 0xcafe0005);
        expect(await b.read(5), 0xcafe0005);
        expect(await b.idle(), 0xcafe0005);
        expect(dout.value.toInt(), 0x0005, reason: 'CHIPSELECT low holds');
        await b.step(addr: 7, write: 0x1234);
        expect(dout.value.isValid, isFalse, reason: 'the yosys model gives X');
        expect(await b.idle(), 0xcafe0005);
        await b.stop();
      },
    );
  });
}
