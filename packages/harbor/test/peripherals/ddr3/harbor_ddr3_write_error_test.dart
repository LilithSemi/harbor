import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../../bus/port/memory_harness.dart';
import '../../bus/port/memory_native_harness.dart';
import '../../bus/port/port_harness.dart';

/// A fast sim Wishbone build with the bus and the status outputs on the top.
class _Top extends BridgeModule {
  _Top(HarborDdr3 ddr)
    : super('Ddr3WriteErrorTop_${ddr.definitionName}', name: 'top') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    addSubModule(ddr);
    ddr.input('clk').srcConnection! <= input('clk');
    ddr.input('reset').srcConnection! <= input('reset');
    if (ddr.tryInput('ddr_clk') != null) {
      ddr.input('ddr_clk').srcConnection! <= input('clk');
      ddr.input('ddr_reset').srcConnection! <= input('reset');
    }
    pullUpInterface(ddr.interface('bus'));
    for (final p in [...ddr.inputs.keys, ...ddr.outputs.keys]) {
      if (const ['clk', 'reset', 'ddr_clk', 'ddr_reset'].contains(p)) continue;
      if (p.startsWith('bus_') && p != 'bus_error' && p != 'bus_write_error') {
        continue;
      }
      if (p.startsWith('train_') || p.startsWith('spd_info_')) continue;
      pullUpPort(ddr.port(p), newPortName: p);
    }
  }
}

void main() {
  tearDown(Simulator.reset);

  test('a Wishbone write burst left early sets bus_write_error', () async {
    const config = HarborDdrConfig.artyS7();
    final top = _Top(
      HarborDdr3(
        config: config,
        baseAddress: 0x80000000,
        clockHz: 100000000,
        ckPeriodPs: 2500,
        fastSim: true,
      ),
    );
    final s = Sim(top);
    final wb = WbMaster(s, 'bus', Random(3), gap: 0, keepCyc: 0);
    await s.start();
    Simulator.setMaxSimTime(1 << 40);
    // A burst that ends with CTI 111 at a good address, and its read back.
    wb.queue.add(
      WbTxn(true, WbMode.burst, [
        for (var i = 0; i < 4; i++)
          WbBeat(0x100 + i * 4, data: 0x1100 + i, sel: 0xf),
      ]),
    );
    wb.queue.add(WbTxn(false, WbMode.classic, [WbBeat(0x10c)]));
    await waitUntil(s, () => wb.done, limit: 200000);
    expect(wb.finished.last.beats.single.rdata, 0x1103);
    expect(s.pre('bus_write_error'), 0);
    expect(s.pre('bus_error'), 0);

    // A burst past the size that the master leaves after 2 beats. The port
    // gave ACK to both, so no beat can carry the error.
    wb.queue.add(
      WbTxn(true, WbMode.burst, [
        for (var i = 0; i < 8; i++) WbBeat(config.size + i * 4, sel: 0xf),
      ], abortAfter: 2),
    );
    wb.queue.add(WbTxn(false, WbMode.classic, [WbBeat(0x10c)]));
    await waitUntil(s, () => wb.done, limit: 200000);
    final left = wb.finished[wb.finished.length - 2];
    expect(
      [for (final b in left.beats.take(2)) (b.ack, b.err)],
      [(1, 0), (1, 0)],
    );
    expect(wb.finished.last.beats.single.rdata, 0x1103);
    await s.cycles(8);
    expect(s.pre('bus_write_error'), 1);
    expect(s.pre('bus_error'), 1);
    await s.stop();
  });
}
