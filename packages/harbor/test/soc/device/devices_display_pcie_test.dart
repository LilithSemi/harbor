import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

final _board = HarborBoard.get('kc705');

HarborFpgaTarget _target() => _board.fpgaTarget(
  pins: const ['clk', 'clk_n', 'pcie_refclk_p'],
  frequency: 100000000,
  extraPins: {
    'pcie_refclk_n': _board.pins['pcie_refclk_n']!,
    'pcie_perst_n': _board.pins['pcie_perst_n']!,
    ..._board.pcieLane0Pins,
  },
);

HarborDeviceContext _ctx({
  HarborBoard? board,
  HarborDeviceTarget? target = const HarborSimTarget(),
  int? busDataWidth = 32,
  Iterable<HarborDeviceSpec> devices = const [],
  HarborFabricKind fabric = HarborFabricKind.axi4,
}) => HarborDeviceContext.fromValues(
  board: board,
  target: target,
  fabricHz: 100000000,
  fabric: fabric,
  busAddressWidth: 32,
  busDataWidth: busDataWidth,
  devices: devices,
);

List<HarborDeviceSpec> _parse(
  HarborDeviceSet set,
  List<String> texts,
  HarborDeviceContext ctx,
) {
  final issues = <HarborDeviceIssue>[];
  final specs = set.parseAll(texts, ctx, issues);
  expect(issues, isEmpty);
  return specs;
}

List<HarborDeviceIssue> _check(
  HarborDeviceSet set,
  List<String> texts, {
  HarborBoard? board,
  HarborDeviceTarget? target = const HarborSimTarget(),
  int? busDataWidth = 32,
}) {
  final ctx = _ctx(board: board, target: target, busDataWidth: busDataWidth);
  final specs = _parse(set, texts, ctx);
  return set.check(specs, ctx);
}

void _expectIssue(List<HarborDeviceIssue> issues, String? key, String message) {
  expect(
    issues.where((i) => i.key == key && i.message.contains(message)),
    isNotEmpty,
    reason: 'wanted $key containing "$message" in $issues',
  );
}

/// A master with idle outputs, so that the fabric has a master to build.
class _StubMaster extends BridgeModule {
  _StubMaster(int dataWidth)
    : super('DisplayPcieStubMaster_$dataWidth', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final i = addInterface(
      Axi4LiteInterface(addressWidth: 32, dataWidth: dataWidth),
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final p in i.getPorts([PairDirection.fromProvider]).values) {
      p <= Const(0, width: p.width);
    }
  }
}

HarborSoC _soc(HarborDeviceTarget? target) => HarborSoC(
  name: 'DisplayPcieSoc',
  compatible: 'test,display-pcie',
  target: target,
  fabricKind: HarborFabricKind.axi4,
  clocks: const [
    HarborClockConfig(
      name: 'sys',
      rate: HarborFixedClockRate(100000000),
      sourceFrequency: 200000000,
      isPrimary: true,
    ),
  ],
);

void main() {
  tearDown(() async => Simulator.reset());

  final set = HarborDeviceSet.standard();

  test('the standard set has display and pcie', () {
    expect(set.devices.map((d) => d.type), containsAll(['display', 'pcie']));
  });

  test('the display counts one interrupt for the plic', () {
    final ctx = _ctx();
    final specs = _parse(set, [
      'sdram:0x80000000:32M',
      'display:0x10000000:res=640x480',
      'plic:0xc000000',
    ], ctx);
    expect(specs.last.get<int>('sources'), 2);
  });

  test('a tilelink fabric builds the display and the pcie parts', () {
    final ctx = _ctx(fabric: HarborFabricKind.tilelink);
    for (final text in [
      'display:0x10000000:res=640x480',
      'pcie:0x20000000:window=0x80000000,windowsize=64K',
    ]) {
      final spec = _parse(set, [text], ctx).single;
      final parts = set.devices
          .firstWhere((d) => d.type == spec.type)
          .build(spec, ctx);
      expect(parts.extra, isNotNull, reason: text);
    }
  });

  group('display check', () {
    const sdram = 'sdram:0x80000000:32M';

    test('a display with res and an sdram has no issues', () {
      final ctx = _ctx();
      final specs = _parse(set, [
        sdram,
        'display:0x10008000:res=640x480,fb=0x81e00000',
      ], ctx);
      expect(set.check(specs, _ctx(devices: specs)), isEmpty);
    });

    test('res is required', () {
      final ctx = _ctx();
      final specs = _parse(set, [sdram, 'display:0x10008000'], ctx);
      _expectIssue(
        set.check(specs, _ctx(devices: specs)),
        'res',
        'needs res=WxH',
      );
    });

    test('res must be WxH', () {
      for (final res in ['640', '640x', 'x480', '0x480', 'axb']) {
        final ctx = _ctx();
        final specs = _parse(set, [sdram, 'display:0x10008000:res=$res'], ctx);
        _expectIssue(
          set.check(specs, _ctx(devices: specs)),
          'res',
          'is not WxH',
        );
      }
    });

    test('only the dvi output is built', () {
      final issues = <HarborDeviceIssue>[];
      final specs = set.parseAll(
        ['display:0x10008000:res=640x480,out=hdmi'],
        _ctx(),
        issues,
      );
      expect(specs, isEmpty);
      expect(issues.single.key, 'out');
      expect(issues.single.message, contains('not one of dvi'));
    });

    test('scanout needs fb', () {
      final ctx = _ctx();
      final specs = _parse(set, [
        sdram,
        'display:0x10008000:res=640x480,scanout=true',
      ], ctx);
      _expectIssue(
        set.check(specs, _ctx(devices: specs)),
        'scanout',
        'scanout needs fb',
      );
    });

    test('fb must be page aligned and inside the sdram', () {
      final ctx = _ctx();
      final odd = _parse(set, [
        sdram,
        'display:0x10008000:res=640x480,fb=0x81e00010',
      ], ctx);
      _expectIssue(
        set.check(odd, _ctx(devices: odd)),
        'fb',
        'multiple of 4096',
      );
      final outside = _parse(set, [
        sdram,
        'display:0x10008000:res=640x480,fb=0x90000000',
      ], ctx);
      _expectIssue(
        set.check(outside, _ctx(devices: outside)),
        'fb',
        'must lie inside the sdram',
      );
      final past = _parse(set, [
        sdram,
        'display:0x10008000:res=640x480,fb=0x81f80000',
      ], ctx);
      _expectIssue(
        set.check(past, _ctx(devices: past)),
        'fb',
        'frame of 983040 bytes',
      );
    });

    test('an sdram of unknown size is an issue for fb', () {
      final display = _parse(set, [
        'display:0x10008000:res=640x480,fb=0x81e00000',
      ], _ctx());
      const unsized = HarborDeviceSpec(
        name: 'sdram0',
        type: 'sdram',
        address: 0x80000000,
        values: {'part': null, 'clockfreq': null},
      );
      _expectIssue(
        set.devices
            .firstWhere((d) => d.type == 'display')
            .check(display.single, _ctx(devices: [unsized, ...display])),
        'fb',
        'size of the sdram sdram0 is not known',
      );
    });

    test('a display without an sdram is an issue', () {
      final ctx = _ctx();
      final specs = _parse(set, ['display:0x10008000:res=640x480'], ctx);
      _expectIssue(
        set.check(specs, _ctx(devices: specs)),
        null,
        'needs an sdram device',
      );
    });

    test('the sdram must come before the display', () {
      final ctx = _ctx();
      final specs = _parse(set, ['display:0x10008000:res=640x480', sdram], ctx);
      _expectIssue(
        set.check(specs, _ctx(devices: specs)),
        null,
        'the sdram must come before the display',
      );
    });

    test('a display with a dram only is an issue', () {
      final ctx = _ctx(board: _board, target: null);
      final specs = _parse(set, [
        'dram:0x80000000:1G',
        'display:0x10008000:res=640x480',
      ], ctx);
      _expectIssue(
        set.check(specs, _ctx(board: _board, target: null, devices: specs)),
        null,
        'dram device has no scanout port',
      );
    });

    test('rules across devices are skipped without devices', () {
      final ctx = _ctx();
      final specs = _parse(set, ['display:0x10008000:res=640x480'], ctx);
      final display = set.devices.firstWhere((d) => d.type == 'display');
      expect(display.check(specs.single, ctx), isEmpty);
    });
  });

  group('display build', () {
    test('the video mode follows the resolution', () {
      final vga = HarborDisplayDevice.timingFor(640, 480);
      expect(vga.pixelClock, const HarborDisplayTiming.vga640x480().pixelClock);
      final bench = HarborDisplayDevice.timingFor(100, 50);
      expect(bench.hActive, 100);
      expect(bench.vActive, 50);
      expect(bench.pixelClock, 25000000);
    });

    test('the format sets the words of the scanout line', () {
      final ctx = _ctx();
      final words = {
        for (final fmt in ['rgb565', 'xrgb8888'])
          fmt: HarborDisplayDevice.scanoutLine(
            _parse(set, [
              'display:0x10008000:res=640x480,format=$fmt',
            ], ctx).single,
            sdramClockHz: 25000000,
            wordBytes: 2,
          ).words,
      };
      expect(words['xrgb8888'], 2 * words['rgb565']!);
    });

    test('the sdram gets a scanout port when a display is in the set', () {
      final ctx = _ctx();
      final specs = _parse(set, [
        'sdram:0x80000000:32M',
        'display:0x10008000:res=640x480',
      ], ctx);
      final withDisplay = _ctx(devices: specs);
      final sdram =
          set.devices
                  .firstWhere((d) => d.type == 'sdram')
                  .build(specs.first, withDisplay)
                  .peripheral!
              as HarborSdram;
      expect(sdram.scanoutPorts, 1);
      expect(sdram.scanoutLine, isNotNull);
      final alone =
          set.devices
                  .firstWhere((d) => d.type == 'sdram')
                  .build(specs.first, ctx)
                  .peripheral!
              as HarborSdram;
      expect(alone.scanoutPorts, 0);
    });

    test('the parts have an extra hook and no peripheral', () {
      final ctx = _ctx();
      final specs = _parse(set, ['display:0x10008000:res=640x480'], ctx);
      final parts = set.devices
          .firstWhere((d) => d.type == 'display')
          .build(specs.single, ctx);
      expect(parts.peripheral, isNull);
      expect(parts.extra, isNotNull);
    });
  });

  test('the sdram device has no pins on a sim target', () {
    final ctx = _ctx();
    final specs = _parse(set, ['sdram:0x80000000:32M'], ctx);
    final parts = set.devices
        .firstWhere((d) => d.type == 'sdram')
        .build(specs.single, ctx);
    expect(parts.pins, isEmpty);
  });

  group('display apply', () {
    final ulx = HarborBoard.get('ulx3s-85f');
    final target = ulx.fpgaTarget(
      pins: [
        'clk',
        for (var i = 0; i < 4; i++) 'gpdi_dp[$i]',
        ...ulx.pins.keys.where((k) => k.startsWith('sdram_')),
      ],
    );

    HarborSoC ulxSoc() => HarborSoC(
      name: 'UlxDisplaySoc',
      compatible: 'test,ulx-display',
      target: target,
      fabricKind: HarborFabricKind.axi4,
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 25000000,
          sourceFrequency: 25000000,
          isPrimary: true,
        ),
      ],
    );

    HarborDeviceContext ulxCtx([
      Iterable<HarborDeviceSpec> devices = const [],
    ]) => HarborDeviceContext.fromValues(
      board: ulx,
      target: target,
      fabricHz: 25000000,
      fabric: HarborFabricKind.axi4,
      busAddressWidth: 32,
      busDataWidth: 64,
      devices: devices,
    );

    test(
      'adds the scanout display after the sdram and exposes the pin',
      () async {
        final specs = _parse(set, [
          'sdram:0x80000000:32M',
          'display:0x10008000:res=640x480,fb=0x81e00000,pixelhz=25000000,'
              'format=rgb565',
        ], ulxCtx());
        final soc = ulxSoc();
        soc.addMaster(_StubMaster(64));
        set.apply(soc, specs, ulxCtx(specs));
        final display = soc.peripherals
            .whereType<HarborScanoutDisplay>()
            .single;
        final sdram = soc.peripherals.whereType<HarborSdram>().single;
        expect(soc.peripherals.last, same(display));
        expect(display.formats, [HarborPixelFormat.rgb565]);
        expect(display.timing.hActive, 640);
        expect(display.timing.vActive, 480);
        expect(display.timing.pixelClock, 25000000);
        expect(sdram.scanoutPorts, 1);
        expect(soc.exposedPinsOf(display)['gpdi'], 'gpdi_dp');
        expect(display.input('scan_clk').srcConnection, isNotNull);
        expect(soc.exposedPinsOf(sdram)['sdram_dq'], 'sdram_dq');
        expect(soc.clockDomain('pixel'), isNotNull);
        expect(soc.clockDomain('shift'), isNotNull);
        await soc.build();
      },
    );

    test('the display keeps its place in the device list', () {
      final specs = _parse(set, [
        'sdram:0x80000000:32M',
        'display:0x10008000:res=640x480,pixelhz=25000000',
        'uart:0x10000000',
        'plic:0x0c000000',
      ], ulxCtx());
      final soc = ulxSoc();
      set.apply(soc, specs, ulxCtx(specs));
      expect(soc.peripherals.map((p) => p.runtimeType.toString()), [
        'HarborSdram',
        'HarborScanoutDisplay',
        'HarborUart',
        'HarborPlic',
      ]);
    });

    test('a display with no fb is placed by the firmware', () async {
      final specs = _parse(set, [
        'sdram:0x80000000:32M',
        'display:0x10008000:res=640x480,pixelhz=25000000',
      ], ulxCtx());
      final soc = ulxSoc();
      set.apply(soc, specs, ulxCtx(specs));
      final display = soc.peripherals.whereType<HarborScanoutDisplay>().single;
      expect(display.placement, HarborFramebufferPlacement.firmware);
    });
  });

  group('pcie check', () {
    test('a pcie with a window on the kc705 has no issues', () {
      expect(
        _check(
          set,
          ['pcie:0x20000000:window=0x80000000,windowsize=64K'],
          board: _board,
          target: _target(),
        ),
        isEmpty,
      );
    });

    test('a pcie with no window and no DMA ranges is an issue', () {
      _expectIssue(
        _check(set, ['pcie:0x20000000'], board: _board, target: _target()),
        null,
        'DMA reaches nothing',
      );
    });

    test('a pcie without a board is an issue', () {
      _expectIssue(
        _check(set, ['pcie:0x20000000']),
        null,
        'needs a board with PCIe pins',
      );
    });

    test('a board without PCIe pins is an issue', () {
      final issues = _check(
        set,
        ['pcie:0x20000000'],
        board: HarborBoard.get('ulx3s-85f'),
        target: null,
      );
      _expectIssue(issues, null, 'has no pcie_refclk_p');
    });

    test('a simulation target is an issue', () {
      _expectIssue(
        _check(set, ['pcie:0x20000000'], board: _board),
        null,
        'needs an FPGA target',
      );
    });

    test('window needs windowsize', () {
      _expectIssue(
        _check(
          set,
          ['pcie:0x20000000:window=0x80000000'],
          board: _board,
          target: null,
        ),
        'windowsize',
        'window=<addr> needs windowsize=<bytes>',
      );
    });

    test('windowsize needs window', () {
      _expectIssue(
        _check(
          set,
          ['pcie:0x20000000:windowsize=64K'],
          board: _board,
          target: null,
        ),
        'windowsize',
        'without window describes a BAR that decodes nothing',
      );
    });

    test('windowsize is a power of two of at least 4K', () {
      for (final size in ['2K', '12K']) {
        _expectIssue(
          _check(
            set,
            ['pcie:0x20000000:window=0x80000000,windowsize=$size'],
            board: _board,
            target: null,
          ),
          'windowsize',
          'power of two of at least 4K',
        );
      }
    });

    test('window is a multiple of 4', () {
      _expectIssue(
        _check(
          set,
          ['pcie:0x20000000:window=0x80000002,windowsize=64K'],
          board: _board,
          target: null,
        ),
        'window',
        'not a multiple of 4',
      );
    });

    test('regwindow follows the same rules', () {
      _expectIssue(
        _check(
          set,
          ['pcie:0x20000000:regwindow=0x10000000'],
          board: _board,
          target: null,
        ),
        'regwindowsize',
        'regwindow=<addr> needs regwindowsize=<bytes>',
      );
      _expectIssue(
        _check(
          set,
          ['pcie:0x20000000:regwindowsize=4K'],
          board: _board,
          target: null,
        ),
        'regwindowsize',
        'without regwindow describes a BAR that decodes nothing',
      );
      _expectIssue(
        _check(
          set,
          ['pcie:0x20000000:regwindow=0x10000000,regwindowsize=3K'],
          board: _board,
          target: null,
        ),
        'regwindowsize',
        'power of two of at least 4K',
      );
      _expectIssue(
        _check(
          set,
          ['pcie:0x20000000:regwindow=0x10000001,regwindowsize=4K'],
          board: _board,
          target: null,
        ),
        'regwindow',
        'not a multiple of 4',
      );
    });

    test('both windows with good values have no issues', () {
      final ctx = _ctx(board: _board, target: null);
      final specs = _parse(set, [
        'pcie:0x20000000:window=0x80000000,windowsize=64K,'
            'regwindow=0x10000000,regwindowsize=4K',
      ], ctx);
      expect(
        set.check(specs, _ctx(board: _board, target: null, devices: specs)),
        isEmpty,
      );
    });
  });

  group('pcie apply', () {
    test('a window adds the BAR2 completer and the top ports', () async {
      final target = _target();
      final ctx = _ctx(board: _board, target: target, busDataWidth: 64);
      final specs = _parse(set, [
        'sram:0x80000000:64K',
        'pcie:0x20000000:window=0x80000000,windowsize=64K',
      ], ctx);
      final soc = _soc(target);
      soc.addMaster(_StubMaster(64));
      set.apply(
        soc,
        specs,
        _ctx(board: _board, target: target, busDataWidth: 64, devices: specs),
      );
      expect(soc.peripherals.last, isA<HarborPcieStatus>());
      for (final p in [
        'pcie_refclk_p',
        'pcie_refclk_n',
        'pcie_perst_n',
        'pcie_rxp',
        'pcie_rxn',
      ]) {
        expect(soc.inputs, contains(p));
      }
      expect(soc.outputs.keys, containsAll(['pcie_txp', 'pcie_txn']));
      expect(
        soc.subModules.whereType<HarborPcieMemoryCompleter>().map(
          (m) => m.name,
        ),
        ['pcie0_mem'],
      );
      await soc.build();
    });

    test('the register window joins the router', () async {
      final target = _target();
      final ctx = _ctx(board: _board, target: target);
      final specs = _parse(set, [
        'sram:0x80000000:64K',
        'sram2=sram:0x10000000:4K',
        'pcie:0x20000000:window=0x80000000,windowsize=64K,'
            'regwindow=0x10000000,regwindowsize=4K',
      ], ctx);
      final soc = _soc(target);
      soc.addMaster(_StubMaster(32));
      set.apply(
        soc,
        specs,
        _ctx(board: _board, target: target, devices: specs),
      );
      final names = soc.subModules
          .whereType<BridgeModule>()
          .map((m) => m.name)
          .toList();
      expect(names, containsAll(['pcie0_reg', 'pcie0_mem']));
      final reg = soc.subModules
          .whereType<HarborPcieMemoryCompleter>()
          .singleWhere((c) => c.registerMode);
      expect(reg.memoryOffset, 0x10000000);
      await soc.build();
    });
  });
}
