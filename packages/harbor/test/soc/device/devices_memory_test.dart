import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

HarborDeviceContext _ctx({
  HarborBoard? board,
  HarborDeviceTarget? target = const HarborSimTarget(),
  int fabricHz = 50000000,
  HarborFabricKind fabric = HarborFabricKind.wishbone,
  int? oscillatorHz,
  Iterable<HarborDeviceSpec> devices = const [],
}) => HarborDeviceContext.fromValues(
  oscillatorHz: oscillatorHz,
  board: board,
  target: target,
  fabricHz: fabricHz,
  fabric: fabric,
  busAddressWidth: 32,
  busDataWidth: 32,
  devices: devices,
);

HarborDeviceContext _boardCtx(String name, {int fabricHz = 50000000}) {
  final board = HarborBoard.get(name);
  return _ctx(
    board: board,
    target: board.fpgaTarget(
      pins: const [],
      frequency: fabricHz,
      ddrDllOn: true,
    ),
    fabricHz: fabricHz,
  );
}

HarborDeviceSpec _spec(
  HarborDeviceSet set,
  String text,
  HarborDeviceContext ctx,
) {
  final issues = <HarborDeviceIssue>[];
  final specs = set.parseAll([text], ctx, issues);
  expect(issues, isEmpty);
  return specs.single;
}

HarborDevice _device(HarborDeviceSet set, String type) =>
    set.devices.firstWhere((d) => d.type == type);

List<HarborDeviceIssue> _check(
  HarborDeviceSet set,
  List<String> texts,
  HarborDeviceContext ctx,
) {
  final issues = <HarborDeviceIssue>[];
  final specs = set.parseAll(texts, ctx, issues);
  expect(issues, isEmpty);
  return set.check(specs, _withDevices(ctx, specs));
}

HarborDeviceContext _withDevices(
  HarborDeviceContext ctx,
  List<HarborDeviceSpec> specs,
) => HarborDeviceContext.fromValues(
  board: ctx.board,
  target: ctx.target,
  fabricHz: ctx.clockHz(null),
  busAddressWidth: 32,
  busDataWidth: 32,
  devices: specs,
);

void main() {
  final set = HarborDeviceSet.standard();

  test('the standard set has the memory devices', () {
    expect(
      set.devices.map((d) => d.type),
      containsAll(['flash', 'sdram', 'dram']),
    );
  });

  group('flash', () {
    test('the part comes from the board', () {
      for (final (board, part) in [
        ('arty-s7-50', 's25fl128s'),
        ('kc705', 'n25q128'),
        ('orangecrab-25f', 'gd25q128'),
        ('ulx3s-85f', 'is25lp128'),
      ]) {
        final ctx = _boardCtx(board);
        final s = _spec(set, 'flash:0x20000000:16M', ctx);
        expect(s.get<String>('part'), part, reason: board);
        expect(_device(set, 'flash').check(s, ctx), isEmpty, reason: board);
      }
    });

    test('a missing part follows the size rule', () {
      final ctx = _ctx();
      final flash = _device(set, 'flash');
      final s16 = _spec(set, 'flash:0x20000000:16M', ctx);
      expect(s16.get<String?>('part'), isNull);
      expect(flash.check(s16, ctx), isEmpty);
      final built16 =
          flash.build(s16, ctx).peripheral! as HarborSpiFlashController;
      expect(
        built16.config.jedecId,
        const HarborSpiFlashConfig.w25q128().jedecId,
      );
      final s32 = _spec(set, 'flash:0x20000000:32M', ctx);
      final built32 =
          flash.build(s32, ctx).peripheral! as HarborSpiFlashController;
      expect(built32.config.size, 32 * 1024 * 1024);
      expect(built32.config.addressBytes, 4);
      final none = _spec(set, 'flash:0x20000000', ctx);
      expect(flash.check(none, ctx).map((i) => i.key), ['size']);
    });

    test('the nexys-video flash part is the s25fl256', () {
      final ctx = _boardCtx('nexys-video');
      final s = _spec(set, 'flash:0x20000000:32M', ctx);
      expect(s.get<String>('part'), 's25fl256');
      expect(_device(set, 'flash').check(s, ctx), isEmpty);
      final own = _spec(set, 'flash:0x20000000:16M:part=w25q128', ctx);
      expect(own.get<String>('part'), 'w25q128');
    });

    test('an explicit part beats the board', () {
      final ctx = _boardCtx('arty-s7-50');
      final s = _spec(set, 'flash:0x20000000:16M:part=w25q128', ctx);
      expect(s.get<String>('part'), 'w25q128');
      expect(
        _device(set, 'flash').check(s, ctx).map((i) => i.key),
        contains('part'),
      );
    });

    test('a size that differs from the part is an issue', () {
      final ctx = _ctx();
      final s = _spec(set, 'flash:0x20000000:8M:part=w25q128', ctx);
      expect(_device(set, 'flash').check(s, ctx).map((i) => i.key), ['size']);
    });

    test('an unknown read-only partition is an issue', () {
      final ctx = _ctx();
      final s = _spec(set, 'flash:0x20000000:16M:part=w25q128,ro=nope', ctx);
      expect(_device(set, 'flash').check(s, ctx).map((i) => i.key), ['ro']);
    });

    test('ro lists the read-only partitions', () {
      final ctx = _ctx();
      for (final (ro, expected) in [
        ('fsbl+vars', ['river-fsbl', 'river-vars']),
        ('none', <String>[]),
      ]) {
        final s = _spec(set, 'flash:0x20000000:16M:part=w25q128,ro=$ro', ctx);
        final flash =
            _device(set, 'flash').build(s, ctx).peripheral!
                as HarborSpiFlashController;
        expect([
          for (final p in flash.config.partitions)
            if (p.osReadOnly) p.label,
        ], expected);
      }
    });

    test('the default read-only partition is river-vars', () {
      final ctx = _ctx();
      final s = _spec(set, 'flash:0x20000000:16M:part=w25q128', ctx);
      final flash =
          _device(set, 'flash').build(s, ctx).peripheral!
              as HarborSpiFlashController;
      expect(
        [
          for (final p in flash.config.partitions)
            if (p.osReadOnly) p.label,
        ],
        ['river-vars'],
      );
    });

    test('a part with no write engine refuses ctrl', () {
      final ctx = _boardCtx('arty-s7-50');
      final s = _spec(set, 'flash:0x20000000:16M:ctrl=0x30000000', ctx);
      expect(_device(set, 'flash').check(s, ctx).map((i) => i.key), ['ctrl']);
    });

    test('ctrl adds the write port and pins follow the target', () {
      final ctx = _boardCtx('arty-s7-50');
      final s = _spec(
        set,
        'flash:0x20000000:16M:part=w25q128,ctrl=0x30000000',
        ctx,
      );
      final parts = _device(set, 'flash').build(s, ctx);
      expect(
        (parts.peripheral! as HarborSpiFlashController).cpuPortBase,
        0x30000000,
      );
      expect(parts.pins.map((p) => p.port), ['spi_cs_n', 'spi_io']);
      final sim = _ctx();
      final s2 = _spec(set, 'flash:0x20000000:16M:part=w25q128', sim);
      expect(_device(set, 'flash').build(s2, sim).pins.map((p) => p.port), [
        'spi_clk',
        'spi_cs_n',
        'spi_io_out',
        'spi_io_oe',
        'spi_io_in',
      ]);
    });

    group('bitstream slot', () {
      HarborFpgaTarget artix(String device) => HarborFpgaTarget.artix7(
        device: device,
        package: 'fbg484',
        useOpenXc7: true,
      );

      test('every known part gets its slot', () {
        for (final (target, slot) in [
          (
            const HarborFpgaTarget.spartan7(device: 'xc7s50', package: 'x'),
            0x300000,
          ),
          (artix('xc7a100t'), 0x400000),
          (artix('xc7a200t'), 0xa00000),
          (
            const HarborFpgaTarget.kintex7(device: 'xc7k325t', package: 'x'),
            0xb00000,
          ),
        ]) {
          final layout = harborFlashLayout(target, 32 * 1024 * 1024, null);
          expect(layout.first.label, 'fpga-bitstream');
          expect(layout.first.size, slot, reason: target.device);
          expect(layout[1].offset, slot, reason: target.device);
        }
      });

      test('an unknown xc7 part throws', () {
        expect(
          () => harborFlashLayout(artix('xc7a35t'), 16 * 1024 * 1024, null),
          throwsArgumentError,
        );
        final ctx = _ctx(target: artix('xc7a35t'));
        final s = _spec(set, 'flash:0x20000000:16M:part=w25q128', ctx);
        expect(_device(set, 'flash').check(s, ctx), hasLength(1));
      });

      test('the device tree holds the public layout', () {
        final target = artix('xc7a200t');
        final ctx = _ctx(target: target);
        final s = _spec(set, 'flash:0x20000000:16M:part=w25q128', ctx);
        final flash =
            _device(set, 'flash').build(s, ctx).peripheral!
                as HarborSpiFlashController;
        final layout = harborFlashLayout(target, 16 * 1024 * 1024, null);
        final children = flash.dtNode.children.single.children;
        expect(
          [for (final c in children) c.properties['label']],
          [for (final p in layout) p.label],
        );
        expect(
          [for (final c in children) c.properties['reg']],
          [
            for (final p in layout) [p.offset, p.size],
          ],
        );
      });
    });
  });

  group('sdram', () {
    test('the part comes from the board and the size is checked', () {
      final ctx = _boardCtx('ulx3s-85f');
      final s = _spec(set, 'sdram:0x80000000:32M', ctx);
      expect(s.get<String>('part'), 'as4c16m16sb6');
      expect(_device(set, 'sdram').check(s, ctx), isEmpty);
    });

    test('a size mismatch is an issue', () {
      final ctx = _boardCtx('ulx3s-85f');
      final s = _spec(set, 'sdram:0x80000000:16M', ctx);
      expect(_device(set, 'sdram').check(s, ctx).map((i) => i.key), ['size']);
    });

    test('a board with no sdram part gets the as4c16m16sb6', () {
      final ctx = _boardCtx('kc705');
      final s = _spec(set, 'sdram:0x80000000:32M', ctx);
      expect(s.get<String>('part'), 'as4c16m16sb6');
      expect(_device(set, 'sdram').check(s, ctx), isEmpty);
    });

    test('builds with the pads', () {
      final ctx = _boardCtx('ulx3s-85f');
      final s = _spec(set, 'sdram:0x80000000:32M', ctx);
      final parts = _device(set, 'sdram').build(s, ctx);
      expect(parts.peripheral, isA<HarborSdram>());
      expect(parts.pins.map((p) => p.pad), contains('sdram_dq'));
    });

    test('two sdram devices must agree on clockfreq', () {
      final ctx = _boardCtx('ulx3s-85f');
      final issues = _check(set, [
        'a=sdram:0x80000000:32M:clockfreq=100000000',
        'b=sdram:0x90000000:32M:clockfreq=125000000',
      ], ctx);
      expect(issues.map((i) => i.key), contains('clockfreq'));
      expect(
        _check(set, [
          'a=sdram:0x80000000:32M:clockfreq=100000000',
          'b=sdram:0x90000000:32M:clockfreq=100000000',
        ], ctx),
        isEmpty,
      );
    });
  });

  group('dram', () {
    test('the part comes from the board', () {
      for (final (board, part) in [
        ('kc705', 'kc705'),
        ('arty-s7-50', 'arty-s7'),
        ('orangecrab-25f', 'orangecrab'),
      ]) {
        final ctx = _boardCtx(board);
        final s = _spec(set, 'dram:0x80000000:1G', ctx);
        expect(s.get<String?>('part'), part, reason: board);
        expect(s.get<String>('train'), 'hw');
        expect(s.get<int>('oscfreq'), ctx.oscillatorHz);
      }
    });

    test('kc705 builds standalone', () {
      final ctx = _boardCtx('kc705');
      final s = _spec(set, 'dram:0x80000000:1G', ctx);
      expect(_device(set, 'dram').check(s, ctx), isEmpty);
      final parts = _device(set, 'dram').build(s, ctx);
      expect(parts.peripheral, isA<HarborDdr3>());
      expect(parts.pins.map((p) => p.pad), contains('sdram_dqs_n'));
      expect(parts.extra, isNotNull);
    });

    test('arty-s7 builds standalone', () {
      final ctx = _boardCtx('arty-s7-50', fabricHz: 100000000);
      final s = _spec(set, 'dram:0x80000000:256M:train=runtime', ctx);
      expect(_device(set, 'dram').check(s, ctx), isEmpty);
      final parts = _device(set, 'dram').build(s, ctx);
      expect(parts.peripheral, isA<HarborDdr3>());
    });

    test('a size that differs from the part is an issue', () {
      final ctx = _boardCtx('arty-s7-50');
      final s = _spec(set, 'dram:0x80000000:1G', ctx);
      expect(_device(set, 'dram').check(s, ctx).map((i) => i.key), ['size']);
    });

    test('a simulation target exposes the memory bus', () {
      final ctx = _ctx();
      final s = _spec(set, 'dram:0x80000000:256M:part=arty-s7', ctx);
      final parts = _device(set, 'dram').build(s, ctx);
      expect(parts.pins.map((p) => p.port), contains('mem_stb'));
    });

    test('ctrlgear 2 is an issue', () {
      final ctx = _boardCtx('arty-s7-50');
      final s = _spec(set, 'dram:0x80000000:256M:ctrlgear=2', ctx);
      expect(_device(set, 'dram').check(s, ctx).map((i) => i.key), [
        'ctrlgear',
      ]);
    });

    test('a second dram device is an issue', () {
      final ctx = _boardCtx('kc705');
      final issues = _check(set, [
        'a=dram:0x80000000:1G',
        'b=dram:0xC0000000:1G',
      ], ctx);
      expect(issues.single.key, isNull);
      expect(issues.single.message, 'a SoC takes one dram device, a is first');
    });

    test('an explicit part that differs from the board is an issue', () {
      final ctx = _boardCtx('kc705');
      final s = _spec(set, 'dram:0x80000000:256M:part=arty-s7', ctx);
      expect(
        _device(set, 'dram').check(s, ctx).map((i) => i.key),
        contains('part'),
      );
    });
  });

  group('values', () {
    test('xilinx dram clocks match the solver', () {
      for (final (board, hz, ckHz, srcHz, size) in [
        ('kc705', 50000000, 333333333, 200000000, '1G'),
        ('arty-s7-50', 100000000, 333333333, 100000000, '256M'),
      ]) {
        final ctx = _boardCtx(board, fabricHz: hz);
        final s = _spec(set, 'dram:0x80000000:$size', ctx);
        final sol = solveDdr3ClockTree(srcHz, ckHz, 200000000)!;
        final ckMhz = sol.vco / sol.ckDivide / 1e6;
        final ctrlMhz = sol.vco / sol.ctrlDivide / 1e6;
        final ddr =
            _device(set, 'dram').build(s, ctx).peripheral! as HarborDdr3;
        expect(ddr.board.tCkPs, (1e6 / ckMhz).round(), reason: board);
        expect(ddr.clockHz, (ctrlMhz * 1e6).round(), reason: board);
        expect(ddr.ddrCkMhz, ckMhz, reason: board);
      }
    });

    test('kc705 values', () {
      final ctx = _boardCtx('kc705');
      final s = _spec(set, 'dram:0x80000000:1G', ctx);
      final ddr = _device(set, 'dram').build(s, ctx).peripheral! as HarborDdr3;
      expect(ddr.board.tCkPs, 3000);
      expect(ddr.clockHz, 83333333);
    });

    test('ecp5 dram clocks come from the realised PLL', () {
      final ctx = _boardCtx('orangecrab-25f');
      final s = _spec(set, 'dram:0x80000000:128M:clockfreq=400000000', ctx);
      expect(_device(set, 'dram').check(s, ctx), isEmpty);
      final sol = HarborClockGenerator.ecp5PllSolve(48000000, 400000000);
      final ddr = _device(set, 'dram').build(s, ctx).peripheral! as HarborDdr3;
      expect(ddr.board.tCkPs, (1e12 / sol.fout).round());
      expect(ddr.clockHz, (sol.fout / 4).round());
    });

    test('ecp5 dram with no clockfreq runs CK at 400 MHz', () {
      final ctx = _boardCtx('orangecrab-25f');
      final s = _spec(set, 'dram:0x90000000:128M', ctx);
      expect(_device(set, 'dram').check(s, ctx), isEmpty);
      final ddr = _device(set, 'dram').build(s, ctx).peripheral! as HarborDdr3;
      expect(ddr.board.tCkPs, 2500);
      expect(ddr.clockHz, 100000000);
    });

    test('ecp5 dram refuses a CK below 333 MHz', () {
      final ctx = _boardCtx('orangecrab-25f');
      final s = _spec(set, 'dram:0x80000000:128M:clockfreq=100000000', ctx);
      final issues = _device(set, 'dram').check(s, ctx);
      expect(issues.map((i) => i.key), ['clockfreq']);
    });

    test('ecp5 dram refuses a CK the PLL cannot make', () {
      final ctx = _boardCtx('orangecrab-25f');
      for (final key in ['clockfreq=96000001', 'clockfreq=1000']) {
        final s = _spec(set, 'dram:0x80000000:128M:$key', ctx);
        final issues = _device(set, 'dram').check(s, ctx);
        expect(issues.map((i) => i.key), ['clockfreq'], reason: key);
      }
    });

    test('train=runtime needs a board with the knob window', () {
      final ctx = _boardCtx('ax7203');
      final s = _spec(set, 'dram:0x80000000:1G:train=runtime', ctx);
      final issues = _device(set, 'dram').check(s, ctx);
      expect(issues.map((i) => i.key), contains('train'));
    });

    test('the clockfreq disagreement names the other device', () {
      final sd = _check(set, [
        'a=sdram:0x80000000:32M:clockfreq=100000000',
        'b=sdram:0x90000000:32M:clockfreq=125000000',
      ], _boardCtx('ulx3s-85f'));
      expect(
        sd.single.message,
        'the sdram devices share one clock, so clockfreq must agree with a',
      );
    });

    test('ecp5 flash uses usrmclk and has no spi_clk', () {
      final ctx = _boardCtx('orangecrab-25f');
      final s = _spec(set, 'flash:0x20000000:16M', ctx);
      final parts = _device(set, 'flash').build(s, ctx);
      expect(parts.pins.map((p) => p.port), ['spi_cs_n', 'spi_io']);
      expect(parts.pins.map((p) => p.pad), ['spi_cs_n', 'spi_io']);
    });

    test('two flash devices prefix the pads with the name', () {
      final ctx = _boardCtx('arty-s7-50');
      final specs = [
        _spec(set, 'a=flash:0x20000000:16M', ctx),
        _spec(set, 'b=flash:0x30000000:16M', ctx),
      ];
      final both = _withDevices(ctx, specs);
      final parts = _device(set, 'flash').build(specs.first, both);
      expect(parts.pins.map((p) => p.pad), ['a_spi_cs_n', 'a_spi_io']);
    });

    test('the sdram pads', () {
      final ctx = _boardCtx('ulx3s-85f');
      final s = _spec(set, 'sdram:0x80000000:32M', ctx);
      expect(_device(set, 'sdram').build(s, ctx).pins.map((p) => p.pad), [
        'sdram_clk',
        'sdram_cke',
        'sdram_cs_n',
        'sdram_ras_n',
        'sdram_cas_n',
        'sdram_we_n',
        'sdram_ba',
        'sdram_addr',
        'sdram_dqm',
        'sdram_dq',
      ]);
    });
  });

  group('slow CK', () {
    test('the controller refuses the 300 MHz kc705 period', () {
      final ctx = _boardCtx('kc705');
      expect(
        () => HarborDdr3(
          board: HarborDdr3Board.kc705(tCkPs: 3333),
          baseAddress: 0x80000000,
          clockHz: 75000000,
          target: ctx.target,
          ddrCkMhz: 300,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('DDR3 runs at 333.33 MHz CK or faster'),
          ),
        ),
      );
    });

    test('the check refuses 300 MHz on kc705', () {
      final ctx = _boardCtx('kc705');
      final s = _spec(set, 'dram:0x80000000:1G:clockfreq=300000000', ctx);
      expect(_device(set, 'dram').check(s, ctx).map((i) => i.key), [
        'clockfreq',
      ]);
    });

    test('a separate oscfreq on an aligned part is an issue', () {
      for (final (board, size) in [('kc705', '1G'), ('arty-s7-50', '256M')]) {
        final ctx = _boardCtx(board);
        final s = _spec(set, 'dram:0x80000000:$size:oscfreq=125000000', ctx);
        expect(_device(set, 'dram').check(s, ctx).map((i) => i.key), [
          'oscfreq',
        ], reason: board);
      }
    });
  });

  group('apply', () {
    _SpySoc soc0(
      HarborDeviceContext ctx,
      List<HarborClockConfig> clocks, {
      XilinxDdr3TreeSpec? tree,
    }) => _SpySoc(
      target: ctx.target,
      clocks: clocks,
      fabricKind: ctx.fabric,
      xilinxDdr3Tree: tree,
    );

    Iterable<Logic> sources(Logic l) => l.srcConnections;

    test('xilinx dram wires the shared tree and maps the train slave', () {
      final ctx = _boardCtx('kc705', fabricHz: 50000000);
      final specs = set.parseAll(['dram:0x80000000:1G:train=runtime'], ctx, []);
      final soc = soc0(ctx, const [
        HarborClockConfig(
          name: 'sys',
          rate: HarborFixedClockRate(50000000),
          sourceFrequency: 200000000,
          source: HarborClockSource.ddr3Core,
        ),
      ], tree: const XilinxDdr3TreeSpec.kc705(coreClkHz: 50000000));
      set.apply(soc, specs, ctx);
      final ddr = soc.peripherals.single as HarborDdr3;
      final tree = soc.xilinxDdr3Clocks!;
      expect(sources(ddr.input('ddr_clk').srcConnection!), isNotEmpty);
      expect(soc.inputs.containsKey('ddr_osc'), isFalse);
      expect([for (final s in soc.slaves) s.$2], containsAll(['train']));
      final train = soc.slaves.firstWhere((s) => s.$2 == 'train');
      expect(
        train.$3,
        BusAddressRange(ddr.trainBase, HarborDdr3.trainWindowSize),
      );
      expect(soc.slaves.where((s) => s.$2 == 'train'), hasLength(1));
      expect(tree.ddrCkMhz, closeTo(ddr.ddrCkMhz!, 1e-9));
    });

    test(
      'xilinx dram resets the controller through a ddr_clk synchronizer',
      () {
        final ctx = _boardCtx('kc705', fabricHz: 50000000);
        final specs = set.parseAll(
          ['dram:0x80000000:1G:train=runtime'],
          ctx,
          [],
        );
        final soc = soc0(ctx, const [
          HarborClockConfig(
            name: 'sys',
            rate: HarborFixedClockRate(50000000),
            sourceFrequency: 200000000,
            source: HarborClockSource.ddr3Core,
          ),
        ], tree: const XilinxDdr3TreeSpec.kc705(coreClkHz: 50000000));
        set.apply(soc, specs, ctx);
        final ddr = soc.peripherals.single as HarborDdr3;
        final names = <String>{};
        final seen = <Logic>{};
        void walk(Logic l) {
          if (!seen.add(l)) return;
          names.add(l.name);
          l.srcConnections.forEach(walk);
        }

        walk(ddr.input('ddr_reset').srcConnection!);
        expect(names, containsAll(['ddr_rst', 'ddr_rst_sync_1']));
        expect(seen, isNot(contains(soc.clockDomain('sys')!.reset)));
        final flop = seen.firstWhere((l) => l.name == 'ddr_rst_sync_1');
        final seq = flop.srcConnections.single.parentModule!;
        final clkSeen = <Logic>{};
        void walkClk(Logic l) {
          if (!clkSeen.add(l)) return;
          l.srcConnections.forEach(walkClk);
        }

        seq.inputs.values.forEach(walkClk);
        expect(clkSeen, contains(soc.xilinxDdr3Clocks!.controllerClk));
      },
    );

    test('a separate oscillator adds ddr_osc and a 400 MHz CK', () {
      final board = HarborBoard.get('arty-s7-50');
      final ctx = _ctx(
        target: board.fpgaTarget(
          pins: const [],
          frequency: 50000000,
          ddrDllOn: true,
        ),
        fabricHz: 50000000,
        oscillatorHz: 50000000,
      );
      final specs = set.parseAll(
        [
          'dram:0x80000000:${HarborDdr3Board.ax7203().config.size}:part=ax7203,oscfreq=100000000',
        ],
        ctx,
        [],
      );
      final soc = soc0(ctx, const [
        HarborClockConfig(
          name: 'sys',
          rate: HarborFixedClockRate(50000000),
          sourceFrequency: 50000000,
        ),
      ]);
      set.apply(soc, specs, ctx);
      final ddr = soc.peripherals.single as HarborDdr3;
      expect(soc.inputs.containsKey('ddr_osc'), isTrue);
      expect(ddr.ddrCkMhz, 400);
      expect(ddr.board.tCkPs, 2500);
      expect(sources(ddr.input('ddr_ck_fast').srcConnection!), isNotEmpty);
    });

    test('sdram with clockfreq wires the mem domain', () {
      final ctx = _boardCtx('ulx3s-85f', fabricHz: 25000000);
      final specs = set.parseAll(
        ['sdram:0x80000000:32M:clockfreq=100000000'],
        ctx,
        [],
      );
      final soc = soc0(ctx, const [
        HarborClockConfig(
          name: 'sys',
          rate: HarborFixedClockRate(25000000),
          sourceFrequency: 25000000,
        ),
        HarborClockConfig(
          name: 'mem',
          rate: HarborFixedClockRate(100000000),
          sourceFrequency: 25000000,
        ),
      ]);
      set.apply(soc, specs, ctx);
      final sdram = soc.peripherals.single as HarborSdram;
      expect(sdram.clockHz, 100000000);
      expect(sources(sdram.input('mem_clk').srcConnection!), isNotEmpty);
      expect(sources(sdram.input('mem_reset').srcConnection!), isNotEmpty);
    });
    test('sdram clockfreq with no mem domain throws', () {
      final ctx = _boardCtx('ulx3s-85f', fabricHz: 25000000);
      final specs = set.parseAll(
        ['sdram:0x80000000:32M:clockfreq=100000000'],
        ctx,
        [],
      );
      final soc = soc0(ctx, const [
        HarborClockConfig(
          name: 'sys',
          rate: HarborFixedClockRate(25000000),
          sourceFrequency: 25000000,
        ),
      ]);
      expect(() => set.apply(soc, specs, ctx), throwsStateError);
    });

    test('a dram that differs from the SoC clock tree throws', () {
      final ctx = _boardCtx('kc705', fabricHz: 50000000);
      final specs = set.parseAll(
        ['dram:0x80000000:1G:clockfreq=400000000'],
        ctx,
        [],
      );
      expect(set.check(specs, ctx), isEmpty);
      final soc = soc0(ctx, const [
        HarborClockConfig(
          name: 'sys',
          rate: HarborFixedClockRate(50000000),
          sourceFrequency: 200000000,
          source: HarborClockSource.ddr3Core,
        ),
      ], tree: const XilinxDdr3TreeSpec.kc705(coreClkHz: 50000000));
      expect(
        () => set.apply(soc, specs, ctx),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('clock tree'),
          ),
        ),
      );
    });
  });

  group('write port range', () {
    test('the ctrl window may not overlap another device or the flash', () {
      final ctx = _ctx();
      List<String?> keys(List<String> texts) => [
        for (final i in _check(set, texts, ctx)) i.key,
      ];
      expect(
        keys([
          'flash:0x20000000:16M:part=w25q128,ctrl=0x30000000',
          'sram:0x30000800:4K',
        ]),
        ['ctrl'],
      );
      expect(keys(['flash:0x20000000:16M:part=w25q128,ctrl=0x20001000']), [
        'ctrl',
      ]);
      expect(
        keys([
          'flash:0x20000000:16M:part=w25q128,ctrl=0x30000000',
          'sram:0x30001000:4K',
        ]),
        isEmpty,
      );
    });
  });

  for (final fabric in [HarborFabricKind.axi4, HarborFabricKind.tilelink]) {
    test('${fabric.name} builds flash, sdram and dram', () {
      final ctx = _ctx(fabric: fabric);
      for (final text in [
        'flash:0x20000000:16M:part=w25q128',
        'sdram:0x80000000:32M',
        'dram:0x90000000:256M:part=arty-s7',
      ]) {
        final spec = _spec(set, text, ctx);
        final parts = _device(set, spec.type).build(spec, ctx);
        expect(parts.peripheral, isNotNull, reason: text);
      }
    });
  }
}

class _SpySoc extends HarborSoC {
  final slaves = <(BridgeModule, String, BusAddressRange)>[];

  _SpySoc({super.target, super.clocks, super.fabricKind, super.xilinxDdr3Tree})
    : super(name: 'spy', compatible: 'test,spy');

  @override
  void addPeripheralSlave(
    BridgeModule module,
    String busInterfaceName,
    BusAddressRange range,
  ) {
    slaves.add((module, busInterfaceName, range));
    super.addPeripheralSlave(module, busInterfaceName, range);
  }
}
