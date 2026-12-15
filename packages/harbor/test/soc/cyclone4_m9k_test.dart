import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _target = HarborFpgaTarget.cyclone4e();

String _sv(Module m) => SystemVerilogService(m, register: false).allContents;

/// Writes [value] to entry 5 on [rf], reads entry 5 and returns the read data
/// on each of the next [cycles] clock edges.
Future<List<LogicValue>> _writeThenRead(
  HarborRegisterFile rf,
  int value, {
  int? strb,
  int cycles = 3,
}) async {
  final clk = SimpleClockGenerator(10).clk;
  Logic pin(String n, int v) {
    final l = Logic(name: n, width: rf.input(n).width)..inject(v);
    rf.input(n).srcConnection! <= l;
    return l;
  }

  rf.input('clk').srcConnection! <= clk;
  pin('reset', 0);
  final en = pin('wr_en', 1);
  pin('wr_addr', 5);
  pin('wr_data', value);
  if (rf.byteWrite) pin('wr_strb', strb ?? 0xf);
  pin('rd0_addr', 5);
  await rf.build();
  final seen = <LogicValue>[];
  Simulator.setMaxSimTime(1000);
  unawaited(Simulator.run());
  for (var i = 0; i < cycles; i++) {
    await clk.nextPosedge;
    if (i == 0) Simulator.registerAction(Simulator.time + 3, () => en.put(0));
    await clk.nextNegedge;
    seen.add(rf.readData(0).value);
  }
  await Simulator.endSimulation();
  return seen;
}

void main() {
  tearDown(Simulator.reset);

  test('the Cyclone IV target selects the m9k block RAM', () {
    expect(_target.blockRam, HarborBlockRam.m9k);
  });

  test('the dual clock memory emits the inference template', () async {
    final clk = Logic();
    final ram = HarborDualClockBram(
      wrClk: clk,
      wrEn: Logic(),
      wrAddr: Logic(width: 9),
      wrData: Logic(width: 32),
      rdClk: clk,
      rdReset: Const(0),
      rdEn: Const(1),
      rdAddr: Logic(width: 9),
      width: 32,
      depth: 512,
      primitive: HarborBlockRam.m9k,
    );
    await ram.build();
    expect(ram.definitionName, 'HarborDualClockBram_32x512_m9k');
    final sv = _sv(ram);
    expect(sv, contains('a Cyclone IV M9K'));
    expect(sv, contains('logic [31:0] mem [0:511];'));
  });

  group('register file', () {
    test('a single write port file is inferred with a read latency of 1', () {
      final rf = HarborRegisterFile(numEntries: 512, target: _target);
      expect(rf.definitionName, contains('_L1_'));
      expect(rf.definitionName, endsWith('_m9k'));
      expect(rf.readLatency, 1);
      expect(
        HarborRegisterFile.blockRamReadLatency(_target),
        1,
        reason: 'single write, single bank',
      );
    });

    test('a multi-write file stays in flops', () {
      final rf = HarborRegisterFile(numWritePorts: 2, target: _target);
      expect(rf.definitionName, endsWith('_flop'));
      expect(rf.readLatency, 0);
      expect(
        HarborRegisterFile.blockRamReadLatency(_target, numWritePorts: 2),
        isNull,
      );
    });

    test('the memory is one 32x512 inference module', () async {
      final rf = HarborRegisterFile(
        numEntries: 512,
        numReadPorts: 1,
        reservedZero: false,
        target: _target,
      );
      await rf.build();
      final sv = _sv(rf);
      expect(sv, contains('module HarborDualClockBram_32x512_m9k'));
      expect(sv, isNot(contains('reg_0')));
    });

    test('a read gives the written word one cycle later', () async {
      final rf = HarborRegisterFile(
        numEntries: 32,
        numReadPorts: 1,
        reservedZero: false,
        target: _target,
      );
      final seen = await _writeThenRead(rf, 0xdeadbeef);
      expect(seen.last.toInt(), 0xdeadbeef);
    });

    test(
      'write first returns the word that is written in the same cycle',
      () async {
        final rf = HarborRegisterFile(
          numEntries: 32,
          numReadPorts: 1,
          reservedZero: false,
          target: _target,
        );
        final seen = await _writeThenRead(rf, 0x12345678);
        expect(seen.first.toInt(), 0x12345678);
      },
    );

    test('byte write uses one memory for each lane', () async {
      final rf = HarborRegisterFile(
        numEntries: 32,
        numReadPorts: 1,
        reservedZero: false,
        byteWrite: true,
        target: _target,
      );
      await rf.build();
      expect(
        RegExp('module HarborDualClockBram_8x32_m9k').allMatches(_sv(rf)),
        hasLength(1),
      );
      expect(
        RegExp(r'HarborDualClockBram_8x32_m9k\s+\w+').allMatches(_sv(rf)),
        hasLength(4),
      );
    });
  });

  group('sram', () {
    test('a 4 KiB memory is one inferred memory for each byte lane', () async {
      final sram = HarborSram(
        baseAddress: 0x80000000,
        size: 4096,
        target: _target,
      );
      await sram.build();
      expect(sram.definitionName, contains('cyclone4'));
      final sv = _sv(sram);
      expect(
        RegExp(r'HarborDualClockBram_8x1024_m9k\s+\w+').allMatches(sv),
        hasLength(4),
      );
    });

    test('a memory past the 126 blocks of the part refuses', () {
      expect(
        () =>
            HarborSram(baseAddress: 0x80000000, size: 1 << 20, target: _target),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('M9K'), contains('126')),
          ),
        ),
      );
    });
  });
}
