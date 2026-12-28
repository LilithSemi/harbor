import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

Future<HarborDdr3> _build(HarborDdr3Board board) async {
  final ddr = HarborDdr3(
    board: board,
    baseAddress: 0x80000000,
    clockHz: 83333333,
    protocol: HarborFabricKind.axi4,
    busDataWidth: 64,
    idWidth: 4,
  );
  await ddr.build();
  return ddr;
}

String _sv(HarborDdr3 ddr) => SynthBuilder(
  ddr,
  SystemVerilogSynthesizer(),
).getSynthFileContents().map((f) => f.contents).join('\n');

void main() {
  configTests();
  tearDown(Simulator.reset);

  test('the preset ranks default to 2 and take 1', () {
    expect(const HarborDdrConfig.kc705().ranks, 2);
    expect(const HarborDdrConfig.kc705(ranks: 1).ranks, 1);
    expect(
      const HarborDdrConfig.kc705(ranks: 2),
      const HarborDdrConfig.kc705(),
    );
    final one = const HarborDdrConfig.kc705(ranks: 1);
    expect(one.size, const HarborDdrConfig.kc705().size);
    expect(one.rowWidth, 16);
    expect(one.spd, const HarborDdrConfig.kc705().spd);
  });

  test('the board takes ranks 1 and 2 and rejects other values', () {
    expect(HarborDdr3Board.kc705().config, const HarborDdrConfig.kc705());
    expect(
      HarborDdr3Board.kc705(ranks: 1).config,
      const HarborDdrConfig.kc705(ranks: 1),
    );
    for (final r in [0, 3, -1]) {
      expect(
        () => HarborDdr3Board.kc705(ranks: r),
        throwsA(isA<ArgumentError>()),
      );
    }
  });

  test(
    'ranks 1 leaves no second rank on the pads',
    () async {
      final ddr = await _build(
        HarborDdr3Board.kc705(deskewDump: false, ranks: 1),
      );
      for (final n in [
        'sdram_ck',
        'sdram_ck_n',
        'sdram_cke',
        'sdram_cs_n',
        'sdram_odt',
      ]) {
        expect(ddr.output(n).width, 1, reason: n);
      }
      final sv = _sv(ddr);
      expect(sv, contains('output logic sdram_cs_n,'));
      expect(sv, contains('output logic sdram_ck,'));
      expect(sv, isNot(contains('ck_obufds_1')));
      expect(sv, isNot(contains('sdram_cs_n[1]')));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'the default build equals the build with ranks 2',
    () async {
      final def = await _build(HarborDdr3Board.kc705(deskewDump: false));
      final a = _sv(def);
      expect(def.output('sdram_cs_n').width, 2);
      expect(def.output('sdram_ck').width, 2);
      Simulator.reset();
      final two = await _build(
        HarborDdr3Board.kc705(deskewDump: false, ranks: 2),
      );
      expect(_sv(two), a);
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

HarborDdr3 _fromConfig(HarborDdrConfig config) => HarborDdr3(
  config: config,
  baseAddress: 0x80000000,
  clockHz: 83333333,
  target: const HarborFpgaTarget.kintex7(device: 'xc7k325t', package: 'ffg900'),
  useSpd: false,
);

void configTests() {
  test('a config with ranks 1 still gets the KC705 board', () {
    final one = _fromConfig(const HarborDdrConfig.kc705(ranks: 1));
    expect(one.board.name, 'kc705');
    expect(one.board.config.ranks, 1);
    final two = _fromConfig(const HarborDdrConfig.kc705());
    expect(two.board.name, 'kc705');
    expect(two.board.config.ranks, 2);
  });
}
