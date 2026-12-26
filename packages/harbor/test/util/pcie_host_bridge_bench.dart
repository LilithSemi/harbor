import 'dart:async';
import 'dart:collection';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import 'pcie_host_bridge_forward.dart';
import 'pcie_host_model.dart';

const hbCompleterId = 0x0100;
const hbBar4 = 0xf8000000;

/// 10 cycles per microsecond.
const hbClockHz = 10000000;

/// A forward range of the full 32 bit forward address, for the benches.
const anyForwardAddress = [BusAddressRange(0, 1 << 32)];

int hbHostFill(int address) => (address * 7 + (address >> 9) + 0x31) & 0xff;

const _fromDevice = [
  ('req_valid', 'REQ_VALID'),
  ('req_id', 'REQ_ID'),
  ('req_write', 'REQ_WRITE'),
  ('req_addr', 'REQ_ADDR'),
  ('req_len', 'REQ_LEN'),
  ('req_size', 'REQ_SIZE'),
  ('req_burst', 'REQ_BURST'),
  ('req_exclusive', 'REQ_EXCLUSIVE'),
  ('wdata_valid', 'WDATA_VALID'),
  ('wdata_data', 'WDATA_DATA'),
  ('wdata_strb', 'WDATA_STRB'),
  ('wdata_last', 'WDATA_LAST'),
  ('rdata_ready', 'RDATA_READY'),
  ('wresp_ready', 'WRESP_READY'),
];

const _toDevice = [
  ('req_ready', 'REQ_READY'),
  ('wdata_ready', 'WDATA_READY'),
  ('rdata_valid', 'RDATA_VALID'),
  ('rdata_id', 'RDATA_ID'),
  ('rdata_data', 'RDATA_DATA'),
  ('rdata_err', 'RDATA_ERR'),
  ('rdata_last', 'RDATA_LAST'),
  ('wresp_valid', 'WRESP_VALID'),
  ('wresp_id', 'WRESP_ID'),
  ('wresp_err', 'WRESP_ERR'),
];

/// A memory master port of [kind] with its master waist on plain ports.
class _MasterShell extends BridgeModule {
  _MasterShell(HarborFabricKind kind, HarborMemoryWaistConfig config)
    : super(
        'HostBridgeMasterShell_${kind.name}_a${config.addressWidth}'
        '_d${config.dataWidth}_i${config.idWidth}_n${config.outstanding}',
        name: 'shell',
      ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final port = HarborMemoryMasterPort.create(
      module: this,
      name: 'bus',
      kind: kind,
      config: config,
      clk: input('clk'),
      reset: input('reset'),
    );
    final w = port.waist;
    for (final (n, s) in _fromDevice) {
      final p = w.port(s);
      p <= addInput('w_$n', Logic(width: p.width), width: p.width);
    }
    for (final (n, s) in _toDevice) {
      final p = w.port(s);
      addOutput('w_$n', width: p.width) <= p;
    }
  }
}

/// The bridge with a master port on each window. The MEM waist ports are
/// `m_*` and the PREF waist ports are `p_*`. The other bridge ports keep
/// their names.
class HostBridgeTop extends BridgeModule {
  /// With [barCounters], the completer counters are the top inputs
  /// `bar_accepted` and `bar_retired`. Else both are 0.
  ///
  /// The forward master is the slave shell with the ports `f_*`, and the
  /// status slave is the master shell with the ports `s_*`.
  HostBridgeTop(HarborPcieHostBridge dut, {bool barCounters = false})
    : super('HostBridgeTop_${dut.definitionName}', name: 'top') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    addSubModule(dut);
    dut.input('clk').srcConnection! <= input('clk');
    dut.input('reset').srcConnection! <= input('reset');
    for (final (prefix, iface) in [
      ('m_', 'mem'),
      if (dut.pref != null) ('p_', 'pref'),
      ('e_', 'bus'),
    ]) {
      final port = switch (iface) {
        'mem' => dut.mem,
        'pref' => dut.pref!,
        _ => dut.ecam,
      };
      final shell = addSubModule(
        _MasterShell(dut.fabricKind, port.waist.config),
      );
      shell.input('clk').srcConnection! <= input('clk');
      shell.input('reset').srcConnection! <= input('reset');
      connectInterfaces(shell.interface('bus'), dut.interface(iface));
      for (final p in [...shell.inputs.keys, ...shell.outputs.keys]) {
        if (p.startsWith('w_')) {
          pullUpPort(shell.port(p), newPortName: '$prefix${p.substring(2)}');
        }
      }
    }
    final shells = <(String, BridgeModule, String)>[
      if (dut.forwardDepth > 0)
        (
          'f_',
          ForwardShell(dut.fabricKind, dut.addressWidth ?? 32, dut.dataWidth),
          'forward',
        ),
      if (dut.statusBase != null) ('s_', StatusShell(dut.fabricKind), 'status'),
    ];
    for (final (prefix, shell, iface) in shells) {
      addSubModule(shell);
      shell.input('clk').srcConnection! <= input('clk');
      shell.input('reset').srcConnection! <= input('reset');
      connectInterfaces(shell.interface('bus'), dut.interface(iface));
      for (final p in [...shell.inputs.keys, ...shell.outputs.keys]) {
        if (p.startsWith('w_')) {
          pullUpPort(shell.port(p), newPortName: '$prefix${p.substring(2)}');
        }
      }
    }
    final intfNames = dut.interfaces.keys.toList();
    bool inIntf(String p) =>
        p != 'bus_master_enable' && intfNames.any((n) => p.startsWith('${n}_'));
    for (final p in [...dut.inputs.keys, ...dut.outputs.keys]) {
      if (p == 'clk' || p == 'reset' || inIntf(p)) continue;
      if (!barCounters && p.startsWith('bar_')) {
        if (dut.inputs.containsKey(p)) {
          dut.input(p).srcConnection! <= Const(0, width: dut.input(p).width);
        }
        continue;
      }
      pullUpPort(dut.port(p), newPortName: p);
    }
  }
}

/// A finished fabric read.
class FabricRead {
  final List<BigInt> data = [];
  final List<bool> errs = [];
  final List<int> cycles = [];
  int requestCycle = 0;
  bool get anyErr => errs.any((e) => e);
}

/// A finished fabric write.
class FabricWrite {
  bool err = false;
  int requestCycle = 0;
  int responseCycle = 0;
}

class _Op {
  final bool write;
  final int addr;
  final int len;
  final int size;
  final int burst;
  final int id;
  final List<BigInt> data;
  final List<int> strb;
  final FabricRead? read;
  final FabricWrite? wr;
  final Completer<void> done = Completer();

  _Op({
    required this.write,
    required this.addr,
    required this.len,
    required this.size,
    required this.burst,
    required this.id,
    this.data = const [],
    this.strb = const [],
    this.read,
    this.wr,
  });
}

/// Drives one master waist of a [HostBridgeTop].
class FabricMaster {
  final Module top;
  final Logic clk;
  final String prefix;
  int Function() cycle;
  final int busBytes;
  final Map<String, Logic> _in = {};
  final Queue<_Op> _reqs = Queue();
  final Queue<(BigInt, int, bool)> _beats = Queue();
  final List<_Op> _reads = [];
  final List<_Op> _writes = [];
  bool _running = true;

  FabricMaster(this.top, this.clk, this.prefix, {int Function()? cycle})
    : cycle = cycle ?? (() => 0),
      busBytes = top.input('${prefix}wdata_data').width ~/ 8 {
    for (final (n, _) in _fromDevice) {
      final p = top.input('$prefix$n');
      final l = Logic(name: 'tb_$prefix$n', width: p.width);
      p.srcConnection! <= l;
      l.inject(0);
      _in[n] = l;
    }
  }

  bool get idle =>
      _reqs.isEmpty && _beats.isEmpty && _reads.isEmpty && _writes.isEmpty;

  int _out(String n) => top.output('$prefix$n').value.toInt();
  // Lanes outside a narrow beat can be X. They read as 0.
  BigInt _outBig(String n) {
    final v = top.output('$prefix$n').value;
    var out = BigInt.zero;
    for (var i = 0; i < v.width; i++) {
      if (v[i] == LogicValue.one) out |= BigInt.one << i;
    }
    return out;
  }

  bool _high(String n) {
    final v = top.output('$prefix$n').value;
    return v.isValid && v.toBool();
  }

  Future<FabricRead> read(
    int addr, {
    int len = 0,
    int? size,
    int burst = 1,
    int id = 0,
  }) async {
    final r = FabricRead();
    final op = _Op(
      write: false,
      addr: addr,
      len: len,
      size: size ?? busBytes.bitLength - 1,
      burst: burst,
      id: id,
      read: r,
    );
    _reqs.add(op);
    await op.done.future;
    return r;
  }

  Future<FabricWrite> write(
    int addr,
    List<BigInt> data, {
    List<int>? strb,
    int? size,
    int burst = 1,
    int id = 0,
  }) async {
    final wr = FabricWrite();
    final op = _Op(
      write: true,
      addr: addr,
      len: data.length - 1,
      size: size ?? busBytes.bitLength - 1,
      burst: burst,
      id: id,
      data: data,
      strb: strb ?? List.filled(data.length, (1 << busBytes) - 1),
      wr: wr,
    );
    _reqs.add(op);
    await op.done.future;
    return wr;
  }

  void start() => unawaited(_run());
  void stop() => _running = false;

  Future<void> _run() async {
    while (_running) {
      final req = _reqs.isEmpty ? null : _reqs.first;
      _in['req_valid']!.inject(req == null ? 0 : 1);
      if (req != null) {
        _in['req_id']!.inject(req.id);
        _in['req_write']!.inject(req.write ? 1 : 0);
        _in['req_addr']!.inject(req.addr);
        _in['req_len']!.inject(req.len);
        _in['req_size']!.inject(req.size);
        _in['req_burst']!.inject(req.burst);
      }
      final beat = _beats.isEmpty ? null : _beats.first;
      _in['wdata_valid']!.inject(beat == null ? 0 : 1);
      if (beat != null) {
        _in['wdata_data']!.inject(beat.$1);
        _in['wdata_strb']!.inject(beat.$2);
        _in['wdata_last']!.inject(beat.$3 ? 1 : 0);
      }
      _in['rdata_ready']!.inject(_reads.isEmpty ? 0 : 1);
      _in['wresp_ready']!.inject(_writes.isEmpty ? 0 : 1);
      await clk.nextNegedge;
      final now = cycle();
      if (req != null && _high('req_ready')) {
        _reqs.removeFirst();
        if (req.write) {
          req.wr!.requestCycle = now;
          _writes.add(req);
          for (var i = 0; i <= req.len; i++) {
            _beats.add((req.data[i], req.strb[i], i == req.len));
          }
        } else {
          req.read!.requestCycle = now;
          _reads.add(req);
        }
      }
      if (beat != null && _high('wdata_ready')) _beats.removeFirst();
      if (_reads.isNotEmpty && _high('rdata_valid')) {
        final id = _out('rdata_id');
        final op = _reads.firstWhere(
          (o) => o.id == id,
          orElse: () => throw StateError('read data for id $id'),
        );
        op.read!.data.add(_outBig('rdata_data'));
        op.read!.errs.add(_high('rdata_err'));
        op.read!.cycles.add(now);
        if (_high('rdata_last')) {
          if (op.read!.data.length != op.len + 1) {
            throw StateError(
              'read of ${op.len + 1} beats got '
              '${op.read!.data.length}',
            );
          }
          _reads.remove(op);
          op.done.complete();
        }
      }
      if (_writes.isNotEmpty && _high('wresp_valid')) {
        final id = _out('wresp_id');
        final op = _writes.firstWhere(
          (o) => o.id == id,
          orElse: () => throw StateError('write response for id $id'),
        );
        op.wr!.err = _high('wresp_err');
        op.wr!.responseCycle = now;
        _writes.remove(op);
        op.done.complete();
      }
      await clk.nextPosedge;
    }
  }
}

/// One beat seen on the bridge TX port.
class TxBeat {
  final int cycle;
  final bool last;
  TxBeat(this.cycle, this.last);
}

class BridgeConfig {
  final int width;
  final int dataWidth;
  final HarborFabricKind kind;
  final int readTags;
  final int firstTag;
  final int maxReadRequestBytes;
  final int maxPayloadBytes;
  final int memBytes;
  final int prefBytes;
  final int forwardDepth;
  final List<BusAddressRange> forwardRanges;
  final bool status;
  final bool barCounters;

  const BridgeConfig({
    this.width = 64,
    this.dataWidth = 64,
    this.kind = HarborFabricKind.axi4,
    this.readTags = 4,
    this.firstTag = 28,
    this.maxReadRequestBytes = 512,
    this.maxPayloadBytes = 256,
    this.memBytes = 1 << 20,
    this.prefBytes = 1 << 20,
    this.forwardDepth = 8,
    this.forwardRanges = anyForwardAddress,
    this.status = true,
    this.barCounters = false,
  });

  @override
  String toString() => 'W$width D$dataWidth ${kind.name}';
}

/// A HarborPcieHostBridge bench with a host model on the PCIe stream and a
/// fabric master on each window.
class BridgeBench {
  final BridgeConfig config;
  final HarborPcieHostBridge dut;
  final HostBridgeTop top;
  final Logic clk;
  final Logic reset;
  final Logic maxPayload;
  final Logic maxReadRequest;
  final Logic busMaster;
  final Logic cplUnclaimed;
  final PcieStreamDriver driver;
  final PcieStreamSink sink;
  final PcieHostModel host;
  final FabricMaster memPort;
  final FabricMaster? prefPort;
  final FabricMaster ecamPort;
  final HarborPcieStream tx;
  final HarborPcieStream rx;
  int cycle = 0;
  int _tag = 0;
  Future<void> _sendLock = Future.value();
  bool _pumping = false;

  /// Completions from the responder wait while this is set.
  bool holdCompletions = false;

  /// Beats seen on TX, in order.
  final List<TxBeat> txBeats = [];

  /// Cycle of the first beat of each TLP in [PcieStreamSink.received].
  final List<int> txFirstCycles = [];

  /// Cycle of the last beat of each TLP in [PcieStreamSink.received].
  final List<int> txLastCycles = [];

  /// Cycle of the last beat of each TLP on the bridge RX port.
  final List<int> rxLastCycles = [];

  /// Cycles of the requests taken on the bridge MEM waist.
  final List<int> waistReqCycles = [];

  /// Cycles of the read beats that leave the bridge MEM waist.
  final List<int> waistRdataCycles = [];

  /// Cycles of the write responses that leave the bridge MEM waist.
  final List<int> waistWrespCycles = [];

  /// The forward slave, or null with no forward.
  ForwardSlave? forward;

  /// The status master, or null with no status page.
  StatusMaster? status;

  /// The completer counters when the bench has [BridgeConfig.barCounters].
  final Logic barAccepted = Logic(name: 'tb_bar_accepted', width: 16);
  final Logic barRetired = Logic(name: 'tb_bar_retired', width: 16);
  final Logic barWedged = Logic(name: 'tb_bar_wedged');
  final Logic barStalls = Logic(name: 'tb_bar_stalls', width: 16);

  /// Rising edges of the host MSI request: the cycle and the vector bit.
  final List<(int, int)> irqPulses = [];

  /// Ring base and entries set by [mboxSetup].
  int mboxRing = 0;
  int mboxSize = 0;

  BridgeBench._(
    this.config,
    this.dut,
    this.top,
    this.clk,
    this.reset,
    this.maxPayload,
    this.maxReadRequest,
    this.busMaster,
    this.cplUnclaimed,
    this.driver,
    this.sink,
    this.host,
    this.memPort,
    this.prefPort,
    this.ecamPort,
    this.tx,
    this.rx,
  );

  static Future<BridgeBench> create(
    BridgeConfig config, {
    int seed = 1,
    double gapChance = 0.2,
    double readyChance = 0.7,
  }) async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset');
    final maxPayload = Logic(name: 'max_payload', width: 3);
    final maxReadRequest = Logic(name: 'max_read_request', width: 3);
    final busMaster = Logic(name: 'bus_master');
    final cplUnclaimed = Logic(name: 'cpl_unclaimed', width: 16);
    final completerId = Logic(name: 'completer_id', width: 16);
    final dut = HarborPcieHostBridge(
      clk: Logic(),
      reset: Logic(),
      completerId: Logic(width: 16),
      maxPayload: Logic(width: 3),
      maxReadRequest: Logic(width: 3),
      busMasterEnable: Logic(),
      cplUnclaimed: Logic(width: 16),
      rx: HarborPcieStream(width: config.width, name: 'dut_rx'),
      tx: HarborPcieStream(width: config.width, name: 'dut_tx'),
      clockHz: hbClockHz,
      fabricKind: config.kind,
      dataWidth: config.dataWidth,
      memBytes: config.memBytes,
      prefBytes: config.prefBytes,
      readTags: config.readTags,
      firstTag: config.firstTag,
      maxReadRequestBytes: config.maxReadRequestBytes,
      maxPayloadBytes: config.maxPayloadBytes,
      inboundBase: 0x80000000,
      dramBytes: 1 << 30,
      forwardDepth: config.forwardDepth,
      barAccepted: Logic(width: 16),
      barRetired: Logic(width: 16),
      barWedged: Logic(),
      barWriteFullStalls: Logic(width: 16),
      forwardRanges: config.forwardRanges,
      statusBase: config.status ? 0x1000 : null,
    );
    final top = HostBridgeTop(dut, barCounters: config.barCounters);
    await top.build();
    final rx = HarborPcieStream(width: config.width, name: 'rx');
    final tx = HarborPcieStream(width: config.width, name: 'tx');
    top.input('clk').srcConnection! <= clk;
    top.input('reset').srcConnection! <= reset;
    top.input('completer_id').srcConnection! <= completerId;
    top.input('max_payload').srcConnection! <= maxPayload;
    top.input('max_read_request').srcConnection! <= maxReadRequest;
    top.input('bus_master_enable').srcConnection! <= busMaster;
    top.input('cpl_unclaimed').srcConnection! <= cplUnclaimed;
    for (final s in ['data', 'keep', 'last', 'valid', 'user']) {
      top.input('rx_$s').srcConnection! <= _field(rx, s);
      _field(tx, s) <= top.output('tx_$s');
    }
    rx.ready <= top.output('rx_ready');
    top.input('tx_ready').srcConnection! <= tx.ready;
    completerId.inject(hbCompleterId);
    maxPayload.inject(0);
    maxReadRequest.inject(2);
    busMaster.inject(1);
    cplUnclaimed.inject(0x1234);
    reset.inject(1);
    final host = PcieHostModel(seed: seed, maxPayload: 256);
    final b = BridgeBench._(
      config,
      dut,
      top,
      clk,
      reset,
      maxPayload,
      maxReadRequest,
      busMaster,
      cplUnclaimed,
      PcieStreamDriver(clk: clk, stream: rx, seed: seed, gapChance: gapChance),
      PcieStreamSink(
        clk: clk,
        stream: tx,
        seed: seed + 1,
        readyChance: readyChance,
        onTlp: host.receive,
      ),
      host,
      FabricMaster(top, clk, 'm_'),
      dut.pref == null ? null : FabricMaster(top, clk, 'p_'),
      FabricMaster(top, clk, 'e_'),
      tx,
      rx,
    );
    if (config.barCounters) {
      top.input('bar_accepted').srcConnection! <= b.barAccepted;
      top.input('bar_retired').srcConnection! <= b.barRetired;
      top.input('bar_wedged').srcConnection! <= b.barWedged;
      top.input('bar_write_full_stalls').srcConnection! <= b.barStalls;
      b.barAccepted.inject(0);
      b.barRetired.inject(0);
      b.barWedged.inject(0);
      b.barStalls.inject(0);
    }
    if (dut.forwardDepth > 0) {
      b.forward = ForwardSlave(top, clk, 'f_', () => b.cycle);
    }
    if (dut.statusBase != null) b.status = StatusMaster(top, clk, 's_');
    b.memPort.cycle = () => b.cycle;
    b.prefPort?.cycle = () => b.cycle;
    b.ecamPort.cycle = () => b.cycle;
    return b;
  }

  static Logic _field(HarborPcieStream s, String f) => switch (f) {
    'data' => s.data,
    'keep' => s.keep,
    'last' => s.last,
    'valid' => s.valid,
    _ => s.user,
  };

  FabricMaster port(bool prefetchable) => prefetchable ? prefPort! : memPort;

  Future<void> start() async {
    Simulator.setMaxSimTime(100000000);
    unawaited(Simulator.run());
    clk.posedge.listen((_) => cycle++);
    var open = false;
    clk.negedge.listen((_) {
      if (tx.valid.value.isValid &&
          tx.valid.value.toBool() &&
          tx.ready.value.toBool()) {
        final last = tx.last.value.toBool();
        txBeats.add(TxBeat(cycle, last));
        if (!open) txFirstCycles.add(cycle);
        open = !last;
        if (last) txLastCycles.add(cycle);
      }
    });
    clk.negedge.listen((_) {
      bool high(Logic l) => l.value.isValid && l.value.toBool();
      if (high(rx.valid) && high(rx.ready) && high(rx.last)) {
        rxLastCycles.add(cycle);
      }
      final w = dut.mem.waist;
      if (high(w.reqValid) && high(w.reqReady)) waistReqCycles.add(cycle);
      if (high(w.rdataValid) && high(w.rdataReady)) {
        waistRdataCycles.add(cycle);
      }
      if (high(w.wrespValid) && high(w.wrespReady)) {
        waistWrespCycles.add(cycle);
      }
    });
    var irqPrev = 0;
    clk.negedge.listen((_) {
      final v = top.output('irq_request').value;
      if (!v.isValid) return;
      final now = v.toInt();
      for (var i = 0; i < 8; i++) {
        if (now >> i & 1 == 1 && irqPrev >> i & 1 == 0) {
          irqPulses.add((cycle, i));
        }
      }
      irqPrev = now;
    });
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    await clk.nextPosedge;
    sink.start();
    forward?.start();
    for (final p in [memPort, if (prefPort != null) prefPort!, ecamPort]) {
      p.start();
    }
    _pumping = true;
    unawaited(_pump());
  }

  Future<void> send(PcieTlp tlp, {int user = HarborPcieStream.userBar4}) {
    final done = _sendLock.then((_) async {
      await driver.send(tlp, user: user);
    });
    _sendLock = done;
    return done;
  }

  Future<void> _pump() async {
    while (_pumping) {
      final tlp = holdCompletions ? null : host.responder.next();
      if (tlp == null) {
        await clk.nextPosedge;
      } else {
        await send(tlp, user: 0);
      }
    }
  }

  Future<void> finish() async {
    _pumping = false;
    sink.stop();
    forward?.stop();
    for (final p in [memPort, if (prefPort != null) prefPort!, ecamPort]) {
      p.stop();
    }
    await clk.nextPosedge;
    await Simulator.endSimulation();
  }

  Future<void> cycles(int count) async {
    for (var i = 0; i < count; i++) {
      await clk.nextPosedge;
    }
  }

  Future<void> waitUntil(
    bool Function() done, {
    int timeout = 20000,
    String what = 'condition',
  }) async {
    for (var i = 0; !done(); i++) {
      if (i >= timeout) fail('timeout waiting for $what');
      await clk.nextPosedge;
    }
  }

  /// Waits for [future] for at most [timeout] cycles.
  Future<T> within<T>(Future<T> future, {int timeout = 20000}) async {
    var finished = false;
    T? value;
    unawaited(
      future.then((v) {
        value = v;
        finished = true;
      }),
    );
    await waitUntil(() => finished, timeout: timeout, what: 'fabric access');
    return value as T;
  }

  Future<void> writeReg(int offset, int value, {int firstBe = 0xf}) => send(
    PcieTlp.memWrite(
      address: hbBar4 + offset,
      data: [for (var i = 0; i < 4; i++) (value >> (8 * i)) & 0xff],
      firstBe: firstBe,
    ),
  );

  /// Sends a BAR4 read of [lengthDw] DWs and returns its completion.
  Future<PcieTlp> readRaw(int offset, int lengthDw) async {
    final tag = _tag++ & 0xff;
    final before = host.completions.length;
    await send(
      PcieTlp.memRead(
        address: hbBar4 + offset,
        lengthDw: lengthDw,
        tag: tag,
        tc: 1,
        attr: 2,
      ),
    );
    await waitUntil(
      () => host.completions.length > before,
      what: 'BAR4 read 0x${offset.toRadixString(16)}',
    );
    final c = host.completions[before];
    expect(c.tag, tag);
    expect(c.completerId, hbCompleterId);
    expect(c.tc, 1);
    expect(c.attr, 2);
    return c;
  }

  Future<int> readReg(int offset) async {
    final c = await readRaw(offset, 1);
    expect(c.status, PcieCplStatus.success);
    expect(c.lengthDw, 1);
    expect(c.byteCount, 4);
    return _le(c.data, 0);
  }

  static int _le(List<int> b, int o) =>
      b[o] | b[o + 1] << 8 | b[o + 2] << 16 | b[o + 3] << 24;

  /// Programs sub-window [n].
  Future<void> setWindow(
    int n, {
    required int offset,
    required int size,
    required int host,
    bool trapped = false,
    bool enable = true,
  }) async {
    final base =
        HarborPcieHostBridge.registerSubWindow +
        n * HarborPcieHostBridge.subWindowStride;
    await writeReg(base + HarborPcieHostBridge.subOffsetLow, offset);
    await writeReg(base + HarborPcieHostBridge.subOffsetHigh, offset >> 32);
    await writeReg(base + HarborPcieHostBridge.subSizeLow, size);
    await writeReg(base + HarborPcieHostBridge.subSizeHigh, size >> 32);
    await writeReg(base + HarborPcieHostBridge.subHostLow, host);
    await writeReg(base + HarborPcieHostBridge.subHostHigh, host >> 32);
    await writeReg(
      base + HarborPcieHostBridge.subMode,
      (enable ? HarborPcieHostBridge.modeEnable : 0) |
          (trapped ? HarborPcieHostBridge.modeTrapped : 0),
    );
  }

  /// Fills host memory with a pattern.
  void seedHost(int address, int length) {
    host.memory.write(address, [
      for (var i = 0; i < length; i++) hbHostFill(address + i),
    ]);
  }

  /// The bus word of host memory at [address], aligned down.
  BigInt hostWord(int address) {
    final bytes = dut.dataWidth ~/ 8;
    final base = address & ~(bytes - 1);
    final b = host.memory.read(base, bytes);
    var v = BigInt.zero;
    for (var i = 0; i < bytes; i++) {
      v |= BigInt.from(b[i]) << (8 * i);
    }
    return v;
  }

  /// A bus word from bytes in memory order.
  BigInt word(List<int> bytes) {
    var v = BigInt.zero;
    for (var i = 0; i < bytes.length; i++) {
      v |= BigInt.from(bytes[i]) << (8 * i);
    }
    return v;
  }

  /// Memory reads the bridge sent.
  List<PcieTlp> get reads => [
    for (final t in sink.received)
      if (t.kind == PcieTlpKind.memRead32 || t.kind == PcieTlpKind.memRead64) t,
  ];

  /// Memory writes the bridge sent.
  List<PcieTlp> get writes => [
    for (final t in sink.received)
      if (t.kind == PcieTlpKind.memWrite32 || t.kind == PcieTlpKind.memWrite64)
        t,
  ];

  /// A completion for [request] with [status] and no data.
  PcieTlp errorCompletion(PcieTlp request, PcieCplStatus status) {
    final (begin, end) = pcieReadSpan(request);
    return PcieTlp.completion(
      completerId: 0,
      requesterId: request.requesterId,
      tag: request.tag,
      status: status,
      byteCount: end - begin,
      lowerAddress: begin & 0x7f,
    );
  }

  /// One completion with all the data of [request].
  PcieTlp fullCompletion(PcieTlp request, {bool poisoned = false}) {
    final (begin, end) = pcieReadSpan(request);
    final dwStart = begin & ~3;
    final dwStop = (end + 3) & ~3;
    return PcieTlp.completion(
      completerId: 0,
      requesterId: request.requesterId,
      tag: request.tag,
      byteCount: end - begin,
      lowerAddress: begin & 0x7f,
      data: host.memory.read(dwStart, dwStop - dwStart),
      poisoned: poisoned,
    );
  }

  /// One completion for the bytes [start] to [stop] of [request], where
  /// [start] is the first byte of the read or a DW boundary and [stop] is a
  /// DW boundary.
  PcieTlp partialCompletion(PcieTlp request, int start, int stop) {
    final (_, end) = pcieReadSpan(request);
    final dwStart = start & ~3;
    return PcieTlp.completion(
      completerId: 0,
      requesterId: request.requesterId,
      tag: request.tag,
      byteCount: end - start,
      lowerAddress: start & 0x7f,
      data: host.memory.read(dwStart, stop - dwStart),
    );
  }
}

/// A mailbox record, 8 DWs.
class MboxRecord {
  final List<int> dw;
  MboxRecord(this.dw);

  int get seq => dw[0] & 0xffff;
  int get kind => dw[0] >> 16 & 0xf;
  int get sub => dw[0] >> 20 & 7;
  int get offset => dw[3] | dw[4] << 32;
  int get data => dw[5] | dw[6] << 32;

  /// The DWs of a record with the given fields. Reserved fields are 0.
  static List<int> expected({
    required int seq,
    required int kind,
    int sub = 0,
    required int be,
    int cfgDevice = 0,
    int cfgFunction = 0,
    required int offset,
    int data = 0,
    int version = 1,
  }) => [
    version << 24 | sub << 20 | kind << 16 | seq,
    be,
    kind < 2 ? cfgDevice << 11 | cfgFunction << 8 : 0,
    offset & 0xffffffff,
    offset >>> 32 & 0xffffffff,
    data & 0xffffffff,
    data >>> 32 & 0xffffffff,
    0,
  ];
}

/// Host side of the mailbox on a [BridgeBench].
extension MailboxHost on BridgeBench {
  /// Sets the ring and MBOX_CTRL.
  Future<void> mboxSetup({
    int ring = 0x50000000,
    int size = 8,
    int vector = 3,
    bool enable = true,
  }) async {
    mboxRing = ring;
    mboxSize = size;
    await writeReg(HarborPcieHostBridge.registerMboxRingLow, ring);
    await writeReg(HarborPcieHostBridge.registerMboxRingHigh, ring >> 32);
    await writeReg(HarborPcieHostBridge.registerMboxRingSize, size);
    await writeReg(
      HarborPcieHostBridge.registerMboxCtrl,
      vector << 8 | (enable ? 1 : 0),
    );
  }

  /// The record at ring position [index] as the host reads it.
  MboxRecord record(int index) {
    final base = mboxRing + (index % mboxSize) * 32;
    final bytes = host.memory.read(base, 32);
    return MboxRecord([
      for (var i = 0; i < 8; i++)
        bytes[4 * i] |
            bytes[4 * i + 1] << 8 |
            bytes[4 * i + 2] << 16 |
            bytes[4 * i + 3] << 24,
    ]);
  }

  /// Waits for the host MSI of the [count]th record.
  Future<void> waitRecord(int count) =>
      waitUntil(() => irqPulses.length >= count, what: 'host MSI $count');

  /// The answer to a stalled access: the two data DWs and the sequence.
  Future<void> mboxAnswer(int seq, int low, int high) async {
    await writeReg(HarborPcieHostBridge.registerMboxAnswerLow, low);
    await writeReg(HarborPcieHostBridge.registerMboxAnswerHigh, high);
    await writeReg(HarborPcieHostBridge.registerMboxAnswer, seq);
  }

  Future<int> mboxStatus() => readReg(HarborPcieHostBridge.registerMboxStatus);
}
