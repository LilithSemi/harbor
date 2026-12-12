import 'dart:async';

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// A stand-in [Ddr3PhyEcp5] alone, with the seam and the `sim_*` inputs
/// driven from the test.
class _Rig {
  final Ddr3PhyEcp5 phy;
  final Ddr3Dfi dfi;
  final Logic clk;
  final Logic reset;

  _Rig._(this.phy, this.dfi, this.clk, this.reset);

  static Future<_Rig> start(Ddr3PhyEcp5Config p) async {
    final dfi = Ddr3Dfi(
      Ddr3PhyEcp5.dfiFor(const HarborDdrConfig.orangeCrab(), p),
    );
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset');
    final phy = Ddr3PhyEcp5(clk, reset, dfi: dfi, config: p, standIn: true);
    await phy.build();
    for (final i in phy.inputs.values) {
      if (i.name == 'clk' || i.name == 'reset') continue;
      i.srcConnection!.put(0);
    }
    final r = _Rig._(phy, dfi, clk, reset);
    r.set('sim_pll_locked', 1);
    r.set('sim_dll_lock', 1);
    r.set('dfi_init_start', 1);
    reset.put(1);
    Simulator.setMaxSimTime(1 << 40);
    unawaited(Simulator.run());
    await r.cycles(4);
    reset.put(0);
    return r;
  }

  void set(String n, int v) => phy.input(n).srcConnection!.put(v);

  int out(String n) => phy.output(n).value.toInt();

  Future<void> cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextNegedge;
    }
  }

  Future<void> untilReady() async {
    for (var i = 0; i < 400; i++) {
      await cycles(1);
      if (out('dfi_init_complete') == 1) return;
    }
    fail('no init');
  }
}

void main() {
  tearDown(() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
    await Simulator.reset();
  });

  const base = Ddr3PhyEcp5Config(tCkPs: 2500);

  test('no PLL lock: error code 1 and no init', () async {
    final r = await _Rig.start(
      const Ddr3PhyEcp5Config(tCkPs: 2500, pllLockTimeout: 200),
    );
    r.set('sim_pll_locked', 0);
    await r.cycles(260);
    expect(r.out('phy_init_err'), 1);
    expect(r.out('dfi_init_complete'), 0);
    expect(r.out('sim_ddr_reset'), 1);
  });

  test('PLL and DDRDLLA lock lost after init', () async {
    final r = await _Rig.start(base);
    await r.untilReady();
    expect(r.out('phy_pll_lost'), 0);
    expect(r.out('phy_dll_lost'), 0);
    r.set('sim_pll_locked', 0);
    await r.cycles(4);
    expect(r.out('phy_pll_lost'), 1);
    expect(r.out('phy_dll_lost'), 0);
    r.set('sim_dll_lock', 0);
    await r.cycles(4);
    expect(r.out('phy_dll_lost'), 1);
  });

  test('no phyupd ack: the PHY drops the request and flags it', () async {
    const p = Ddr3PhyEcp5Config(tCkPs: 2500, updateCycles: 256);
    final r = await _Rig.start(p);
    await r.untilReady();
    var asked = false;
    for (var i = 0; i < 2000; i++) {
      await r.cycles(1);
      asked |= r.out('dfi_phyupd_req') == 1;
      if (r.out('phy_upd_timeout') == 1) break;
    }
    expect(asked, isTrue);
    expect(r.out('phy_upd_timeout'), 1);
    await r.cycles(4);
    expect(r.out('dfi_phyupd_req'), 0);
  });

  test('more groups than reads overflow the read buffer', () async {
    final r = await _Rig.start(base);
    await r.untilReady();
    r.set('dfi_rddata_en', 1);
    r.set('sim_rd_dv', 15);
    await r.cycles(40);
    expect(r.out('phy_rd_fifo_err'), 1);
  });

  test(
    'a read with no data flags an underflow, unless gate training is on',
    () async {
      final r = await _Rig.start(base);
      await r.untilReady();
      r.set('dfi_rdlvl_gate_en', 1);
      r.set('dfi_rddata_en', 15);
      await r.cycles(1);
      r.set('dfi_rddata_en', 0);
      await r.cycles(40);
      r.set('dfi_rdlvl_gate_en', 0);
      expect(r.out('phy_rd_underflow'), 0);
      r.set('dfi_rddata_en', 15);
      await r.cycles(1);
      r.set('dfi_rddata_en', 0);
      await r.cycles(40);
      expect(r.out('phy_rd_underflow'), 1);
    },
  );
}
