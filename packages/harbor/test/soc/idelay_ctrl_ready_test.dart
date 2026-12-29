import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

/// A block with the IDELAYCTRL reset and ready logic of the DDR3 PHY: RST
/// holds in reset and for 16 cycles after, RDY goes through two flops, and
/// a timeout sets when RDY does not come in 4096 cycles.
class _PhyLikeUser extends BridgeModule
    with HarborDeviceTreeNodeProvider
    implements HarborIdelayCtrlUser {
  late final Logic rdySync;
  late final Logic timeout;

  _PhyLikeUser() : super('PhyLikeUser', name: 'user') {
    final clk = createPort('clk', PortDirection.input).port;
    final reset = createPort('reset', PortDirection.input).port;
    final rdy = addInput(HarborIdelayCtrlUser.rdyPort, Logic());
    final cnt = Logic(name: 'rst_cnt', width: 5);
    Sequential(
      clk,
      reset: reset,
      resetValues: {cnt: 16},
      [cnt < mux(cnt.eq(0), cnt, cnt - 1)],
    );
    addOutput(HarborIdelayCtrlUser.rstPort) <= reset | cnt.neq(0);
    final rdy1 = Logic(name: 'rdy_s1');
    rdySync = Logic(name: 'rdy_s2');
    timeout = Logic(name: 'init_timeout');
    final t = Logic(name: 'init_count', width: 13);
    Sequential(clk, reset: reset, [
      rdy1 < rdy,
      rdySync < rdy1,
      If(
        ~rdySync & ~timeout,
        then: [
          If(t.eq(4096), then: [timeout < 1], orElse: [t < t + 1]),
        ],
      ),
    ]);
  }

  @override
  int? get idelayRefMhz => 200;

  @override
  bool get ownIdelayCtrl => false;

  @override
  String? get idelayLoc => null;

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,phy-like-user'],
    reg: BusAddressRange(0x20001000, 0x1000),
  );
}

Iterable<Module> _leaves(Module m) sync* {
  for (final s in m.subModules) {
    if (s.subModules.isEmpty) yield s;
    yield* _leaves(s);
  }
}

void main() {
  tearDown(Simulator.reset);

  test('the shared IDELAYCTRL RDY reaches its user with no timeout', () async {
    final soc = HarborSoC(
      name: 'RdySoc',
      compatible: 'test,rdy-soc',
      target: HarborBoard.get('kc705').fpgaTarget(useHimbaechel: true),
      clocks: const [
        HarborClockConfig(
          name: 'sys',
          rate: HarborFixedClockRate(83333333),
          sourceFrequency: 200000000,
        ),
        HarborClockConfig(
          name: 'ref',
          rate: HarborFixedClockRate(200000000),
          sourceFrequency: 200000000,
        ),
      ],
    );
    final user = soc.addPeripheral(_PhyLikeUser());
    await soc.build();

    // The board clock is REFCLK. The clock cells have no model, so the test
    // drives their outputs.
    final ref = SimpleClockGenerator(10).clk;
    final sys = SimpleClockGenerator(24).clk;
    soc.input('clk').srcConnection! <= ref;
    soc.input('clk_n').srcConnection! <= ~ref;
    for (final l in _leaves(soc)) {
      for (final MapEntry(key: name, value: o) in l.outputs.entries) {
        if (o.srcConnection != null) continue;
        if (name.startsWith('CLKOUT')) o <= sys;
        if (name == 'LOCKED') o.put(1);
        if (l.name.endsWith('ibufds') && name == 'O') o <= ref;
      }
    }
    harborSimPowerUp(ref, [
      for (final s in soc.internalSignals)
        if (s.name == 'porCount' || s.name.endsWith('LockCnt')) s,
    ]);

    // IDELAYCTRL stand-in: RDY is low while RST is high and rises 20 REFCLK
    // edges after RST falls.
    final cell = soc.subModules.whereType<XilinxIdelayctrl>().single;
    final rst = cell.input('RST');
    final rdy = cell.output('RDY')..put(0);
    var edges = 0;
    var rstSeen = false;
    ref.posedge.listen((_) {
      final r = rst.value;
      if (!r.isValid || r.toBool()) {
        if (r.isValid) rstSeen = true;
        edges = 0;
        rdy.put(0);
      } else if (++edges >= 20) {
        rdy.put(1);
      }
    });

    Simulator.setMaxSimTime(20000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 200000; i++) {
      await sys.nextPosedge;
      if (user.rdySync.value == LogicValue.one ||
          user.timeout.value == LogicValue.one) {
        break;
      }
    }
    final synced = user.rdySync.value;
    final timedOut = user.timeout.value;
    await Simulator.endSimulation();
    expect(rstSeen, isTrue, reason: 'the cell saw RST high');
    expect(synced, LogicValue.one, reason: 'RDY reached rdy_s2');
    expect(timedOut, LogicValue.zero, reason: 'init did not time out');
  });
}
