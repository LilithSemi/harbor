import 'dart:async';
import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';

int waitRef(int ck, int r, int s) {
  final c = ((ck & 0xffff) + r - 1) & 0xffff;
  final q = c >> s;
  return q == 0 ? 0 : (q - 1) & 0xffff;
}

void main() {
  tearDown(Simulator.reset);
  final cases = <(String, HarborDdrConfig, Ddr3DfiConfig, Ddr3TrainConfig)>[
    (
      'ax7203',
      const HarborDdrConfig.ax7203(),
      Ddr3PhyXilinx.dfiFor(
        const HarborDdrConfig.ax7203(),
        const Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hr, tCkPs: 2500),
      ),
      const Ddr3TrainConfig(),
    ),
    (
      'orangecrab',
      const HarborDdrConfig.orangeCrab(),
      Ddr3PhyEcp5.dfiFor(
        const HarborDdrConfig.orangeCrab(),
        const Ddr3PhyEcp5Config.orangeCrab(),
      ),
      ecp5Train(const Ddr3PhyEcp5Config.orangeCrab()),
    ),
  ];
  for (final (name, cfg, dfi, train) in cases) {
    test(
      'the wait registers equal the wait formula, $name',
      () async {
        final clk = SimpleClockGenerator(10).clk;
        final reset = Logic();
        final tStart = Logic();
        final load = Logic();
        final idx = Logic(width: Ddr3Timers.indexWidth);
        final val = Logic(width: Ddr3Timers.valueWidth);
        final timers = Ddr3Timers(
          clk,
          reset,
          preset: cfg.timings.clocks(),
          geometry: Ddr3Geometry.fromConfig(cfg),
          maxGeometry: Ddr3Geometry.fromConfig(cfg),
          baseBits: 8,
          start: tStart,
          load: load,
          loadIndex: idx,
          loadValue: val,
        );
        final start = Logic();
        final m = Ddr3Train(
          clk,
          reset,
          start: start,
          geoRanks: timers.geo(Ddr3GeomField.ranks),
          timers: timers,
          rddata: Const(0, width: 2 * dfi.dataWidth * dfi.ratio),
          rddataValid: Const(0, width: dfi.ratio),
          wrlvlResp: Const(0, width: dfi.lanes),
          wrlvlRespValid: Const(0),
          rdlvlResp: Const(0, width: dfi.lanes),
          dlyAck: Const(0),
          phyupdReq: Const(0),
          tCkPs: cfg.tCkPs,
          preset: cfg.timings.clocks(),
          dfi: dfi,
          train: train,
        );
        await m.build();
        final sig = {
          for (final s in m.signals)
            if (s.naming != Naming.unnamed) s.name: s,
        };
        final r = dfi.ratio;
        final sh = dfi.ratioShift;
        final fields = [
          Ddr3TimerField.tMod,
          Ddr3TimerField.tRcd,
          Ddr3TimerField.tRp,
          Ddr3TimerField.tRas,
          Ddr3TimerField.tRfc,
          Ddr3TimerField.tWldqsen,
          Ddr3TimerField.tWlmrd,
          Ddr3TimerField.cwl,
          Ddr3TimerField.tWr,
        ];
        final regNames = [
          'wait_mod_q',
          'wait_rcd_q',
          'wait_rp_q',
          'wait_ras_q',
          'wait_rfc_q',
          'wait_wldqsen_q',
          'wait_strobe_q',
          'wait_odt_off_q',
          'wait_wr_pre_q',
        ];
        for (final n in regNames) {
          expect(sig.containsKey(n), isTrue, reason: n);
        }
        reset.inject(1);
        start.inject(0);
        tStart.inject(0);
        load.inject(0);
        idx.inject(0);
        val.inject(0);
        Simulator.setMaxSimTime(1 << 40);
        unawaited(Simulator.run());
        await clk.nextPosedge;
        await clk.nextPosedge;
        reset.inject(0);
        await clk.nextNegedge;
        final rng = Random(11);
        var n = 0;
        var bad = 0;
        final vectors = <List<int>>[
          [for (final _ in fields) 0],
          [for (final f in fields) f.maxValue],
          [for (final _ in fields) 1],
          [for (final f in fields) f.maxValue - 1],
        ];
        for (var i = 0; i < 4000; i++) {
          vectors.add([
            for (final f in fields)
              switch (rng.nextInt(5)) {
                0 => rng.nextInt(4),
                1 => f.maxValue - rng.nextInt(3),
                2 => r * rng.nextInt(f.maxValue ~/ r + 1),
                _ => rng.nextInt(f.maxValue + 1),
              },
          ]);
        }
        for (final v in vectors) {
          for (var j = 0; j < fields.length; j++) {
            m.input(fields[j].portName).put(v[j]);
          }
          final mod = v[0], rcd = v[1], rp = v[2], ras = v[3], rfc = v[4];
          final dqsen = v[5], wlmrd = v[6], cwl = v[7], wr = v[8];
          final wrRec = (cwl + wr + 4) & 0xffff;
          final exp = [
            waitRef(mod, r, sh),
            waitRef(rcd, r, sh),
            waitRef(rp, r, sh),
            waitRef(ras, r, sh),
            waitRef(rfc, r, sh),
            waitRef(dqsen, r, sh),
            (waitRef(wlmrd + dfi.tphyWrlat, r, sh) + 1) & 0xffff,
            waitRef((cwl - 1) & 0xffff, r, sh),
            waitRef(wrRec > ras ? wrRec : ras, r, sh),
          ];
          start.inject(1);
          var readyAt = -1;
          for (var c = 1; c <= Ddr3Train.waitCycles + 2; c++) {
            await clk.nextNegedge;
            if (readyAt < 0 && sig['waits_ready']!.value.toBool()) {
              readyAt = c;
            }
          }
          n++;
          final got = [for (final rn in regNames) sig[rn]!.value.toInt()];
          var ok = readyAt == Ddr3Train.waitCycles;
          for (var j = 0; j < exp.length; j++) {
            if (got[j] != exp[j] && !(j == 7 && cwl == 0)) ok = false;
          }
          if (!ok) {
            bad++;
          }
          start.inject(0);
          await clk.nextNegedge;
          await clk.nextNegedge;
        }
        expect(bad, 0, reason: '$name: $bad of $n vectors differ');
        Simulator.endSimulation();
        await Simulator.simulationEnded;
      },
      timeout: const Timeout(Duration(minutes: 20)),
    );
  }
}
