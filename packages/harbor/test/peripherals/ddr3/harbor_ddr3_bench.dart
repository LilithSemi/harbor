/// A memory test master and a [HarborDdr3] on one top, and a run helper for
/// two clocks.
library;

import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

/// Writes [bursts] bursts of 4 beats, then reads them back and compares.
/// Burst `i` is at `base + i * stride`, and beat `j` of it holds a value from
/// `4 i + j`. `done` goes high at the end, `mismatches` counts wrong read
/// beats and `bus_errors` counts error responses.
class MemtestMaster extends BridgeModule {
  static const beats = 4;

  MemtestMaster(
    HarborFabricKind kind, {
    int bursts = 8,
    int stride = 0x1170,
    int base = 0,
    int addressWidth = 32,
    int dataWidth = 32,
    int idWidth = 1,
    int outstanding = 1,
    super.name = 'memtest',
  }) : super(
         'MemtestMaster_${kind.name}_b${bursts}_s${stride}_o${base}'
         '_a${addressWidth}_d$dataWidth',
       ) {
    final clk = createPort('clk', PortDirection.input).port;
    final reset = createPort('reset', PortDirection.input).port;
    final start = createPort('start', PortDirection.input).port;
    final port = HarborMemoryMasterPort.create(
      module: this,
      name: 'bus',
      kind: kind,
      config: HarborMemoryWaistConfig(
        addressWidth: addressWidth,
        dataWidth: dataWidth,
        idWidth: idWidth,
        outstanding: outstanding,
      ),
      clk: clk,
      reset: reset,
    );
    final w = port.waist;
    final bw = bursts.bitLength + 1;
    final state = Logic(name: 'state', width: 4);
    final burst = Logic(name: 'burst', width: bw);
    final beat = Logic(name: 'beat', width: 3);
    final addr = Logic(name: 'addr', width: addressWidth);
    final mism = Logic(name: 'mismatches', width: 16);
    final errs = Logic(name: 'errors', width: 16);
    const sWreq = 0, sWdata = 1, sWresp = 2, sRreq = 3, sRdata = 4, sDone = 5;
    const sIdle = 6;
    final lanes = dataWidth ~/ 8;
    Logic data() {
      final n = (burst.zeroExtend(32) << 2) + beat.zeroExtend(32);
      final v =
          ((n + 1) * Const(0x9E3779B1, width: 32)) ^
          Const(0xA5A5A5A5, width: 32);
      return dataWidth == 32
          ? v
          : [
              for (var i = 0; i < dataWidth ~/ 32; i++) v ^ Const(i, width: 32),
            ].rconcat();
    }

    final dat = data();
    final isState = {
      for (final s in [sIdle, sWreq, sWdata, sWresp, sRreq, sRdata, sDone])
        s: state.eq(s),
    };
    w.reqValid <= isState[sWreq]! | isState[sRreq]!;
    w.reqId <= Const(0, width: idWidth);
    w.reqWrite <= isState[sWreq]!;
    w.reqAddr <= addr;
    w.reqLen <= Const(beats - 1, width: HarborMemoryWaistConfig.lenWidth);
    w.reqSize <=
        Const(lanes.bitLength - 1, width: HarborMemoryWaistConfig.sizeWidth);
    w.reqBurst <=
        Const(
          HarborMemoryBurst.incr.value,
          width: HarborMemoryWaistConfig.burstWidth,
        );
    w.reqExclusive <= Const(0);
    w.wdataValid <= isState[sWdata]!;
    w.wdataData <= dat;
    w.wdataStrb <= Const((1 << lanes) - 1, width: lanes);
    w.wdataLast <= beat.eq(beats - 1);
    w.rdataReady <= isState[sRdata]!;
    w.wrespReady <= isState[sWresp]!;

    final lastBurst = burst.eq(bursts - 1);
    final rdBeat = w.rdataValid & isState[sRdata]!;
    final wrong = rdBeat & (w.rdataData.neq(dat) | w.rdataErr);
    Sequential(clk, [
      If(
        reset,
        then: [
          state < sIdle,
          burst < 0,
          beat < 0,
          addr < base,
          mism < 0,
          errs < 0,
        ],
        orElse: [
          If.block([
            Iff(isState[sIdle]! & start, [state < sWreq]),
            Iff(isState[sWreq]! & w.reqReady, [state < sWdata, beat < 0]),
            Iff(isState[sWdata]! & w.wdataReady, [
              If(
                beat.eq(beats - 1),
                then: [state < sWresp],
                orElse: [beat < beat + 1],
              ),
            ]),
            Iff(isState[sWresp]! & w.wrespValid, [
              If(w.wrespErr, then: [errs < errs + 1]),
              If(
                lastBurst,
                then: [state < sRreq, burst < 0, addr < base],
                orElse: [
                  state < sWreq,
                  burst < burst + 1,
                  addr < addr + stride,
                ],
              ),
            ]),
            Iff(isState[sRreq]! & w.reqReady, [state < sRdata, beat < 0]),
            Iff(rdBeat, [
              If(w.rdataErr, then: [errs < errs + 1]),
              If(wrong, then: [mism < mism + 1]),
              If(
                w.rdataLast,
                then: [
                  beat < 0,
                  If(
                    lastBurst,
                    then: [state < sDone],
                    orElse: [
                      state < sRreq,
                      burst < burst + 1,
                      addr < addr + stride,
                    ],
                  ),
                ],
                orElse: [beat < beat + 1],
              ),
            ]),
          ]),
        ],
      ),
    ]);
    addOutput('done') <= isState[sDone]!;
    addOutput('mismatches', width: 16) <= mism;
    addOutput('bus_errors', width: 16) <= errs;
  }
}

/// A [HarborDdr3] with a [MemtestMaster] on its port `bus`. Every other port
/// of the DDR3 is a port of the top with the same name, and the extra bus
/// ports are pulled up.
class Ddr3MemtestTop extends BridgeModule {
  final HarborDdr3 ddr;
  late final MemtestMaster master;

  Ddr3MemtestTop(
    this.ddr, {
    int bursts = 8,
    int stride = 0x1170,
    int base = 0,
    super.name = 'top',
  }) : super(
         'Ddr3MemtestTop_${ddr.definitionName}_b${bursts}_s${stride}_o$base',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('start', PortDirection.input);
    addSubModule(ddr);
    master = addSubModule(
      MemtestMaster(
        ddr.protocol,
        bursts: bursts,
        stride: stride,
        base: base,
        addressWidth: ddr.busAddressWidth,
        dataWidth: ddr.busDataWidth,
        idWidth: ddr.idWidth,
        outstanding: ddr.outstanding,
      ),
    );
    for (final m in [ddr, master]) {
      m.input('clk').srcConnection! <= input('clk');
      m.input('reset').srcConnection! <= input('reset');
    }
    master.input('start').srcConnection! <= input('start');
    connectInterfaces(master.interface('bus'), ddr.interface('bus'));
    for (var k = 1; k < ddr.readChannels; k++) {
      pullUpInterface(ddr.interface('bus_r$k'));
    }
    for (final s in ddr.secondarySlaves) {
      pullUpInterface(ddr.interface(s.busInterfaceName));
    }
    for (final p in [...ddr.inputs.keys, ...ddr.outputs.keys]) {
      if (p == 'clk' || p == 'reset') continue;
      if (p.startsWith('bus_') && p != 'bus_error') continue;
      if (p.startsWith('train_') && p != 'train_refresh_debt') continue;
      if (p.startsWith('spd_info_')) continue;
      pullUpPort(ddr.port(p), newPortName: p);
    }
    for (final p in ['done', 'mismatches', 'bus_errors']) {
      addOutput('memtest_$p', width: master.output(p).width) <=
          master.output(p);
    }
  }
}

/// A running top with a fabric clock and a controller clock.
class Ddr3TopRun {
  final BridgeModule top;
  final Logic fabricClk;
  final Logic ddrClk;

  Ddr3TopRun._(this.top, this.fabricClk, this.ddrClk);

  /// Builds [top] and runs it. [fabricPeriod] and [ddrPeriod] are the clock
  /// periods. [drive] gives inputs other than the clocks and the resets a
  /// value, default 0.
  static Future<Ddr3TopRun> start(
    BridgeModule top, {
    int fabricPeriod = 10,
    int ddrPeriod = 14,
    int maxTime = 1 << 50,
    Map<String, int> drive = const {},
    Logic? fabricClock,
    Logic? ddrClock,
  }) async {
    final fabricClk = fabricClock ?? SimpleClockGenerator(fabricPeriod).clk;
    // A sameClock build has no `ddr_clk`: the controller runs on `clk`.
    final split = top.tryInput('ddr_clk') != null;
    final ddrClk = split
        ? ddrClock ?? SimpleClockGenerator(ddrPeriod).clk
        : fabricClk;
    for (final input in top.inputs.values) {
      if (input.name != 'clk' && input.name != 'ddr_clk') {
        input.srcConnection!.put(drive[input.name] ?? 0);
      }
    }
    top.input('clk').srcConnection! <= fabricClk;
    if (split) top.input('ddr_clk').srcConnection! <= ddrClk;
    await top.build();
    top.input('reset').srcConnection!.put(1);
    if (split) top.input('ddr_reset').srcConnection!.put(1);
    Simulator.setMaxSimTime(maxTime);
    unawaited(Simulator.run());
    for (var i = 0; i < 8; i++) {
      await ddrClk.nextPosedge;
    }
    if (split) top.input('ddr_reset').srcConnection!.inject(0);
    await fabricClk.nextNegedge;
    top.input('reset').srcConnection!.inject(0);
    for (var i = 0; i < 4; i++) {
      await fabricClk.nextNegedge;
    }
    return Ddr3TopRun._(top, fabricClk, ddrClk);
  }

  /// Drives input [name] with [v]. Call it between clock edges.
  void set(String name, int v) => top.input(name).srcConnection!.inject(v);

  int out(String name) => top.output(name).value.toInt();

  bool high(String name) => top.output(name).value == LogicValue.one;

  /// Waits on the fabric clock until [done], at most [limit] cycles.
  Future<bool> waitFabric(bool Function() done, {int limit = 200000}) async {
    for (var i = 0; i < limit; i++) {
      await fabricClk.nextNegedge;
      if (done()) return true;
    }
    return false;
  }

  /// Waits on the controller clock until [done], at most [limit] cycles.
  Future<bool> waitDdr(bool Function() done, {int limit = 200000}) async {
    for (var i = 0; i < limit; i++) {
      await ddrClk.nextNegedge;
      if (done()) return true;
    }
    return false;
  }

  Future<void> stop() => Simulator.endSimulation();
}
