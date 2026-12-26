import 'dart:async';

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(Simulator.reset);

  test('a one lane build reads back the window entry it just wrote', () async {
    const cfg = HarborDdrConfig(
      speedBin: Ddr3SpeedBin.s1600k,
      type: HarborDdrType.ddr3,
      size: 128 * 1024 * 1024,
      dataWidth: 8,
      frequency: 400000000,
      ranks: 1,
      rowWidth: 14,
      density: DdrDensity.gb1,
      deviceWidth: 8,
    );
    final dfi = Ddr3DfiConfig.fromConfig(cfg, perBitRead: true, gateTaps: 32);
    expect(dfi.lanes, 1);
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic()..put(1);
    final timers = Ddr3Timers(
      clk,
      reset,
      preset: cfg.timings.clocks(),
      geometry: Ddr3Geometry.fromConfig(cfg),
      maxGeometry: Ddr3Geometry.fromConfig(cfg),
      baseBits: 4,
    );
    Logic z(int w) => Const(0, width: w);
    final dut = Ddr3Train(
      clk,
      reset,
      start: Const(0),
      geoRanks: timers.geo(Ddr3GeomField.ranks),
      timers: timers,
      rddata: z(2 * dfi.dataWidth * dfi.ratio),
      rddataValid: z(dfi.ratio),
      wrlvlResp: z(dfi.lanes),
      wrlvlRespValid: Const(0),
      rdlvlResp: z(dfi.lanes),
      dlyAck: Const(0),
      phyupdReq: Const(0),
      tCkPs: cfg.tCkPs,
      preset: cfg.timings.clocks(),
      dfi: dfi,
    );
    await dut.build();
    final sig = {for (final s in dut.internalSignals) s.name: s};
    Simulator.setMaxSimTime(100000);
    unawaited(Simulator.run());
    for (var i = 0; i < 3; i++) {
      await clk.nextPosedge;
    }
    reset.put(0);
    void put(String n, int v) => sig[n]!.put(v);
    void state(int sub) {
      put('hw_on', 1);
      put('hw_sub', sub);
      put('hw_step', Ddr3CalState.gate.index);
      put('hw_lane_q', 0);
      put('hw_bit_q', 0);
      put('hw_index', 0);
    }

    // The clear sub-state writes the single entry. Then upd writes it again
    // in the cycle that the next read address is the same entry.
    await clk.nextNegedge;
    state(3);
    await clk.nextPosedge;
    await clk.nextNegedge;
    state(7);
    final tw = sig['e_q']!.width ~/ 3;
    put('e_q', 5 | (7 << tw) | (3 << 2 * tw));
    final written = sig['ram_wd']!.value;
    await clk.nextPosedge;
    await clk.nextNegedge;
    expect(sig['e_q']!.value, written);
    Simulator.endSimulation();
  });
}
