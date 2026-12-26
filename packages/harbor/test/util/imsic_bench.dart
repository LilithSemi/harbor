import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';

import 'reg_bus.dart';

const isDeliv = 0x70;
const isThr = 0x72;
const isEip = 0x80;
const isEie = 0xC0;

/// The drivers of the CSR port of one hart.
class ImsicCsr {
  final Logic valid = Logic(name: 'drv_valid');
  final Logic level = Logic(name: 'drv_level');
  final Logic op = Logic(name: 'drv_op', width: 3);
  final Logic isel = Logic(name: 'drv_isel', width: 8);
  final Logic wdata;
  final Logic respReady = Logic(name: 'drv_resp_ready');
  final Logic coreReset = Logic(name: 'drv_core_reset');

  ImsicCsr(int xlen) : wdata = Logic(name: 'drv_wdata', width: xlen);
}

class ImsicBench {
  final HarborImsic dut;
  final Logic clk;
  final Logic coreClk;
  final Logic reset = Logic(name: 'reset');
  final RegBus bus;
  final RegBus? mBus;
  final List<ImsicCsr> csr;

  /// The chance that the response ready is high in a core cycle.
  double readyChance = 1;
  final Random rng;

  ImsicBench._(
    this.dut,
    this.clk,
    this.coreClk,
    this.bus,
    this.mBus,
    this.csr,
    this.rng,
  );

  static Future<ImsicBench> start({
    int harts = 2,
    HarborImsicLevels levels = HarborImsicLevels.supervisorAndMachine,
    int identities = 63,
    int xlen = 64,
    bool sameClock = true,
    int corePeriod = 14,
    HarborFabricKind kind = HarborFabricKind.wishbone,
    int guestIndexBits = 0,
    int? hartIndexBits,
    int seed = 1,
  }) async {
    final hasM = levels == HarborImsicLevels.supervisorAndMachine;
    final dut = HarborImsic(
      harts: harts,
      levels: levels,
      identities: identities,
      xlen: xlen,
      sBase: 0x28000000,
      mBase: hasM ? 0x24000000 : null,
      sameClock: sameClock,
      fabricKind: kind,
      guestIndexBits: guestIndexBits,
      hartIndexBits: hartIndexBits,
    );
    final clk = SimpleClockGenerator(10).clk;
    final coreClk = sameClock ? clk : SimpleClockGenerator(corePeriod).clk;
    final bus = RegBus.attach(dut, clk);
    final mBus = hasM ? RegBus.attach(dut, clk, name: 'mbus') : null;
    final csr = [for (var h = 0; h < harts; h++) ImsicCsr(xlen)];
    final b = ImsicBench._(dut, clk, coreClk, bus, mBus, csr, Random(seed));
    dut.input('clk').srcConnection! <= clk;
    dut.input('reset').srcConnection! <= b.reset;
    if (!sameClock) {
      dut.input('core_clk').srcConnection! <= coreClk;
    }
    for (var h = 0; h < harts; h++) {
      final c = csr[h];
      void drive(String port, Logic l) =>
          dut.input('csr${h}_$port').srcConnection! <= l;
      drive('req_valid', c.valid);
      drive('req_level', c.level);
      drive('req_op', c.op);
      drive('req_isel', c.isel);
      drive('req_wdata', c.wdata);
      drive('resp_ready', c.respReady);
      drive('core_reset', c.coreReset);
    }
    await dut.build();
    b.reset.inject(1);
    for (final c in csr) {
      c.coreReset.inject(1);
    }
    bus.idle();
    mBus?.idle();
    for (final c in csr) {
      c.valid.inject(0);
      c.level.inject(0);
      c.op.inject(0);
      c.isel.inject(0);
      c.wdata.inject(0);
      c.respReady.inject(1);
    }
    Simulator.setMaxSimTime(50000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
      await coreClk.nextPosedge;
    }
    b.reset.inject(0);
    for (final c in csr) {
      c.coreReset.inject(0);
    }
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
      await coreClk.nextPosedge;
    }
    return b;
  }

  bool _high(Logic l) => l.value.isValid && l.value.toInt() == 1;

  /// The page offset of the file of hart [h] in its level region.
  int page(int h, {bool machine = false}) =>
      h << (machine ? 12 : 12 + dut.guestIndexBits);

  /// Sends an MSI with [id] to hart [h].
  Future<void> msi(int h, int id, {bool machine = false, bool be = false}) {
    final v = be ? _swap32(id) : id;
    return (machine ? mBus! : bus).write(
      page(h, machine: machine) + (be ? 4 : 0),
      v,
    );
  }

  static int _swap32(int v) =>
      ((v & 0xff) << 24) |
      ((v & 0xff00) << 8) |
      ((v >> 8) & 0xff00) |
      ((v >> 24) & 0xff);

  /// Puts a request on the port of hart [h] just after a core clock edge.
  void request(
    int h,
    HarborImsicCsrOp op, {
    int isel = 0,
    BigInt? wdata,
    bool machine = false,
    int opCode = -1,
  }) {
    final c = csr[h];
    c.valid.inject(1);
    c.level.inject(machine ? 1 : 0);
    c.op.inject(opCode >= 0 ? opCode : op.code);
    c.isel.inject(isel);
    c.wdata.inject(wdata ?? BigInt.zero);
  }

  /// Runs one request and returns the response.
  Future<({BigInt data, bool illegal})> op(
    int h,
    HarborImsicCsrOp op, {
    int isel = 0,
    BigInt? wdata,
    bool machine = false,
    int opCode = -1,
  }) async {
    await send(
      h,
      op,
      isel: isel,
      wdata: wdata,
      machine: machine,
      opCode: opCode,
    );
    return response(h);
  }

  /// Puts a request on the port of hart [h] and returns after the core clock
  /// edge that takes it.
  Future<void> send(
    int h,
    HarborImsicCsrOp op, {
    int isel = 0,
    BigInt? wdata,
    bool machine = false,
    int opCode = -1,
  }) async {
    if (!coreClk.value.toBool()) await coreClk.nextPosedge;
    request(h, op, isel: isel, wdata: wdata, machine: machine, opCode: opCode);
    for (var i = 0; ; i++) {
      if (i > 1000) throw StateError('csr$h: request not taken');
      await coreClk.nextNegedge;
      final fire = _high(dut.output('csr${h}_req_ready'));
      await coreClk.nextPosedge;
      if (fire) break;
    }
    csr[h].valid.inject(0);
  }

  /// Waits for the response of hart [h] with the random ready.
  Future<({BigInt data, bool illegal})> response(int h) async {
    if (!coreClk.value.toBool()) await coreClk.nextPosedge;
    final c = csr[h];
    for (var i = 0; ; i++) {
      if (i > 1000) throw StateError('csr$h: no response');
      c.respReady.inject(rng.nextDouble() < readyChance ? 1 : 0);
      await coreClk.nextNegedge;
      final take =
          _high(c.respReady) && _high(dut.output('csr${h}_resp_valid'));
      final data = dut.output('csr${h}_resp_rdata').value;
      final illegal = _high(dut.output('csr${h}_resp_illegal'));
      await coreClk.nextPosedge;
      if (take) {
        c.respReady.inject(1);
        return (data: data.toBigInt(), illegal: illegal);
      }
    }
  }

  Future<int> read(int h, int isel, {bool machine = false}) async {
    final r = await op(h, HarborImsicCsrOp.read, isel: isel, machine: machine);
    if (r.illegal)
      throw StateError('illegal read of 0x${isel.toRadixString(16)}');
    return r.data.toInt();
  }

  Future<int> write(
    int h,
    int isel,
    int v, {
    bool machine = false,
    HarborImsicCsrOp kind = HarborImsicCsrOp.write,
  }) async {
    final r = await op(
      h,
      kind,
      isel: isel,
      wdata: BigInt.from(v).toUnsigned(dut.xlen),
      machine: machine,
    );
    return r.data.toInt();
  }

  Future<int> topei(int h, {bool machine = false, bool claim = false}) async {
    final r = await op(
      h,
      claim ? HarborImsicCsrOp.topeiClaim : HarborImsicCsrOp.topeiRead,
      machine: machine,
    );
    return r.data.toInt();
  }

  int get seip => dut.seip.value.toInt();
  int get meip => dut.meip!.value.toInt();
  int get ignored => dut.ignoredMsiCount.value.toInt();
  int get illegalCount => dut.illegalCsrCount.value.toInt();

  Future<void> cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  Future<void> end() async {
    await clk.nextPosedge;
    await Simulator.endSimulation();
  }
}
