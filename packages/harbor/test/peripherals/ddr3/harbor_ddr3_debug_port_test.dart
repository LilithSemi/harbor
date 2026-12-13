import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_device_core.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_kc705_333.dart';
import 'harbor_ddr3_bench.dart';

const _kintex = HarborFpgaTarget.kintex7(device: 'xc7k325t', package: 'ffg900');

HarborDdr3 _ddr(HarborDdr3Board board, {bool standIn = false}) => HarborDdr3(
  board: board,
  baseAddress: 0x80000000,
  clockHz: 1000000000000 ~/ (4 * board.tCkPs),
  protocol: HarborFabricKind.axi4,
  target: _kintex,
  sameClock: true,
  phyStandIn: standIn,
  useSpd: false,
);

void main() {
  tearDown(Simulator.reset);

  test('the KC705 map, and no wide diagnostic ports', () {
    final ddr = _ddr(HarborDdr3Board.kc705());
    expect(
      [for (final e in ddr.debugMap) (e.name, e.firstWord, e.words, e.width)],
      [
        ('cal_lane_taps', 0, 14, 448),
        ('cal_desk_eye', 14, 56, 1792),
        ('cal_desk_beat', 70, 4, 128),
        ('phy_dbg_idelay_dq', 74, 20, 640),
        ('phy_dbg_wr_last', 94, 37, 1156),
        ('phy_dbg_flags', 131, 1, 5),
      ],
    );
    expect(ddr.debugSelWidth, 8);
    expect(ddr.input('dbg_sel').width, 8);
    expect(ddr.output('dbg_data').width, 32);
    expect(ddr.output('dbg_data').srcConnection!.name, 'dbg_data_q');
    for (final n in HarborDdr3.debugSignals) {
      expect(ddr.tryOutput(n), isNull, reason: n);
    }
    for (final n in ['cal_fail_code', 'cal_lane_wlat', 'cal_attempts']) {
      expect(ddr.tryOutput(n), isNotNull, reason: n);
    }
  });

  test('no port with the diagnostics off', () {
    for (final ddr in [
      _ddr(HarborDdr3Board.artyS7()),
      _ddr(HarborDdr3Board.kc705(deskewDump: false)),
      HarborDdr3(
        board: HarborDdr3Board.orangeCrab(),
        baseAddress: 0,
        clockHz: 100000000,
        protocol: HarborFabricKind.axi4,
        useSpd: false,
      ),
    ]) {
      expect(ddr.debugMap, isEmpty, reason: ddr.board.name);
      expect(ddr.debugSelWidth, 0);
      expect(ddr.tryInput('dbg_sel'), isNull, reason: ddr.board.name);
      expect(ddr.tryOutput('dbg_data'), isNull, reason: ddr.board.name);
      expect(ddr.tryOutput('cal_lane_taps'), isNotNull, reason: ddr.board.name);
    }
  });

  test(
    'KC705, 2 ranks: the IDELAY taps of both ranks reach the PHY mux',
    () async {
      final ddr = _ddr(HarborDdr3Board.kc705());
      await ddr.build();
      final phy = ddr.phyModule!;
      final ranks = ddr.board.config.ranks;
      final dw = ddr.dfiConfig.dataWidth;
      expect(ranks, 2);
      final e = ddr.debugMap.firstWhere((e) => e.name == 'phy_dbg_idelay_dq');
      expect(e.width, ranks * dw * 5);
      final mux = ddr.subModules.firstWhere((m) => m.name == 'dbg_phy_mux');
      final src = mux.input('src_0');
      expect(src.width, e.width);

      // A different tap on each flop, so a swapped or missing field shows.
      final rnd = Random(5);
      final taps = [for (var i = 0; i < ranks * dw; i++) rnd.nextInt(32)];
      for (final (i, t) in taps.indexed) {
        phy.signals.firstWhere((s) => s.name == 'idly_cnt_$i').put(t);
      }
      final v = src.value.toBigInt();
      for (final (i, t) in taps.indexed) {
        expect((v >> (5 * i)).toUnsigned(5).toInt(), t, reason: 'idly_cnt_$i');
      }
    },
  );

  test(
    'KC705 PHY stand-in, 1 rank: every word reads its source after training',
    () async {
      final kc = HarborDdr3Board.kc705();
      final board = HarborDdr3Board.custom(
        name: 'kc705-small',
        config: kc705Small1At333,
        xilinx: kc.xilinx,
        // The board training less the stress pass, to keep the run short.
        train: const Ddr3TrainConfig(deskewDump: true, readBeatSearch: true),
        sched: kc.sched,
        rttNom: kc.rttNom,
        rttWr: kc.rttWr,
      );
      final ddr = _ddr(board, standIn: true);
      final top = Ddr3MemtestTop(ddr, bursts: 8);
      final clk = SimpleClockGenerator(20).clk;
      final cfg = board.config;
      final device = Ddr3DeviceCore(
        Ddr3DeviceGeometry.fromConfig(cfg),
        Ddr3Timings.forPart(
          cfg.speedBin,
          cfg.density,
          board.tCkPs,
          deviceWidth: cfg.deviceWidth,
        ),
        ranks: cfg.ranks,
        powerUpResetCycles: 64,
        resetToCkeCycles: 64,
        sharedZq: true,
        wlSeed: 1,
      );
      final bench = Ddr3XilinxPinBench(
        clk,
        top,
        ddr.dfiConfig,
        board.xilinx!,
        device,
      );
      bench.pads = Ddr3XilinxPadModel(
        ddr.dfiConfig,
        tCkPs: board.tCkPs,
        p: const Ddr3PadParams(),
        taps: board.train.taps,
        seed: 1,
        roundTripCapPs: board.xilinx!.maxRoundTripPs,
      )..bindDevice(device);
      final run = await Ddr3TopRun.start(
        top,
        fabricClock: clk,
        drive: {'start': 1},
      );
      final done = await run.waitFabric(
        () => run.high('memtest_done') || run.high('cal_failed'),
        limit: 1500000,
      );
      print('trained and memtest done at ${DateTime.now()}');
      expect(done, isTrue);
      expect(run.high('cal_done'), isTrue);
      expect(run.out('memtest_mismatches'), 0);
      expect(bench.violation, isNull, reason: '${bench.violation}');

      final phy = ddr.phyModule!;
      Logic sig(String n) => phy.signals.firstWhere((s) => s.name == n);
      Logic source(String n) => ddr.controller.tryOutput(n) ?? phy.output(n);

      // Reads word [w]: dbg_sel changes after a falling edge and the word
      // is on dbg_data after debugLatency rising edges.
      final history = <int>[];
      Future<int> read(int w) async {
        run.set('dbg_sel', w);
        history.clear();
        for (var i = 0; i < HarborDdr3.debugLatency; i++) {
          await clk.nextNegedge;
          history.add(run.out('dbg_data'));
        }
        return history.last;
      }

      final read32 = <String, BigInt>{};
      for (final e in ddr.debugMap) {
        var v = BigInt.zero;
        for (var k = 0; k < e.words; k++) {
          v |= BigInt.from(await read(e.firstWord + k)) << (32 * k);
        }
        read32[e.name] = v;
        expect(v, source(e.name).value.toBigInt(), reason: e.name);
      }

      // No sticky PHY flag is set after training.
      expect(read32['phy_dbg_flags'], BigInt.zero);

      // The word holds while dbg_sel holds.
      final last = ddr.debugMap.last;
      final w0 = await read(last.firstWord);
      for (var i = 0; i < 64; i++) {
        await clk.nextNegedge;
        expect(run.out('dbg_data'), w0);
      }

      // The latency: two words with other values, then the change shows on
      // the last of the debugLatency edges only.
      final all = <int, int>{};
      for (final e in ddr.debugMap) {
        final v = read32[e.name]!;
        for (var k = 0; k < e.words; k++) {
          all[e.firstWord + k] = (v >> (32 * k)).toUnsigned(32).toInt();
        }
      }
      final a = all.keys.first;
      final b = all.keys.firstWhere((k) => all[k] != all[a]);
      expect(await read(a), all[a]);
      await read(b);
      expect(history.take(HarborDdr3.debugLatency - 1), everyElement(all[a]));
      expect(history.last, all[b]);

      // The IDELAYE2 taps of each rank, rank 0 low, 5 bits per DQ.
      final dw = ddr.dfiConfig.dataWidth;
      final idly = read32['phy_dbg_idelay_dq']!;
      for (var i = 0; i < cfg.ranks * dw; i++) {
        expect(
          (idly >> (5 * i)).toUnsigned(5).toInt(),
          sig('idly_cnt_$i').value.toInt(),
          reason: 'idly_cnt_$i',
        );
      }

      // phy_dbg_wr_last: enables, the data of two cycles, then their masks.
      final wl = read32['phy_dbg_wr_last']!;
      var at = 0;
      BigInt field(int n) {
        final f = (wl >> at).toUnsigned(n);
        at += n;
        return f;
      }

      for (final n in [
        'dbg_wl_en_q',
        'dbg_wl_data_q0',
        'dbg_wl_data_q1',
        'dbg_wl_mask_q0',
        'dbg_wl_mask_q1',
      ]) {
        final s = sig(n);
        expect(field(s.width), s.value.toBigInt(), reason: n);
      }
      expect(
        at,
        ddr.debugMap.firstWhere((e) => e.name == 'phy_dbg_wr_last').width,
      );
      // The memtest writes every byte, so no enabled phase has a mask bit.
      final ratio = ddr.dfiConfig.ratio;
      final en = sig('dbg_wl_en_q').value.toInt();
      final maskW = 2 * ddr.dfiConfig.lanes;
      expect(en, isNot(0));
      final mask0 = sig('dbg_wl_mask_q0').value.toBigInt();
      for (var p = 0; p < ratio; p++) {
        if (en >> p & 1 == 0) continue;
        expect((mask0 >> (p * maskW)).toUnsigned(maskW), BigInt.zero);
      }

      bench.finish();
      await run.stop();
    },
    timeout: const Timeout(Duration(minutes: 40)),
  );
}
