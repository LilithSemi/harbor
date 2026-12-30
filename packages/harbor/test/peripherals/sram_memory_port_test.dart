import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../bus/port/memory_harness.dart';
import '../bus/port/port_harness.dart';
import 'memory_port_bench.dart';

const _ecp5 = HarborFpgaTarget.ecp5(device: '85f', package: 'CABGA381');

Iterable<HarborPdkSramMacro> _macros(HarborSram sram) => sram.subModules
    .whereType<HarborSramCore>()
    .single
    .subModules
    .whereType<HarborPdkSramMacro>();

String _tag(HarborDeviceTarget? t) => switch (t) {
  null => 'generic',
  HarborAsicTarget() => 'asic',
  _ => 'ecp5',
};

final _pdks = <(String, PdkProvider Function())>[
  ('sky130', () => Sky130Provider(pdkRoot: '/pdk/sky130A')),
  ('gf180mcu', () => Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD')),
];

const _config = HarborMemoryWaistConfig(
  addressWidth: 12,
  dataWidth: 32,
  idWidth: 2,
  outstanding: 2,
);

/// A requester linked to a [HarborSram] of [size] bytes over the native port.
class _SramBench extends BridgeModule {
  late final HarborSram sram;

  _SramBench(
    HarborFabricKind kind,
    HarborDeviceTarget? target, {
    int size = 4096,
    int dataWidth = 32,
  }) : super(
         'SramPortBench_${kind.name}_${_tag(target)}_${size}_d$dataWidth',
         name: 'top',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final config = dataWidth == _config.dataWidth
        ? _config
        : HarborMemoryWaistConfig(
            addressWidth: (size - 1).bitLength,
            dataWidth: dataWidth,
            idWidth: _config.idWidth,
            outstanding: _config.outstanding,
          );
    sram = addSubModule(
      HarborSram(
        baseAddress: 0,
        size: size,
        dataWidth: dataWidth,
        busAddressWidth: config.addressWidth,
        protocol: kind,
        idWidth: _config.idWidth,
        target: target,
      ),
    );
    sram.input('clk').srcConnection! <= input('clk');
    sram.input('reset').srcConnection! <= input('reset');
    linkRequester(this, sram, config, kind);
  }
}

void main() {
  tearDown(endAndReset);

  for (final kind in HarborFabricKind.values) {
    for (final target in [null, _ecp5]) {
      test('${kind.name} ${target == null ? 'generic' : 'ECP5'}: random '
          'bursts match a reference memory', () async {
        final s = Sim(_SramBench(kind, target));
        final check = MemoryPortCheck(
          s,
          Random(kind.index * 7 + (target == null ? 1 : 2)),
          busBytes: 4,
          idWidth: _config.idWidth,
          span: 0x1000,
        );
        Simulator.setMaxSimTime(20000000);
        await s.start();
        Simulator.setMaxSimTime(20000000);
        await check.fill();
        final bad = await check.run(
          40,
          extra: longBursts(Random(5), check.busBytes),
        );
        await s.stop();
        expect(bad, isEmpty);
      });
    }
  }

  for (final (pdkName, pdk) in _pdks) {
    // 3 KiB is a 512 word row and a 256 word row on both PDKs, so the bursts
    // cross a row edge and use a part row.
    const size = 3072;
    test('ASIC $pdkName $size B: random bursts, byte writes on each lane and '
        'reads across the row edge match a reference memory', () async {
      final asic = HarborAsicTarget(provider: pdk(), topCell: 'top');
      final s = Sim(_SramBench(HarborFabricKind.axi4, asic, size: size));
      final check = MemoryPortCheck(
        s,
        Random(9 + size),
        busBytes: 4,
        idWidth: _config.idWidth,
        span: size,
      );
      Burst w(int addr, int size, int strb, int data) => Burst(
        id: 1,
        write: true,
        addr: addr,
        len: 0,
        size: size,
        burst: 1,
        data: [data],
        strb: [strb],
      );
      Burst r(int addr, {int len = 0}) =>
          Burst(id: 2, write: false, addr: addr, len: len, size: 2, burst: 1);
      await s.start();
      Simulator.setMaxSimTime(40000000);
      await check.fill();
      final bad = await check.run(
        20,
        extra: [
          w(0x100, 2, 0, 0xffffffff),
          w(0x106, 0, 0x4, 0x00ab0000),
          w(0x108, 2, 0x9, 0x11223344),
          for (var lane = 0; lane < 4; lane++) ...[
            w(0x7f8 + lane, 0, 1 << lane, 0xa0 + lane << (8 * lane)),
            w(0x800 + lane, 0, 1 << lane, 0xb0 + lane << (8 * lane)),
          ],
          r(0x100),
          r(0x104),
          r(0x108),
          r(0x7f0, len: 7),
        ],
      );
      await s.stop();
      expect(bad, isEmpty);
    });
  }

  for (final (pdkName, pdk) in _pdks) {
    test('ASIC $pdkName macro pins: only the addressed row and the written '
        'lanes are selected, at the PDK polarity', () async {
      final asic = HarborAsicTarget(provider: pdk(), topCell: 'top');
      final top = _SramBench(HarborFabricKind.axi4, asic);
      final s = Sim(top);
      final errors = <String>[];
      final req = WaistRequester(s, 'up', Random(2), errors: errors);
      final macros = _macros(top.sram);
      final shape = pdk().sramMacroShapes.firstWhere(
        (sh) =>
            pdk()
                .sramMacro(words: sh.words, width: sh.width)!
                .properties['name'] ==
            macros.first.definitionName,
      );
      final block = pdk().sramMacro(words: shape.words, width: shape.width)!;
      // Every enable of both PDKs is active low.
      expect(block.activeLow, containsAll(['chipSelect', 'writeEnable']));
      int at(Module m, String name) =>
          m.input(block.pinMapping[name]!).previousValue!.toInt();
      final cycles = {for (final m in macros) m.name: <(int, int)>[]};
      s.onRise(() {
        for (final m in macros) {
          cycles[m.name]!.add((at(m, 'chipSelect'), at(m, 'writeEnable')));
        }
      });
      await s.start();
      await s.cycles(6);
      req.send(
        Burst(
          id: 0,
          write: true,
          addr: 0x40,
          len: 3,
          size: 2,
          burst: 1,
          data: [1, 2, 3, 4],
          strb: [15, 15, 15, 15],
        ),
      );
      req.send(
        Burst(
          id: 1,
          write: true,
          addr: 0x80,
          len: 0,
          size: 2,
          burst: 1,
          data: [5],
          strb: [0],
        ),
      );
      req.send(
        Burst(
          id: 1,
          write: true,
          addr: 0x86,
          len: 0,
          size: 0,
          burst: 1,
          data: [0x6 << 16],
          strb: [4],
        ),
      );
      req.send(
        Burst(id: 2, write: false, addr: 0x40, len: 3, size: 2, burst: 1),
      );
      await waitUntil(s, () => req.done, limit: 2000);
      await s.cycles(6);
      await s.stop();
      expect(errors, isEmpty);
      expect(req.readResp.single.map((b) => b.$2), [1, 2, 3, 4]);
      // Row 1 starts at word 512 on both PDKs, so the test never selects it.
      final lanesPerMacro = shape.width ~/ 8;
      for (final m in macros) {
        final c = cycles[m.name]!;
        final row = int.parse(m.name.split('_')[1]);
        final col = int.parse(m.name.split('_')[2]);
        final hasLane2 = 2 ~/ lanesPerMacro == col;
        expect(c.take(6), everyElement((1, 1)), reason: m.name);
        expect(c.skip(c.length - 6), everyElement((1, 1)), reason: m.name);
        expect(c.where((x) => x.$2 == 0 && x.$1 != 0), isEmpty);
        if (row == 1) {
          expect(c, everyElement((1, 1)), reason: m.name);
          continue;
        }
        // 4 word writes and the byte write each take one cycle. The write
        // with no lane selects nothing. 4 reads.
        final writes = 4 + (hasLane2 ? 1 : 0);
        expect(c.where((x) => x == (0, 0)), hasLength(writes), reason: m.name);
        expect(c.where((x) => x.$1 == 0), hasLength(writes + 4));
      }
    });
  }

  for (final (pdkName, pdk) in _pdks) {
    test('ASIC $pdkName: an access past the size selects no macro, reads 0 '
        'and acks with no error', () async {
      // 550 words end 38 words into a part row of 64 or 256 words.
      final asic = HarborAsicTarget(provider: pdk(), topCell: 'top');
      final top = _SramBench(HarborFabricKind.axi4, asic, size: 2200);
      final s = Sim(top);
      final errors = <String>[];
      final req = WaistRequester(s, 'up', Random(3), errors: errors);
      final macros = _macros(top.sram);
      final shape = pdk().sramMacroShapes.first;
      final block = pdk().sramMacro(words: shape.words, width: shape.width)!;
      final csPin = block.pinMapping['chipSelect']!;
      final selected = {for (final m in macros) m.name: 0};
      s.onRise(() {
        for (final m in macros) {
          final cs = m.input(csPin).previousValue!.toInt();
          // Both PDKs select at a low level.
          if (cs == 0) selected[m.name] = selected[m.name]! + 1;
        }
      });
      Burst w(int addr, int data) => Burst(
        id: 1,
        write: true,
        addr: addr,
        len: 0,
        size: 2,
        burst: 1,
        data: [data],
        strb: [15],
      );
      Burst r(int addr) =>
          Burst(id: 2, write: false, addr: addr, len: 0, size: 2, burst: 1);
      await s.start();
      await s.cycles(4);
      for (final b in [
        w(0x880, 0x11111111),
        w(0x898, 0xdeadbeef),
        w(0xc00, 0xcafef00d),
        r(0x880),
        r(0x898),
        r(0xc00),
      ]) {
        req.send(b);
      }
      await waitUntil(s, () => req.done, limit: 2000);
      await s.stop();
      expect(errors, isEmpty);
      expect(req.writeResp.map((x) => x.$2), [0, 0, 0]);
      expect([for (final b in req.readResp) b.single.$2], [0x11111111, 0, 0]);
      expect([for (final b in req.readResp) b.single.$3], [0, 0, 0]);
      // Only the in range write and read of 0x880 select a macro.
      for (final m in macros) {
        final row = int.parse(m.name.split('_')[1]);
        expect(selected[m.name], row == 1 ? 2 : 0, reason: m.name);
      }
    });
  }

  group('ASIC short', () {
    final sky130 = Sky130Provider(pdkRoot: '/pdk/sky130A');
    HarborAsicTarget asic() =>
        HarborAsicTarget(provider: sky130, topCell: 'top');

    test('wishbone random bursts match a reference memory', () async {
      final s = Sim(_SramBench(HarborFabricKind.wishbone, asic(), size: 2048));
      final check = MemoryPortCheck(
        s,
        Random(11),
        busBytes: 4,
        idWidth: _config.idWidth,
        span: 2048,
      );
      await s.start();
      Simulator.setMaxSimTime(20000000);
      await check.fill();
      final bad = await check.run(8);
      await s.stop();
      expect(bad, isEmpty);
    });

    test(
      'an 8 bit SRAM uses the 8x1024 macro with its 1 bit write mask',
      () async {
        final top = _SramBench(
          HarborFabricKind.axi4,
          asic(),
          size: 1024,
          dataWidth: 8,
        );
        final macro = _macros(top.sram).single;
        expect(macro.definitionName, 'sky130_sram_1kbyte_1rw1r_8x1024_8');
        expect(macro.input('wmask0').width, 1);
        final s = Sim(top);
        final errors = <String>[];
        final req = WaistRequester(s, 'up', Random(12), errors: errors);
        const addrs = [0x000, 0x1ff, 0x200, 0x3ff];
        await s.start();
        for (final a in addrs) {
          req.send(
            Burst(
              id: 1,
              write: true,
              addr: a,
              len: 0,
              size: 0,
              burst: 1,
              data: [a & 0xff ^ 0x5a],
              strb: [1],
            ),
          );
        }
        for (final a in addrs) {
          req.send(
            Burst(id: 2, write: false, addr: a, len: 0, size: 0, burst: 1),
          );
        }
        await waitUntil(s, () => req.done, limit: 2000);
        await s.stop();
        expect(errors, isEmpty);
        expect(
          [for (final r in req.readResp) r.single.$2],
          [for (final a in addrs) a & 0xff ^ 0x5a],
        );
      },
    );

    test('a read and a write each take 1 cycle from strobe to ack', () async {
      final top = _SramBench(HarborFabricKind.axi4, asic(), size: 2048);
      final s = Sim(top);
      final errors = <String>[];
      final req = WaistRequester(s, 'up', Random(4), errors: errors);
      // The named signals exist once the build in start() runs.
      int at(String n) => top.sram.internalSignals
          .firstWhere((x) => x.name == n)
          .previousValue!
          .toInt();
      final trace = <(int, int)>[];
      s.onRise(() => trace.add((at('beats_stb'), at('mem_ack'))));
      await s.start();
      await s.cycles(4);
      req.send(
        Burst(
          id: 1,
          write: true,
          addr: 0x40,
          len: 0,
          size: 2,
          burst: 1,
          data: [0x12345678],
          strb: [15],
        ),
      );
      await waitUntil(s, () => req.done, limit: 2000);
      req.send(
        Burst(id: 2, write: false, addr: 0x40, len: 0, size: 2, burst: 1),
      );
      await waitUntil(s, () => req.done, limit: 2000);
      await s.cycles(4);
      await s.stop();
      expect(errors, isEmpty);
      expect(req.readResp.single.single.$2, 0x12345678);
      final accesses = [
        for (var i = 0; i < trace.length; i++)
          if (trace[i].$1 == 1) i,
      ];
      final acks = [
        for (var i = 0; i < trace.length; i++)
          if (trace[i].$2 == 1) i,
      ];
      expect(accesses, hasLength(2));
      expect(acks, [for (final i in accesses) i + 1]);
    });

    test('a PDK with SRAM macros and no shapes throws', () {
      expect(
        () => HarborSram(
          baseAddress: 0,
          size: 2048,
          target: HarborAsicTarget(provider: _NoShapes(), topCell: 'top'),
        ),
        throwsArgumentError,
      );
    });
  });

  group('ASIC macro tiles', () {
    final gf180 = Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD');
    final sky130 = Sky130Provider(pdkRoot: '/pdk/sky130A');
    Map<String, int> cells(PdkProvider pdk, int size) {
      final sram = HarborSram(
        baseAddress: 0x80000000,
        size: size,
        busAddressWidth: 32,
        target: HarborAsicTarget(provider: pdk, topCell: 'top'),
      );
      final counts = <String, int>{};
      for (final m in _macros(sram)) {
        counts[m.definitionName] = (counts[m.definitionName] ?? 0) + 1;
      }
      return counts;
    }

    test('16 KiB at 32 bits on gf180 is 32 sram512x8 macros', () {
      expect(cells(gf180, 16384), {'gf180mcu_fd_ip_sram__sram512x8m8wm1': 32});
    });

    test('a small gf180 SRAM uses the smallest macro', () {
      expect(cells(gf180, 256), {'gf180mcu_fd_ip_sram__sram64x8m8wm1': 4});
      expect(cells(gf180, 1024), {'gf180mcu_fd_ip_sram__sram256x8m8wm1': 4});
    });

    test('a depth that is not a multiple of 512 ends in a smaller row', () {
      expect(cells(gf180, 2560), {
        'gf180mcu_fd_ip_sram__sram512x8m8wm1': 4,
        'gf180mcu_fd_ip_sram__sram128x8m8wm1': 4,
      });
      expect(cells(gf180, 3072), {
        'gf180mcu_fd_ip_sram__sram512x8m8wm1': 4,
        'gf180mcu_fd_ip_sram__sram256x8m8wm1': 4,
      });
      expect(
        HarborSramCore.asicSramMacroRows(
          gf180,
          2560 ~/ 4,
          32,
        ).map((s) => s.words),
        [512, 128],
      );
    });

    test('sky130 uses the 32 bit macros with the byte write mask', () {
      expect(cells(sky130, 16384), {'sky130_sram_2kbyte_1rw1r_32x512_8': 8});
      expect(cells(sky130, 2560), {
        'sky130_sram_2kbyte_1rw1r_32x512_8': 1,
        'sky130_sram_1kbyte_1rw1r_32x256_8': 1,
      });
    });

    test('a shape the PDK does not ship throws', () {
      expect(
        () => gf180.sramMacro(words: 4096, width: 32),
        throwsArgumentError,
      );
      expect(
        () => sky130.sramMacro(words: 2048, width: 32),
        throwsArgumentError,
      );
    });

    test('the core flow reads the macro once and places every instance', () {
      final leaves = [
        for (final e in cells(gf180, 16384).entries)
          for (var i = 0; i < e.value; i++) e.key,
      ];
      final tcl = HarborAsicTarget(
        provider: gf180,
        topCell: 'top',
      ).generateOpenroadTcl(leafCells: leaves);
      const cell = 'gf180mcu_fd_ip_sram__sram512x8m8wm1';
      expect(
        'read_lef \$::env(SRAM_DIR)/lef/$cell.lef\n'.allMatches(tcl),
        hasLength(1),
      );
      expect(tcl, contains('set sram_masters {$cell}'));
    });
  });

  test('definitionName carries the kind, depth, crossing and parameters', () {
    String name({
      HarborFabricKind kind = HarborFabricKind.wishbone,
      int idWidth = 1,
      int beats = 8,
      int? addressWidth,
      HarborDeviceTarget? target,
    }) => HarborSram(
      baseAddress: 0,
      size: 4096,
      protocol: kind,
      idWidth: idWidth,
      wishboneBurstBeats: beats,
      busAddressWidth: addressWidth,
      target: target,
    ).definitionName;
    expect(name(), 'HarborSram_4096_d32_a12_wishbone_i1_n1_q0_b8_generic');
    expect({
      name(),
      name(kind: HarborFabricKind.axi4),
      name(kind: HarborFabricKind.tilelink),
      name(idWidth: 3),
      name(beats: 4),
      name(addressWidth: 16),
      name(target: _ecp5),
      name(target: const HarborSimTarget()),
    }, hasLength(8));
    // The burst block changes nothing outside Wishbone.
    expect(
      name(kind: HarborFabricKind.axi4, beats: 4),
      name(kind: HarborFabricKind.axi4),
    );
  });

  test('busDataWidth other than dataWidth is refused', () {
    expect(
      () => HarborSram(baseAddress: 0, size: 4096, busDataWidth: 64),
      throwsArgumentError,
    );
  });
}

class _NoShapes extends Sky130Provider {
  _NoShapes() : super(pdkRoot: '/pdk/sky130A');

  @override
  List<HarborSramMacroShape> get sramMacroShapes => const [];
}
