import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../bus/fabric/axi4_fabric_harness.dart' show ReadWant, checkReads;
import '../bus/port/memory_harness.dart';
import '../bus/port/port_harness.dart';

/// The sim target build with its own RAM leaf and AXI4 ports on the top.
class _Top extends BridgeModule {
  late final HarborDdr3 ddr;

  _Top() : super('Ddr3HostSimDramTop', name: 'top') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    ddr = addSubModule(
      HarborDdr3(
        config: const HarborDdrConfig.artyS7(),
        baseAddress: 0x40000000,
        clockHz: 100000000,
        ckPeriodPs: 2500,
        protocol: HarborFabricKind.axi4,
        idWidth: 2,
        readChannels: 2,
        target: const HarborSimTarget(topCell: 'soc'),
        simExternalMem: false,
      ),
    );
    ddr.input('clk').srcConnection! <= input('clk');
    ddr.input('reset').srcConnection! <= input('reset');
    for (final p in ['ddr_clk', 'ddr_reset']) {
      ddr.input(p).srcConnection! <= Const(0);
    }
    pullUpInterface(ddr.interface('bus'));
    pullUpInterface(ddr.interface('bus_r1'));
  }
}

/// Reference memory that reads 0 until written, like the RAM leaf.
class _Golden {
  final Map<int, int> words = {};

  int read(int addr) => words[addr ~/ 4] ?? 0;

  void write(int addr, int data, int strb) {
    var v = read(addr);
    for (var i = 0; i < 4; i++) {
      if (strb >> i & 1 == 1)
        v = (v & ~(0xff << 8 * i)) | (data & 0xff << 8 * i);
    }
    words[addr ~/ 4] = v;
  }
}

void main() {
  tearDown(Simulator.reset);

  test('the sim target RAM leaf serves two read channels against a golden '
      'memory', () async {
    final top = _Top();
    final s = Sim(top);
    final rng = Random(5);
    final wr = AxiManager(s, 'bus', rng, stall: 0.2);
    final rd = AxiManager(s, 'bus_r1', rng, stall: 0.2, readOnly: true);
    await s.start();
    Simulator.setMaxSimTime(10000000);
    final golden = _Golden();
    final gen = BurstGen(rng, busBytes: 4, idWidth: 2, span: 0x800);
    const n = 20;
    for (var i = 0; i < n; i++) {
      final w = gen.next(write: true);
      wr.write(w);
      final addrs = beatAddrs(w.addr, w.len, w.size, w.burst);
      for (var k = 0; k < w.beats; k++) {
        golden.write(addrs[k], w.data[k], w.strb[k]);
      }
    }
    await waitUntil(s, () => wr.bResp.length == n, limit: 200000);
    for (var i = 0; i < n; i++) {
      wr.read(gen.next(write: false));
      rd.read(gen.next(write: false));
    }
    await waitUntil(
      s,
      () =>
          wr.rBeats.length == wr.readBeatsExpected &&
          rd.rBeats.length == rd.readBeatsExpected,
      limit: 400000,
    );
    await s.stop();
    ReadWant want(Burst b) => (
      0,
      [
        for (final a in beatAddrs(b.addr, b.len, b.size, b.burst))
          golden.read(a),
      ],
    );
    expect(wr.rBeats, isNotEmpty);
    expect(rd.rBeats, isNotEmpty);
    expect([
      ...checkReads('bus', wr.arOrder, wr.rBeats, want),
      ...checkReads('bus_r1', rd.arOrder, rd.rBeats, want),
    ], isEmpty);
  });
}
