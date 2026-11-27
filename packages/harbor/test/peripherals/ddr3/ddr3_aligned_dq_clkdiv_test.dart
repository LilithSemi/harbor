import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

/// The `.port(net)` of instance [inst] in [sv].
String? _pin(String sv, String inst, String port) {
  final m = RegExp('\\s$inst\\(([^;]*)\\);').firstMatch(sv);
  if (m == null) return null;
  return RegExp('\\.$port\\(([^)]*)\\)').firstMatch(m.group(1)!)?.group(1);
}

HarborDdr3 _ddr(HarborDdr3Board b) => HarborDdr3(
  board: b,
  baseAddress: 0x80000000,
  clockHz: 83333333,
  protocol: HarborFabricKind.axi4,
  busDataWidth: 64,
  idWidth: 4,
);

Future<String> _sv(HarborDdr3 ddr) async {
  await ddr.build();
  return SynthBuilder(
    ddr,
    SystemVerilogSynthesizer(),
  ).getSynthFileContents().map((f) => f.contents).join('\n');
}

HarborSoC _soc({required bool treeDiv}) => HarborSoC(
  name: 'AlignedDiv',
  compatible: 'test,aligned-div',
  target: HarborBoard.get('kc705').fpgaTarget(useHimbaechel: true),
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
  xilinxDdr3Tree: XilinxDdr3TreeSpec.kc705(
    coreClkHz: 50000000,
    alignedDqClkDiv: treeDiv,
  ),
);

HarborDdr3 _socDdr(HarborSoC soc) {
  final tree = soc.xilinxDdr3Clocks!;
  return HarborDdr3(
    board: HarborDdr3Board.artyS7(alignedDqClkDiv: true),
    baseAddress: 0x80000000,
    clockHz: (tree.controllerClkMhz * 1e6).round(),
    busAddressWidth: 32,
    busDataWidth: 32,
    protocol: HarborFabricKind.axi4,
    idWidth: 4,
    sameClock: true,
    target: soc.target,
    ddrCkMhz: tree.ddrCkMhz,
    useSpd: false,
  );
}

void main() {
  tearDown(() async => endAndReset());

  test(
    'DQ and DM serializers take the aligned CLKDIV, DQS and CK do not',
    () async {
      final sv = await _sv(_ddr(HarborDdr3Board.artyS7(alignedDqClkDiv: true)));
      for (var pin = 0; pin < 16; pin++) {
        final n = 'dq_oserdes_$pin';
        expect(_pin(sv, n, 'CLK'), 'ck90', reason: n);
        expect(_pin(sv, n, 'CLKDIV'), 'clkdiv90', reason: n);
        expect(_pin(sv, n, 'RST'), 'div90_rst_2', reason: n);
      }
      for (var l = 0; l < 2; l++) {
        expect(_pin(sv, 'dm_oserdes_$l', 'CLKDIV'), 'clkdiv90');
        expect(_pin(sv, 'dqs_oserdes_$l', 'CLKDIV'), 'clk');
        // T1 of the lane comes from its kept flop on the aligned CLKDIV.
        expect(_pin(sv, 'dq_t90_${l}_io', 'clk'), 'clkdiv90');
        expect(
          _pin(sv, 'dq_oserdes_${8 * l}', 'T1'),
          _pin(sv, 'dq_t90_${l}_io', 'q'),
        );
      }
      expect(_pin(sv, 'ck_oserdes', 'CLKDIV'), 'clk');
      expect(sv, contains('input logic ddr_clkdiv90_fast'));
      await Simulator.reset();
      final base = await _sv(_ddr(HarborDdr3Board.artyS7()));
      expect(base, isNot(contains('clkdiv90')));
    },
  );

  test('HarborSoC connects ddr_clkdiv90_fast to the tree', () {
    final soc = _soc(treeDiv: true);
    final ddr = soc.addPeripheral(_socDdr(soc), clockDomainName: 'bus');
    final div = soc.xilinxDdr3Clocks!.ddrClkDiv90;
    Logic? x = ddr.input('ddr_clkdiv90_fast');
    while (x != null && !identical(x, div)) {
      x = x.srcConnection;
    }
    expect(x, same(div));
    final bare = _soc(treeDiv: false);
    expect(
      () => bare.addPeripheral(_socDdr(bare), clockDomainName: 'bus'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('needs ddr_clkdiv90_fast'),
        ),
      ),
    );
  });

  test('the DQ drive turnaround gaps grow by one cycle', () {
    const base = Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: 3000,
      maxRoundTripPs: 2000,
      writePhase: true,
    );
    const ad = Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: 3000,
      maxRoundTripPs: 2000,
      writePhase: true,
      alignedDqClkDiv: true,
    );
    int rw(Ddr3PhyXilinxConfig p) => Ddr3PhyXilinx.rdWrGapSlots(p, p.gateTaps);
    int wr(Ddr3PhyXilinxConfig p) => Ddr3PhyXilinx.wrRdGapSlots(p, p.gateTaps);
    expect(rw(ad) - rw(base), 4);
    expect(wr(ad) - wr(base), 4);
  });

  test(
    'training passes with the aligned CLKDIV stage and the moved windows',
    () async {
      final r = await trainRun(
        Ddr3CoreSetup(
          'aligned_div',
          config: const HarborDdrConfig.artyS7(),
          perBitRead: true,
          capPads: true,
          pads: const Ddr3PadParams(),
          train: const Ddr3TrainConfig(),
          xilinx: const Ddr3PhyXilinxConfig(
            bank: Ddr3XilinxBank.hr,
            tCkPs: 3000,
            maxRoundTripPs: 2000,
            writePhase: true,
            alignedDqClkDiv: true,
          ),
        ),
        seed: 1,
        setup: (r) => (r.bench as Ddr3XilinxPinBench).hrLaneBeats = [1, 0],
      );
      expect(r.high('cal_done'), isTrue);
      expect(r.out('cal_fail_lane'), 0);
      await r.finish();
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
