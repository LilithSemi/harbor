// A SoC with no related clock domain gives the same RTL, constraint and
// other files as before related clock groups. The golden hashes are of the files that commit c7cf3c43
// generated for the same SoCs, except the .dts files, which now have the
// clock provider nodes, and the Xilinx rtl/SameSoc.sv files, which have the
// lock timer outside the domain reset gate since c4f56f82.

import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

// FNV-1a over the code units of the file, and its length.
(int, int) _hash(String s) {
  var h = 0xcbf29ce484222325;
  for (final c in s.codeUnits) {
    h = (h ^ c) * 0x100000001b3;
  }
  return (h, s.length);
}

HarborClockConfig _fixed(String name, int hz, int sourceHz) =>
    HarborClockConfig.fixed(
      name: name,
      frequency: hz,
      sourceFrequency: sourceHz,
    );

HarborFpgaTarget _arty({bool himbaechel = true}) => HarborBoard.get(
  'arty-s7-50',
).fpgaTarget(pins: ['clk'], useHimbaechel: himbaechel);

HarborFpgaTarget _ulx3s() =>
    HarborBoard.get('ulx3s-85f').fpgaTarget(pins: ['clk']);

final Map<String, HarborSoC Function()> _shapes = {
  'xilinx_pll': () => HarborSoC(
    name: 'SameSoc',
    compatible: 'test,same',
    target: _arty(),
    clocks: [
      _fixed('sys', 100000000, 100000000),
      _fixed('periph', 25000000, 100000000),
    ],
  ),
  'xilinx_legacy': () => HarborSoC(
    name: 'SameSoc',
    compatible: 'test,same',
    target: _arty(himbaechel: false),
    clocks: [
      _fixed('sys', 100000000, 100000000),
      _fixed('periph', 25000000, 100000000),
    ],
  ),
  'xilinx_ddr3_tree': () => HarborSoC(
    name: 'SameSoc',
    compatible: 'test,same',
    target: _arty(),
    xilinxDdr3Tree: const XilinxDdr3TreeSpec(
      sourceHz: 100000000,
      ddrCkHz: 400000000,
      coreClkHz: 80000000,
    ),
    clocks: [
      const HarborClockConfig(
        name: 'sys',
        rate: HarborFixedClockRate(80000000),
        sourceFrequency: 100000000,
        source: HarborClockSource.ddr3Core,
      ),
      _fixed('periph', 25000000, 100000000),
    ],
  ),
  'ecp5_pair': () => HarborSoC(
    name: 'SameSoc',
    compatible: 'test,same',
    target: _ulx3s(),
    clocks: [
      const HarborClockConfig(
        name: 'sys',
        rate: HarborFixedClockRate(125000000),
        sourceFrequency: 25000000,
        coClkosSecondary: (
          name: 'periph',
          frequency: 62500000,
          tolerancePpm: 0,
        ),
      ),
    ],
  ),
  'ecp5_single': () => HarborSoC(
    name: 'SameSoc',
    compatible: 'test,same',
    target: _ulx3s(),
    clocks: [_fixed('sys', 50000000, 25000000)],
  ),
  'ice40': () => HarborSoC(
    name: 'SameSoc',
    compatible: 'test,same',
    target: const HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
    clocks: [_fixed('sys', 48000000, 12000000)],
  ),
  'sim': () => HarborSoC(
    name: 'SameSoc',
    compatible: 'test,same',
    target: const HarborSimTarget(frequency: 50000000),
    clocks: [
      _fixed('sys', 50000000, 50000000),
      _fixed('periph', 25000000, 50000000),
    ],
  ),
};

const _golden = <String, Map<String, (int, int)>>{
  'ecp5_pair': {
    'Makefile': (495059147552973521, 1331),
    'SameSoc.asl': (7470617933230681178, 1804),
    'SameSoc.board.zon': (-6589013096454627945, 30),
    'SameSoc.dot': (-2149597148694511815, 707),
    'SameSoc.dts': (-4752648085314914180, 1223),
    'SameSoc.lpf': (1337399614674271354, 135),
    'SameSoc.mermaid.md': (5741161713959148040, 278),
    'SameSoc.svd': (-6655472510253444097, 4842),
    'blackboxes.v': (7946178668517572946, 213),
    'filelist.f': (8253695743297555114, 86),
    'rtl/HarborRegFifoRam_8x16_z.sv': (751694156358841185, 391),
    'rtl/HarborUart_wishbone_a12_d8.sv': (-980433539107001463, 17219),
    'rtl/SameSoc.sv': (-7069569779285871839, 2581),
    'synth.tcl': (4212939998231840589, 361),
  },
  'ecp5_single': {
    'Makefile': (495059147552973521, 1331),
    'SameSoc.asl': (2147641182289869341, 950),
    'SameSoc.board.zon': (-6589013096454627945, 30),
    'SameSoc.dot': (-4084993997186451352, 541),
    'SameSoc.dts': (-5000684561134702642, 738),
    'SameSoc.lpf': (1337399614674271354, 135),
    'SameSoc.mermaid.md': (2635185933585697679, 177),
    'SameSoc.svd': (5138338741275487232, 2676),
    'blackboxes.v': (7946178668517572946, 213),
    'filelist.f': (8253695743297555114, 86),
    'rtl/HarborRegFifoRam_8x16_z.sv': (751694156358841185, 391),
    'rtl/HarborUart_wishbone_a12_d8.sv': (-980433539107001463, 17219),
    'rtl/SameSoc.sv': (972981914787641540, 1806),
    'synth.tcl': (4212939998231840589, 361),
  },
  'ice40': {
    'Makefile': (2391041266662821264, 1203),
    'SameSoc.asl': (-5152760225575466754, 950),
    'SameSoc.board.zon': (-6589013096454627945, 30),
    'SameSoc.dot': (-4084993997186451352, 541),
    'SameSoc.dts': (8557031782924080298, 738),
    'SameSoc.mermaid.md': (2635185933585697679, 177),
    'SameSoc.pcf': (7135374137636439768, 36),
    'SameSoc.svd': (5138338741275487232, 2676),
    'blackboxes.v': (4880401761593396368, 197),
    'filelist.f': (8253695743297555114, 86),
    'rtl/HarborRegFifoRam_8x16_z.sv': (751694156358841185, 391),
    'rtl/HarborUart_wishbone_a12_d8.sv': (-980433539107001463, 17219),
    'rtl/SameSoc.sv': (3360419834968724524, 1654),
    'synth.tcl': (8123021073663040747, 288),
  },
  'sim': {
    'Makefile': (223147974696988217, 527),
    'SameSoc.asl': (-4153540468769233408, 1804),
    'SameSoc.board.zon': (-6589013096454627945, 30),
    'SameSoc.dot': (-2149597148694511815, 707),
    'SameSoc.dts': (3929508069911477244, 1221),
    'SameSoc.mermaid.md': (5741161713959148040, 278),
    'SameSoc.svd': (-6655472510253444097, 4842),
    'filelist.f': (8253695743297555114, 86),
    'rtl/HarborRegFifoRam_8x16_z.sv': (751694156358841185, 391),
    'rtl/HarborUart_wishbone_a12_d8.sv': (-980433539107001463, 17219),
    'rtl/SameSoc.sv': (-115699846492672307, 1467),
    'sim/main.cpp': (5791494639812662376, 2267),
  },
  'xilinx_ddr3_tree': {
    'Makefile': (4092749530086661189, 1703),
    'SameSoc.asl': (397536079683848712, 1804),
    'SameSoc.board.zon': (-6589013096454627945, 30),
    'SameSoc.dot': (-2149597148694511815, 707),
    'SameSoc.dts': (5626380889198415388, 1221),
    'SameSoc.mermaid.md': (5741161713959148040, 278),
    'SameSoc.svd': (-6655472510253444097, 4842),
    'SameSoc.xdc': (-6221002852093531583, 255),
    'blackboxes.v': (7061807202766855238, 637),
    'filelist.f': (8253695743297555114, 86),
    'rtl/HarborRegFifoRam_8x16_z.sv': (751694156358841185, 391),
    'rtl/HarborUart_wishbone_a12_d8.sv': (-980433539107001463, 17219),
    'rtl/SameSoc.sv': (4863060774732538172, 5390),
    'synth.tcl': (8754186939209856494, 298),
  },
  'xilinx_legacy': {
    'Makefile': (-4867464998208257664, 2652),
    'SameSoc.asl': (7412525891477192275, 1804),
    'SameSoc.board.zon': (-6589013096454627945, 30),
    'SameSoc.dot': (-2149597148694511815, 707),
    'SameSoc.dts': (-2559847139917859394, 1223),
    'SameSoc.mermaid.md': (5741161713959148040, 278),
    'SameSoc.svd': (-6655472510253444097, 4842),
    'SameSoc.xdc': (5675218752929593860, 157),
    'blackboxes.v': (7377462997714334490, 380),
    'filelist.f': (8253695743297555114, 86),
    'rtl/HarborRegFifoRam_8x16_z.sv': (751694156358841185, 391),
    'rtl/HarborUart_wishbone_a12_d8.sv': (-980433539107001463, 17219),
    'rtl/SameSoc.sv': (-2141445476541047582, 3120),
    'support/nextpnr/pll_clocks.py': (-6206591418438292872, 386),
    'synth.tcl': (8754186939209856494, 298),
  },
  'xilinx_pll': {
    'Makefile': (4092749530086661189, 1703),
    'SameSoc.asl': (7412525891477192275, 1804),
    'SameSoc.board.zon': (-6589013096454627945, 30),
    'SameSoc.dot': (-2149597148694511815, 707),
    'SameSoc.dts': (-2559847139917859394, 1223),
    'SameSoc.mermaid.md': (5741161713959148040, 278),
    'SameSoc.svd': (-6655472510253444097, 4842),
    'SameSoc.xdc': (-5432929697504731895, 257),
    'blackboxes.v': (7377462997714334490, 380),
    'filelist.f': (8253695743297555114, 86),
    'rtl/HarborRegFifoRam_8x16_z.sv': (751694156358841185, 391),
    'rtl/HarborUart_wishbone_a12_d8.sv': (-980433539107001463, 17219),
    'rtl/SameSoc.sv': (-2141445476541047582, 3120),
    'synth.tcl': (8754186939209856494, 298),
  },
};

/// The hash of each generated file of [soc], by its path in the output.
Future<Map<String, (int, int)>> _files(HarborSoC soc) async {
  final domains = ['sys', if (soc.clockDomain('periph') != null) 'periph'];
  for (var i = 0; i < domains.length; i++) {
    soc.addPeripheral(
      HarborUart(baseAddress: 0x10000000 + 0x1000 * i),
      clockDomainName: domains[i],
    );
  }
  final dir = Directory.systemTemp.createTempSync('harbor_clock_same_');
  try {
    await soc.generateAll(dir);
    final files = dir.listSync(recursive: true).whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    return {
      for (final f in files)
        f.path.substring(dir.path.length + 1): _hash(
          f.readAsStringSync().replaceAll(dir.path, '<out>'),
        ),
    };
  } finally {
    dir.deleteSync(recursive: true);
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final e in _shapes.entries) {
    test('${e.key} with no related domain gives the same files', () async {
      final got = await _files(e.value());
      printOnFailure("'${e.key}': $got,");
      expect(got, _golden[e.key]);
    });
  }
}
