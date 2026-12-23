import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

/// A PLL that makes the 125 MHz GMII TX clock and the 200 MHz IDELAYCTRL
/// reference from the 100 MHz sys clock.
class _EthIo extends BridgeModule
    with HarborDeviceTreeNodeProvider, HarborClockRateProvider {
  Logic get clk125 => output('clk125');
  Logic get clk200 => output('clk200');

  _EthIo() : super('Kc705EthIo', name: 'io') {
    final clk = createPort('clk', PortDirection.input).port;
    final reset = createPort('reset', PortDirection.input).port;
    // VCO 1000 MHz, CLKOUT0 is 125 MHz and CLKOUT1 is 200 MHz.
    final pll = XilinxPlle2Adv(
      clkfboutMult: 10,
      divclkDivide: 1,
      clkinPeriod: 10.0,
      clkout0Divide: 8,
      clkout1Divide: 5,
      name: 'eth_pll',
    );
    pll.input('CLKIN1').srcConnection! <= clk;
    pll.input('CLKIN2').srcConnection! <= Const(0);
    pll.input('CLKINSEL').srcConnection! <= Const(1);
    pll.input('CLKFBIN').srcConnection! <= pll.output('CLKFBOUT');
    pll.input('RST').srcConnection! <= reset;
    pll.input('PWRDWN').srcConnection! <= Const(0);
    for (final (out, n) in [('CLKOUT0', 'clk125'), ('CLKOUT1', 'clk200')]) {
      final b = XilinxBufg(name: '${n}_bufg');
      b.input('I').srcConnection! <= pll.output(out);
      addOutput(n) <= b.output('O').named('${n}_net');
    }
  }

  @override
  Map<String, double> clockRates(String instance) => {
    '$instance.clk125_net': 125.0,
    '$instance.clk200_net': 200.0,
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
  mac.input('clk200').srcConnection! <= io.clk200;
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

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('harbor_kc705_eth_');
    final soc = _soc(board.fpgaTarget(useHimbaechel: true));
    mac = soc.peripherals.whereType<HarborEthernetMac>().single;
    await soc.generateAll(dir);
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
      'create_clock -period 5.000 [get_nets io.clk200_net]',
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
    expect(rtl, contains(RegExp(r'\.clk200\(')));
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
}
