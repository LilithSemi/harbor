import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _bar2 = HarborPcieEndpointConfig(bar2Bytes: 1 << 16, msiVectors: 2);

HarborFpgaTarget _target(HarborBoard board, {bool himbaechel = true}) =>
    board.fpgaTarget(
      pins: [
        'clk',
        'clk_n',
        'uart_tx',
        'uart_rx',
        'pcie_refclk_p',
        for (final g in board.gpioGroups.values) ...g.pins,
      ],
      extraPins: {
        'pcie_refclk_n': board.pins['pcie_refclk_n']!,
        'pcie_perst_n': board.pins['pcie_perst_n']!,
        ...board.pcieLane0Pins,
      },
      useHimbaechel: himbaechel,
    );

HarborSoC _soc(
  HarborFpgaTarget target,
  HarborFabricKind kind, {
  int dmaChannels = 1,
  int? bar2Memory = 0x80000000,
  HarborPcieEndpointConfig config = _bar2,
  bool gen2 = true,
}) {
  final soc = HarborSoC(
    name: 'PcieHelperSoc',
    compatible: 'test,pcie-helper',
    target: target,
    fabricKind: kind,
    clocks: const [
      HarborClockConfig(
        name: 'sys',
        rate: HarborFixedClockRate(100000000),
        sourceFrequency: 200000000,
      ),
    ],
  );
  final uart = soc.addPeripheral(
    HarborUart(baseAddress: 0x10000000, fabricKind: kind),
  );
  soc.exposePin(uart, 'tx', externalName: 'uart_tx');
  soc.exposePin(uart, 'rx', externalName: 'uart_rx');
  soc.addPeripheral(
    HarborSram(
      baseAddress: 0x80000000,
      size: 1 << 16,
      target: target,
      dataWidth: 64,
      busAddressWidth: 32,
      protocol: kind,
    ),
  );
  soc.addPcieEndpoint(
    baseAddress: 0x20000000,
    config: config,
    gen2: gen2,
    dmaChannels: dmaChannels,
    bar2Memory: bar2Memory,
    memoryRanges: const [BusAddressRange(0x80000000, 1 << 16)],
  );
  final gpio = soc.addPeripheral(
    HarborGpio(baseAddress: 0x10001000, fabricKind: kind),
  );
  soc.bindBoardGpio(gpio, HarborBoard.get('kc705'));
  return soc;
}

final _xdcLine = RegExp(
  r'^set_property -dict \{PACKAGE_PIN (\S+)(.*)\} \[get_ports (\S+)\]$',
);

void main() {
  tearDown(() async => Simulator.reset());

  final board = HarborBoard.get('kc705');

  group('a KC705 SoC with the endpoint and GPIO helpers', () {
    late Directory dir;
    late String xdc;
    late String dts;

    setUpAll(() async {
      final soc = _soc(_target(board), HarborFabricKind.axi4);
      dir = Directory.systemTemp.createTempSync('harbor_kc705_pcie_');
      await soc.generateAll(dir);
      xdc = File('${dir.path}/PcieHelperSoc.xdc').readAsStringSync();
      dts = soc.generateDts();
    });

    tearDownAll(() async {
      dir.deleteSync(recursive: true);
      await Simulator.reset();
    });

    test('the pcie pins are bound to the preset sites', () {
      final sites = {
        for (final line in xdc.split('\n'))
          if (_xdcLine.firstMatch(line) case final m?) m.group(3)!: m.group(1)!,
      };
      for (final (port, pin) in [
        ('pcie_refclk_p', 'pcie_refclk_p'),
        ('pcie_refclk_n', 'pcie_refclk_n'),
        ('pcie_perst_n', 'pcie_perst_n'),
        ('pcie_rxp', 'pcie_rxp[0]'),
        ('pcie_rxn', 'pcie_rxn[0]'),
        ('pcie_txp', 'pcie_txp[0]'),
        ('pcie_txn', 'pcie_txn[0]'),
      ]) {
        expect(sites[port], board.pins[pin]!.split(' ').first, reason: port);
      }
      expect(sites['pcie_rxp'], 'M6');
      expect(sites['pcie_txp'], 'L4');
    });

    test('the XDC times the four endpoint clocks', () {
      const p = 'pcie_endpoint.pcie_phy.gtx_pcie_phy.pipe_clock';
      for (final (net, ns) in [
        ('pclk', '4.000'),
        ('userclk1', '8.000'),
        ('oob_clk', '16.000'),
        ('txoutclk_buf', '10.000'),
      ]) {
        expect(xdc, contains('create_clock -period $ns [get_nets $p.$net]'));
      }
    });

    test('the endpoint is placed next to the hard block', () {
      expect(
        xdc,
        contains(
          'set_property LOC SLICE_X125Y171 [get_cells '
          'pcie_endpoint.pcie_trn_axi.trntd31_nff]',
        ),
      );
    });

    test('the nextpnr script has the rates', () async {
      final soc = _soc(
        _target(board, himbaechel: false),
        HarborFabricKind.axi4,
      );
      final out = Directory.systemTemp.createTempSync('harbor_kc705_pcie_py_');
      addTearDown(() => out.deleteSync(recursive: true));
      await soc.generateAll(out);
      final py = File(
        '${out.path}/support/nextpnr/pll_clocks.py',
      ).readAsStringSync();
      const p = 'pcie_endpoint.pcie_phy.gtx_pcie_phy.pipe_clock';
      expect(py, contains("('$p.pclk', 250.00)"));
      expect(py, contains("('$p.userclk1', 125.00)"));
    });

    test('the Makefile has the reference clock patch', () {
      final mk = File('${dir.path}/Makefile').readAsStringSync();
      expect(mk, contains('GTXE2_CHANNEL.GTREFCLK1_USED'));
    });

    test('the device tree has the status node', () {
      expect(dts, contains('harbor,pcie-endpoint'));
      expect(dts, contains('max-link-speed = <2>;'));
      expect(dts, contains('num-lanes = <1>;'));
      expect(dts, contains('harbor,msi-vectors = <2>;'));
      expect(dts, contains('harbor,dma;'));
      expect(dts, contains('harbor,bar2-bytes = <65536>;'));
      expect(dts, contains('0x20000000'));
    });

    test('the GPIO pins are bound to the preset sites', () {
      final sites = {
        for (final line in xdc.split('\n'))
          if (_xdcLine.firstMatch(line) case final m?) m.group(3)!: m.group(1)!,
      };
      for (final g in board.gpioGroups.values) {
        for (final pin in g.pins) {
          expect(sites[pin], board.pins[pin]!.split(' ').first, reason: pin);
        }
      }
      expect(sites['btn_c'], 'G12');
      expect(sites['dip[3]'], 'Y28');
      expect(sites['led[7]'], 'F16');
    });

    test('the device tree names the GPIO lines', () {
      expect(dts, contains('"btn_c", "btn_n", "btn_s", "btn_w", "btn_e"'));
      expect(dts, contains('"led[6]", "led[7]"'));
    });
  });

  test('the DMA and the completer are masters of the fabric', () async {
    final soc = _soc(_target(board), HarborFabricKind.axi4);
    final dir = Directory.systemTemp.createTempSync('harbor_kc705_pcie_m_');
    addTearDown(() => dir.deleteSync(recursive: true));
    await soc.generateAll(dir);
    // Each master joins through its crossing and a fabric slave port.
    final crossings = soc.subModules.whereType<HarborPcieMemoryCrossing>();
    expect(crossings.map((m) => m.name), ['pcie_dma_cdc', 'pcie_mem_cdc']);
    for (final p in ['dma', 'mem']) {
      expect(soc.tryOutput('pcie_${p}_debug_dropped'), isNull, reason: p);
    }
    // The DMA takes every completion, so a stray tag reaches its stale count.
    final router = soc.subModules.whereType<HarborPcieRouter>().single;
    final dma = router.clients.singleWhere((c) => c.name == 'dma');
    expect(dma.takesCompletions, isTrue);
    expect(dma.completionTags, isNull);
  });

  for (final kind in [HarborFabricKind.wishbone, HarborFabricKind.tilelink]) {
    test('the helper builds on a ${kind.name} fabric', () async {
      final soc = _soc(_target(board), kind);
      final dir = Directory.systemTemp.createTempSync('harbor_kc705_pcie_k_');
      addTearDown(() => dir.deleteSync(recursive: true));
      await soc.generateAll(dir);
      expect(File('${dir.path}/PcieHelperSoc.xdc').existsSync(), isTrue);
    });
  }

  test('each function is an option', () async {
    final soc = _soc(
      _target(board),
      HarborFabricKind.axi4,
      dmaChannels: 0,
      bar2Memory: null,
      config: const HarborPcieEndpointConfig(),
    );
    final dir = Directory.systemTemp.createTempSync('harbor_kc705_pcie_o_');
    addTearDown(() => dir.deleteSync(recursive: true));
    await soc.generateAll(dir);
    final dts = soc.generateDts();
    expect(dts, isNot(contains('harbor,dma')));
    expect(dts, isNot(contains('harbor,bar2-bytes')));
    expect(soc.subModules.whereType<HarborPcieMemoryCrossing>(), isEmpty);
    expect(soc.subModules.whereType<HarborPcieDma>(), isEmpty);
    expect(soc.subModules.whereType<HarborPcieMemoryCompleter>(), isEmpty);
  });

  test('a target without the lane pins is refused with the fix', () {
    final target = board.fpgaTarget(pins: ['clk', 'clk_n']);
    expect(
      () => _soc(target, HarborFabricKind.axi4),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          allOf(contains('pcie_perst_n'), contains('pcieLane0Pins')),
        ),
      ),
    );
  });

  test('a BAR2 window needs a BAR2 in the config', () {
    expect(
      () => _soc(
        _target(board),
        HarborFabricKind.axi4,
        config: const HarborPcieEndpointConfig(),
      ),
      throwsArgumentError,
    );
  });

  test('more than one DMA engine is refused', () {
    expect(
      () => _soc(_target(board), HarborFabricKind.axi4, dmaChannels: 2),
      throwsArgumentError,
    );
  });

  test('the lane 0 pins of the board are the 1 bit port names', () {
    expect(board.pcieLane0Pins.keys, [
      'pcie_rxp',
      'pcie_rxn',
      'pcie_txp',
      'pcie_txn',
    ]);
    expect(board.pcieLane0Pins['pcie_txn'], 'L3 MGT');
    expect(HarborBoard.get('ulx3s-85f').pcieLane0Pins, isEmpty);
  });
}
