/// AXI4 masters, an AXI4 fabric and a fast sim [HarborDdr3], and a master
/// that reads lines.
library;

import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../../bus/fabric/axi4_fabric_harness.dart' show exposeInterface;
import '../../bus/port/memory_harness.dart';
import '../../bus/port/port_harness.dart';

/// The AX7203 DDR3 at 400 MHz CK, so `ddr_clk` is 100 MHz.
const ax7203 = HarborDdrConfig.ax7203();
const ax7203CkPs = 2500;

/// A master that reads `words` words from `fetch_addr` on a pulse of
/// `fetch_start`, in bursts of [burstWords] beats. It has the AXI4 master
/// port `bus`. `done` goes high when every word is back.
class DisplayMaster extends BridgeModule {
  DisplayMaster({
    int outstanding = 4,
    int burstWords = 16,
    String name = 'disp',
  }) : super('DisplayMaster_n${outstanding}_b$burstWords', name: name) {
    for (final p in ['clk', 'reset', 'fetch_start']) {
      createPort(p, PortDirection.input);
    }
    createPort('fetch_addr', PortDirection.input, width: 32);
    createPort('words', PortDirection.input, width: 16);
    final clk = input('clk');
    final reset = input('reset');
    final port = HarborMemoryMasterPort.create(
      module: this,
      name: 'bus',
      kind: HarborFabricKind.axi4,
      config: HarborMemoryWaistConfig(
        addressWidth: 32,
        dataWidth: 32,
        outstanding: outstanding,
      ),
      clk: clk,
      reset: reset,
    );
    final w = port.waist;
    final addr = Logic(name: 'addr', width: 32);
    final reqLeft = Logic(name: 'req_left', width: 17);
    final rdLeft = Logic(name: 'rd_left', width: 17);
    final sent = Logic(name: 'sent', width: 17);
    final busy = Logic(name: 'busy_q');
    final done = Logic(name: 'done_q');
    final start = input('fetch_start');
    w.reqValid <= busy & reqLeft.neq(0);
    w.reqId <= Const(0);
    w.reqWrite <= Const(0);
    w.reqAddr <= addr;
    w.reqLen <= Const(burstWords - 1, width: HarborMemoryWaistConfig.lenWidth);
    w.reqSize <= Const(2, width: HarborMemoryWaistConfig.sizeWidth);
    w.reqBurst <=
        Const(
          HarborMemoryBurst.incr.value,
          width: HarborMemoryWaistConfig.burstWidth,
        );
    w.reqExclusive <= Const(0);
    w.wdataValid <= Const(0);
    w.wdataData <= Const(0, width: 32);
    w.wdataStrb <= Const(0, width: 4);
    w.wdataLast <= Const(0);
    w.wrespReady <= Const(0);
    // Ready only while a sent read has beats to come.
    final inFlight = sent.neq(0);
    w.rdataReady <= inFlight;
    final reqFire = w.reqValid & w.reqReady;
    final beat = w.rdataValid & w.rdataReady;
    final bw = Const(burstWords, width: 17);
    Sequential(clk, [
      If(
        reset,
        then: [busy < 0, done < 0, reqLeft < 0, rdLeft < 0, sent < 0],
        orElse: [
          If(
            start & ~busy,
            then: [
              busy < 1,
              done < 0,
              addr < input('fetch_addr'),
              reqLeft < input('words').zeroExtend(17),
              rdLeft < input('words').zeroExtend(17),
              sent < 0,
            ],
          ),
          If(
            reqFire,
            then: [
              addr < addr + burstWords * 4,
              reqLeft < reqLeft - bw,
              sent < sent + bw - beat.zeroExtend(17),
            ],
            orElse: [
              If(beat, then: [sent < sent - 1]),
            ],
          ),
          If(
            beat,
            then: [
              rdLeft < rdLeft - 1,
              If(rdLeft.eq(1), then: [busy < 0, done < 1]),
            ],
          ),
        ],
      ),
    ]);
    addOutput('done') <= done;
    addOutput('busy') <= busy;
    addOutput('wr_en') <= Const(0);
  }
}

/// A fabric master the test drives on `<name>_*`.
class CoreCfg {
  final String name;
  final int idWidth;
  final int outstanding;
  final int? readChannel;

  /// AXI4 exclusive slots, as in [HarborFabricMaster.exclusiveIds]. With
  /// any core exclusive, the DDR3 gets a monitor.
  final int? exclusiveIds;
  const CoreCfg(
    this.name,
    this.idWidth,
    this.outstanding, {
    this.readChannel,
    this.exclusiveIds,
  });
}

/// AXI4 masters, an AXI4 crossbar and a fast sim AX7203 [HarborDdr3] with
/// [readChannels] read channels and [outstanding] requests per channel.
/// The fabric runs on `clk` and the DDR3 on `ddr_clk`.
class Ddr3FabricBench extends BridgeModule {
  late final HarborDdr3 ddr;

  Ddr3FabricBench({
    required List<CoreCfg> cores,
    required int readChannels,
    required int outstanding,
    HarborFabricTopology topology = HarborFabricTopology.crossbar,
  }) : super(
         'Ddr3FabricBench_c${readChannels}_n${outstanding}_${cores.length}'
         '${cores.any((c) => (c.exclusiveIds ?? 0) != 0) ? 'x' : ''}'
         '${cores.map((c) => '${c.idWidth}').join()}',
         name: 'top',
       ) {
    for (final p in ['clk', 'reset', 'ddr_clk', 'ddr_reset']) {
      createPort(p, PortDirection.input);
    }
    final masters = <HarborFabricMaster>[];
    for (final c in cores) {
      final intf = Axi4Interface(
        addressWidth: 32,
        dataWidth: 32,
        idWidth: c.idWidth,
      );
      exposeInterface(this, intf, c.name, PairDirection.fromProvider);
      masters.add(
        HarborFabricMaster(
          name: c.name,
          interface: intf,
          outstanding: c.outstanding,
          readChannel: c.readChannel,
          exclusiveIds: c.exclusiveIds,
        ),
      );
    }
    final idW = HarborAxi4Fabric.fullIdWidthOf(masters);
    final exclusive = HarborAxi4Fabric.exclusiveOf(masters);
    ddr = addSubModule(
      HarborDdr3(
        config: ax7203,
        baseAddress: 0,
        clockHz: 100000000,
        busAddressWidth: 32,
        busDataWidth: 32,
        ckPeriodPs: ax7203CkPs,
        protocol: HarborFabricKind.axi4,
        idWidth: idW,
        exclusive: exclusive,
        readChannels: readChannels,
        outstanding: outstanding,
        fastSim: true,
      ),
    );
    for (final p in ['clk', 'reset', 'ddr_clk', 'ddr_reset']) {
      ddr.input(p).srcConnection! <= input(p);
    }
    addOutput('bus_error') <= ddr.output('bus_error');
    final fabric = HarborFabric.build(
      kind: HarborFabricKind.axi4,
      topology: topology,
      clk: input('clk'),
      reset: input('reset'),
      masters: masters,
      slaves: [
        HarborFabricSlave(
          name: 'ddr',
          range: BusAddressRange(0, ax7203.size),
          interface: ddr.interface('bus').interface,
          readInterfaces: [
            for (var k = 1; k < readChannels; k++)
              ddr.interface('bus_r$k').interface,
          ],
          outstanding: outstanding,
          exclusive: exclusive,
        ),
      ],
    );
    addOutput('fabric_error') <= fabric.busError;
  }
}

/// A running [Ddr3FabricBench] with a manager per core.
class Ddr3FabricRun {
  final Ddr3FabricBench top;
  final Sim sim;
  final Logic ddrClk;
  final Map<String, AxiManager> managers;
  final List<String> errors = [];

  Ddr3FabricRun._(this.top, this.sim, this.ddrClk, this.managers);

  /// Builds and starts [top], with fabric and memory clock periods
  /// [fabricPeriod] and [ddrPeriod], and waits for the controller to finish
  /// its init. [stall] is the VALID gap and READY stall chance of the cores.
  static Future<Ddr3FabricRun> start(
    Ddr3FabricBench top, {
    int seed = 1,
    double stall = 0.2,
    int fabricPeriod = 10,
    int ddrPeriod = 10,
    List<String> cores = const [],
  }) async {
    final fabricClk = SimpleClockGenerator(
      fabricPeriod + (fabricPeriod & 1),
    ).clk;
    final ddrClk = SimpleClockGenerator(ddrPeriod + (ddrPeriod & 1)).clk;
    for (final input in top.inputs.values) {
      if (input.name != 'clk' && input.name != 'ddr_clk') {
        input.srcConnection!.put(0);
      }
    }
    top.input('clk').srcConnection! <= fabricClk;
    top.input('ddr_clk').srcConnection! <= ddrClk;
    await top.build();
    final sim = Sim(top, clk: fabricClk);
    final rng = Random(seed);
    final managers = {
      for (final c in cores)
        c: AxiManager(
          sim,
          c,
          rng,
          awIdle: stall,
          wIdle: stall / 3,
          arIdle: stall,
          stall: stall,
        ),
    };
    final run = Ddr3FabricRun._(top, sim, ddrClk, managers);
    for (final c in cores) {
      for (final (v, r) in [('B', 'B'), ('R', 'R')]) {
        StableCheck(sim, '${c}_${v}VALID', '${c}_${r}READY', [
          if (v == 'B') ...['${c}_BID', '${c}_BRESP'],
          if (v == 'R') ...['${c}_RID', '${c}_RDATA', '${c}_RLAST'],
        ], run.errors);
      }
    }
    sim.attach();
    sim.watchEnd();
    top.input('reset').srcConnection!.put(1);
    top.input('ddr_reset').srcConnection!.put(1);
    Simulator.setMaxSimTime(1 << 50);
    unawaited(Simulator.run());
    for (var i = 0; i < 8; i++) {
      await ddrClk.nextPosedge;
    }
    top.input('ddr_reset').srcConnection!.inject(0);
    await fabricClk.nextNegedge;
    top.input('reset').srcConnection!.inject(0);
    for (var i = 0; i < 16; i++) {
      await fabricClk.nextNegedge;
    }
    sim.running = true;
    final ctrl = top.ddr.controller;
    for (var i = 0; ; i++) {
      await ddrClk.nextPosedge;
      if (ctrl.output('init_done').value == LogicValue.one) break;
      if (i > 200000) throw StateError('the controller never finished init');
    }
    return run;
  }

  /// All errors of the bench and the stability checks.
  List<String> get allErrors => [...errors];
}
