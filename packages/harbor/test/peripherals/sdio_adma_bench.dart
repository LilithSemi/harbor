import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../bus/port/memory_harness.dart';
import '../bus/port/port_harness.dart';
import '../util/reg_bus.dart';
import '../util/sd_cmd_probe.dart';

const admaCtrl = 0x00;
const admaStatus = 0x08;
const admaClkDiv = 0x10;
const admaCmd = 0x18;
const admaBlkSize = 0x50;
const admaIntStatus = 0x60;
const admaIntEnable = 0x68;
const admaAdmaAddr = 0x70;
const admaAdmaErrStatus = 0x80;
const admaAdmaErrAddr = 0x88;

const admaDataDone = 0x02;
const admaWriteErr = 0x20;
const admaAdmaErr = 0x80;
const admaErrBase = 0x8000;

const admaCmdRead = 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10);
const admaCmdWrite = 24 | (1 << 6) | (1 << 8) | (1 << 10);
const admaTable = 1 << 11;

List<int> admaBitsMsb(int value, int width) => [
  for (var i = width - 1; i >= 0; i--) (value >> i) & 1,
];

List<int> admaResp48() => [
  0,
  0,
  ...admaBitsMsb(0, 6),
  ...admaBitsMsb(0, 32),
  ...admaBitsMsb(0, 7),
  1,
];

List<int> admaCrc16(List<int> bits) {
  var c = List<int>.filled(16, 0);
  for (final b in bits) {
    final inv = b ^ c[15];
    c = [
      for (var i = 0; i < 16; i++)
        if (i == 0)
          inv
        else if (i == 5)
          c[4] ^ inv
        else if (i == 12)
          c[11] ^ inv
        else
          c[i - 1],
    ];
  }
  return [for (var i = 15; i >= 0; i--) c[i]];
}

/// The 4-bit DAT groups of one block of [words]: start, data nibbles (byte 0
/// first, high nibble first), then the per-lane CRC16.
List<int> admaFourBitBlock(List<int> words) {
  final data = <int>[
    for (final w in words)
      for (var b = 0; b < 4; b++) ...[
        (w >> (8 * b + 4)) & 0xF,
        (w >> (8 * b)) & 0xF,
      ],
  ];
  final laneCrc = [
    for (var l = 0; l < 4; l++) admaCrc16([for (final g in data) (g >> l) & 1]),
  ];
  final crc = [
    for (var t = 0; t < 16; t++)
      [for (var l = 0; l < 4; l++) laneCrc[l][t] << l].reduce((a, b) => a | b),
  ];
  return [0, ...data, ...crc];
}

/// The SDIO controller with its ADMA master on a memory slave port of the same
/// kind. The slave waist is on ports `mem_*`, the register port on `bus_*`.
class AdmaSdioMemTop extends BridgeModule {
  AdmaSdioMemTop(
    HarborSdioController dut,
    HarborFabricKind kind,
    HarborMemoryWaistConfig config,
  ) : super('SdioMemTop_${dut.definitionName}', name: 'top') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    addSubModule(dut);
    final slave = addSubModule(MemSlaveShell(config, kind: kind));
    for (final m in [dut, slave]) {
      m.input('clk').srcConnection! <= input('clk');
      m.input('reset').srcConnection! <= input('reset');
    }
    connectInterfaces(dut.interface('dma'), slave.interface('bus'));
    pullUpInterface(dut.interface('bus'), newIntfName: 'bus');
    pullUpInterface(slave.interface('mem'), newIntfName: 'mem');
    for (final p in [...dut.inputs.keys, ...dut.outputs.keys]) {
      if (p == 'clk' || p == 'reset') continue;
      if (p.startsWith('bus_') || p.startsWith('dma_')) continue;
      pullUpPort(dut.port(p), newPortName: p);
    }
  }
}

/// The SDIO controller with its ADMA master on the memory slave port `bus`
/// of a [HarborDdr3]. The DDR3 controller clock is the input `ddr_clk`, and
/// its reset is `reset`. The register port is on `bus_*`.
class AdmaSdioDdrTop extends BridgeModule {
  AdmaSdioDdrTop(HarborSdioController dut, HarborDdr3 ddr)
    : super(
        'SdioDdrTop_${dut.definitionName}_${ddr.definitionName}',
        name: 'top',
      ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('ddr_clk', PortDirection.input);
    addSubModule(dut);
    addSubModule(ddr);
    for (final m in [dut, ddr]) {
      m.input('clk').srcConnection! <= input('clk');
      m.input('reset').srcConnection! <= input('reset');
    }
    ddr.input('ddr_clk').srcConnection! <= input('ddr_clk');
    ddr.input('ddr_reset').srcConnection! <= input('reset');
    connectInterfaces(dut.interface('dma'), ddr.interface('bus'));
    pullUpInterface(dut.interface('bus'), newIntfName: 'bus');
    for (final p in [...dut.inputs.keys, ...dut.outputs.keys]) {
      if (p == 'clk' || p == 'reset') continue;
      if (p.startsWith('bus_') || p.startsWith('dma_')) continue;
      pullUpPort(dut.port(p), newPortName: p);
    }
  }
}

/// Watches the ADMA master waist and records what crosses it.
class AdmaProbe {
  final List<Burst> writes = [];
  final List<Burst> reads = [];
  final List<String> errors = [];
  int cycle = 0;
  int lastResp = -1;
  int doneAt = -1;
  int _inflight = 0;

  AdmaProbe(HarborMemoryWaist w, Logic clk, Logic irq) {
    bool hi(Logic l) => l.value.isValid && l.value.toBool();
    clk.negedge.listen((_) {
      cycle++;
      if (hi(w.reqValid) && hi(w.reqReady)) {
        final b = Burst(
          id: w.reqId.value.toInt(),
          write: hi(w.reqWrite),
          addr: w.reqAddr.value.toInt(),
          len: w.reqLen.value.toInt(),
          size: w.reqSize.value.toInt(),
          burst: w.reqBurst.value.toInt(),
        );
        if (b.write) {
          writes.add(b);
          _inflight++;
        } else {
          reads.add(b);
          if (_inflight != 0) errors.add('$b sent with a write in flight');
        }
      }
      if (hi(w.wrespValid) && hi(w.wrespReady)) {
        _inflight--;
        lastResp = cycle;
      }
      if (doneAt < 0 && hi(irq)) doneAt = cycle;
    });
  }
}

class AdmaBench {
  final cmdProbe = SdCmdProbe();
  final HarborFabricKind kind;
  final int dataWidth;

  /// Requests the ADMA master can have in flight. 1 takes the Wishbone
  /// fast path when [kind] is wishbone.
  final int dmaOutstanding;

  /// How often the memory slave goes idle on its own channels, 0 to 1.
  final double stall;

  /// SD clocks the controller waits for the end of a card's busy.
  final int? writeBusyTimeout;
  final int burstBeats;
  final int writeBatch;
  final bool sampleFall;

  /// DAT lines on the controller and the card model, 4 or 8.
  final int busWidth;
  final int errBase;

  /// A fast sim DDR3 in place of the memory slave, or null.
  final HarborDdr3? ddr;
  late final HarborSdioController sdio;
  late final BridgeModule top;
  late final Sim sim;
  late final RegBus bus;
  late final WaistMemory mem;
  late final AdmaProbe probe;
  final List<String> errors = [];
  final Logic cmdIn = Logic(name: 'tb_cmd_in');
  late final Logic datIn = Logic(name: 'tb_dat_in', width: busWidth);

  AdmaBench(
    this.kind,
    this.dataWidth, {
    this.dmaOutstanding = 4,
    this.stall = 0.3,
    this.writeBusyTimeout,
    this.burstBeats = 8,
    this.writeBatch = 4,
    this.sampleFall = false,
    this.busWidth = 4,
    this.errBase = admaErrBase,
    this.onFabric = false,
    this.crossed = false,
    this.ddr,
  });

  /// Runs the controller on a [HarborSoC] whose `dma` channel reaches only a
  /// 4 KiB SRAM at [fabricSram]. Register addresses then start at
  /// [fabricSdio], and `mem` is not used.
  final bool onFabric;

  /// With [onFabric], runs the controller on its own `card` clock domain, so
  /// both of its ports cross from the fabric clock.
  final bool crossed;
  static const fabricSdio = 0x60000000;
  static const fabricSram = 0x08000000;
  int get _regBase => onFabric ? fabricSdio : 0;

  int get busBytes => dataWidth ~/ 8;
  Logic get clk => sim.clk;
  Logic get irq => top.output('interrupt');

  Future<void> start() async {
    sdio = HarborSdioController(
      baseAddress: 0x60000000,
      fabricKind: kind,
      busAddressWidth: onFabric ? 32 : 12,
      crossFabricClock: crossed,
      dmaDataWidth: dataWidth,
      config: HarborSdioConfig(
        maxSpeed: sampleFall
            ? HarborSdioSpeed.defaultSpeed
            : HarborSdioSpeed.highSpeed,
        maxBusWidth: busWidth == 8
            ? HarborSdioBusWidth.eight
            : HarborSdioBusWidth.four,
        sampleReadOnFall: sampleFall,
      ),
      dmaBurstBeats: burstBeats,
      dmaWriteBatch: writeBatch,
      dmaOutstanding: dmaOutstanding,
      writeBusyTimeout: writeBusyTimeout,
    );
    final cfg = HarborMemoryWaistConfig(
      addressWidth: 32,
      dataWidth: dataWidth,
      outstanding: dmaOutstanding,
    );
    final d = ddr;
    if (onFabric) {
      final soc = HarborSoC(
        name: 'adma_soc',
        compatible: 'test,adma',
        fabricKind: kind,
        target: const HarborSimTarget(frequency: 50000000),
        clocks: [
          if (crossed) ...[
            HarborClockConfig.fixed(
              name: 'sys',
              frequency: 50000000,
              sourceFrequency: 50000000,
              isPrimary: true,
            ),
            HarborClockConfig.fixed(
              name: 'card',
              frequency: 30000000,
              sourceFrequency: 50000000,
            ),
          ],
        ],
      );
      final cpu = soc.addMaster(AdmaCpu(kind));
      soc.addPeripheral(sdio, clockDomainName: crossed ? 'card' : null);
      soc.addMaster(
        sdio,
        busInterfaceName: 'dma',
        clockDomainName: crossed ? 'card' : null,
        memory: true,
        outstanding: dmaOutstanding,
        channel: 'dma',
      );
      soc.addPeripheral(
        HarborSram(
          baseAddress: fabricSram,
          size: 0x1000,
          busAddressWidth: 32,
          dataWidth: dataWidth,
          protocol: kind,
        ),
      );
      cpu.pullUp(soc);
      for (final p in [
        'sd_clk',
        'sd_cmd_out',
        'sd_cmd_oe',
        'sd_cmd_in',
        'sd_dat_out',
        'sd_dat_oe',
        'sd_dat_in',
        'sd_cd',
        'interrupt',
      ]) {
        soc.exposePin(sdio, p, externalName: p);
      }
      soc.buildFabric(
        channelSlaves: {
          'primary': {sdio.name, 'sram'},
          'dma': {'sram'},
        },
      );
      top = soc;
    } else if (d != null) {
      top = AdmaSdioDdrTop(sdio, d);
      top.input('ddr_clk').srcConnection! <= SimpleClockGenerator(14).clk;
    } else {
      top = AdmaSdioMemTop(sdio, kind, cfg);
    }
    sim = Sim(top);
    if (crossed) {
      top.input('card_clk').srcConnection! <= SimpleClockGenerator(18).clk;
    }
    top.input('sd_cmd_in').srcConnection! <= cmdIn;
    top.input('sd_dat_in').srcConnection! <= datIn;
    bus = onFabric
        ? RegBus.attach(top, sim.clk, name: 'cpu', kind: kind)
        : RegBus.attach(top, sim.clk);
    for (final e in top.inputs.entries) {
      if (e.key == 'clk' || e.value.srcConnection != null) continue;
      e.value.srcConnection! <=
          Logic(name: 'tb_${e.key}', width: e.value.width);
    }
    if (!onFabric && d == null) {
      mem = WaistMemory(
        sim,
        'mem',
        Random(7),
        outstanding: dmaOutstanding,
        busBytes: busBytes,
        errors: errors,
        errBase: errBase,
        stall: stall,
      );
    }
    if (onFabric) {
      // The SoC needs a longer reset than [Sim.start] gives.
      final reset = Logic(name: 'tb_reset')..inject(1);
      top.input('clk').srcConnection! <= sim.clk;
      top.input('reset').srcConnection! <= reset;
      for (final n in ['sd_cd']) {
        top.input(n).srcConnection! <= Const(0);
      }
      await top.build();
      bus.idle();
      cmdIn.inject(1);
      datIn.inject((1 << busWidth) - 1);
      Simulator.setMaxSimTime(4000000);
      unawaited(Simulator.run());
      for (var i = 0; i < 12; i++) {
        await sim.clk.nextPosedge;
      }
      reset.inject(0);
      for (var i = 0; i < 4; i++) {
        await sim.clk.nextPosedge;
      }
    } else {
      await sim.start();
      Simulator.setMaxSimTime(4000000);
    }
    bus.idle();
    cmdIn.inject(1);
    datIn.inject((1 << busWidth) - 1);
    probe = AdmaProbe(sdio.dmaPort.waist, sim.clk, irq);
    await wr(admaClkDiv, 0);
    await wr(admaCtrl, 0x01 | (1 << 4)); // enable, 4-bit bus
    await wr(admaIntEnable, admaDataDone | admaAdmaErr);
  }

  Future<void> settle() async {
    if (kind == HarborFabricKind.wishbone) await sim.clk.nextPosedge;
  }

  Future<void> wr(int addr, int data) async {
    // These frames carry no valid CRC7 or index, so skip those checks.
    final value = addr == admaCmd ? data | 0x3000 : data;
    await bus.write(_regBase + addr, value);
    await settle();
  }

  Future<int> rd(int addr) async {
    final v = await bus.read(_regBase + addr);
    await settle();
    return v;
  }

  int read32(int addr) {
    if (ddr != null) return ddr!.simDevice!.read(addr, 4);
    final lane = addr % busBytes;
    return (mem.mem.read(addr) >> (8 * lane)) & 0xFFFFFFFF;
  }

  void write32(int addr, int v) {
    if (ddr != null) return ddr!.simDevice!.write(addr, v, 4);
    final lane = addr % busBytes;
    mem.mem.write(addr, v << (8 * lane), 0xF << lane);
  }

  void descriptors(int at, List<(int, int)> runs) {
    for (var i = 0; i < runs.length; i++) {
      final (addr, len) = runs[i];
      write32(at + 8 * i, addr);
      write32(at + 8 * i + 4, len | (i == runs.length - 1 ? 0x80000000 : 0));
    }
  }

  /// Answers the command, then sends [words] as one 4-bit block. Returns
  /// when data-done raises the interrupt.
  Future<void> cardRead(List<int> words) => cardReadBlocks([words]);

  /// Answers the command, then sends each of [blocks] with an end bit and
  /// [nac] idle clocks after every block. A card on an open-ended read keeps
  /// sending after the last block the host asked for, so [extra] more blocks
  /// follow. The card launches each DAT and CMD bit just after the SD clock
  /// edge picked by [launchOnRise], so a host that samples on the other edge
  /// sees a value that is stable for half a clock. Bit n reaches the host
  /// pads [delayOf] (n) system clocks after its launch edge. Returns when the
  /// transfer ends, or after [cycles] system clocks when that is not 0.
  Future<void> cardReadBlocks(
    List<List<int>> blocks, {
    int extra = 0,
    int nac = 2,
    bool launchOnRise = true,
    int Function(int bit)? delayOf,
    int stopAfterBits = -1,
    int cycles = 0,
    bool cmdAlreadySent = false,
  }) async {
    final resp = admaResp48();
    final stream = <int>[
      for (final w in [
        ...blocks,
        for (var k = 0; k < extra; k++)
          [for (var i = 0; i < blocks[0].length; i++) 0xE0000000 + i],
      ]) ...[...admaFourBitBlock(w), 0xF, for (var i = 0; i < nac; i++) 0xF],
    ];
    final total = resp.length + stream.length;
    var sawDrive = cmdAlreadySent, idx = 0, bit = 0;
    var prevHigh = top.output('sd_clk').value.toInt() == 1;
    final late = <int, List<(Logic, int)>>{};
    for (var i = 0; i < 4000000; i++) {
      await clk.nextPosedge;
      for (final (line, v) in late.remove(i) ?? const <(Logic, int)>[]) {
        line.inject(v);
      }
      void out(Logic line, int v) {
        final d = delayOf == null ? 0 : delayOf(bit);
        if (d == 0) {
          line.inject(v);
        } else {
          late.putIfAbsent(i + d, () => []).add((line, v));
        }
      }

      final sending = cmdProbe.sending(
        top.output('sd_cmd_oe'),
        top.output('sd_cmd_out'),
      );
      if (sending) sawDrive = true;
      final high = top.output('sd_clk').value.toInt() == 1;
      final edge = launchOnRise ? (high && !prevHigh) : (!high && prevHigh);
      if (edge) {
        if (sawDrive && !sending && idx < total) {
          if (idx < resp.length) {
            out(cmdIn, resp[idx]);
          } else if (stopAfterBits < 0 || idx - resp.length < stopAfterBits) {
            out(datIn, stream[idx - resp.length]);
          } else {
            out(datIn, 0xF);
          }
          idx++;
        } else if (idx == total) {
          out(datIn, 0xF);
        }
        bit++;
      }
      prevHigh = high;
      if (cycles > 0 && i == cycles) return;
      if (cycles == 0 && irq.value.toInt() == 1) {
        await clk.nextNegedge;
        return;
      }
    }
    if (cycles == 0) fail('the card read never finished');
  }

  /// Answers a command with [frame] on CMD, for [cycles] system clocks. The
  /// line behaves like a pad with a slow pull-up: while the controller drives
  /// it the pad follows, and after the controller releases it the pad keeps
  /// the last driven level for [hold] SD clocks, then reads high. The card
  /// starts the frame [ncr] SD clocks after that.
  Future<void> cardRespond(
    List<int> frame, {
    int hold = 3,
    int ncr = 2,
    int cycles = 3000,
  }) async {
    var seen = false, edges = 0, idx = 0, lastLevel = 1;
    var prevHigh = top.output('sd_clk').value.toInt() == 1;
    for (var i = 0; i < cycles; i++) {
      await clk.nextPosedge;
      final sending = cmdProbe.sending(
        top.output('sd_cmd_oe'),
        top.output('sd_cmd_out'),
      );
      final high = top.output('sd_clk').value.toInt() == 1;
      final rise = high && !prevHigh;
      prevHigh = high;
      if (sending) {
        seen = true;
        lastLevel = top.output('sd_cmd_out').value.toInt();
        cmdIn.inject(lastLevel);
      } else if (seen && rise) {
        edges++;
        if (edges <= hold) {
          cmdIn.inject(lastLevel);
        } else if (edges > hold + ncr && idx < frame.length) {
          cmdIn.inject(frame[idx++]);
        } else {
          cmdIn.inject(1);
        }
      }
    }
  }

  /// Answers the command, then takes [blocks] blocks of [blkBytes] bytes from
  /// the controller. After each block the card sends the CRC status token
  /// [token] (or the entry of [tokens] for that block), then idles high for
  /// [busyDelay] SD clocks, then holds DAT0 low for [busyLen] SD clocks (0 is a card with no busy phase). Card outputs
  /// change [lag] system clocks after the SD clock edge picked by
  /// [launchOnRise]. With [noisyOtherEdge] DAT is wrong for one clock around
  /// the other SD clock edge, as a line is while it changes. Returns the
  /// DAT groups taken per block, including the
  /// end bit when the controller drives it.
  /// Rises where the controller drove DAT while the card model held it busy.
  int busyConflicts = 0;

  Future<List<List<int>>> cardWriteBlocks(
    int blocks,
    int blkBytes, {
    List<int> token = const [0, 0, 1, 0, 1],
    List<List<int>>? tokens,
    bool untilDone = false,
    int busyDelay = 0,
    int busyLen = 3,
    int lag = 0,
    bool launchOnRise = true,
    bool noisyOtherEdge = false,
  }) async {
    var lastDat = 0xF;
    void drive(int v) {
      lastDat = v;
      datIn.inject(v);
    }

    final resp = admaResp48();
    final taken = <List<int>>[];
    var cur = <int>[];
    var sawDrive = false, respIdx = 0, phase = 0, wait = 2, step = 0;
    var prevHigh = top.output('sd_clk').value.toInt() == 1;
    var sinceEdge = 1 << 20;
    var pendingEdge = false;
    var cardBusy = false;
    for (var i = 0; i < 30000; i++) {
      await clk.nextPosedge;
      final sending = cmdProbe.sending(
        top.output('sd_cmd_oe'),
        top.output('sd_cmd_out'),
      );
      if (sending) sawDrive = true;
      final datDriving = (top.output('sd_dat_oe').value.toInt() & 1) == 1;
      final high = top.output('sd_clk').value.toInt() == 1;
      final rise = high && !prevHigh;
      final launch = launchOnRise ? rise : (!high && prevHigh);
      final other = launchOnRise ? (!high && prevHigh) : rise;
      prevHigh = high;
      if (noisyOtherEdge && other && phase >= 1) {
        datIn.inject(~lastDat & 0xF);
      }
      if (rise && datDriving && cardBusy) busyConflicts++;
      if (rise && datDriving) {
        cur.add(top.output('sd_dat_out').value.toInt() & 0xF);
      }
      if (!datDriving && cur.isNotEmpty && phase == 1) {
        taken.add(cur);
        cur = <int>[];
        phase = 2;
        wait = 2;
        step = 0;
      }
      if (launch) {
        if (noisyOtherEdge) datIn.inject(lastDat);
        sinceEdge = 0;
        pendingEdge = true;
      } else {
        sinceEdge++;
      }
      if (!(pendingEdge && sinceEdge == lag)) {
        if (irq.value.toInt() == 1 &&
            taken.length == blocks &&
            (!untilDone || phase == 3)) {
          await clk.nextNegedge;
          return taken;
        }
        continue;
      }
      pendingEdge = false;
      if (phase == 0) {
        if (sawDrive && !sending) {
          if (respIdx < resp.length) {
            cmdIn.inject(resp[respIdx++]);
          }
          if (respIdx == resp.length) phase = 1;
        }
      } else if (phase == 2) {
        final tk = tokens == null ? token : tokens[taken.length - 1];
        if (wait > 0) {
          wait--;
        } else if (step < tk.length) {
          drive(0xE | tk[step++]);
        } else {
          final k = step - tk.length;
          if (k < busyDelay) {
            drive(0xF);
          } else if (k < busyDelay + busyLen) {
            drive(0xE);
            cardBusy = true;
          } else {
            drive(0xF);
            cardBusy = false;
            if (taken.length < blocks) {
              phase = 1;
            } else {
              phase = 3;
            }
          }
          step++;
        }
      }
      if (irq.value.toInt() == 1 &&
            taken.length == blocks &&
            (!untilDone || phase == 3)) {
        await clk.nextNegedge;
        return taken;
      }
    }
    Logic sig(String n) => sdio.signals.firstWhere((x) => x.name == n);
    fail(
      'the card write never finished: phase $phase step $step '
      'blocks ${taken.length} datState ${sig('dat_state').value} '
      'blockLeft ${sig('dat_block_left').value}',
    );
  }

  /// Answers the command, takes the block the controller sends, then sends
  /// [statusBusy] on DAT0: by default an accepted CRC status and a short
  /// busy. The last value stays on DAT0. Returns the DAT groups taken.
  Future<List<int>> cardWrite({
    List<int> statusBusy = const [0, 0, 1, 0, 1, 0, 1],
    int? requiredDataGroups,
    bool throughBlock = false,
  }) async {
    final resp = admaResp48();
    var sawCmd = false, sawDat = false, ri = 0, si = 0;
    final captured = <int>[];
    var endBitObserved = false;
    var prevClk = top.output('sd_clk').value.toInt();
    final maxCycles = requiredDataGroups == null ? 40000 : 200000;
    for (var i = 0; i < maxCycles; i++) {
      await clk.nextPosedge;
      final cmdSending = cmdProbe.sending(
        top.output('sd_cmd_oe'),
        top.output('sd_cmd_out'),
      );
      if (cmdSending) sawCmd = true;
      final datDriving = (top.output('sd_dat_oe').value.toInt() & 1) == 1;
      if (datDriving) sawDat = true;
      final sdClk = top.output('sd_clk').value.toInt();
      if (sawCmd && !cmdSending && !sawDat && sdClk == 0 && ri < resp.length) {
        cmdIn.inject(resp[ri]);
        ri++;
      }
      if (prevClk == 0 && sdClk == 1 && datDriving) {
        final group = top.output('sd_dat_out').value.toInt() & 0xF;
        captured.add(group);
        if (requiredDataGroups != null &&
            captured.length == requiredDataGroups + 1 &&
            group == 0xF) {
          endBitObserved = true;
        }
      }
      prevClk = sdClk;
      if (sawDat &&
          !datDriving &&
          sdClk == 0 &&
          si < statusBusy.length &&
          (requiredDataGroups == null || endBitObserved)) {
        datIn.inject(0xE | statusBusy[si]);
        si++;
      }
      // With [throughBlock] the card finishes the block first, even after an
      // error interrupt.
      if (irq.value.toInt() == 1 &&
          (!throughBlock ||
              (sawDat && !datDriving && si >= statusBusy.length))) {
        await clk.nextNegedge;
        return captured;
      }
    }
    fail('the card write never finished');
  }

  void checkShapes() {
    for (final b in [
      ...probe.writes,
      ...probe.reads,
      if (ddr == null) ...mem.writes,
      if (ddr == null) ...mem.reads,
    ]) {
      expect(
        illegalBurst(b, busBytes),
        isFalse,
        reason: '$b breaks AXI4 rules',
      );
    }
    for (final b in probe.writes) {
      expect(
        (b.addr & 0xFFF) + (b.len + 1) * (1 << b.size),
        lessThanOrEqualTo(4096),
      );
    }
    expect(probe.errors, isEmpty);
    expect(errors, isEmpty);
  }
}

/// Runs a direct DMA CMD18 read of [n] blocks of 512 bytes on the Delta
/// configuration (64-bit master, one request in flight, one beat bursts,
/// 4-bit bus, sample on fall) against a memory that idles [stall] of the
/// time. Checks every byte and the status bits.
Future<void> checkDirectCmd18(int n, double stall) async {
  final b = AdmaBench(
    HarborFabricKind.wishbone,
    64,
    dmaOutstanding: 1,
    stall: stall,
    burstBeats: 1,
    sampleFall: true,
    errBase: 0x1000000,
  );
  await b.start();
  Simulator.setMaxSimTime(400000000);
  final blocks = [
    for (var k = 0; k < n; k++)
      [for (var i = 0; i < 128; i++) (k << 20) + 0x10000 + i * 0x101],
  ];
  await b.wr(admaBlkSize, 512);
  await b.wr(0x58, n);
  await b.wr(admaAdmaAddr, 0x10000);
  await b.wr(admaCmd, 18 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));
  await b.cardReadBlocks(blocks, extra: 2);
  var bad = 0;
  for (var k = 0; k < n; k++) {
    for (var i = 0; i < 128; i++) {
      if (b.read32(0x10000 + k * 512 + i * 4) != blocks[k][i]) bad++;
    }
  }
  final st = await b.rd(admaIntStatus);
  expect(bad, 0);
  expect(st & (admaDataDone | 0xF8), admaDataDone);
  await Simulator.endSimulation();
}

/// A register master whose native port pins are plain `p_<PORT>` ports.
class AdmaCpu extends BridgeModule {
  AdmaCpu(HarborFabricKind kind) : super('AdmaCpu_${kind.name}', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final PairInterface intf = switch (kind) {
      HarborFabricKind.wishbone => WishboneInterface(
        const WishboneConfig(addressWidth: 32, dataWidth: 32, useErr: true),
      ),
      HarborFabricKind.axi4 => Axi4LiteInterface(
        addressWidth: 32,
        dataWidth: 32,
      ),
      HarborFabricKind.tilelink => TileLinkInterface(
        const TileLinkConfig(addressWidth: 32, dataWidth: 32),
      ),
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
