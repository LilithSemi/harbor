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

const _sites = {
  "sdram_ck": "AG10",
  "sdram_ck_n": "AH10",
  "sdram_cke": "AF10",
  "sdram_cs_n": "AC12",
  "sdram_odt": "AD8",
};

Future<(String, String)> _build(String boardName, int ranks) async {
  final board = HarborBoard.get(boardName);
  final target = board.fpgaTarget();
  final soc = HarborSoC(
    name: 'Kc705OneRank',
    compatible: 'test,kc705-one-rank',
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
      config: HarborDdrConfig.kc705(ranks: ranks),
      baseAddress: 0x80000000,
      clockHz: (tree.controllerClkMhz * 1e6).round(),
      busAddressWidth: 32,
      busDataWidth: 32,
      protocol: HarborFabricKind.axi4,
      idWidth: shape.idWidth,
      exclusive: shape.exclusive,
      target: target,
      ddrCkMhz: tree.ddrCkMhz,
      useSpd: false,
    ),
  );
  ddr.input('ddr_clk').srcConnection! <= tree.controllerClk;
  ddr.input('ddr_reset').srcConnection! <= soc.clockDomain('core')!.reset;
  ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
  ddr.input('ddr_ck90_fast').srcConnection! <= tree.ddrCk90;
  ddr.input('ddr_idelay_ref').srcConnection! <= tree.idelayRef;
  for (final pad in _ddrPads) {
    soc.exposePin(ddr, pad, externalName: pad);
  }
  final dir = Directory.systemTemp.createTempSync('harbor_kc705_one_rank_');
  try {
    await soc.generateAll(dir);
    final sv = [
      for (final f in Directory("${dir.path}/rtl").listSync().whereType<File>())
        if (f.path.endsWith(".sv")) f.readAsStringSync(),
    ].join("\n");
    return (File("${dir.path}/Kc705OneRank.xdc").readAsStringSync(), sv);
  } finally {
    dir.deleteSync(recursive: true);
  }
}

void main() {
  pinTests();
  obufdsTests();
  tearDown(() async => Simulator.reset());

  for (final name in ['kc705', 'kc705:toolchain=vivado']) {
    test(
      'the $name constraints of a one rank build have no rank 1 pin',
      () async {
        final (xdc, _) = await _build(name, 1);
        for (final e in _sites.entries) {
          expect(xdc, contains("PACKAGE_PIN ${e.value} "), reason: e.key);
          expect(xdc, contains("[get_ports ${e.key}]"), reason: e.key);
          expect(xdc, isNot(contains("${e.key}[")), reason: e.key);
        }
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
}

void pinTests() {
  test('a 1 bit port takes the pin of name[0] and an explicit name wins', () {
    const base = {'a[0]': 'A1 LVCMOS33', 'b[0]': 'B1 LVCMOS33'};
    final t = HarborFpgaTarget.kintex7(
      device: 'xc7k325t',
      package: 'ffg900',
      pinMap: {...base, 'b': 'C1 LVCMOS33'},
    );
    expect(t.missingPins({'a': 1, 'b': 1}), isEmpty);
    expect(t.missingPins({'a': 2}), ['a[1]']);
    final xdc = t.generateConstraints(
      knownPorts: {'a', 'b'},
      portWidths: {'a': 1, 'b': 1},
    );
    expect(xdc, contains('PACKAGE_PIN A1 IOSTANDARD LVCMOS33} [get_ports a]'));
    expect(xdc, contains('PACKAGE_PIN C1 IOSTANDARD LVCMOS33} [get_ports b]'));
    expect(xdc, isNot(contains('B1')));
  });
}

void obufdsTests() {
  for (final name in ['kc705', 'kc705:toolchain=vivado']) {
    for (final ranks in [1, 2]) {
      test('the $name build with $ranks ranks drives each CK pair through one '
          'OBUFDS', () async {
        final (_, sv) = await _build(name, ranks);
        final cells = RegExp(
          r'OBUFDS\s+ck_obufds\w*\(\.I\(\w+\),\.O\((\w+)(?:\[(\d+)\])?\),'
          r'\.OB\((\w+)(?:\[(\d+)\])?\)\);',
        ).allMatches(sv).toList();
        expect(cells, hasLength(ranks));
        for (final (i, m) in cells.indexed) {
          expect(m.group(1), 'ddr3_ck_p');
          expect(m.group(3), 'ddr3_ck_n');
          if (ranks > 1) expect(m.group(2), '$i');
        }
        expect(sv, contains('.ddr3_ck_p(sdram_ck)'));
        expect(sv, contains('.ddr3_ck_n(sdram_ck_n)'));
        expect(sv, isNot(contains('OBUF  ck_obuf')));
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  }
}
