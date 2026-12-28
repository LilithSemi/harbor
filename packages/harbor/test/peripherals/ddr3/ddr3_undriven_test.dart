/// Every signal that the DDR3 logic reads has a driver.
library;

import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

/// Whether [l] is an input pin of a black box. A black box pin with no
/// driver is an open pin in the SV.
bool _blackBoxPin(Logic l) {
  final p = l.parentModule;
  return l.isInput && p is BridgeModule && p.isSystemVerilogLeaf;
}

/// The signals in [top] that a gate or a port reads but that have no driver.
/// The walk does not go into a module that writes its own SV, because its
/// internal signals are not in the SV. The test drives the inputs of [top].
List<String> undrivenReads(Module top) {
  final bad = <String>[];
  void walk(Module m) {
    if (m is SystemVerilog &&
        m.generatedDefinitionType != DefinitionGenerationType.standard) {
      return;
    }
    for (final s in m.signals) {
      if (s is Const || s.srcConnection != null || s.dstConnections.isEmpty) {
        continue;
      }
      if (s is LogicNet || s.isInOut) continue;
      if (s.isInput && m == top) continue;
      if (s.dstConnections.every(_blackBoxPin)) continue;
      if (s is LogicStructure &&
          s.elements.every((e) => e.srcConnection != null)) {
        continue;
      }
      bad.add('${m.name}.${s.name}');
    }
    m.subModules.forEach(walk);
  }

  walk(top);
  return bad;
}

Ddr3Train buildTrain({required bool loaded}) {
  const cfg = HarborDdrConfig.ax7203();
  final dfi = Ddr3PhyXilinx.dfiFor(
    cfg,
    const Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hr, tCkPs: 2500),
  );
  final clk = Logic();
  final reset = Logic();
  final timers = Ddr3Timers(
    clk,
    reset,
    preset: cfg.timings.clocks(),
    geometry: Ddr3Geometry.fromConfig(cfg),
    baseBits: 8,
    start: loaded ? Logic() : null,
    load: loaded ? Logic() : null,
    loadIndex: loaded ? Logic(width: Ddr3Timers.indexWidth) : null,
    loadValue: loaded ? Logic(width: Ddr3Timers.valueWidth) : null,
  );
  return Ddr3Train(
    clk,
    reset,
    start: Logic(),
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
    train: const Ddr3TrainConfig(),
  );
}

void main() {
  tearDown(Simulator.reset);

  for (final loaded in [false, true]) {
    test(
      'the trainer reads no undriven signal, loaded timers $loaded',
      () async {
        final m = buildTrain(loaded: loaded);
        await m.build();
        expect(undrivenReads(m), isEmpty);
      },
    );
  }

  for (final (name, board) in [
    ('KC705', HarborDdr3Board.kc705()),
    ('Arty S7', HarborDdr3Board.artyS7()),
  ]) {
    test('HarborDdr3 on $name reads no undriven signal', () async {
      final ddr = HarborDdr3(
        board: board,
        baseAddress: 0x80000000,
        clockHz: 100000000,
        protocol: HarborFabricKind.axi4,
      );
      await ddr.build();
      expect(undrivenReads(ddr), isEmpty);
    });
  }
}
