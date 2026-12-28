import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'harbor_ddr3_bench.dart';

/// Every board preset, on the fast sim device for a memory test and with its
/// real PHY for elaboration.
final _boards = <String, (HarborDdr3Board, HarborFabricKind)>{
  'arty-s7 hw': (HarborDdr3Board.artyS7(), HarborFabricKind.axi4),
  'arty-s7 runtime': (
    HarborDdr3Board.artyS7(runtimeTrain: true),
    HarborFabricKind.wishbone,
  ),
  'ax7203': (HarborDdr3Board.ax7203(), HarborFabricKind.axi4),
  'kc705': (HarborDdr3Board.kc705(), HarborFabricKind.tilelink),
  'nexys-video': (HarborDdr3Board.nexysVideo(), HarborFabricKind.axi4),
  'nexys-video runtime': (
    HarborDdr3Board.nexysVideo(runtimeTrain: true),
    HarborFabricKind.wishbone,
  ),
  'orangecrab': (HarborDdr3Board.orangeCrab(), HarborFabricKind.wishbone),
};

HarborDdr3 _ddr(
  HarborDdr3Board board,
  HarborFabricKind kind, {
  bool fastSim = false,
}) => HarborDdr3(
  board: board,
  baseAddress: 0x80000000,
  clockHz: 100000000,
  protocol: kind,
  fastSim: fastSim,
);

void main() {
  tearDown(Simulator.reset);

  for (final e in _boards.entries) {
    final (board, kind) = e.value;

    test('${e.key}: fast sim memory test on ${kind.name}', () async {
      final ddr = _ddr(board, kind, fastSim: true);
      final top = Ddr3MemtestTop(ddr, bursts: 6);
      final run = await Ddr3TopRun.start(
        top,
        drive: {'start': 1, 'i2c_scl_in': 1, 'i2c_sda_in': 1},
      );
      final done = await run.waitFabric(
        () => run.high('memtest_done'),
        limit: 400000,
      );
      final mism = run.out('memtest_mismatches');
      final errs = run.out('memtest_bus_errors');
      final cal = run.high('cal_done');
      final init = run.high('init_done');
      await run.stop();
      expect(done, isTrue, reason: 'the memory test never ended');
      expect(mism, 0);
      expect(errs, 0);
      expect(cal, isTrue);
      expect(init, isTrue);
    });

    test(
      '${e.key}: the real PHY elaborates with its pads and status',
      () async {
        final ddr = _ddr(board, kind);
        await ddr.build();
        final c = board.config;
        final lanes = c.dataWidth ~/ 8;
        expect(ddr.inOut('sdram_dq').width, c.dataWidth);
        expect(ddr.inOut('sdram_dqs').width, lanes);
        expect(ddr.output('sdram_dm').width, lanes);
        expect(ddr.output('sdram_ck').width, c.ranks);
        expect(ddr.output('sdram_ck_n').width, c.ranks);
        if (c.chipSelect) {
          expect(ddr.output('sdram_cs_n').width, c.ranks);
        } else {
          expect(ddr.outputs, isNot(contains('sdram_cs_n')));
        }
        expect(ddr.output('sdram_cke').width, c.ranks);
        expect(ddr.output('sdram_odt').width, c.ranks);
        expect(
          ddr.output('sdram_addr').width,
          c.rowWidth > 13 ? c.rowWidth : 13,
        );
        expect(ddr.output('sdram_ba').width, 3);
        expect(ddr.output('sdram_reset_n').width, 1);
        final x = board.xilinx;
        if (x != null) {
          expect(ddr.inOut('sdram_dqs_n').width, lanes);
          for (final n in [
            'phy_idelay_rdy',
            'phy_rdy_lost',
            'phy_init_timeout',
            'phy_rank_fifo_err',
            'phy_dly_overlap',
            'phy_wr_dly_overlap',
          ]) {
            expect(ddr.output(n).width, 1, reason: n);
          }
          final sv = SynthBuilder(
            ddr,
            SystemVerilogSynthesizer(),
          ).getSynthFileContents().map((f) => f.contents).join('\n');
          // One CK serializer and one OBUFDS for each rank.
          expect(RegExp(r'\bOBUFDS\b').allMatches(sv).length, greaterThan(0));
          expect(RegExp(r' ck_obufds(_\d)?\(').allMatches(sv).length, c.ranks);
          if (c.ranks > 1) {
            expect(sv, contains(' ck_obufds_0('));
            expect(sv, contains(' ck_obufds_1('));
            expect(sv, contains(' ck_oserdes_1('));
          }
          for (final loc in x.idelayLocs) {
            expect(sv, contains('(* LOC = "$loc" *)'));
          }
          expect(
            RegExp(r'\(\* LOC = "IDELAYCTRL_').allMatches(sv),
            hasLength(x.idelayLocs.length),
          );
        } else {
          expect(ddr.output('phy_init_err').width, 2);
          for (final n in [
            'phy_dll_lock',
            'phy_dll_lost',
            'phy_pll_lost',
            'phy_upd_timeout',
            'phy_rd_fifo_err',
            'phy_rd_underflow',
          ]) {
            expect(ddr.output(n).width, 1, reason: n);
          }
          expect(ddr.input('ddr_locked').width, 1);
        }
        for (final n in [
          'cal_done',
          'cal_failed',
          'cal_fail_code',
          'cal_lane_pass',
          'refresh_debt',
          'sched_err',
          'train_refresh_debt',
          'init_done',
          'bus_error',
        ]) {
          expect(ddr.output(n).width, greaterThan(0), reason: n);
        }
        // The named status ports each exist where the board has them, and
        // each is driven by the inner module output of its name, so a tie
        // off fails.
        final inner = <String, Logic>{
          ...ddr.controller.statusOutputs,
          for (final e in ddr.phyModule!.outputs.entries)
            if (e.key.startsWith('phy_')) e.key: e.value,
        };
        for (final n in [
          'phy_rank_fifo_err',
          'phy_wr_dly_overlap',
          'phy_rd_fifo_err',
          'spd_bus_err',
          'cal_phyupd_ignored',
          'cal_done',
          'cal_failed',
          'cal_fail_code',
          'cal_fail_lane',
          'cal_lane_pass',
          'refresh_debt',
          'train_refresh_debt',
          'sched_err',
          'init_failed',
          'init_done',
        ]) {
          final has = ddr.outputs.containsKey(n);
          expect(has, inner.containsKey(n), reason: '$n wrapper and inner');
          if (has) {
            expect(
              identical(ddr.output(n).srcConnection, inner[n]),
              isTrue,
              reason: '$n is not driven by the inner module output',
            );
          }
        }
        expect(ddr.outputs.containsKey('spd_bus_err'), c.spd != null);
        for (final n in [...ddr.outputs.keys, ...ddr.inputs.keys]) {
          expect(n.startsWith('dfi_'), isFalse, reason: n);
          expect(RegExp(r'^w\d+_').hasMatch(n), isFalse, reason: n);
        }
        // A wide diagnostic on the read port is not a port of its own.
        final dbg = {for (final e in ddr.debugMap) e.name};
        for (final n in dbg) {
          expect(ddr.outputs.containsKey(n), isFalse, reason: n);
        }
        for (final n in inner.keys) {
          if (dbg.contains(n)) continue;
          expect(ddr.outputs.containsKey(n), isTrue, reason: n);
          expect(
            identical(ddr.output(n).srcConnection, inner[n]),
            isTrue,
            reason: '$n is not the inner output',
          );
        }
        if (c.spd != null) {
          expect(ddr.output('spd_status').width, greaterThan(0));
          expect(ddr.output('mux_reset_n').width, 1);
        }
        if (board.train.runtimeTrainable) {
          expect(ddr.trainBase, 0x80000000 + c.size - HarborDdr3.trainReserve);
          expect(ddr.interface('train'), isNotNull);
        }
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }

  test('kc705 aligns the DQ CLKDIV by default', () {
    expect(HarborDdr3Board.kc705().xilinx!.alignedDqClkDiv, isTrue);
    expect(
      HarborDdr3Board.kc705(alignedDqClkDiv: false).xilinx!.alignedDqClkDiv,
      isFalse,
    );
  });

  test('a fixed write shift with a training window is rejected', () {
    final base = HarborDdr3Board.artyS7();
    final board = HarborDdr3Board.custom(
      name: 'fixed-window',
      config: base.config,
      xilinx: Ddr3PhyXilinxConfig(
        bank: Ddr3XilinxBank.hr,
        tCkPs: 3000,
        fixedWriteShift: true,
      ),
      train: const Ddr3TrainConfig(runtimeTrainable: true, firmwareStart: true),
    );
    expect(
      () => HarborDdr3(board: board, baseAddress: 0, clockHz: 100000000),
      throwsArgumentError,
    );
  });

  test('read check options reach the HarborDdr3 ports', () async {
    final d = _ddr(
      HarborDdr3Board.artyS7(
        readCheck: const Ddr3ReadCheckConfig(
          bytes: 2097152,
          passes: 4,
          maskedWrites: true,
          blocks: 16,
          firstFail: true,
        ),
        maskedFill: Ddr3MaskedFill.raw,
      ),
      HarborFabricKind.axi4,
    );
    await d.build();
    expect(d.output('rdchk_block').width, 256);
    final wordBytes = d.output('rdchk_ff_xor').width ~/ 8;
    expect(
      d.output('rdchk_ff_word').width,
      (2097152 ~/ wordBytes - 1).bitLength,
    );
    expect(d.output('rdchk_ff_valid').width, 1);
  });

  test(
    'event log ports and the ZQCS knob reach the HarborDdr3 ports',
    () async {
      final d = _ddr(
        HarborDdr3Board.artyS7(
          readCheck: const Ddr3ReadCheckConfig(
            bytes: 2097152,
            passes: 4,
            events: true,
          ),
          zqPeriodMs: 0,
        ),
        HarborFabricKind.axi4,
      );
      await d.build();
      final ww = d.output('rdchk_ev_zq_word').width;
      expect(ww % 8, 0);
      expect(d.output('rdchk_ev_upd_word').width, ww);
      expect(d.output('rdchk_ev_pre_word').width, ww);
      for (final n in ['zq', 'upd', 'pre']) {
        expect(d.output('rdchk_ev_${n}_n').width, 16);
      }
      expect(d.output('rdchk_ev_ref_count').width, 24);
      expect(d.board.tag, contains('_zqms0'));
    },
  );

  test('a board whose CK period differs from the PHY is rejected', () {
    expect(
      () => HarborDdr3(
        board: HarborDdr3Board.ax7203(),
        baseAddress: 0,
        clockHz: 100000000,
        ckPeriodPs: 3000,
      ),
      throwsArgumentError,
    );
  });

  test('a config with a preset gets its board, an unknown one needs a board '
      'for an FPGA target', () {
    final kc = HarborDdr3(
      config: const HarborDdrConfig.kc705(),
      baseAddress: 0,
      clockHz: 100000000,
    );
    expect(kc.board.xilinx!.bank, Ddr3XilinxBank.hp);
    expect(kc.board.xilinx!.idelayBanks, 1);
    expect(kc.board.xilinx!.idelayLocs, isEmpty);
    final oc = HarborDdr3(
      config: const HarborDdrConfig.orangeCrab(),
      baseAddress: 0,
      clockHz: 100000000,
    );
    expect(oc.board.ecp5, isNotNull);
    expect(oc.board.ecp5!.dmRemapping, [1, 0]);
    final arty = HarborDdr3(
      config: const HarborDdrConfig.artyS7(),
      baseAddress: 0,
      clockHz: 100000000,
    );
    expect(arty.board.xilinx!.idelayLocs, ['IDELAYCTRL_X1Y0']);
    // Presets match by value, so a copy that is not a const still matches.
    final fresh = [
      HarborDdrConfig.kc705(),
      HarborDdrConfig.artyS7(),
      HarborDdrConfig.ax7203(),
      HarborDdrConfig.nexysVideo(),
      HarborDdrConfig.orangeCrab(),
    ];
    expect(fresh[0], const HarborDdrConfig.kc705());
    expect(fresh[0].hashCode, const HarborDdrConfig.kc705().hashCode);
    expect(fresh[0], isNot(fresh[1]));
    final kc2 = HarborDdr3(
      config: fresh[0],
      baseAddress: 0,
      clockHz: 100000000,
      target: const HarborFpgaTarget.artix7(
        device: 'xc7k325t',
        package: 'ffg900',
      ),
    );
    expect(kc2.board.xilinx!.idelayBanks, 1);
    final arty2 = HarborDdr3(
      config: fresh[1],
      baseAddress: 0,
      clockHz: 100000000,
      target: const HarborFpgaTarget.artix7(
        device: 'xc7s50',
        package: 'csga324',
      ),
    );
    expect(arty2.board.xilinx!.idelayLocs, ['IDELAYCTRL_X1Y0']);
    final nexys = HarborDdr3(
      config: fresh[3],
      baseAddress: 0,
      clockHz: 100000000,
      target: const HarborFpgaTarget.artix7(
        device: 'xc7a200t',
        package: 'sbg484',
      ),
    );
    expect(nexys.board.name, 'nexys-video');
    expect(nexys.board.xilinx!.idelayLocs, ['IDELAYCTRL_X1Y3']);
    expect(nexys.board.rttNom, Ddr3Rtt.rzq4);
    // A kc705 part with another size is not the preset.
    const kcOther = HarborDdrConfig(
      type: HarborDdrType.ddr3,
      size: 512 * 1024 * 1024,
      dataWidth: 64,
      frequency: 400000000,
      ranks: 2,
      rowWidth: 16,
      colWidth: 11,
      density: DdrDensity.gb8,
      deviceWidth: 8,
      speedBin: Ddr3SpeedBin.s1600k,
    );
    expect(
      () => HarborDdr3(
        config: kcOther,
        baseAddress: 0,
        clockHz: 100000000,
        target: const HarborFpgaTarget.artix7(
          device: 'xc7k325t',
          package: 'ffg900',
        ),
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.toString(),
          'message',
          contains('Pass a board'),
        ),
      ),
    );
    const odd = HarborDdrConfig(
      type: HarborDdrType.ddr3,
      size: 64 * 1024 * 1024,
      frequency: 400000000,
      speedBin: Ddr3SpeedBin.s1600k,
    );
    expect(
      () => HarborDdr3(
        config: odd,
        baseAddress: 0,
        clockHz: 100000000,
        target: const HarborFpgaTarget.artix7(
          device: 'xc7a200t',
          package: 'fbg484',
        ),
      ),
      throwsArgumentError,
    );
    expect(
      () => HarborDdr3(
        config: const HarborDdrConfig(
          type: HarborDdrType.ddr4,
          size: 64 * 1024 * 1024,
          frequency: 400000000,
          speedBin: Ddr3SpeedBin.s1600k,
        ),
        baseAddress: 0,
        clockHz: 100000000,
        fastSim: true,
      ),
      throwsArgumentError,
    );
  });
}
