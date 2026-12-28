import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(Simulator.reset);

  test('the Nexys Video config has no chip select', () {
    expect(const HarborDdrConfig.nexysVideo().chipSelect, isFalse);
    expect(const HarborDdrConfig.kc705().chipSelect, isTrue);
    expect(
      const HarborDdrConfig.nexysVideo(),
      isNot(
        const HarborDdrConfig(
          type: HarborDdrType.ddr3,
          size: 512 * 1024 * 1024,
          frequency: 333333333,
          speedBin: Ddr3SpeedBin.s1600k,
          casLatency: 5,
          density: DdrDensity.gb4,
        ),
      ),
    );
  });

  test('no chip select with two ranks is an error', () {
    expect(
      () => HarborDdrConfig(
        type: HarborDdrType.ddr3,
        size: 1024 * 1024 * 1024,
        frequency: 333333333,
        speedBin: Ddr3SpeedBin.s1600k,
        ranks: 2,
        chipSelect: false,
      ),
      throwsA(isA<AssertionError>()),
    );
    expect(
      () => const Ddr3DfiConfig(
        rowWidth: 15,
        colWidth: 10,
        dataWidth: 16,
        ranks: 2,
        chipSelect: false,
      ).validate(),
      throwsArgumentError,
    );
  });

  test('the Nexys Video DDR3 has no sdram_cs_n pad', () async {
    final ddr = HarborDdr3(
      board: HarborDdr3Board.nexysVideo(),
      baseAddress: 0x80000000,
      clockHz: 100000000,
      protocol: HarborFabricKind.axi4,
    );
    await ddr.build();
    expect(ddr.outputs.containsKey('sdram_cs_n'), isFalse);
    expect(ddr.outputs.containsKey('sdram_cke'), isTrue);
    final sv = SynthBuilder(
      ddr,
      SystemVerilogSynthesizer(),
    ).getSynthFileContents().map((f) => f.contents).join('\n');
    expect(sv, isNot(contains('cs_n_oserdes')));
    expect(sv, isNot(contains('cs_n_obuf')));
    expect(sv, contains('ras_n_oserdes_0'));
  });

  test('a board with a chip select keeps the pad', () async {
    final ddr = HarborDdr3(
      board: HarborDdr3Board.kc705(),
      baseAddress: 0x80000000,
      clockHz: 100000000,
      protocol: HarborFabricKind.tilelink,
    );
    await ddr.build();
    expect(ddr.output('sdram_cs_n').width, 2);
  });
}
