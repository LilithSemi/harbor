import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _ddrPads = [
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
];

/// The KC705 names the one-rank DDR3 control pads with an index.
const _kc705Extra = {
  'sdram_ck': 'AG10 DIFF_SSTL15',
  'sdram_ck_n': 'AH10 DIFF_SSTL15',
  'sdram_cke': 'AF10 SSTL15',
  'sdram_cs_n': 'AC12 SSTL15',
  'sdram_odt': 'AD8 SSTL15',
};

Future<Directory> _generate({
  required String board,
  required bool useHimbaechel,
}) async {
  final kc705 = board == 'kc705';
  final b = HarborBoard.get(board);
  final target = b.fpgaTarget(
    useHimbaechel: useHimbaechel,
    ddrDllOn: kc705 ? null : true,
    extraPins: kc705 ? _kc705Extra : const {},
  );
  final sourceHz = kc705 ? 200000000 : 100000000;
  final soc = HarborSoC(
    name: 'NoPython',
    compatible: 'test,no-python',
    target: target,
    clocks: [
      HarborClockConfig(
        name: 'sys',
        rate: const HarborFixedClockRate(50000000),
        sourceFrequency: sourceHz,
        source: HarborClockSource.ddr3Core,
      ),
    ],
    xilinxDdr3Tree: XilinxDdr3TreeSpec(
      sourceHz: sourceHz,
      ddrCkHz: 400000000,
      coreClkHz: 50000000,
      alignedDqClkDiv: !kc705,
    ),
  );
  final tree = soc.xilinxDdr3Clocks!;
  final ddr = soc.addPeripheral(
    HarborDdr3(
      config: kc705
          ? const HarborDdrConfig.ax7203()
          : const HarborDdrConfig.artyS7(),
      baseAddress: 0x80000000,
      clockHz: (tree.controllerClkMhz * 1e6).round(),
      busAddressWidth: 32,
      busDataWidth: 32,
      target: target,
      ddrCkMhz: tree.ddrCkMhz,
    ),
  );
  ddr.input('ddr_clk').srcConnection! <= tree.controllerClk;
  ddr.input('ddr_reset').srcConnection! <= soc.clockDomain('sys')!.reset;
  ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
  ddr.input('ddr_ck90_fast').srcConnection! <= tree.ddrCk90;
  ddr.input('ddr_idelay_ref').srcConnection! <= tree.idelayRef;
  for (final pad in _ddrPads) {
    soc.exposePin(ddr, pad, externalName: pad);
  }
  final dir = Directory.systemTemp.createTempSync('harbor_no_python_');
  addTearDown(() async {
    dir.deleteSync(recursive: true);
    await Simulator.reset();
  });
  await soc.generateAll(dir);
  return dir;
}

void main() {
  for (final board in ['kc705', 'arty-s7-50']) {
    test('Himbaechel $board DDR3 tree has no Python hook', () async {
      final dir = await _generate(board: board, useHimbaechel: true);
      final mk = File('${dir.path}/Makefile').readAsStringSync();
      expect(mk, contains('nextpnr-himbaechel'));
      for (final flag in ['--pre-pack', '--pre-place', '--pre-route']) {
        expect(mk, isNot(contains(flag)), reason: flag);
      }
      expect(mk, isNot(contains('PREPACK')));
      expect(mk, isNot(contains('PREPLACE')));
      expect(mk, isNot(contains('PREROUTE')));
      for (final f in ['clocks', 'pll_clocks', 'constraints', 'show_bels']) {
        expect(
          File('${dir.path}/support/nextpnr/$f.py').existsSync(),
          isFalse,
          reason: f,
        );
      }
    });
  }

  test('legacy arty-s7-50 DDR3 tree keeps the Python hooks', () async {
    final dir = await _generate(board: 'arty-s7-50', useHimbaechel: false);
    final mk = File('${dir.path}/Makefile').readAsStringSync();
    expect(mk, contains('nextpnr-xilinx'));
    expect(mk, contains('\$(PREPACK) \$(PREPLACE) \$(PREROUTE)'));
    for (final f in ['clocks', 'constraints', 'show_bels']) {
      expect(
        File('${dir.path}/support/nextpnr/$f.py').existsSync(),
        isTrue,
        reason: f,
      );
    }
  });
}
