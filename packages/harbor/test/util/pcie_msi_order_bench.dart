import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import 'pcie_host_bridge_bench.dart';
import 'pcie_host_bridge_forward.dart';
import 'pcie_host_model.dart';
import 'pcie_waist_memory.dart';

const _orderAddressWidth = 20;
const _orderBar2Bytes = 1 << 16;

/// The router with a memory completer on BAR2 and the host bridge with its
/// MSI forward on BAR4, as an endpoint has them.
class MsiOrderTop extends BridgeModule {
  late final HarborPcieMemoryCompleter completer;
  late final HostBridgeTop bridge;
  late final HarborPcieRouter router;
  late final HarborPcieStream bridgeRx;

  MsiOrderTop({
    required HarborPcieStream upRx,
    required HarborPcieStream upTx,
    required HarborPcieHostBridge dut,
    HarborFabricKind kind = HarborFabricKind.axi4,
  }) : super('MsiOrderTop', name: 'order_top') {
    final clk = createPort('clk', PortDirection.input).port;
    final reset = createPort('reset', PortDirection.input).port;
    final completerId = addInput('completer_id', Logic(width: 16), width: 16);
    final maxPayload = addInput('max_payload', Logic(width: 3), width: 3);
    final maxReadRequest = addInput(
      'max_read_request',
      Logic(width: 3),
      width: 3,
    );
    final busMaster = addInput('bus_master_enable', Logic());
    final rx = HarborPcieStream.addSink(this, upRx, prefix: 'up_rx_');
    final tx = HarborPcieStream.addSource(this, upTx, prefix: 'up_tx_');

    HarborPcieStream s(String n) => HarborPcieStream(width: 64, name: n);
    final memRx = s('mem_rx');
    final memTx = s('mem_tx');
    final brRx = bridgeRx = s('br_rx');
    final brTx = s('br_tx');

    completer = addSubModule(
      HarborPcieMemoryCompleter(
        clk: clk,
        reset: reset,
        maxPayload: maxPayload,
        rcb128: Const(0),
        completerId: completerId,
        rx: memRx,
        tx: memTx,
        fabricKind: kind,
        dataWidth: 64,
        addressWidth: _orderAddressWidth,
        barBytes: _orderBar2Bytes,
        memoryOffset: 0x4000,
        barHitBit: HarborPcieStream.userBar2.bitLength - 1,
      ),
    );
    bridge = addSubModule(HostBridgeTop(dut, barCounters: true));
    router = HarborPcieRouter(
      clk: clk,
      reset: reset,
      width: 64,
      completerId: completerId,
      upstreamRx: rx,
      upstreamTx: tx,
      clients: [
        HarborPcieRouterClient(
          name: 'mem',
          barMask: HarborPcieStream.userBar2,
          rx: memRx,
          tx: memTx,
        ),
        HarborPcieRouterClient(
          name: 'bridge',
          barMask: HarborPcieStream.userBar4,
          rx: brRx,
          tx: brTx,
          takesCompletions: true,
        ),
      ],
    );

    final wired = <String>{};
    void wire(String name, Logic source) {
      wired.add(name);
      bridge.input(name).srcConnection! <= source;
    }

    wire('clk', clk);
    wire('reset', reset);
    wire('completer_id', completerId);
    wire('max_payload', maxPayload);
    wire('max_read_request', maxReadRequest);
    wire('bus_master_enable', busMaster);
    wire('cpl_unclaimed', router.cplUnclaimed);
    wire('bar_accepted', completer.writesAccepted);
    wire('bar_retired', completer.writesRetired);
    wire('bar_wedged', completer.memoryWedged);
    wire('bar_write_full_stalls', completer.writeFullStalls);
    wire('tx_ready', brTx.ready);
    for (final f in ['data', 'keep', 'last', 'valid', 'user']) {
      wire('rx_$f', _field(brRx, f));
      _field(brTx, f) <= bridge.output('tx_$f');
    }
    brRx.ready <= bridge.output('rx_ready');
    for (final name in bridge.inputs.keys) {
      if (wired.contains(name)) continue;
      pullUpPort(bridge.port(name), newPortName: name);
    }
    for (final name in bridge.outputs.keys) {
      if (name.startsWith('tx_') || name == 'rx_ready') continue;
      pullUpPort(bridge.port(name), newPortName: name);
    }

    final target = addSubModule(WaistTarget(kind, completer.memoryConfig));
    target.input('clk').srcConnection! <= clk;
    target.input('reset').srcConnection! <= reset;
    connectInterfaces(completer.interface('memory'), target.interface('bus'));
    for (final p in WaistTarget.portNames) {
      pullUpPort(target.port(p), newPortName: 'mem_$p');
    }
    addOutput('writes_accepted', width: 16) <= completer.writesAccepted;
    addOutput('writes_retired', width: 16) <= completer.writesRetired;
  }

  static Logic _field(HarborPcieStream s, String f) => switch (f) {
    'data' => s.data,
    'keep' => s.keep,
    'last' => s.last,
    'valid' => s.valid,
    _ => s.user,
  };
}

/// A host model on the upstream stream of a [MsiOrderTop] and a memory on
/// the BAR2 fabric port that can hold write responses.
class MsiOrderBench {
  final MsiOrderTop top;
  final Logic clk;
  final Logic reset;
  final PcieStreamDriver driver;
  final PcieStreamSink sink;
  final WaistMemory memory;
  int cycle = 0;

  /// Cycles in which a write response left the memory.
  final List<int> responseCycles = [];

  late final ForwardSlave forward;
  late final StatusMaster status;
  late final FabricMaster memPort;
  late final FabricMaster ecamPort;

  /// Cycles in which `mbox_enable` went from low to high.
  final List<int> mboxRiseCycles = [];

  /// Cycle of the last beat of each TLP that the bridge takes.
  final List<int> bridgeLastCycles = [];

  MsiOrderBench._(
    this.top,
    this.clk,
    this.reset,
    this.driver,
    this.sink,
    this.memory,
  );

  static Future<MsiOrderBench> create({
    int seed = 1,
    HarborFabricKind kind = HarborFabricKind.axi4,
    double rate = 1,
  }) async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset');
    final dut = HarborPcieHostBridge(
      clk: Logic(),
      reset: Logic(),
      completerId: Logic(width: 16),
      maxPayload: Logic(width: 3),
      maxReadRequest: Logic(width: 3),
      busMasterEnable: Logic(),
      cplUnclaimed: Logic(width: 16),
      rx: HarborPcieStream(width: 64, name: 'dut_rx'),
      tx: HarborPcieStream(width: 64, name: 'dut_tx'),
      clockHz: hbClockHz,
      forwardRanges: anyForwardAddress,
      statusBase: 0x1000,
      barAccepted: Logic(width: 16),
      barRetired: Logic(width: 16),
      barWedged: Logic(),
      barWriteFullStalls: Logic(width: 16),
    );
    final rx = HarborPcieStream(width: 64, name: 'rx');
    final tx = HarborPcieStream(width: 64, name: 'tx');
    final top = MsiOrderTop(upRx: rx, upTx: tx, dut: dut, kind: kind);
    await top.build();
    top.input('clk').srcConnection! <= clk;
    top.input('reset').srcConnection! <= reset;
    final constants = <(String, int)>[
      ('completer_id', hbCompleterId),
      ('max_payload', 1),
      ('max_read_request', 2),
      ('bus_master_enable', 1),
    ];
    for (final (name, value) in constants) {
      final l = Logic(name: 'tb_$name', width: top.input(name).width);
      top.input(name).srcConnection! <= l;
      l.inject(value);
    }
    reset.inject(1);
    final masters = {
      for (final prefix in ['m_', if (dut.pref != null) 'p_', 'e_'])
        prefix: FabricMaster(top, clk, prefix),
    };
    final memory = WaistMemory(
      top,
      clk,
      prefix: 'mem_w_',
      bytes: {},
      fill: (a) => 0,
      seed: seed,
      rate: rate,
    );
    memory.start();
    final bench = MsiOrderBench._(
      top,
      clk,
      reset,
      PcieStreamDriver(clk: clk, stream: rx, seed: seed, gapChance: 0),
      PcieStreamSink(clk: clk, stream: tx, seed: seed + 1, readyChance: 1),
      memory,
    );
    final waist = top.completer.memory.waist;
    bench.forward = ForwardSlave(top, clk, 'f_', () => bench.cycle);
    bench.status = StatusMaster(top, clk, 's_');
    bench.memPort = masters['m_']!..cycle = () => bench.cycle;
    bench.ecamPort = masters['e_']!..cycle = () => bench.cycle;
    var mboxPrev = 0;
    clk.posedge.listen((_) => bench.cycle++);
    clk.negedge.listen((_) {
      bool high(Logic l) => l.value.isValid && l.value.toBool();
      if (high(waist.wrespValid) && high(waist.wrespReady)) {
        bench.responseCycles.add(bench.cycle);
      }
      final br = top.bridgeRx;
      if (high(br.valid) && high(br.ready) && high(br.last)) {
        bench.bridgeLastCycles.add(bench.cycle);
      }
      final mbox = top.output('mbox_enable').value;
      if (mbox.isValid) {
        if (mbox.toInt() != 0 && mboxPrev == 0) {
          bench.mboxRiseCycles.add(bench.cycle);
        }
        mboxPrev = mbox.toInt();
      }
    });
    return bench;
  }

  bool get mboxEnabled => top.output('mbox_enable').value.toInt() == 1;

  int get accepted => top.output('writes_accepted').value.toInt();

  int get retired => top.output('writes_retired').value.toInt();

  Future<void> start() async {
    Simulator.setMaxSimTime(1 << 40);
    unawaited(Simulator.run());
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    await clk.nextPosedge;
    sink.start();
    forward.start();
    memPort.start();
    ecamPort.start();
  }

  Future<void> cycles(int count) async {
    for (var i = 0; i < count; i++) {
      await clk.nextPosedge;
    }
  }

  /// A write of [value] to the BAR2 offset [offset].
  Future<void> bar2Write(int offset, int value) => driver.send(
    PcieTlp.memWrite(
      address: 0x38000000 + offset,
      data: [for (var i = 0; i < 4; i++) (value >> (8 * i)) & 0xff],
    ),
    user: HarborPcieStream.userBar2,
  );

  /// A write of [count] bytes to the BAR2 offset [offset].
  Future<void> bar2WriteBytes(int offset, int count) => driver.send(
    PcieTlp.memWrite(
      address: 0x38000000 + offset,
      data: [for (var i = 0; i < count; i++) (i * 7 + 1) & 0xff],
    ),
    user: HarborPcieStream.userBar2,
  );

  /// A write of [value] to the BAR4 offset [offset].
  Future<void> bar4Write(int offset, int value) => driver.send(
    PcieTlp.memWrite(
      address: hbBar4 + offset,
      data: [for (var i = 0; i < 4; i++) (value >> (8 * i)) & 0xff],
    ),
    user: HarborPcieStream.userBar4,
  );

  /// An MSI forward of [data] to [address]: the three BAR4 writes.
  Future<void> bar4Forward(int address, int data) async {
    await bar4Write(HarborPcieHostBridge.registerMsiAddrLow, address);
    await bar4Write(HarborPcieHostBridge.registerMsiAddrHigh, address >> 32);
    await bar4Write(HarborPcieHostBridge.registerMsiData, data);
  }

  Future<void> finish() async {
    memory.holdResponses = false;
    memory.holdAfter = null;
    await cycles(200);
    expect(retired, accepted, reason: 'writes_retired');
    sink.stop();
    forward.stop();
    memPort.stop();
    ecamPort.stop();
    memory.stop();
    await clk.nextPosedge;
    await Simulator.endSimulation();
  }
}
