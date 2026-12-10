import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_train_kc705_333.dart';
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
      // The stage takes D and T1 from flops on the falling edge of clk.
      bool negedgeFlop(String q) => RegExp(
        'always_ff @\\(negedge clk\\) begin'
        '((?!always_ff)[\\s\\S])*?\\b$q <=',
      ).hasMatch(sv);
      for (var l = 0; l < 2; l++) {
        expect(negedgeFlop('dq_d_$l'), isTrue, reason: 'dq_d_$l');
        expect(negedgeFlop('dm_d_$l'), isTrue, reason: 'dm_d_$l');
        expect(
          RegExp('Ddr3KeepFlop_i1_n\\s+dq_t_${l}_io\\(').hasMatch(sv),
          isTrue,
        );
        expect(_pin(sv, 'dq_t90_${l}_io', 'd'), _pin(sv, 'dq_t_${l}_io', 'q'));
        expect(
          RegExp('Ddr3KeepFlop_i1\\s+dqs_t_${l}_io\\(').hasMatch(sv),
          isTrue,
          reason: 'DQS keeps its rising edge flop',
        );
      }
      expect(
        RegExp(
          r'module Ddr3KeepFlop_i1_n \([\s\S]*?always_ff @\(negedge clk\)',
        ).hasMatch(sv),
        isTrue,
      );
      // The reset sync: a kept flop of the reset sets both stages at once,
      // and they release on clkdiv90 with no logic in front.
      expect(_pin(sv, 'div90_rst_src', 'd'), 'reset');
      final src = _pin(sv, 'div90_rst_src', 'q')!;
      final sync = RegExp(
        'always_ff @\\(posedge clkdiv90 or posedge $src\\) begin'
        '((?!always_ff)[\\s\\S])*?end\\s*\\nend',
      ).firstMatch(sv)?.group(0);
      expect(sync, isNotNull, reason: 'async set sync on clkdiv90');
      expect(sync, contains("div90_rst_1 <= 1'h0;"));
      expect(sync, contains('div90_rst_2 <= div90_rst_1;'));
      expect(sv, contains('input logic ddr_clkdiv90_fast'));
      await Simulator.reset();
      final base = await _sv(
        _ddr(HarborDdr3Board.artyS7(alignedDqClkDiv: false)),
      );
      expect(base, isNot(contains('clkdiv90')));
    },
  );

  test('artyS7 aligns the DQ CLKDIV by default', () {
    expect(HarborDdr3Board.artyS7().xilinx!.alignedDqClkDiv, isTrue);
    expect(
      HarborDdr3Board.artyS7(alignedDqClkDiv: false).xilinx!.alignedDqClkDiv,
      isFalse,
    );
  });

  test('HarborSoC connects ddr_clkdiv90_fast to the tree', () {
    final soc = _soc(treeDiv: true);
    final ddr = soc.addPeripheral(_socDdr(soc), clockDomainName: 'bus');
    final div = soc.xilinxDdr3Clocks!.ddrClkDiv90;
    Logic? x = ddr.input('ddr_clkdiv90_fast');
    while (x != null && !identical(x, div)) {
      x = x.srcConnection;
    }
    expect(x, same(div));
    expect(soc.xilinxDdr3Clocks!.controllerMhz, closeTo(83.333, 0.001));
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

  test('the XDC times ddr_clkdiv90 and the top RTL keeps it', () async {
    final soc = _soc(treeDiv: true);
    final tree = soc.xilinxDdr3Clocks!;
    final ddr = soc.addPeripheral(_socDdr(soc), clockDomainName: 'bus');
    ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
    ddr.input('ddr_ck90_fast').srcConnection! <= tree.ddrCk90;
    ddr.input('ddr_idelay_ref').srcConnection! <= tree.idelayRef;
    final dir = Directory.systemTemp.createTempSync('harbor_aligned_div_');
    addTearDown(() => dir.deleteSync(recursive: true));
    await soc.generateAll(dir);
    final xdc = File('${dir.path}/AlignedDiv.xdc').readAsStringSync();
    expect(
      xdc,
      contains('create_clock -period 12.000 [get_nets ddr_clkdiv90]'),
    );
    final top = File('${dir.path}/rtl/AlignedDiv.sv').readAsStringSync();
    expect(top, contains('(* keep = 1 *) logic ddr_clkdiv90;'));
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
    'training passes with the aligned CLKDIV stage, then the read check',
    () async {
      final r = await trainRun(
        Ddr3CoreSetup(
          'aligned_div',
          config: const HarborDdrConfig.artyS7(),
          perBitRead: true,
          capPads: true,
          pads: const Ddr3PadParams(),
          train: const Ddr3TrainConfig(deskewDump: true),
          xilinx: const Ddr3PhyXilinxConfig(
            bank: Ddr3XilinxBank.hr,
            tCkPs: 3000,
            maxRoundTripPs: 2000,
            writePhase: true,
            alignedDqClkDiv: true,
            deskewDump: true,
          ),
          readCheck: const Ddr3ReadCheckConfig(bytes: 256, passes: 3),
        ),
        seed: 1,
        setup: (r) => (r.bench as Ddr3XilinxPinBench).hrLaneBeats = [1, 0],
      );
      expect(r.high('cal_done'), isTrue);
      expect(r.out('cal_fail_lane'), 0);
      // The eye of each DQ, and the tap each DQ reads with.
      BigInt big(String n) => r.s.dut.output(n).value.toBigInt();
      int bits(BigInt v, int lo, int n) =>
          (v >> lo & ((BigInt.one << n) - BigInt.one)).toInt();
      final tw = r.s.dut.output('cal_desk_eye').width ~/ 32;
      final eye = big('cal_desk_eye');
      final taps = big('phy_dbg_idelay_dq');
      final tapW = r.s.dut.output('phy_dbg_idelay_dq').width ~/ 16;
      for (var dq = 0; dq < 16; dq++) {
        final lo = bits(eye, dq * 2 * tw, tw);
        final hi = bits(eye, dq * 2 * tw + tw, tw);
        final tap = bits(taps, dq * tapW, tapW);
        print('DQ $dq eye $lo..$hi tap $tap');
        expect(hi, greaterThanOrEqualTo(lo), reason: 'DQ $dq');
      }
      await waitUntil(r.s, () => r.high('rdchk_done'), limit: 20000);
      expect(r.high('rdchk_done'), isTrue);
      expect(r.high('rdchk_bus_err'), isFalse);
      for (final n in ['rdchk_total', 'rdchk_min', 'rdchk_max']) {
        expect(big(n), BigInt.zero, reason: n);
      }
      await r.finish();
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  // Write leveling passes, and the write eye fails, as on the board.
  test(
    'KC705: DQ pins that load one CK late fail with writeNoEye',
    () async {
      final r = await trainRun(
        kc705PhySetup(
          'kc705_late_dq',
          ranks: 1,
          config: kc705Small1At333,
          capPads: true,
          xilinx: const Ddr3PhyXilinxConfig(
            bank: Ddr3XilinxBank.hp,
            tCkPs: 3000,
            maxRoundTripPs: 3500,
          ),
        ),
        seed: 1,
        setup: (r) =>
            (r.bench as Ddr3XilinxPinBench).lateDq = BigInt.from(0xFFFF),
      );
      expect(r.bench.violation, isNull);
      expect(r.high('cal_failed'), isTrue);
      expect(
        Ddr3CalFail.values[r.out('cal_fail_code')],
        Ddr3CalFail.writeNoEye,
      );
      await r.finish();
    },
    timeout: const Timeout(Duration(minutes: 30)),
  );
}
