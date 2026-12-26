// An IMSIC with interrupt file groups in a HarborSoC. An MSI from a fabric
// master to a hart in group 1 must reach its file on both levels.

import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

class _Cpu extends BridgeModule {
  _Cpu() : super('ImsicSocCpu', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final i = addInterface(
      WishboneInterface(
        WishboneConfig(addressWidth: 32, dataWidth: 32, useErr: true),
      ),
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final e in i.getPorts([PairDirection.fromProvider]).entries) {
      final w = e.value.width;
      e.value <= addInput('p_${e.key}', Logic(width: w), width: w);
    }
    for (final e in i.getPorts([PairDirection.fromConsumer]).entries) {
      addOutput('p_${e.key}', width: e.value.width) <= e.value;
    }
  }

  void pullUp(HarborSoC soc) {
    for (final n in [...inputs.keys, ...outputs.keys]) {
      if (!n.startsWith('p_')) continue;
      soc.pullUpPort(port(n), newPortName: 'cpu_${n.substring(2)}');
    }
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  test('an MSI reaches the files of a hart in group 1', () async {
    final soc = HarborSoC(
      name: 'imsic_groups',
      compatible: 'test,imsic',
      target: const HarborSimTarget(frequency: 50000000),
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 50000000,
          sourceFrequency: 50000000,
          isPrimary: true,
        ),
      ],
    );
    final cpu = soc.addMaster(_Cpu());
    final imsic = soc.addPeripheral(
      HarborImsic(
        harts: 4,
        levels: HarborImsicLevels.supervisorAndMachine,
        sBase: 0x28000000,
        mBase: 0x24000000,
        hartIndexBits: 1,
        groupIndexBits: 1,
        groupIndexShift: 16,
        sameClock: true,
      ),
    );
    cpu.pullUp(soc);
    soc.buildFabric();

    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset')..inject(1);
    soc.input('clk').srcConnection! <= clk;
    soc.input('reset').srcConnection! <= reset;
    for (final e in imsic.inputs.entries) {
      if (!e.key.startsWith('csr')) continue;
      final l = Logic(name: 'drv_${e.key}', width: e.value.width);
      imsic.input(e.key).srcConnection! <= l;
      l.inject(e.key.endsWith('resp_ready') ? 1 : 0);
    }
    final bus = RegBus.attach(soc, clk, name: 'cpu', kind: soc.fabricKind);
    await soc.build();

    bus.idle();
    Simulator.setMaxSimTime(1000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 8; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    for (var i = 0; i < 8; i++) {
      await clk.nextPosedge;
    }

    int eip(int hart, String level) => imsic.signals
        .singleWhere((s) => s.name == 'h${hart}_${level}_eip_0')
        .value
        .toInt();

    // Group 1 starts at 1 << 16 from the base, and hart 2 is its first hart.
    expect((await bus.access(0x28010000, write: true, data: 5)).err, isFalse);
    expect((await bus.access(0x24011000, write: true, data: 7)).err, isFalse);
    // A page in the gap between the groups reads zero.
    expect(await bus.read(0x28008000), 0);
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
    }
    expect(eip(2, 's'), 1 << 5);
    expect(eip(3, 'm'), 1 << 7);
    for (final (h, l) in [(0, 's'), (1, 's'), (3, 's'), (0, 'm'), (2, 'm')]) {
      expect(eip(h, l), 0, reason: 'hart $h level $l');
    }
    expect(imsic.output('ignored_msi_count').value.toInt(), 0);
    await Simulator.endSimulation();
  });
}
