// A SoC with the PCIe host bridge, an APLIC in MSI mode and an IMSIC for the
// host bridge SoC tests, and a bench that runs it with a host model on the
// PCIe stream.

import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import 'pcie_dma_bench.dart';
import 'pcie_host_model.dart';
import 'reg_bus.dart';

const hbSramBase = 0x80000000;
const hbSramSize = 0x2000;
const hbPcieStatusBase = 0x20000000;
const hbStatusBase = 0x20001000;
const hbAplicBase = 0x0C000000;
const hbUartBase = 0x10000000;
const hbImsicBase = 0x28000000;
const hbImsicMBase = 0x24000000;
const hbEcamBase = 0x30000000;
const hbMemBase = 0x40000000;
const hbPrefBase = 0x50000000;
const hbWindow = 0x10000000;
const hbBar4 = 0xf9000000;

const hbOptions = HarborPcieHostBridgeOptions(
  ecamBase: hbEcamBase,
  memBase: hbMemBase,
  memBytes: hbWindow,
  prefBase: hbPrefBase,
  prefBytes: hbWindow,
  statusBase: hbStatusBase,
);

const hbHighPref = HarborPcieHostBridgeOptions(
  ecamBase: hbEcamBase,
  memBase: hbMemBase,
  memBytes: hbWindow,
  prefBase: 0x100000000,
  prefBytes: hbWindow,
  statusBase: hbStatusBase,
);

/// A register master of the SoC. Its AXI4-Lite port is on top ports.
class HostBridgeSocCpu extends BridgeModule {
  HostBridgeSocCpu([HarborFabricKind kind = HarborFabricKind.axi4])
    : super('HostBridgeSocCpu_${kind.name}', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final PairInterface intf = switch (kind) {
      HarborFabricKind.wishbone => WishboneInterface(
        const WishboneConfig(addressWidth: 32, dataWidth: 64, useErr: true),
      ),
      _ => Axi4LiteInterface(addressWidth: 32, dataWidth: 64),
    };
    final i = addInterface(
      intf,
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

class HostBridgeRig {
  final HarborSoC soc;
  final HarborPcieBlock block;
  final HarborPcieLink link;

  /// The APLIC, or the PLIC of a SoC with no AIA routing.
  final BridgeModule controller;
  final HarborImsic? imsic;
  final Logic sysClk;
  final Logic userClk;
  final Logic linkUp;
  final Logic userReset;
  final Logic completerId;
  final Logic maxPayload;
  final Logic maxReadRequest;
  final Logic busMaster;
  final Logic msiEnable;
  final Logic granted;
  final HarborPcieStream rxDriver;
  final HarborPcieStream txSink;

  /// The UART of [make] with `uart` set.
  HarborUart? uart;

  HostBridgeRig._(
    this.soc,
    this.block,
    this.link,
    this.controller,
    this.imsic,
    this.sysClk,
    this.userClk,
    this.linkUp,
    this.userReset,
    this.completerId,
    this.maxPayload,
    this.maxReadRequest,
    this.busMaster,
    this.msiEnable,
    this.granted,
    this.rxDriver,
    this.txSink,
  );

  /// Builds the SoC with the host bridge. [options] null builds the same SoC
  /// with no host bridge. With [withImsic] or [msiAplic] false the APLIC is
  /// in direct mode. [uart] adds a UART as a wired interrupt source.
  static HostBridgeRig make({
    HarborPcieHostBridgeOptions? options = hbOptions,
    int bar4Bytes = 0x1000,
    int dmaChannels = 1,
    HarborFabricKind kind = HarborFabricKind.axi4,
    bool sameClock = false,
    int? classCode,
    int rangeBytes = hbSramSize,
    bool withImsic = true,
    bool withPlic = false,
    bool msiAplic = true,
    bool uart = false,
    HarborFabricTopology? fabricTopology,
    List<BusAddressRange>? memoryRanges,
  }) {
    const target = HarborSimTarget(frequency: 50000000);
    final soc = HarborSoC(
      name: 'HostBridgeSoc',
      compatible: 'test,host-bridge-soc',
      fabricKind: kind,
      fabricTopology: fabricTopology,
      target: target,
      cpus: const [HarborCpu(hartId: 0, isa: 'rv64imac')],
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 50000000,
          sourceFrequency: 50000000,
          isPrimary: true,
        ),
      ],
    );
    soc.addPeripheral(
      HarborSram(
        baseAddress: hbSramBase,
        size: hbSramSize,
        dataWidth: 64,
        busAddressWidth: 32,
        protocol: kind,
      ),
    );
    soc.addMaster(HostBridgeSocCpu(kind)).pullUp(soc);
    final imsic = withImsic
        ? soc
              .addImsic(
                harts: 1,
                sBase: hbImsicBase,
                mBase: hbImsicMBase,
                levels: HarborImsicLevels.supervisorAndMachine,
                sameClock: true,
              )
              .imsic
        : null;
    final controller = soc.addPeripheral<BridgeModule>(
      withPlic
          ? HarborPlic(
              baseAddress: hbAplicBase,
              sources: 32,
              contexts: 1,
              busAddressWidth: 32,
              busDataWidth: 64,
              fabricKind: kind,
            )
          : imsic == null || !msiAplic
          ? HarborAplic(baseAddress: hbAplicBase, fabricKind: kind)
          : HarborAplic(
              baseAddress: hbAplicBase,
              delivery: HarborAplicDelivery.msi,
              msi: HarborAplicMsiConfig.forImsic(imsic, dataWidth: 64),
              fabricKind: kind,
            ),
    );
    final routing = HarborInterruptRouting.forSoC(soc);
    if (routing?.imsic != null) routing!.addMsiMaster(soc);
    final uartDevice = !uart
        ? null
        : soc.addPeripheral(
            HarborUart(
              baseAddress: hbUartBase,
              busAddressWidth: 32,
              busDataWidth: 64,
              regShift: 2,
              fabricKind: kind,
            ),
          );

    final sysClk = SimpleClockGenerator(10).clk;
    final userClk = sameClock ? sysClk : SimpleClockGenerator(16).clk;
    final userReset = Logic(name: 'user_reset');
    final linkUp = Logic(name: 'link_up');
    Logic cfg(String n, Logic source) =>
        soc.addInput(n, source, width: source.width);
    final completerId = Logic(name: 'completer_id', width: 16);
    final maxPayload = Logic(name: 'max_payload', width: 3);
    final maxReadRequest = Logic(name: 'max_read_request', width: 3);
    final busMaster = Logic(name: 'bus_master');
    final msiEnable = Logic(name: 'msi_enable');
    final granted = Logic(name: 'granted', width: 3);

    final rxDriver = HarborPcieStream(width: 64, name: 'drv_rx');
    final txSink = HarborPcieStream(width: 64, name: 'sink_tx');
    final rx = HarborPcieStream(width: 64, name: 'up_rx');
    final tx = HarborPcieStream(width: 64, name: 'up_tx');
    rx.data <= cfg('rx_data', rxDriver.data);
    rx.keep <= cfg('rx_keep', rxDriver.keep);
    rx.last <= cfg('rx_last', rxDriver.last);
    rx.valid <= cfg('rx_valid', rxDriver.valid);
    rx.user <= cfg('rx_user', rxDriver.user);
    rxDriver.ready <= (soc.addOutput('rx_ready')..gets(rx.ready));
    tx.ready <= cfg('tx_ready', txSink.ready);
    txSink.data <= (soc.addOutput('tx_data', width: 64)..gets(tx.data));
    txSink.keep <= (soc.addOutput('tx_keep', width: 8)..gets(tx.keep));
    txSink.last <= (soc.addOutput('tx_last')..gets(tx.last));
    txSink.valid <= (soc.addOutput('tx_valid')..gets(tx.valid));
    txSink.user <= (soc.addOutput('tx_user', width: 22)..gets(tx.user));

    final irqPending = Logic(name: 'irq_pending', width: 8);
    final irqRequest = Logic(name: 'irq_request', width: 8);
    final link = HarborPcieLink(
      userClk: sameClock ? soc.defaultClock.$1 : cfg('user_clk', userClk),
      userClkHz: 62500000,
      userReset: cfg('user_reset', userReset),
      linkUp: cfg('link_up', linkUp),
      completerId: cfg('completer_id', completerId),
      maxPayload: cfg('max_payload', maxPayload),
      maxReadRequest: cfg('max_read_request', maxReadRequest),
      rcb128: Const(0),
      busMasterEnable: cfg('bus_master', busMaster),
      msiEnable: cfg('msi_enable', msiEnable),
      msiVectorsGranted: cfg('granted', granted),
      rx: rx,
      tx: tx,
      config: HarborPcieEndpointConfig(
        bar2Bytes: hbSramSize,
        bar4Bytes: bar4Bytes,
        msiVectors: 2,
        classCode:
            classCode ??
            (options == null
                ? HarborPcieEndpointConfig.defaultClassCode
                : HarborPcieEndpointConfig.hostBridgeClassCode),
      ),
      irqPending: irqPending,
      irqRequest: irqRequest,
      diagnostics: [for (var i = 0; i < 7; i++) Const(0x1000 + i, width: 32)],
      wideDiagnostic: 2,
    );
    final block = soc.addPcieFunctions(
      link: link,
      baseAddress: hbPcieStatusBase,
      bar2Memory: hbSramBase,
      dmaChannels: dmaChannels,
      dmaOutstanding: kind == HarborFabricKind.wishbone ? 1 : 2,
      memoryRanges: memoryRanges ?? [BusAddressRange(hbSramBase, rangeBytes)],
      hostBridge: options,
    );
    soc.addOutput('irq_out', width: 8).gets(irqPending);
    soc.addOutput('irq_request_out', width: 8).gets(irqRequest);

    final rig = HostBridgeRig._(
      soc,
      block,
      link,
      controller,
      imsic,
      sysClk,
      userClk,
      linkUp,
      userReset,
      completerId,
      maxPayload,
      maxReadRequest,
      busMaster,
      msiEnable,
      granted,
      rxDriver,
      txSink,
    )..uart = uartDevice;
    return rig;
  }
}

/// A bench driver of the CSR port of hart 0 on the SoC top ports.
class HostBridgeCsr {
  final HarborSoC soc;
  final Logic clk;
  final Map<String, Logic> _in = {};

  HostBridgeCsr.attach(this.soc, this.clk) {
    for (final n in const [
      'core_reset',
      'req_valid',
      'req_level',
      'req_op',
      'req_isel',
      'req_wdata',
      'resp_ready',
    ]) {
      final port = soc.input('csr0_$n');
      final l = Logic(name: 'drv_csr0_$n', width: port.width);
      port.srcConnection! <= l;
      _in[n] = l..inject(n == 'resp_ready' ? 1 : 0);
    }
  }

  bool _high(String port) {
    final v = soc.output('csr0_$port').value;
    return v.isValid && v.toInt() == 1;
  }

  /// Runs one request and returns the read data. The level is supervisor
  /// unless [machine] is set.
  Future<int> op(
    HarborImsicCsrOp op,
    int isel, [
    int wdata = 0,
    bool machine = false,
  ]) async {
    _in['req_level']!.inject(machine ? 1 : 0);
    _in['req_op']!.inject(op.code);
    _in['req_isel']!.inject(isel);
    _in['req_wdata']!.inject(wdata);
    _in['req_valid']!.inject(1);
    for (var i = 0; ; i++) {
      if (i > 1000) fail('csr0: request not taken');
      await clk.nextNegedge;
      final taken = _high('req_ready');
      await clk.nextPosedge;
      if (taken) break;
    }
    _in['req_valid']!.inject(0);
    for (var i = 0; ; i++) {
      if (i > 1000) fail('csr0: no response');
      await clk.nextNegedge;
      if (_high('resp_valid')) {
        final data = soc.output('csr0_resp_rdata').value.toInt();
        expect(_high('resp_illegal'), isFalse, reason: 'isel $isel');
        await clk.nextPosedge;
        return data;
      }
      await clk.nextPosedge;
    }
  }
}

/// A SoC in simulation, with the host on the PCIe stream and a CPU on the
/// fabric.
class HostBridgeSocBench {
  final HostBridgeRig rig;
  final PcieHostModel host;
  final PcieStreamDriver driver;
  final PcieStreamSink sink;
  final RegBus cpu;
  final HostBridgeCsr csr;
  late final HarborInterruptRouting routing;
  final List<PcieTlp> sent = [];
  Future<void> _sendLock = Future.value();
  bool running = false;

  HostBridgeSocBench(
    this.rig,
    this.host,
    this.driver,
    this.sink,
    this.cpu,
    this.csr,
  );

  static Future<HostBridgeSocBench> create({
    int seed = 4,
    bool sameClock = false,
    HarborFabricKind kind = HarborFabricKind.axi4,
    bool uart = false,
  }) async {
    final rig = HostBridgeRig.make(
      sameClock: sameClock,
      kind: kind,
      uart: uart,
    );
    final soc = rig.soc;
    final routing = HarborInterruptRouting.forSoC(soc)!;
    soc.buildFabric();
    routing.connectSoCSources(soc);
    final reset = Logic(name: 'reset')..inject(1);
    soc.input('clk').srcConnection! <= rig.sysClk;
    soc.input('reset').srcConnection! <= reset;
    final cpu = RegBus.attach(soc, rig.sysClk, name: 'cpu', kind: kind);
    final csr = HostBridgeCsr.attach(soc, rig.sysClk);
    await soc.build();

    rig.completerId.inject(dmaCompleterId);
    rig.maxPayload.inject(1);
    rig.maxReadRequest.inject(2);
    rig.busMaster.inject(1);
    rig.msiEnable.inject(1);
    rig.granted.inject(1);
    rig.linkUp.inject(1);
    cpu.idle();
    rig.userReset.inject(1);

    final host = PcieHostModel(
      seed: seed,
      maxPayload: 256,
      completerId: dmaCompleterId,
    );
    late final HostBridgeSocBench bench;
    final sink = PcieStreamSink(
      clk: rig.userClk,
      stream: rig.txSink,
      seed: seed + 1,
      readyChance: 0.8,
      onTlp: (tlp) {
        bench.sent.add(tlp);
        host.receive(tlp);
      },
    );
    bench = HostBridgeSocBench(
      rig,
      host,
      PcieStreamDriver(clk: rig.userClk, stream: rig.rxDriver, seed: seed),
      sink,
      cpu,
      csr,
    )..routing = routing;
    Simulator.setMaxSimTime(1 << 40);
    unawaited(Simulator.run());
    for (var i = 0; i < 8; i++) {
      await rig.sysClk.nextPosedge;
    }
    reset.inject(0);
    for (var i = 0; i < 8; i++) {
      await rig.userClk.nextPosedge;
    }
    rig.userReset.inject(0);
    await rig.userClk.nextPosedge;
    sink.start();
    bench.running = true;
    unawaited(bench.pump());
    return bench;
  }

  Future<void> pump() async {
    while (running) {
      final tlp = host.responder.next();
      if (tlp == null) {
        await rig.userClk.nextPosedge;
      } else {
        await send(tlp, user: 0);
      }
    }
  }

  Future<void> finish() async {
    running = false;
    sink.stop();
    await rig.userClk.nextPosedge;
    await Simulator.endSimulation();
    if (sink.error != null) fail('the TX sink stopped: ${sink.error}');
  }

  Future<void> send(PcieTlp tlp, {required int user}) {
    final done = _sendLock.then((_) => driver.send(tlp, user: user));
    _sendLock = done;
    return done;
  }

  Future<void> bar4Write(int offset, int value) => send(
    PcieTlp.memWrite(address: hbBar4 + offset, data: leBytes(value)),
    user: HarborPcieStream.userBar4,
  );

  /// Maps the first 64 KiB of the MEM window to the host address 0x20000000.
  Future<void> mapMemWindow() async {
    const sub = HarborPcieHostBridge.registerSubWindow;
    await bar4Write(sub + HarborPcieHostBridge.subOffsetLow, 0);
    await bar4Write(sub + HarborPcieHostBridge.subOffsetHigh, 0);
    await bar4Write(sub + HarborPcieHostBridge.subSizeLow, 0x10000);
    await bar4Write(sub + HarborPcieHostBridge.subSizeHigh, 0);
    await bar4Write(sub + HarborPcieHostBridge.subHostLow, 0x20000000);
    await bar4Write(sub + HarborPcieHostBridge.subHostHigh, 0);
    await bar4Write(
      sub + HarborPcieHostBridge.subMode,
      HarborPcieHostBridge.modeEnable,
    );
    for (var i = 0; i < 16; i++) {
      await rig.userClk.nextPosedge;
    }
  }

  /// Writes the 32 bit register at [address] on the 64 bit fabric.
  Future<void> write32(int address, int value) async {
    final upper = address & 4 != 0;
    await cpu.write(
      address,
      upper ? value << 32 : value,
      sel: upper ? 0xf0 : 0x0f,
    );
  }

  /// Reads a 32 bit register of the bridge status page.
  Future<int> status(int offset) async {
    final upper = offset & 4 != 0;
    final v = await cpu.read(hbStatusBase + offset, sel: upper ? 0xf0 : 0x0f);
    return (upper ? v >>> 32 : v) & 0xffffffff;
  }

  /// Fires an MSI forward of [data] to [address].
  Future<void> forward(int address, int data) async {
    await bar4Write(HarborPcieHostBridge.registerMsiAddrLow, address);
    await bar4Write(HarborPcieHostBridge.registerMsiAddrHigh, address >> 32);
    await bar4Write(HarborPcieHostBridge.registerMsiData, data);
  }

  bool get seip => rig.soc.output('csr0_seip').value.toInt() == 1;

  /// Turns on delivery and enables identity [id] in the supervisor file.
  Future<void> enable(int id) async {
    await csr.op(HarborImsicCsrOp.write, 0x70, 1);
    await csr.op(HarborImsicCsrOp.write, 0xc0, 1 << id);
  }

  Future<void> waitUntil(
    bool Function() done, {
    int timeout = 200000,
    String what = 'condition',
  }) async {
    for (var i = 0; !done(); i++) {
      if (sink.error != null) fail('the TX sink stopped: ${sink.error}');
      if (i >= timeout) fail('timeout waiting for $what');
      await rig.userClk.nextPosedge;
    }
  }
}

HarborPcieHostBridge hostBridgeOf(HostBridgeRig rig) => rig.block.hostBridge!;
