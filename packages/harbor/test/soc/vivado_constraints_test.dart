import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

/// A clock net with no PLL, MMCM or BUFR in front of it.
class _PlainClock extends BridgeModule
    with HarborDeviceTreeNodeProvider, HarborClockRateProvider {
  _PlainClock() : super('PlainClock', name: 'plain') {
    final clk = createPort('clk', PortDirection.input).port;
    createPort('reset', PortDirection.input);
    addOutput('out_clk') <= ~clk;
  }

  @override
  Map<String, double> clockRates(String instance) => {
    '$instance.out_clk': 50.0,
  };

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,plain-clock'],
    reg: BusAddressRange(0x20000000, 0x1000),
  );
}

/// A FIFO between two clocks of the SoC.
class _FifoHolder extends BridgeModule with HarborDeviceTreeNodeProvider {
  _FifoHolder() : super('FifoHolder', name: 'holder') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final wrClk = createPort('wr_clk', PortDirection.input).port;
    final rdClk = createPort('rd_clk', PortDirection.input).port;
    final sync = addSubModule(HarborCdcSync(name: 'xsync'));
    sync.input('dst_clk').srcConnection! <= rdClk;
    sync.input('dst_reset').srcConnection! <= Const(0);
    sync.input('async_in').srcConnection! <= Const(0);
    final fifo = addSubModule(HarborCdcFifo(name: 'xfifo'));
    fifo.input('wr_clk').srcConnection! <= wrClk;
    fifo.input('rd_clk').srcConnection! <= rdClk;
    for (final p in ['wr_reset', 'wr_en', 'rd_reset', 'rd_en']) {
      fifo.input(p).srcConnection! <= Const(0);
    }
    fifo.input('wr_data').srcConnection! <= Const(0, width: 32);
    addOutput('rd_data', width: 32) <= fifo.output('rd_data');
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,fifo-holder'],
    reg: BusAddressRange(0x21000000, 0x1000),
  );
}

/// A parent that is not a Harbor module, with a synchronizer two levels down.
class _Wrapped extends BridgeModule with HarborDeviceTreeNodeProvider {
  _Wrapped() : super('Wrapped', name: 'wrapped') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final rdClk = createPort('rd_clk', PortDirection.input).port;
    final inner = addSubModule(BridgeModule('Inner', name: 'inner'));
    final innerClk = inner.createPort('rd_clk', PortDirection.input).port;
    innerClk.srcConnection! <= rdClk;
    final sync = inner.addSubModule(HarborCdcSync(name: 'deep_sync'));
    sync.input('dst_clk').srcConnection! <= innerClk;
    sync.input('dst_reset').srcConnection! <= Const(0);
    sync.input('async_in').srcConnection! <= Const(0);
    inner.addOutput('q') <= sync.output('sync_out');
    addOutput('q') <= inner.output('q');
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,wrapped'],
    reg: BusAddressRange(0x22000000, 0x1000),
  );
}

/// A holder with a waist FIFO, a flop with a stable value, a TCK style
/// synchronizer and a join reset chain.
class _Mixed extends BridgeModule
    with HarborDeviceTreeNodeProvider, HarborQuasiStatic {
  _Mixed() : super('MixedHolder', name: 'mixed') {
    final clk = createPort('clk', PortDirection.input).port;
    final reset = createPort('reset', PortDirection.input).port;
    final wrClk = createPort('wr_clk', PortDirection.input).port;
    final rdClk = createPort('rd_clk', PortDirection.input).port;
    final fifo = HarborWaistCdcFifo(
      wrClk: wrClk,
      wrReset: Const(0),
      wrEn: Const(0),
      wrData: Const(0, width: 8),
      rdClk: rdClk,
      rdReset: Const(0),
      rdEn: Const(0),
      depth: 16,
      name: 'wfifo',
    );
    final hold = Logic(name: 'hold_value', width: 8);
    Sequential(wrClk, [hold < hold + 1]);
    final tck0 = Logic(name: 'mode_tck0');
    final tck1 = Logic(name: 'mode_tck1');
    Sequential(rdClk, [tck0 < hold[0], tck1 < tck0]);
    final s1 = Logic(name: 'addr_s1');
    final s2 = Logic(name: 'addr_s2');
    Sequential(rdClk, [s1 < hold[1], s2 < s1]);
    final joined = harborCdcJoinReset(rdClk, reset, clk, name: 'mx_join');
    final branch = addSubModule(HarborRegisteredResetBranch(name: 'rbranch'));
    branch.input('clk').srcConnection! <= rdClk;
    branch.input('reset_assert').srcConnection! <= reset;
    branch.input('release_in').srcConnection! <= tck1;
    final wide = addSubModule(
      HarborRegisteredResetBranch(name: 'rbranch2', copies: 2),
    );
    wide.input('clk').srcConnection! <= rdClk;
    wide.input('reset_assert').srcConnection! <= reset;
    wide.input('release_in').srcConnection! <= tck1;
    addOutput('q', width: 8) <= fifo.output('rd_data') ^ hold;
    addOutput('b') <= branch.output('reset_out') ^ wide.output('reset_out_1');
    addOutput('t') <= tck1 | joined | s2;
  }

  @override
  List<String> get quasiStaticStems => const ['hold_value'];

  @override
  List<String> get quasiStaticSampleStems => const ['mode_tck0'];

  @override
  String get quasiStaticClock => 'rd_clk';

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,mixed'],
    reg: BusAddressRange(0x24000000, 0x1000),
  );
}

/// A holder of a BSCANE2.
class _Jtag extends BridgeModule with HarborDeviceTreeNodeProvider {
  _Jtag() : super('JtagHolder', name: 'jtag') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final b = addSubModule(XilinxBscane2(jtagChain: 4));
    b.input('TDO').srcConnection! <= Const(0);
    addOutput('tck') <= b.output('TCK');
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,jtag'],
    reg: BusAddressRange(0x23000000, 0x1000),
  );
}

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

HarborSoC _ethSoc(HarborFpgaTarget target) {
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
      // The reference of the IDELAYCTRL of the SoC.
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

/// A KC705 SoC with DDR3 on the IDELAYCTRL of the SoC.
HarborSoC _ddrSoc() {
  final target = HarborBoard.get('kc705:toolchain=vivado').fpgaTarget();
  final soc = HarborSoC(
    name: 'Kc705Ddr',
    compatible: 'test,kc705-ddr',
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
        tolerancePpm: 100,
      ),
    ],
    xilinxDdr3Tree: const XilinxDdr3TreeSpec.kc705(coreClkHz: 50000000),
  );
  final tree = soc.xilinxDdr3Clocks!;
  final shape = soc.memoryBusShape();
  final ddr = soc.addPeripheral(
    HarborDdr3(
      config: HarborDdrConfig.kc705(),
      baseAddress: 0x80000000,
      clockHz: (tree.controllerClkMhz * 1e6).round(),
      busAddressWidth: 32,
      busDataWidth: 32,
      protocol: HarborFabricKind.axi4,
      idWidth: shape.idWidth,
      exclusive: shape.exclusive,
      target: target,
      ddrCkMhz: tree.ddrCkMhz,
      idelayCtrl: false,
      useSpd: false,
    ),
  );
  ddr.input('ddr_clk').srcConnection! <= tree.controllerClk;
  ddr.input('ddr_reset').srcConnection! <= soc.clockDomain('core')!.reset;
  ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
  ddr.input('ddr_ck90_fast').srcConnection! <= tree.ddrCk90;
  for (final pad in [
    'sdram_ck',
    'sdram_ck_n',
    'sdram_cke',
    'sdram_cs_n',
    'sdram_ras_n',
    'sdram_cas_n',
    'sdram_we_n',
    'sdram_ba',
    'sdram_addr',
    'sdram_dm',
    'sdram_dq',
    'sdram_dqs',
    'sdram_dqs_n',
    'sdram_odt',
    'sdram_reset_n',
  ]) {
    soc.exposePin(ddr, pad, externalName: pad);
  }
  return soc;
}

/// The two XDC files, the joined XDC and the joined RTL of a generated [soc].
Future<({String pre, String timing, String xdc, String rtl, String tcl})>
_generate(HarborSoC soc) async {
  final dir = Directory.systemTemp.createTempSync('harbor_vivado_xdc_');
  try {
    await soc.generateAll(dir, docs: false);
    final pre = File('${dir.path}/${soc.name}.xdc').readAsStringSync();
    final timingFile = File('${dir.path}/${soc.name}_timing.xdc');
    final timing = timingFile.existsSync() ? timingFile.readAsStringSync() : '';
    return (
      pre: pre,
      timing: timing,
      xdc: '$pre$timing',
      tcl: File('${dir.path}/build.tcl').existsSync()
          ? File('${dir.path}/build.tcl').readAsStringSync()
          : '',
      rtl: Directory('${dir.path}/rtl')
          .listSync()
          .whereType<File>()
          .map((f) => f.readAsStringSync())
          .join('\n'),
    );
  } finally {
    dir.deleteSync(recursive: true);
  }
}

HarborSoC _soc({
  required bool plainClock,
  bool extra = false,
  bool wrapped = false,
  bool jtag = false,
  bool mixed = false,
}) {
  final soc = HarborSoC(
    name: 'VivadoSoc',
    compatible: 'test,vivado',
    target: const HarborFpgaTarget.spartan7(
      device: 'xc7s50',
      package: 'csga324',
      frequency: 100000000,
      pinMap: {'clk': 'R2 LVCMOS33'},
    ),
    clocks: [
      HarborClockConfig.fixed(
        name: 'sys',
        frequency: 50000000,
        sourceFrequency: 100000000,
      ),
      HarborClockConfig.related('periph', relatedTo: 'sys', mul: 1, div: 2),
      HarborClockConfig.fixed(
        name: 'other',
        frequency: 25000000,
        sourceFrequency: 100000000,
      ),
      if (extra)
        HarborClockConfig.fixed(
          name: 'extra',
          frequency: 10000000,
          sourceFrequency: 100000000,
        ),
    ],
  );
  final holder = soc.addPeripheral(_FifoHolder());
  holder.input('wr_clk').srcConnection! <= soc.clockDomain('sys')!.clk;
  holder.input('rd_clk').srcConnection! <= soc.clockDomain('other')!.clk;
  soc.addPeripheral(
    HarborSram(baseAddress: 0x80000000, size: 0x1000, busAddressWidth: 32),
  );
  if (wrapped) {
    final w = soc.addPeripheral(_Wrapped());
    w.input('rd_clk').srcConnection! <= soc.clockDomain('other')!.clk;
  }
  if (jtag) soc.addPeripheral(_Jtag());
  if (mixed) {
    final m = soc.addPeripheral(_Mixed());
    m.input('wr_clk').srcConnection! <= soc.clockDomain('sys')!.clk;
    m.input('rd_clk').srcConnection! <= soc.clockDomain('other')!.clk;
  }
  if (plainClock) soc.addPeripheral(_PlainClock());
  return soc;
}

const _legalCommands = {
  'set_property',
  'create_clock',
  'create_generated_clock',
  'set_input_delay',
  'set_output_delay',
  'set_max_delay',
  'set_bus_skew',
  'set_multicycle_path',
  'set_false_path',
  'set_clock_groups',
  'create_waiver',
};

void main() {
  tearDown(() async => Simulator.reset());

  group('vivado xdc', () {
    test('PLL domains get no create_clock on a net', () async {
      final xdc = (await _generate(_soc(plainClock: false))).xdc;
      expect(xdc, contains('create_clock -period 10.000 [get_ports clk]'));
      expect(xdc, isNot(contains(RegExp(r'create_clock[^\n]*get_nets'))));
      expect(xdc, isNot(contains('timing-allow-fail')));
    });

    test('a net with no derivable source keeps its create_clock', () async {
      final xdc = (await _generate(_soc(plainClock: true))).xdc;
      expect(
        xdc,
        contains('create_clock -period 20.000 [get_nets plain/out_clk]'),
      );
    });

    test(
      'a pair with a CDC FIFO has no pair line, other unrelated pairs do',
      () async {
        final covered = (await _generate(_soc(plainClock: false))).xdc;
        expect(covered, isNot(contains('-from [get_clocks')));
        final xdc = (await _generate(_soc(plainClock: false, extra: true))).xdc;
        expect(xdc, isNot(contains('set_clock_groups')));
        final lines = xdc
            .split('\n')
            .where(
              (l) => l.startsWith(
                'set_max_delay -datapath_only -from [get_clocks',
              ),
            )
            .toList();
        expect(lines, hasLength(6));
        for (final l in lines) {
          expect(l, matches(RegExp(r' (20|40|100)\.000$')));
        }
      },
    );

    test('the CDC FIFO has gray pointer delays and skew', () async {
      final xdc = (await _generate(_soc(plainClock: false))).xdc;
      for (final cmd in ['set_max_delay -datapath_only', 'set_bus_skew']) {
        expect(
          xdc,
          contains(
            '$cmd -from [get_cells -hierarchical -filter {REF_NAME =~ FD* && '
            '(NAME =~ holder/xfifo/wr_ptr_gray_reg* || '
            'NAME =~ */holder/xfifo/wr_ptr_gray_reg*)}] -to [get_cells '
            '-hierarchical -filter {REF_NAME =~ FD* && '
            '(NAME =~ holder/xfifo/wr_gray_sync0_reg* || '
            'NAME =~ */holder/xfifo/wr_gray_sync0_reg*)}] 40.000',
          ),
        );
        expect(xdc, contains('NAME =~ holder/xfifo/rd_gray_sync0_reg* || '));
      }
      expect(xdc, contains('rd_gray_sync0_reg*)}] 20.000'));
    });

    test('a synchronizer and the FIFO storage get delay lines', () async {
      final xdc = (await _generate(_soc(plainClock: false))).xdc;
      expect(
        xdc,
        contains(
          'set_max_delay -datapath_only -from [all_clocks] '
          '-to [get_cells -hierarchical -filter '
          '{REF_NAME =~ FD* && (NAME =~ holder/xsync/sync_stage_0_reg* || '
          'NAME =~ */holder/xsync/sync_stage_0_reg*)}] 40.000',
        ),
      );
      expect(
        xdc,
        contains(
          'set_max_delay -datapath_only -from [get_cells -hierarchical '
          '-filter {REF_NAME =~ FD* && (NAME =~ holder/xfifo/mem_*_reg* || '
          'NAME =~ */holder/xfifo/mem_*_reg*)}] 40.000',
        ),
      );
    });

    test('a waist FIFO RAM and a held value get delay lines', () async {
      final xdc = (await _generate(_soc(plainClock: false, mixed: true))).xdc;
      expect(
        xdc,
        contains(
          'if {[llength [set ram [get_cells -quiet -hierarchical -filter '
          '{REF_NAME =~ RAM* && (NAME =~ mixed/wfifo/mem/* || '
          'NAME =~ */mixed/wfifo/mem/*)}]]]} {'
          'set_max_delay -datapath_only -from [get_clocks -of_objects '
          '[get_pins -of_objects \$ram -filter {REF_PIN_NAME == WCLK}]] '
          '-through [get_pins -of_objects \$ram -filter {DIRECTION == OUT}] '
          '-to [get_clocks -of_objects '
          '[get_pins -hierarchical -filter {NAME =~ mixed/wfifo/rd_ptr_reg*/C '
          '|| NAME =~ */mixed/wfifo/rd_ptr_reg*/C}]] 40.000}',
        ),
      );
      expect(xdc, isNot(contains('wfifo/rd_head_reg')));
      // The line has RAM cells only when the storage is distributed RAM.
      final g = await _generate(_soc(plainClock: false, mixed: true));
      expect(
        g.rtl,
        matches(
          RegExp(r'ram_style = "distributed"[^\n]*\n\s*logic \[\d+:0\] mem \['),
        ),
      );
      expect(
        xdc,
        contains(
          'set_max_delay -datapath_only -from [get_cells -hierarchical '
          '-filter {REF_NAME =~ FD* && (NAME =~ mixed/hold_value_reg* || '
          'NAME =~ */mixed/hold_value_reg*)}] -to [get_clocks -of_objects '
          '[get_pins -hierarchical -filter {NAME =~ mixed/mode_tck0_reg*/C '
          '|| NAME =~ */mixed/mode_tck0_reg*/C}]] 40.000',
        ),
      );
    });

    test('a _tck stage is a synchronizer and a join reset chain has a '
        'false path on its async pins', () async {
      final g = await _generate(_soc(plainClock: false, mixed: true));
      expect(
        g.rtl,
        matches(
          RegExp(
            r'ASYNC_REG = "TRUE" \*\) \(\* DONT_TOUCH = "TRUE" \*\) '
            r'logic\s+mode_tck0;',
          ),
        ),
      );
      expect(
        g.xdc,
        contains(
          '-to [get_cells -hierarchical -filter {REF_NAME =~ FD* && '
          '(NAME =~ mixed/mode_tck0_reg* || NAME =~ */mixed/mode_tck0_reg*',
        ),
      );
      final line = g.xdc
          .split('\n')
          .where((l) => l.startsWith('set_false_path -to [get_pins'))
          .join('\n');
      expect(line, contains('NAME =~ mixed/mx_join_sync_0_reg*/PRE'));
      expect(line, contains('NAME =~ */mixed/mx_join_sync_1_reg*/CLR'));
      expect(line, contains('NAME =~ mixed/rbranch/reset_q*_reg*/PRE'));
    });

    test(
      'the reset branches keep their flops and have one false path',
      () async {
        final g = await _generate(_soc(plainClock: false, mixed: true));
        expect(
          g.rtl,
          contains(
            '(* keep_hierarchy = "yes" *) module HarborRegisteredResetBranch (',
          ),
        );
        expect(
          g.rtl,
          contains(
            '(* keep_hierarchy = "yes" *) module HarborRegisteredResetBranch_x2',
          ),
        );
        expect(
          g.rtl,
          matches(RegExp(r'DONT_TOUCH = "TRUE" \*\) logic\s+reset_q;')),
        );
        final lines = g.xdc
            .split('\n')
            .where(
              (l) => l.startsWith('set_false_path') && l.contains('reset_q'),
            )
            .toList();
        expect(lines, hasLength(1));
        expect(
          lines.single,
          contains('NAME =~ mixed/rbranch/reset_q*_reg*/PRE'),
        );
        expect(
          lines.single,
          contains('NAME =~ mixed/rbranch2/reset_q*_reg*/PRE'),
        );
        // The check counts the flops of both branches after synthesis.
        expect(g.tcl, contains('if {[llength \$resetBranchFlops] != 3} {'));
        expect(g.tcl, contains('NAME =~ mixed/rbranch/reset_q*_reg*'));
        expect(
          g.tcl.indexOf('resetBranchFlops'),
          greaterThan(g.tcl.indexOf('synth_design')),
        );
        expect(
          g.tcl.indexOf('resetBranchFlops'),
          lessThan(g.tcl.indexOf('opt_design')),
        );
      },
    );

    test('a same clock pipeline stage is not a synchronizer', () async {
      final g = await _generate(_soc(plainClock: false, mixed: true));
      expect(g.rtl, contains(RegExp(r'logic\s+addr_s1;')));
      expect(g.rtl, isNot(contains(RegExp(r'ASYNC_REG[^\n]*addr_s\d'))));
      expect(g.xdc, isNot(contains('addr_s')));
    });

    test('a CDC cell under a non-Harbor parent gets its delay line', () async {
      final xdc = (await _generate(_soc(plainClock: false, wrapped: true))).xdc;
      expect(
        xdc,
        contains(
          'set_max_delay -datapath_only -from [all_clocks] '
          '-to [get_cells -hierarchical -filter '
          '{REF_NAME =~ FD* && (NAME =~ wrapped/inner/deep_sync/sync_stage_0_reg* '
          '|| NAME =~ */wrapped/inner/deep_sync/sync_stage_0_reg*)}] 40.000',
        ),
      );
    });

    test(
      'cell lines go to the timing file and port lines to the first',
      () async {
        final g = await _generate(_soc(plainClock: false));
        expect(g.pre, contains('create_clock -period 10.000 [get_ports clk]'));
        expect(g.pre, contains('set_property -dict'));
        for (final l in g.pre.split('\n')) {
          expect(l, isNot(contains(RegExp(r'get_(cells|pins|nets)'))));
        }
        expect(g.timing, contains('get_cells'));
        expect(g.timing, isNot(contains('PACKAGE_PIN')));
      },
    );

    test(
      'the eth cell filters take flops only and the TX path is bound',
      () async {
        final g = await _generate(
          _ethSoc(HarborBoard.get('kc705:toolchain=vivado').fpgaTarget()),
        );
        final lines = g.timing
            .split('\n')
            .where((l) => RegExp(r'^set_(max_delay|bus_skew)').hasMatch(l))
            .where((l) => l.contains('eth0/'));
        expect(lines, isNotEmpty);
        for (final l in lines) {
          expect(l, isNot(contains('-filter {NAME')));
        }
        expect(
          g.timing,
          contains('NAME =~ *eth0/*eth_phy_gmii/tx_slow_fifo/mem_*)}]'),
        );
        expect(
          g.timing,
          contains(
            'set_false_path -hold -fall_from [get_pins -hierarchical -filter '
            '{NAME =~ *eth0/*/txd_oddr_*/C',
          ),
        );
      },
    );

    test('the shared IDELAYCTRL RDY crossing names real flops', () async {
      final g = await _generate(
        _ethSoc(HarborBoard.get('kc705:toolchain=vivado').fpgaTarget()),
      );
      expect(
        g.timing,
        contains(
          'set_max_delay -datapath_only -from [get_cells -hierarchical '
          '-filter {(REF_NAME =~ FD* || REF_NAME == ODDR) && '
          '(NAME =~ idelayctrl_rdy_r*)}] -to [get_cells -hierarchical '
          '-filter {(REF_NAME =~ FD* || REF_NAME == ODDR) && '
          '(NAME =~ *eth0/*idelay_rdy_sync/sync_stage_0*)}] 5.000',
        ),
      );
      expect(g.timing, isNot(contains('eth_phy_gmii/idelay_rdy_r')));
      // The source is a flop of the SoC top, the destination the first
      // stage of the MAC synchronizer.
      final top = RegExp(
        r'module Kc705Eth\b.*?endmodule',
        dotAll: true,
      ).firstMatch(g.rtl)!.group(0)!;
      expect(top, contains(RegExp(r'logic\s+idelayctrl_rdy_r;')));
      expect(top, contains(RegExp(r'idelayctrl_rdy_r <=')));
      expect(top, contains(RegExp(r'^\s*IDELAYCTRL\s', multiLine: true)));
      expect(g.rtl, contains(RegExp(r'HarborCdcSync\w*\s+idelay_rdy_sync\b')));
      expect(g.rtl, contains('sync_stage_0'));
    });

    test('the shared IDELAYCTRL RST and RDY nets have no DONT_TOUCH, '
        'MARK_DEBUG or KEEP', () async {
      final g = await _generate(_ddrSoc());
      final cell = RegExp(
        r'^\s*IDELAYCTRL\s+\w+\(\.REFCLK\(\w+\),\.RST\((\w+)\),\.RDY\((\w+)\)\);',
        multiLine: true,
      ).firstMatch(g.rtl)!;
      final rst = cell.group(1)!;
      final rdy = cell.group(2)!;
      final driver = RegExp(
        'assign $rst = (\\w+);',
      ).firstMatch(g.rtl)!.group(1)!;
      final chain = [
        for (var i = 0; i < 16; i++) '${HarborIdelayCtrlUser.rstPort}_sync_$i',
      ];
      expect(driver, chain.last);
      final marks = RegExp(r'DONT_TOUCH|MARK_DEBUG|\bkeep\b|KEEP');
      for (final net in [rst, rdy, ...chain, HarborIdelayCtrlUser.rdyFlop]) {
        final decl = RegExp(
          '^.*logic(\\s+\\[[^\\]]*\\])?\\s+$net;',
          multiLine: true,
        ).firstMatch(g.rtl);
        expect(decl, isNotNull, reason: net);
        expect(decl!.group(0), isNot(contains(marks)), reason: net);
        for (final l in '${g.xdc}\n${g.timing}'.split('\n')) {
          if (l.contains(net)) expect(l, isNot(contains(marks)), reason: l);
        }
      }
      // The first stages still take ASYNC_REG.
      expect(g.rtl, contains('(* ASYNC_REG = "TRUE" *) logic ${chain.first};'));
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('the shared IDELAYCTRL RDY crossing into the DDR3 PHY has ASYNC_REG '
        'and one delay line', () async {
      final g = await _generate(_ddrSoc());
      for (final s in ['rdy_s1', 'rdy_s2']) {
        expect(
          g.rtl,
          contains(
            '(* ASYNC_REG = "TRUE" *) (* DONT_TOUCH = "TRUE" *) logic $s;',
          ),
        );
      }
      expect(
        g.rtl,
        isNot(contains(RegExp(r'ASYNC_REG[^\n]*idelayctrl_rdy_r'))),
      );
      final rdy = g.xdc
          .split('\n')
          .where((l) => l.contains('rdy_s') || l.contains('idelayctrl_rdy'))
          .toList();
      expect(rdy, [
        'set_max_delay -datapath_only -from [all_clocks] -to [get_cells '
            '-hierarchical -filter {REF_NAME =~ FD* && '
            '(NAME =~ ddr3/ddr3_phy_xilinx/rdy_s1_reg* || '
            'NAME =~ */ddr3/ddr3_phy_xilinx/rdy_s1_reg*)}] 12.000',
      ]);
      expect(g.xdc, isNot(contains('rdy_s2')));
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('reset synchronizers and the eth TX path have CDC waivers', () async {
      final g = await _generate(
        _ethSoc(HarborBoard.get('kc705:toolchain=vivado').fpgaTarget()),
      );
      expect(g.timing, contains('foreach id {CDC-7 CDC-10 CDC-11 CDC-12}'));
      expect(g.timing, contains('all_fanin -startpoints_only -flat \$rstPins'));
      expect(g.timing, contains('set rstFrom [get_pins \$rstNames]'));
      expect(g.timing, contains('-from \$rstFrom -to \$rstPins'));
      expect(g.timing, contains('-from [get_ports \$rstPorts] -to \$rstPins'));
      for (final l in g.timing.split('\n')) {
        if (!l.contains('create_waiver')) continue;
        final from = RegExp(r'-from (\S+|\[[^\]]*\])').firstMatch(l)?.group(1);
        expect(from, isNotNull, reason: l);
        expect(from, isNot(contains('all_clocks')), reason: l);
        expect(from, isNot(contains('REF_PIN_NAME')), reason: l);
        expect(from, isNot(equals('[get_cells')), reason: l);
      }
      expect(g.timing, isNot(contains('-from [all_clocks]')));
      expect(g.timing, contains('NAME =~ sysRstSync_reg*/CLR'));
      expect(g.timing, contains('/eth_tx_frame_fifo/tx_rst_sync_0_reg*/PRE'));
      expect(g.timing, contains('create_waiver -type CDC -id {CDC-13}'));
      expect(g.timing, contains('create_waiver -type CDC -id {CDC-1}'));
      expect(g.timing, contains('/txd_oddr_*/D1'));
    });

    test('the reset waivers fit the rows of a CDC report', () async {
      final g = await _generate(
        _ethSoc(HarborBoard.get('kc705:toolchain=vivado').fpgaTarget()),
      );
      // Rows of a routed KC705 build: source pin, then destination pin.
      const rows = [
        ('resetRequestHold_reg/C', 'busRstSync_reg[0]/CLR'),
        ('resetRequestHold_reg/C', 'fabric_reset_branch/reset_q_reg/PRE'),
        ('busRstSync_reg[1]/C', 'adv7511_clocks/reset2x_pipe_reg[0]/CLR'),
        (
          'adv7511_clocks/reset_sync1_reg/C',
          'adv7511_clocks/pixel_reset_pipe_reg[0]/CLR',
        ),
        (
          'pcie_endpoint/pcie_hard_block/USERCLK2',
          'pcie_dma_cdc/memory_cdc/fabric_join_reset_sync_0_reg/PRE',
        ),
        (
          'coreRstSync_reg[1]/C',
          'debug_jtag/bus_cdc/m_join_reset_sync_0_reg/PRE',
        ),
        (
          'pcie_mem_cdc_reset_branch/reset_q_reg/C',
          'pcie_mem_cdc/memory_cdc/device_join_reset_sync_0_reg/PRE',
        ),
        (
          'adv7511_clocks/pixel_reset_pipe_reg[1]/C',
          'display_0/display_0_scanout/update_ctrl_join_sync_0_reg/PRE',
        ),
      ];
      // A startpoint is a pin that get_pins finds by its own name, and the
      // reset pins use the stem of the flop with a wildcard for the index.
      for (final (source, dest) in rows) {
        expect(source, matches(RegExp(r'/(C|USERCLK\d)$')));
        expect(dest, matches(RegExp(r'_reg(\[\d+\])?/(PRE|CLR)$')));
      }
      expect(g.timing, isNot(contains('lappend rstFrom')));
    });

    test('a clock made in the timing file keeps its users there', () async {
      final g = await _generate(
        _ethSoc(HarborBoard.get('kc705:toolchain=vivado').fpgaTarget()),
      );
      expect(
        g.timing,
        contains('create_generated_clock -name eth0_gmii_gtx_clk'),
      );
      expect(g.timing, contains('set_output_delay -clock eth0_gmii_gtx_clk'));
      expect(g.pre, isNot(contains('-clock eth0_gmii_gtx_clk')));
      expect(g.pre, contains('create_clock -name eth0_gmii_rx_clk'));
      expect(g.pre, contains('set_input_delay -clock eth0_gmii_rx_clk'));
      expect(
        g.pre,
        contains(
          'set_false_path -setup -rise_from [get_clocks eth0_gmii_rx_clk] '
          '-fall_to [get_clocks eth0_gmii_rx_clk]',
        ),
      );
    });

    test('the FIFO source and sync flops keep their names', () async {
      final g = await _generate(_soc(plainClock: false));
      final keep = RegExp(
        r'\(\* DONT_TOUCH = "TRUE" \*\) logic(\s+\[[^\]]*\])? (\w+);',
      );
      final names = keep.allMatches(g.rtl).map((m) => m.group(2)).toSet();
      expect(names, containsAll(['wr_ptr_gray', 'rd_ptr_gray']));
      expect(
        g.rtl,
        contains(
          RegExp(
            r'DONT_TOUCH = "TRUE" \*\) logic\S* \w*RstSync;|DONT_TOUCH = "TRUE" \*\) logic\s+\[1:0\] \w*RstSync;',
          ),
        ),
      );
    });

    test('the BSCANE2 TCK pin gets a create_clock', () async {
      final xdc = (await _generate(_soc(plainClock: false, jtag: true))).timing;
      expect(
        xdc,
        contains(
          'create_clock -name jtag_bscan_tck -period 1000.000 '
          '[get_pins jtag/bscan/TCK]',
        ),
      );
    });

    test('the board clock goes through a BUFG at once', () async {
      final g = await _generate(
        _ethSoc(HarborBoard.get('kc705:toolchain=vivado').fpgaTarget()),
      );
      expect(g.rtl, contains('BUFG  sysosc_bufg(.I(sysclk_diff)'));
      expect(g.rtl, isNot(contains('posedge sysclk_diff')));
    });

    test('the GMII RX edge false path is Vivado only', () async {
      final g = await _generate(_ethSoc(HarborBoard.get('kc705').fpgaTarget()));
      expect(g.xdc, isNot(contains('rise_from')));
    });

    test('ASYNC_REG is in the RTL and not in the XDC', () async {
      final g = await _generate(_soc(plainClock: false));
      expect(g.xdc, isNot(contains('ASYNC_REG')));
      expect(
        g.rtl,
        contains(
          RegExp(
            r'\(\* ASYNC_REG = "TRUE" \*\) \(\* DONT_TOUCH = "TRUE" \*\) logic(\s+\[[^\]]*\])? wr_gray_sync0;',
          ),
        ),
      );
    });

    test('the XDC has only commands that read_xdc accepts', () async {
      // The reset waiver is one Tcl line that build.tcl runs, not read_xdc.
      final xdc = [
        for (final l in (await _generate(
          _soc(plainClock: true),
        )).xdc.split('\n'))
          if (!l.startsWith('set rstPins ')) l,
      ].join('\n');
      for (final l in xdc.split('\n')) {
        if (l.isEmpty || l.startsWith('#')) continue;
        expect(_legalCommands, contains(l.split(' ').first), reason: l);
      }
      for (final word in ['if {', 'llength', 'concat', 'foreach']) {
        expect(xdc, isNot(contains(word)));
      }
    });

    test('every flop of a sync chain has ASYNC_REG and no pipeline flop '
        'has it', () async {
      final eth = await _generate(
        _ethSoc(HarborBoard.get('kc705:toolchain=vivado').fpgaTarget()),
      );
      final mixed = await _generate(_soc(plainClock: false, mixed: true));
      final stage = RegExp(
        r'^[ \t]*((?:\(\*[^\n]*?\*\)\s*)*)logic(?:\s+\[[^\]]*\])?\s+(\w+_s\d+)\s*;',
        multiLine: true,
      );
      const chains = {'phy_tog_s', 'f_gray_s', 'r_gray_s', 'frames_s', 'ovf_s'};
      final seenChains = <String>{};
      var pipeline = 0;
      for (final m in stage.allMatches('${eth.rtl}\n${mixed.rtl}')) {
        final name = m.group(2)!;
        final stem = name.replaceFirst(RegExp(r'\d+$'), '');
        final marked = m.group(1)!.contains('ASYNC_REG');
        if (chains.contains(stem)) {
          seenChains.add(stem);
          expect(marked, isTrue, reason: name);
        } else {
          pipeline++;
          expect(marked, isFalse, reason: name);
        }
      }
      expect(seenChains, equals(chains));
      expect(pipeline, greaterThan(0));
    });

    test('on kc705 every generated clock follows its primary clock', () async {
      final g = await _generate(
        _ethSoc(HarborBoard.get('kc705:toolchain=vivado').fpgaTarget()),
      );
      final xdc = g.xdc;
      final lines = xdc.split('\n');
      int at(String start) => lines.indexWhere((l) => l.startsWith(start));
      expect(at('create_clock -period 5.000 [get_ports clk]'), greaterThan(0));
      for (final (primary, generated) in [
        (
          'create_clock -name eth0_gmii_rx_clk',
          'create_generated_clock -name eth0_gmii_rx_clk_bufr',
        ),
        (
          'create_clock -name eth0_gmii_tx_clk',
          'create_generated_clock -name eth0_gmii_gtx_clk',
        ),
      ]) {
        expect(at(primary), greaterThan(-1), reason: primary);
        expect(at(primary), lessThan(at(generated)), reason: generated);
      }
      expect(xdc, isNot(contains(RegExp(r'create_clock[^\n]*get_nets'))));
      expect(g.rtl, contains('(* ASYNC_REG = "TRUE" *)'));
      expect(
        g.rtl,
        contains(
          RegExp(r'DONT_TOUCH = "TRUE" \*\) logic(\s+\[[^\]]*\])? frames_s0;'),
        ),
      );
      final top = lines
          .where((l) => l.startsWith('set_property -dict'))
          .map(
            (l) => RegExp(
              r'\[get_ports (\{[^}]*\}|\S+)\]',
            ).firstMatch(l)!.group(1)!.replaceAll(RegExp('[{}]'), ''),
          )
          .toSet();
      expect(top, contains('eth0_gmii_rxd[7]'));
      expect(top.where((p) => p.startsWith('sdram_')), isEmpty);
    });

    test('the dvi shift and pixel clocks come from one PLL and stay timed '
        'as related clocks', () async {
      final soc = HarborSoC(
        name: 'DviSoc',
        compatible: 'test,dvi',
        target: HarborBoard.get('nexys-video:toolchain=vivado').fpgaTarget(
          pins: [
            'clk',
            for (var i = 0; i < 4; i++) ...['gpdi_dp[$i]', 'gpdi_dn[$i]'],
          ],
        ),
        fabricKind: HarborFabricKind.axi4,
        clocks: [
          HarborClockConfig.fixed(
            name: 'sys',
            frequency: 50000000,
            sourceFrequency: 100000000,
          ),
        ],
      );
      soc.addPeripheral(
        HarborSram(
          baseAddress: 0x80000000,
          size: 0x10000,
          busAddressWidth: 32,
          protocol: HarborFabricKind.axi4,
        ),
      );
      final display = soc.addFabricScanoutDisplay(
        memory: BusAddressRange(0x80000000, 0x10000),
        timing: const HarborDisplayTiming.vga640x480(),
        baseAddress: 0x10008000,
      );
      // 25.175 MHz is not exact on a PLLE2 from 100 MHz. 25.2 MHz is the
      // nearest pixel clock with a shift clock of 5 times its rate.
      expect(display.timing.pixelClock, 25200000);
      expect(soc.clockDomain('shift')!.config.frequency, 126000000);
      expect(soc.realHzOf('pixel'), 25200000);
      final out = await _generate(soc);
      final params = out.rtl
          .split('\n')
          .singleWhere((l) => l.contains(' shift_pll('));
      expect(params, startsWith('PLLE2_ADV #('));
      expect(params, contains('.CLKFBOUT_MULT(63)'));
      expect(params, contains('.DIVCLK_DIVIDE(5)'));
      expect(params, contains('.CLKOUT0_DIVIDE(10)'));
      expect(params, contains('.CLKOUT1_DIVIDE(50)'));
      expect(out.rtl, isNot(contains('shift_mmcm')));
      expect(out.rtl, isNot(contains('pixel_mmcm')));
      final pairs = out.xdc
          .split('\n')
          .where((l) => l.startsWith('set_max_delay -datapath_only'))
          .toList();
      bool between(String l, String a, String b) =>
          RegExp('-from [^\\n]*$a/O[^\\n]*-to [^\\n]*$b/O').hasMatch(l);
      expect(
        pairs.where((l) => between(l, 'shift_bufg', 'pixel_bufg')),
        isEmpty,
      );
      expect(
        pairs.where((l) => between(l, 'pixel_bufg', 'shift_bufg')),
        isEmpty,
      );
      expect(
        pairs.where((l) => between(l, 'sys_bufg', 'pixel_bufg')),
        isNotEmpty,
      );
    });
  });

  group('vivado port filter', () {
    final vivado = HarborBoard.get('kc705:toolchain=vivado').fpgaTarget();
    final openxc7 = HarborBoard.get('kc705').fpgaTarget();

    bool has(String xdc, String port) =>
        xdc.contains('[get_ports $port]') ||
        xdc.contains('[get_ports {$port}]');

    test('a bit past the width of its port has no line', () {
      final x1 = vivado.generateConstraints(
        knownPorts: {'sdram_cke'},
        portWidths: {'sdram_cke': 1},
      );
      expect(has(x1, 'sdram_cke[0]'), isFalse);
      expect(has(x1, 'sdram_cke[1]'), isFalse);
      final x2 = vivado.generateConstraints(
        knownPorts: {'sdram_cke'},
        portWidths: {'sdram_cke': 2},
      );
      expect(has(x2, 'sdram_cke[0]'), isTrue);
      expect(has(x2, 'sdram_cke[1]'), isTrue);
    });

    test('a 1-bit port takes the pin with its plain name', () {
      final x = vivado.generateConstraints(
        knownPorts: {'clk', 'uart_tx'},
        portWidths: {'clk': 1, 'uart_tx': 1},
      );
      expect(has(x, 'uart_tx'), isTrue);
    });

    test('openXC7 drops a bit beyond the port width', () {
      final x = openxc7.generateConstraints(
        knownPorts: {'sdram_cke'},
        portWidths: {'sdram_cke': 1},
      );
      expect(has(x, 'sdram_cke[1]'), isFalse);
      expect(has(x, 'sdram_cke'), isTrue);
    });
  });
}
