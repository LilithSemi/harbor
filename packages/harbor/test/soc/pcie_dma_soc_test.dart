// The PCIe functions on a simulated SoC. The host writes SoC memory through
// the BAR2 completer, and the DMA engine moves data between the host and SoC
// memory. Each path goes through a clock crossing and the AXI4 fabric.

import 'dart:async';
import 'dart:typed_data';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/pcie_dma_bench.dart';
import '../util/pcie_host_model.dart';
import '../util/reg_bus.dart';

const _sramBase = 0x80000000;
const _cplBase = 0x90000000;
const _statusBase = 0x20000000;
const _sramSize = 0x2000;

/// A register master of the SoC. Its AXI4-Lite port is on top ports.
class _Cpu extends BridgeModule {
  _Cpu() : super('PcieSocCpu', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final i = addInterface(
      Axi4LiteInterface(addressWidth: 32, dataWidth: 64),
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

class _Bench {
  final HarborSoC soc;
  final HarborPcieBlock block;
  final HarborSram sram;
  final Logic sysClk;
  final Logic userClk;
  final Logic linkUp;
  final Logic userReset;
  final PcieHostModel host;
  final PcieStreamDriver driver;
  final PcieStreamSink sink;
  final RegBus cpu;
  final Logic irqOut;
  final Logic? irqIn;
  Future<void> _sendLock = Future.value();
  bool _running = false;
  int _tag = 0;

  /// The largest burst length that the SRAM port saw, in beats minus 1.
  int maxBurst = 0;

  _Bench(
    this.soc,
    this.block,
    this.sram,
    this.sysClk,
    this.userClk,
    this.linkUp,
    this.userReset,
    this.host,
    this.driver,
    this.sink,
    this.cpu,
    this.irqOut,
    this.irqIn,
  );

  static Future<_Bench> create({
    int seed = 4,
    int msiVectors = 1,
    int irqLineCount = 0,
  }) async {
    const target = HarborSimTarget(frequency: 50000000);
    final soc = HarborSoC(
      name: 'PcieDmaSoc',
      compatible: 'test,pcie-dma-soc',
      fabricKind: HarborFabricKind.axi4,
      target: target,
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 50000000,
          sourceFrequency: 50000000,
          isPrimary: true,
        ),
      ],
    );
    final sram = soc.addPeripheral(
      HarborSram(
        baseAddress: _sramBase,
        size: _sramSize,
        dataWidth: 64,
        busAddressWidth: 32,
        protocol: HarborFabricKind.axi4,
        // Under the sim target the array is SystemVerilog only, so its ack
        // is not driven in a ROHD simulation.
      ),
    );
    soc.addMaster(_Cpu()).pullUp(soc);

    final sysClk = SimpleClockGenerator(10).clk;
    final userClk = SimpleClockGenerator(16).clk;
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

    Logic? irqSource;
    Logic? irqIn;
    if (irqLineCount > 0) {
      irqSource = Logic(name: 'irq_source', width: irqLineCount);
      irqIn = irqSource;
    }
    final irqPending = Logic(name: 'irq_pending', width: 8);
    final link = HarborPcieLink(
      userClk: cfg('user_clk', userClk),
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
      config: HarborPcieEndpointConfig(bar2Bytes: 8192, msiVectors: msiVectors),
      irqPending: irqPending,
      diagnostics: [
        for (var i = 0; i < 7; i++) Const(_diagnostic(i), width: 32),
      ],
      wideDiagnostic: 2,
    );
    final block = soc.addPcieFunctions(
      link: link,
      baseAddress: _statusBase,
      bar2Memory: _sramBase,
      dmaOutstanding: 2,
      memoryRanges: const [BusAddressRange(_sramBase, _sramSize)],
      irqLines: irqSource == null ? null : cfg('irq_in', irqSource),
    );
    final irqOut = soc.addOutput('irq_out', width: 8)..gets(irqPending);

    soc.buildFabric();
    final reset = Logic(name: 'reset')..inject(1);
    soc.input('clk').srcConnection! <= sysClk;
    soc.input('reset').srcConnection! <= reset;
    final cpu = RegBus.attach(
      soc,
      sysClk,
      name: 'cpu',
      kind: HarborFabricKind.axi4,
    );
    await soc.build();

    completerId.inject(dmaCompleterId);
    maxPayload.inject(1);
    maxReadRequest.inject(2);
    busMaster.inject(1);
    msiEnable.inject(1);
    granted.inject(msiVectors.bitLength - 1);
    linkUp.inject(1);
    irqSource?.inject(0);
    cpu.idle();
    userReset.inject(1);

    final host = PcieHostModel(seed: seed, maxPayload: 256);
    final bench = _Bench(
      soc,
      block,
      sram,
      sysClk,
      userClk,
      linkUp,
      userReset,
      host,
      PcieStreamDriver(clk: userClk, stream: rxDriver, seed: seed),
      PcieStreamSink(
        clk: userClk,
        stream: txSink,
        seed: seed + 1,
        readyChance: 0.8,
        onTlp: host.receive,
      ),
      cpu,
      irqOut,
      irqIn,
    );
    sysClk.negedge.listen((_) {
      final w = sram.bus!.waist;
      if (w.reqValid.value.isValid && w.reqValid.value.toBool()) {
        final len = w.reqLen.value;
        if (len.isValid && len.toInt() > bench.maxBurst) {
          bench.maxBurst = len.toInt();
        }
      }
    });
    Simulator.setMaxSimTime(1 << 40);
    unawaited(Simulator.run());
    for (var i = 0; i < 8; i++) {
      await sysClk.nextPosedge;
    }
    reset.inject(0);
    for (var i = 0; i < 8; i++) {
      await userClk.nextPosedge;
    }
    userReset.inject(0);
    await userClk.nextPosedge;
    bench.sink.start();
    bench._running = true;
    unawaited(bench._pump());
    return bench;
  }

  Future<void> _pump() async {
    while (_running) {
      final tlp = host.responder.next();
      if (tlp == null) {
        await userClk.nextPosedge;
      } else {
        await send(tlp, user: 0);
      }
    }
  }

  Future<void> finish() async {
    _running = false;
    sink.stop();
    await userClk.nextPosedge;
    await Simulator.endSimulation();
    if (sink.error != null) fail('the TX sink stopped: ${sink.error}');
  }

  Future<void> send(PcieTlp tlp, {int user = HarborPcieStream.userBar0}) {
    final done = _sendLock.then((_) => driver.send(tlp, user: user));
    _sendLock = done;
    return done;
  }

  Future<void> waitUntil(
    bool Function() done, {
    int timeout = 200000,
    String what = 'condition',
  }) async {
    for (var i = 0; !done(); i++) {
      if (sink.error != null) fail('the TX sink stopped: ${sink.error}');
      if (i >= timeout) fail('timeout waiting for $what');
      await userClk.nextPosedge;
    }
  }

  Future<void> writeRegs(int offset, List<int> values) => send(
    PcieTlp.memWrite(
      address: 0xf7000000 + offset,
      data: [for (final v in values) ...leBytes(v)],
    ),
  );

  Future<void> writeReg(int offset, int value) => writeRegs(offset, [value]);

  Future<List<int>> read(int address, int lengthDw, {required int user}) async {
    final request = PcieTlp.memRead(
      address: address,
      lengthDw: lengthDw,
      tag: user == HarborPcieStream.userBar0 ? _tag++ & 0x7f : 0x80 | _tag++,
    );
    final start = host.completions.length;
    await send(request, user: user);
    final got = <PcieTlp>[];
    var scanned = start;
    await waitUntil(() {
      for (; scanned < host.completions.length; scanned++) {
        final c = host.completions[scanned];
        if (c.tag == request.tag) got.add(c);
      }
      if (got.isEmpty) return false;
      final last = got.last;
      return last.status != PcieCplStatus.success ||
          last.lengthDw * 4 - (last.lowerAddress & 3) >= last.byteCount;
    }, what: 'read 0x${address.toRadixString(16)}');
    expect(got.map((c) => c.status), everyElement(PcieCplStatus.success));
    return [for (final c in got) ...c.data];
  }

  Future<void> pushDescriptor({
    required int host,
    required int local,
    required int length,
    required bool d2h,
    required int cookie,
  }) => writeRegs(HarborPcieDma.registerPush, [
    host & 0xffffffff,
    host >> 32,
    local,
    0,
    length,
    (d2h ? HarborPcieDma.flagDeviceToHost : 0) | HarborPcieDma.flagIrq,
    cookie,
    0,
  ]);

  Future<void> waitRecord(int slot, int cookie) => waitUntil(() {
    final r = DmaRecord(host.memory.read(_cplBase + 16 * slot, 16));
    return r.phase && r.cookie == cookie;
  }, what: 'record $cookie');

  Future<void> enableDma({int mask = 0}) async {
    await writeReg(HarborPcieDma.registerCplBaseLow, _cplBase);
    await writeReg(HarborPcieDma.registerCplBaseHigh, 0);
    await writeReg(HarborPcieDma.registerCplSize, 4);
    await writeReg(
      HarborPcieDma.registerIrqMask,
      HarborPcieDma.causeDone | HarborPcieDma.causeError | mask,
    );
    await writeReg(HarborPcieDma.registerControl, HarborPcieDma.controlEnable);
  }

  /// Reads one status register over the SoC bus.
  Future<int> status(int offset) async =>
      (await cpu.read(_statusBase + offset, sel: 0x0f)) & 0xffffffff;

  int debug(String port) => soc.output(port).value.toInt();
}

int _diagnostic(int i) => switch (i) {
  2 => 0xaaaa0002,
  3 => 0xbbbb0003,
  _ => 0x1000 + i,
};

int _pattern(int i) => (i * 7 + 3) & 0xff;

void main() {
  tearDown(() async => Simulator.reset());

  test(
    'the host moves data through the fabric in both directions',
    () async {
      final b = await _Bench.create();
      await b.enableDma();

      // Host to SoC memory through BAR2, and back.
      final window = Uint8List.fromList([
        for (var i = 0; i < 64; i++) _pattern(i),
      ]);
      await b.send(
        PcieTlp.memWrite(address: 0x3800000000, data: window),
        user: HarborPcieStream.userBar2,
      );
      final back = await b.read(
        0x3800000000,
        16,
        user: HarborPcieStream.userBar2,
      );
      expect(back, window);

      // The DMA reads that memory through the fabric and writes it to the host.
      await b.pushDescriptor(
        host: 0x1000,
        local: _sramBase,
        length: 64,
        d2h: true,
        cookie: 7,
      );
      await b.waitRecord(0, 7);
      expect(b.host.memory.read(0x1000, 64), window);
      expect(b.irqOut.value.toInt() & 1, 1, reason: 'done cause is pending');
      final record = DmaRecord(b.host.memory.read(_cplBase, 16));
      expect(record.code, 0);
      expect(record.bytes, 64);
      expect(b.maxBurst, greaterThan(0), reason: 'the DMA reads in a burst');

      // The DMA reads the host and writes SoC memory through the fabric.
      b.maxBurst = 0;
      final payload = [for (var i = 0; i < 128; i++) (i * 5 + 1) & 0xff];
      b.host.memory.write(0x4000, payload);
      await b.pushDescriptor(
        host: 0x4000,
        local: _sramBase + 0x100,
        length: 128,
        d2h: false,
        cookie: 8,
      );
      await b.waitRecord(1, 8);
      expect(b.maxBurst, greaterThan(0), reason: 'the DMA writes in a burst');
      final landed = await b.read(
        0x3800000100,
        32,
        user: HarborPcieStream.userBar2,
      );
      expect(landed, payload);
      await b.finish();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'the status registers read over the bus',
    () async {
      final b = await _Bench.create(msiVectors: 2);
      expect(await b.status(0x00), HarborPcieStatus.identifier);
      // DMA, completer, 2 vectors, 62 MHz and the version.
      expect(await b.status(0x08), 4 | 8 | (1 << 4) | (62 << 8) | (1 << 16));
      for (var i = 0; i < 7; i++) {
        expect(await b.status(0x10 + 8 * i), _diagnostic(i), reason: 'word $i');
      }
      // The reset counter is the words 2 and 3, low half first.
      expect(await b.status(0x20), 0xaaaa0002);
      expect(await b.status(0x28), 0xbbbb0003);
      expect(await b.status(0x10 + 8 * 8), 0, reason: 'no BAR2 errors');
      expect(await b.status(0x400), 0, reason: 'past the registers');

      await b.cpu.write(_statusBase + 0x08, 0xffffffff);
      expect(await b.status(0x08), isNot(0xffffffff), reason: 'read only');

      var cycles = 0;
      final count = b.sysClk.posedge.listen((_) => cycles++);
      await b.status(0x10);
      await count.cancel();
      // ignore: avoid_print
      print('status word read: $cycles bus cycles');
      expect(cycles, lessThan(40));
      await b.finish();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'words 11 and 12 show the completer with no host bridge',
    () async {
      final b = await _Bench.create();
      expect(b.block.hostBridge, isNull);
      expect(b.block.status.trailingWordCount, 2);
      expect(await b.status(0x10 + 8 * 11), 0);
      expect(await b.status(0x10 + 8 * 12), 0);
      // A put on an output stays until the completer drives a new value.
      final completer = b.block.completer!;
      completer.memoryWedged.put(1);
      completer.writeFullStalls.put(0x1234);
      expect(await b.status(0x10 + 8 * 12), 0x1234 << 16 | 1 << 1);
      expect(await b.status(0x10 + 8 * 11), 0);
      expect(await b.status(0x10 + 8 * 13), 0, reason: 'past the words');
      await b.finish();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a link reset during a DMA transfer recovers and shows in the status words',
    () async {
      final b = await _Bench.create();
      expect(b.soc.tryOutput('pcie_dma_debug_dropped'), isNull);
      await b.enableDma();
      b.host.memory.write(0, [for (var i = 0; i < 16; i++) i]);
      await b.pushDescriptor(
        host: 0x8000,
        local: _sramBase,
        length: 0x1000,
        d2h: true,
        cookie: 1,
      );
      for (var i = 0; i < 60; i++) {
        await b.userClk.nextPosedge;
      }
      b.linkUp.inject(0);
      for (var i = 0; i < 40; i++) {
        await b.userClk.nextPosedge;
      }
      b.linkUp.inject(1);
      for (var i = 0; i < 40; i++) {
        await b.userClk.nextPosedge;
      }
      final dma = await b.status(0x10 + 8 * 9);
      final mem = await b.status(0x10 + 8 * 10);
      expect(
        (dma | mem) & 0x3ffffff,
        isNot(0),
        reason: 'the crossing shows what the reset aborted',
      );
      expect(dma >> 26, 0, reason: 'unused bits read 0');
      expect(await b.status(0x10 + 8 * 13), 0, reason: 'past the words');

      // The DMA works again after the reset.
      await b.enableDma();
      final payload = [for (var i = 0; i < 64; i++) (i * 3 + 9) & 0xff];
      b.host.memory.write(0x4000, payload);
      await b.pushDescriptor(
        host: 0x4000,
        local: _sramBase + 0x200,
        length: 64,
        d2h: false,
        cookie: 2,
      );
      await b.waitRecord(0, 2);
      expect(
        await b.read(0x3800000200, 16, user: HarborPcieStream.userBar2),
        payload,
      );
      await b.finish();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a DMA transfer outside the memory ranges fails',
    () async {
      final b = await _Bench.create();
      await b.enableDma();
      await b.pushDescriptor(
        host: 0x1000,
        local: _statusBase,
        length: 64,
        d2h: true,
        cookie: 5,
      );
      await b.waitRecord(0, 5);
      expect(
        DmaRecord(b.host.memory.read(_cplBase, 16)).code,
        isNot(0),
        reason: 'the status registers are not in the ranges of the DMA',
      );
      await b.finish();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a SoC interrupt line becomes an MSI vector',
    () async {
      final b = await _Bench.create(msiVectors: 2, irqLineCount: 1);
      await b.enableDma(mask: 1 << HarborPcieDma.causeLineShift);
      expect(b.irqOut.value.toInt() & 2, 0);
      b.irqIn!.inject(1);
      await b.waitUntil(
        () => b.irqOut.value.isValid && b.irqOut.value.toInt() & 2 == 2,
        what: 'MSI vector 1',
      );
      b.irqIn!.inject(0);
      await b.finish();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test('a BAR2 window outside the memory ranges is refused', () {
    final soc = HarborSoC(name: 'PcieRangeSoc', compatible: 'test,range');
    expect(
      () => soc.addPcieFunctions(
        link: HarborPcieLink(
          userClk: Logic(),
          userClkHz: 62500000,
          userReset: Logic(),
          linkUp: Logic(),
          completerId: Logic(width: 16),
          maxPayload: Logic(width: 3),
          maxReadRequest: Logic(width: 3),
          rcb128: Logic(),
          busMasterEnable: Logic(),
          msiEnable: Logic(),
          msiVectorsGranted: Logic(width: 3),
          rx: HarborPcieStream(width: 64),
          tx: HarborPcieStream(width: 64),
          config: const HarborPcieEndpointConfig(bar2Bytes: 8192),
          irqPending: Logic(width: 8),
        ),
        baseAddress: _statusBase,
        bar2Memory: _sramBase,
        memoryRanges: const [BusAddressRange(_sramBase, 0x1000)],
      ),
      throwsArgumentError,
    );
  });
}
