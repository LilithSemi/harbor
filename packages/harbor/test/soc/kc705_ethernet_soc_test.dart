import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

/// A PLL that makes the 125 MHz GMII TX clock from the 100 MHz sys clock.
class _EthIo extends BridgeModule
    with HarborDeviceTreeNodeProvider, HarborClockRateProvider {
  Logic get clk125 => output('clk125');

  _EthIo() : super('Kc705EthIo', name: 'io') {
    final clk = createPort('clk', PortDirection.input).port;
    final reset = createPort('reset', PortDirection.input).port;
    // VCO 1000 MHz, CLKOUT0 is 125 MHz.
    final pll = XilinxPlle2Adv(
      clkfboutMult: 10,
      divclkDivide: 1,
      clkinPeriod: 10.0,
      clkout0Divide: 8,
      name: 'eth_pll',
    );
    pll.input('CLKIN1').srcConnection! <= clk;
    pll.input('CLKIN2').srcConnection! <= Const(0);
    pll.input('CLKINSEL').srcConnection! <= Const(1);
    pll.input('CLKFBIN').srcConnection! <= pll.output('CLKFBOUT');
    pll.input('RST').srcConnection! <= reset;
    pll.input('PWRDWN').srcConnection! <= Const(0);
    final b = XilinxBufg(name: 'clk125_bufg');
    b.input('I').srcConnection! <= pll.output('CLKOUT0');
    addOutput('clk125') <= b.output('O').named('clk125_net');
  }

  @override
  Map<String, double> clockRates(String instance) => {
    '$instance.clk125_net': 125.0,
  };

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,kc705-eth-io'],
    reg: BusAddressRange(0x20000000, 0x1000),
  );
}

const _gmiiPorts = [
  'gmii_gtx_clk',
  'gmii_tx_clk',
  'gmii_txd',
  'gmii_tx_en',
  'gmii_tx_er',
  'gmii_rx_clk',
  'gmii_rxd',
  'gmii_rx_dv',
  'gmii_rx_er',
  'gmii_crs',
  'gmii_col',
];

HarborSoC _soc(HarborFpgaTarget target) {
  final soc = HarborSoC(
    name: 'Kc705Eth',
    compatible: 'test,kc705-eth',
    target: target,
    clocks: const [
      HarborClockConfig(
        name: 'sys',
        rate: HarborFixedClockRate(100000000),
        sourceFrequency: 200000000,
      ),
      HarborClockConfig(
        name: 'ref',
        rate: HarborFixedClockRate(200000000),
        sourceFrequency: 200000000,
      ),
    ],
  );
  final io = soc.addPeripheral(_EthIo());
  final mac = soc.addEthernetMac(
    baseAddress: 0x30000000,
    config: HarborEthernetConfig.kc705(),
    // The MAC is the only master, so it sets the fabric widths.
    dmaAddressWidth: 32,
    dmaDataWidth: 32,
    mdioPad: true,
    name: 'eth0',
  );
  soc.exposePin(mac, 'phy_rst_n', externalName: 'eth0_rst_n');
  soc.addPeripheral(
    HarborSram(baseAddress: 0x80000000, size: 0x1000, busAddressWidth: 32),
  );
  mac.input('clk125').srcConnection! <= io.clk125;
  for (final p in [..._gmiiPorts, 'mdc', 'mdio']) {
    soc.exposePin(mac, p, externalName: 'eth0_$p');
  }
  return soc;
}

final _xdcLine = RegExp(
  r'^set_property -dict \{PACKAGE_PIN (\S+) IOSTANDARD (\S+)(.*)\} '
  r'\[get_ports (\S+)\]$',
);

void main() {
  final board = HarborBoard.get('kc705');
  late Directory dir;
  late String xdc;
  late String rtl;
  late Map<String, String> sites;
  late HarborEthernetMac mac;
  late HarborSoC soc;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('harbor_kc705_eth_');
    soc = _soc(board.fpgaTarget(useHimbaechel: true));
    mac = soc.peripherals.whereType<HarborEthernetMac>().single;
    await soc.generateAll(dir, docs: false);
    xdc = File('${dir.path}/Kc705Eth.xdc').readAsStringSync();
    rtl = Directory('${dir.path}/rtl')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.sv'))
        .map((f) => f.readAsStringSync())
        .join('\n');
    sites = {
      for (final line in xdc.split('\n'))
        if (_xdcLine.firstMatch(line) case final m?)
          m.group(4)!: '${m.group(1)} ${m.group(2)}',
    };
  });

  tearDownAll(() async {
    dir.deleteSync(recursive: true);
    await Simulator.reset();
  });

  test('every eth0_gmii pin of the preset is bound', () {
    final want = {
      for (final e in board.pins.entries)
        if (e.key.startsWith('eth0_gmii_')) e.key: e.value,
    };
    expect(want, hasLength(25));
    for (final e in want.entries) {
      expect(sites[e.key], e.value, reason: e.key);
    }
    for (final p in ['eth0_mdc', 'eth0_mdio', 'eth0_rst_n']) {
      expect(sites[p], board.pins[p], reason: p);
    }
  });

  test('the PHY clocks are on clock capable balls', () {
    for (final p in ['eth0_gmii_rx_clk', 'eth0_gmii_tx_clk']) {
      expect(board.siteIsClockCapable(board.pins[p]!), isTrue, reason: p);
    }
  });

  test('the XDC times the GMII pins and clocks', () {
    for (final line in [
      'create_clock -name eth0_gmii_rx_clk -period 8.000 '
          '[get_ports eth0_gmii_rx_clk]',
      'create_generated_clock -name eth0_gmii_rx_clk_bufr '
          '-source [get_ports eth0_gmii_rx_clk] -divide_by 1 '
          '[get_pins -hierarchical -filter {NAME =~ *eth0/*/rx_bufr/O}]',
      'create_clock -name eth0_gmii_tx_clk -period 40.000 '
          '[get_ports eth0_gmii_tx_clk]',
      'create_generated_clock -name eth0_gmii_gtx_clk '
          '-source [get_pins -hierarchical -filter '
          '{NAME =~ *eth0/*/gtx_clk_oddr/C}] -multiply_by 1 -invert '
          '[get_ports eth0_gmii_gtx_clk]',
      'set_input_delay -clock eth0_gmii_rx_clk -max 5.500 '
          '[get_ports {eth0_gmii_rxd[*] eth0_gmii_rx_dv eth0_gmii_rx_er}]',
      'set_output_delay -clock eth0_gmii_gtx_clk -max 2.000 '
          '[get_ports {eth0_gmii_txd[*] eth0_gmii_tx_en eth0_gmii_tx_er}]',
      'create_clock -period 8.000 [get_nets io.clk125_net]',
      'create_clock -period 8.000 [get_nets eth0.eth_mac_rx.clk]',
    ]) {
      expect(xdc, contains(line));
    }
    expect(xdc, contains('tx_ack_speed_sync/sync_stage_0*'));
    expect(xdc, contains('tx_slow_fifo/wr_gray_sync0*'));
    expect(xdc, isNot(contains('bufgctrl')));
    expect(xdc, isNot(contains('timing-allow-fail')));
    // Himbaechel takes create_clock only on ports and nets.
    expect(xdc, isNot(contains(RegExp(r'create_clock[^\n]*get_pins'))));
  });

  test('the netlist has the I/O registers and the RX delay line', () {
    int count(String cell) =>
        RegExp('^\\s*$cell\\s', multiLine: true).allMatches(rtl).length;
    expect(count('BUFGCTRL'), 0);
    expect(count('BUFR'), 1);
    expect(count('BUFIO'), 1);
    expect(count('ODDR'), 11);
    expect(count('IDDR'), 10);
    expect(count('IDELAYE2'), 10);
    expect(count('IDELAYCTRL'), 1);
    expect(rtl, contains(RegExp(r'\.gmii_txd\(eth0_gmii_txd\)')));
    expect(rtl, contains(RegExp(r'\.gmii_rx_clk\(eth0_gmii_rx_clk\)')));
    expect(rtl, isNot(contains(RegExp(r'\.clk200\('))));
  });

  test('the IDELAYCTRL of the SoC takes the 200 MHz domain', () {
    final cell = soc.subModules.whereType<XilinxIdelayctrl>().single;
    expect(
      cell.input('REFCLK').srcConnection,
      same(soc.clockDomain('ref')!.clk),
    );
    expect(
      _rdyFlop(mac.input(HarborIdelayCtrlUser.rdyPort))?.parentModule,
      same(soc),
    );
  });

  test('the MAC holds the PHY in reset for 20 ms of the sys clock', () {
    expect(mac.clockFrequency, 100000000);
    expect(mac.phyResetHoldCycles, 2000000);
    expect(rtl, contains(RegExp(r'\.phy_rst_n\(eth0_rst_n\)')));
    expect(rtl, contains('phy_hold_count'));
  });

  test('the device tree has the MAC in gmii mode with the PHY at 7', () {
    final dts = File('${dir.path}/Kc705Eth.dts').readAsStringSync();
    expect(dts, contains('phy-mode = "gmii"'));
    expect(dts, contains('max-speed = <1000>'));
    expect(dts, contains('phy-handle = <&eth0_phy>;'));
    expect(dts, contains(RegExp(r'eth0_phy: ethernet-phy@7 \{\s*reg = <7>;')));
  });

  group('shared IDELAYCTRL', () => _sharedTests(board));
  group('the IDELAYCTRL cell', () => _cellTests(board));
}

/// The SoC RDY flop in the chain of drivers of [net], or null.
Logic? _rdyFlop(Logic net) {
  for (Logic? l = net; l != null; l = l.srcConnection) {
    if (l.name == HarborIdelayCtrlUser.rdyFlop) return l;
  }
  return null;
}

/// A block that takes the SoC IDELAYCTRL at [mhz].
class _RefUser extends BridgeModule
    with HarborDeviceTreeNodeProvider
    implements HarborIdelayCtrlUser {
  final int mhz;
  final String? loc;
  final int base;

  _RefUser(
    this.mhz, {
    this.loc,
    this.base = 0x20001000,
    String name = 'ref_user',
  }) : super('RefUser$mhz', name: name) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    addInput(HarborIdelayCtrlUser.rdyPort, Logic());
    addOutput(HarborIdelayCtrlUser.rstPort) <= input('reset');
  }

  @override
  int? get idelayRefMhz => mhz;

  @override
  bool get ownIdelayCtrl => false;

  @override
  String? get idelayLoc => loc;

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,ref-user'],
    reg: BusAddressRange(base, 0x1000),
  );
}

/// The KC705 SoC with the DDR3 PHY and the GMII MAC.
(HarborSoC, HarborDdr3, HarborEthernetMac) _ddrSoc(HarborFpgaTarget target) {
  final soc = HarborSoC(
    name: 'Kc705EthDdr',
    compatible: 'test,kc705-eth-ddr',
    target: target,
    fabricKind: HarborFabricKind.axi4,
    fabricClockDomain: 'bus',
    clocks: const [
      HarborClockConfig(
        name: 'core',
        rate: HarborFixedClockRate(50000000),
        sourceFrequency: 200000000,
        source: HarborClockSource.ddr3Core,
        isPrimary: true,
      ),
      HarborClockConfig(
        name: 'bus',
        rate: HarborFixedClockRate(83333333),
        sourceFrequency: 200000000,
        source: HarborClockSource.ddr3Controller,
      ),
    ],
    xilinxDdr3Tree: const XilinxDdr3TreeSpec.kc705(coreClkHz: 50000000),
  );
  final tree = soc.xilinxDdr3Clocks!;
  final ddr = soc.addPeripheral(
    HarborDdr3(
      board: HarborDdr3Board.kc705(),
      baseAddress: 0x80000000,
      clockHz: (tree.controllerClkMhz * 1e6).round(),
      busAddressWidth: 32,
      busDataWidth: 32,
      protocol: HarborFabricKind.axi4,
      idWidth: 4,
      sameClock: true,
      target: target,
      ddrCkMhz: tree.ddrCkMhz,
      useSpd: false,
      idelayCtrl: false,
    ),
    clockDomainName: 'bus',
  );
  ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
  ddr.input('ddr_ck90_fast').srcConnection! <= tree.ddrCk90;
  final io = soc.addPeripheral(_EthIo(), clockDomainName: 'bus');
  final mac = soc.addEthernetMac(
    baseAddress: 0x30000000,
    config: HarborEthernetConfig.kc705(),
    dmaAddressWidth: 32,
    dmaDataWidth: 32,
    mdioPad: true,
    clockDomainName: 'bus',
    name: 'eth0',
  );
  mac.input('clk125').srcConnection! <= io.clk125;
  return (soc, ddr, mac);
}

void _sharedTests(HarborBoard board) {
  int count(String rtl, String cell) =>
      RegExp('^\\s*$cell\\s', multiLine: true).allMatches(rtl).length;

  String readRtl(Directory dir) => Directory('${dir.path}/rtl')
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.sv'))
      .map((f) => f.readAsStringSync())
      .join('\n');

  test(
    'the DDR3 PHY and the GMII MAC share one IDELAYCTRL on the tree ref',
    () async {
      final (soc, ddr, mac) = _ddrSoc(board.fpgaTarget(useHimbaechel: true));
      final dir = Directory.systemTemp.createTempSync('harbor_kc705_eth_ddr_');
      addTearDown(() async {
        dir.deleteSync(recursive: true);
        await Simulator.reset();
      });
      await soc.generateAll(dir, docs: false);
      final rtl = readRtl(dir);
      expect(count(rtl, 'IDELAYCTRL'), 1);
      final top = File('${dir.path}/rtl/Kc705EthDdr.sv').readAsStringSync();
      expect(count(top, 'IDELAYCTRL'), 1);
      expect(top, contains('(* IODELAY_GROUP = "harbor_iodelay" *)'));
      expect(rtl, isNot(contains('IODELAY_GROUP = "ddr3_iodelay"')));
      final cell = soc.subModules.whereType<XilinxIdelayctrl>().single;
      final ref = cell.input('REFCLK').srcConnection!;
      expect(ref, same(soc.xilinxDdr3Clocks!.idelayRef));
      for (final m in [ddr, mac]) {
        final rdy = m.input(HarborIdelayCtrlUser.rdyPort);
        expect(
          _rdyFlop(rdy),
          same(_rdyFlop(mac.input(HarborIdelayCtrlUser.rdyPort))),
          reason: m.name,
        );
        expect(_rdyFlop(rdy), isNotNull, reason: m.name);
        expect((m as HarborIdelayCtrlUser).idelayRefMhz, 200, reason: m.name);
      }
      expect(ddr.inputs.containsKey('ddr_idelay_ref'), isFalse);
      expect(mac.inputs.containsKey('clk200'), isFalse);
      expect(top, contains(RegExp(r'\.idelayctrl_rdy\(')));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test('two users with different references are a config error', () async {
    final soc = _soc(board.fpgaTarget(useHimbaechel: true));
    soc.addPeripheral(_RefUser(300));
    addTearDown(Simulator.reset);
    await expectLater(
      soc.build(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('different references'), contains('300 MHz')),
        ),
      ),
    );
  });

  test('a GMII MAC with no reference clock is a config error', () async {
    final soc = HarborSoC(
      name: 'Kc705NoRef',
      compatible: 'test,kc705-no-ref',
      target: board.fpgaTarget(useHimbaechel: true),
      clocks: const [
        HarborClockConfig(
          name: 'sys',
          rate: HarborFixedClockRate(100000000),
          sourceFrequency: 200000000,
        ),
      ],
    );
    soc.addEthernetMac(
      baseAddress: 0x30000000,
      config: HarborEthernetConfig.kc705(),
      dmaAddressWidth: 32,
      dmaDataWidth: 32,
      name: 'eth0',
    );
    addTearDown(Simulator.reset);
    await expectLater(
      soc.build(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('no clock domain at 200 MHz'),
        ),
      ),
    );
  });

  test('a block with its own IDELAYCTRL is refused', () {
    final soc = _soc(board.fpgaTarget(useHimbaechel: true));
    expect(
      () => soc.addPeripheral(
        HarborEthernetMac(
          baseAddress: 0x40000000,
          config: HarborEthernetConfig.kc705(),
          fabricKind: soc.fabricKind,
          target: soc.target!,
          name: 'eth1',
        ),
      ),
      throwsArgumentError,
    );
  });
}

/// A block that builds two IDELAYCTRL cells of its own.
class _TwoCells extends BridgeModule with HarborDeviceTreeNodeProvider {
  _TwoCells() : super('TwoCells', name: 'two_cells') {
    final clk = createPort('clk', PortDirection.input).port;
    final reset = createPort('reset', PortDirection.input).port;
    for (var i = 0; i < 2; i++) {
      final c = addSubModule(
        XilinxIdelayctrl(refclk: clk, rst: reset, name: 'cell_$i'),
      );
      addOutput('rdy_$i') <= c.rdy;
    }
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,two-cells'],
    reg: BusAddressRange(0x20003000, 0x1000),
  );
}

/// A SoC with a 200 MHz domain and [users].
HarborSoC _refSoc(HarborDeviceTarget target, List<BridgeModule> users) {
  final soc = HarborSoC(
    name: 'RefSoc',
    compatible: 'test,ref-soc',
    target: target,
    clocks: const [
      HarborClockConfig(
        name: 'sys',
        rate: HarborFixedClockRate(100000000),
        sourceFrequency: 200000000,
      ),
      HarborClockConfig(
        name: 'ref',
        rate: HarborFixedClockRate(200000000),
        sourceFrequency: 200000000,
      ),
    ],
  );
  for (final u in users) {
    soc.addPeripheral(u);
  }
  return soc;
}

void _cellTests(HarborBoard board) {
  tearDown(Simulator.reset);

  XilinxIdelayctrl cellOf(HarborSoC soc) =>
      soc.subModules.whereType<XilinxIdelayctrl>().single;

  test('one user keeps its LOC', () async {
    final soc = _refSoc(board.fpgaTarget(useHimbaechel: true), [
      _RefUser(200, loc: 'IDELAYCTRL_X1Y0'),
    ]);
    await soc.build();
    expect(cellOf(soc).loc, 'IDELAYCTRL_X1Y0');
    expect(cellOf(soc).iodelayGroup, HarborIdelayCtrlUser.group);
  });

  test('two users drop the LOC', () async {
    final soc = _refSoc(board.fpgaTarget(useHimbaechel: true), [
      _RefUser(200, loc: 'IDELAYCTRL_X1Y0'),
      _RefUser(200, loc: 'IDELAYCTRL_X0Y2', base: 0x20002000, name: 'ref_b'),
    ]);
    await soc.build();
    expect(cellOf(soc).loc, isNull);
  });

  test('a SoC with two IDELAYCTRL cells throws', () async {
    final soc = _refSoc(board.fpgaTarget(useHimbaechel: true), [_TwoCells()]);
    await expectLater(
      soc.build(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('has 2 IDELAYCTRL cells'),
        ),
      ),
    );
  });

  test('a user on a target that is not Xilinx 7-series throws', () async {
    final soc = _refSoc(const HarborSimTarget(), [_RefUser(200)]);
    await expectLater(
      soc.build(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('only a Xilinx 7-series target has'),
        ),
      ),
    );
  });
}
