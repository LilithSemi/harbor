import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import 'pcie_completer_bench.dart';
import 'pcie_host_model.dart';
import 'pcie_waist_memory.dart';

/// A completer with a slave port of its fabric kind and the slave waist on
/// plain ports `w_*`.
class CompleterWaistTop extends BridgeModule {
  CompleterWaistTop(HarborPcieMemoryCompleter dut, HarborFabricKind kind)
    : super('CompleterWaistTop_${dut.definitionName}', name: 'top') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    addSubModule(dut);
    final target = addSubModule(WaistTarget(kind, dut.memoryConfig));
    dut.input('clk').srcConnection! <= input('clk');
    dut.input('reset').srcConnection! <= input('reset');
    target.input('clk').srcConnection! <= input('clk');
    target.input('reset').srcConnection! <= input('reset');
    connectInterfaces(dut.interface('memory'), target.interface('bus'));
    final intfNames = dut.interfaces.keys.toList();
    for (final n in intfNames) {
      if (n == 'memory') continue;
      pullUpInterface(dut.interface(n), newIntfName: n);
    }
    bool inIntf(String p) => intfNames.any((n) => p.startsWith('${n}_'));
    for (final p in [...dut.inputs.keys, ...dut.outputs.keys]) {
      if (p == 'clk' || p == 'reset' || inIntf(p)) continue;
      pullUpPort(dut.port(p), newPortName: p);
    }
    for (final p in WaistTarget.portNames) {
      pullUpPort(target.port(p), newPortName: p);
    }
  }
}

/// A memory on the slave waist `w_*` of [top] with a response delay. It
/// holds up to [capacity] requests in flight. A read gets its data
/// [latency] cycles after its request, and a write gets its response
/// [latency] cycles after its last data beat. One beat moves per cycle.
class SlowWaistMemory {
  final Module top;
  final Logic clk;
  final int latency;
  final int capacity;
  final int busBytes;
  final int Function(int address) fill;
  final Map<int, int> bytes = {};
  final Map<String, Logic> _in = {};

  /// Read requests, by their order of arrival, that never get data.
  final Set<int> silentReads = {};

  /// Read and write requests, by their order of arrival, that get an error
  /// response.
  final Set<int> errorReads = {};
  final Set<int> errorWrites = {};

  /// Write requests, by their order of arrival, that get no response while
  /// they are in this set.
  final Set<int> silentWrites = {};

  /// When set, a ready read is picked at random each cycle, so beats of
  /// different IDs interleave. Reads of one ID stay in order.
  bool reorder = false;
  final Random _random = Random(11);

  /// Every request in order as (write, id, address, len).
  final List<(bool, int, int, int)> requests = [];

  /// Highest count of reads and of writes with no response yet.
  int maxReads = 0;
  int maxWrites = 0;

  /// Cycle of each accepted request and of each response.
  final List<int> requestCycles = [];
  final List<int> responseCycles = [];
  int cycle = 0;

  final List<_Read> _reads = [];
  final List<_Write> _writes = [];
  int _readCount = 0;
  int _writeCount = 0;
  _Write? _dataTarget;
  bool _running = true;

  SlowWaistMemory(
    this.top,
    this.clk, {
    required this.latency,
    required this.capacity,
    required this.fill,
  }) : busBytes = top.output('w_wdata_data').width ~/ 8 {
    for (final n in [
      'req_ready',
      'wdata_ready',
      'rdata_valid',
      'rdata_id',
      'rdata_data',
      'rdata_err',
      'rdata_last',
      'rdata_exokay',
      'wresp_valid',
      'wresp_id',
      'wresp_err',
      'wresp_exokay',
    ]) {
      final p = top.input('w_$n');
      final l = Logic(name: 'tb_w_$n', width: p.width);
      p.srcConnection! <= l;
      _in[n] = l;
      l.inject(0);
    }
  }

  int byte(int a) => bytes[a] ?? fill(a);

  List<BigInt> _snapshot(int addr, int len) => [
    for (var beat = 0; beat <= len; beat++)
      _beatData((addr + beat * busBytes) & ~(busBytes - 1)),
  ];

  BigInt _beatData(int base) {
    var data = BigInt.zero;
    for (var b = 0; b < busBytes; b++) {
      data |= BigInt.from(byte(base + b)) << (8 * b);
    }
    return data;
  }

  bool _high(String n) {
    final v = top.output('w_$n').value;
    return v.isValid && v.toBool();
  }

  int _out(String n) => top.output('w_$n').value.toInt();

  void stop() => _running = false;

  Future<void> start() async {
    while (_running) {
      cycle++;
      final inflight = _reads.length + _writes.length;
      _in['req_ready']!.inject(inflight < capacity ? 1 : 0);
      final dt =
          _dataTarget ??
          (_writes.cast<_Write?>().firstWhere(
            (w) => w!.beatsLeft > 0,
            orElse: () => null,
          ));
      _in['wdata_ready']!.inject(dt != null ? 1 : 0);
      final ready = [
        for (final (i, x) in _reads.indexed)
          if (!x.silent &&
              cycle >= x.readyAt &&
              !_reads.take(i).any((y) => y.id == x.id))
            x,
      ];
      final r = ready.isEmpty
          ? null
          : (reorder ? ready[_random.nextInt(ready.length)] : ready.first);
      _in['rdata_valid']!.inject(r != null ? 1 : 0);
      if (r != null) {
        _in['rdata_data']!.inject(r.beats[r.beat]);
        _in['rdata_id']!.inject(r.id);
        _in['rdata_last']!.inject(r.beat == r.len ? 1 : 0);
        _in['rdata_err']!.inject(r.error ? 1 : 0);
      }
      final b = _writes.cast<_Write?>().firstWhere(
        (w) =>
            w!.beatsLeft == 0 &&
            cycle >= w.respAt &&
            !silentWrites.contains(w.number),
        orElse: () => null,
      );
      _in['wresp_valid']!.inject(b != null ? 1 : 0);
      if (b != null) {
        _in['wresp_id']!.inject(b.id);
        _in['wresp_err']!.inject(b.error ? 1 : 0);
      }
      await clk.nextNegedge;
      final reqFire = _high('req_valid') && _in['req_ready']!.value.toBool();
      final wFire = _high('wdata_valid') && dt != null;
      final rFire = r != null && _high('rdata_ready');
      final bFire = b != null && _high('wresp_ready');
      _Write? newWrite;
      if (reqFire) {
        final write = _high('req_write');
        final id = _out('req_id');
        final addr = _out('req_addr');
        final len = _out('req_len');
        requests.add((write, id, addr, len));
        requestCycles.add(cycle);
        if (write) {
          newWrite = _Write(
            id,
            addr,
            len,
            errorWrites.contains(_writeCount),
            _writeCount,
          );
          _writeCount++;
        } else {
          _reads.add(
            _Read(
              id,
              addr,
              len,
              cycle + latency,
              silentReads.contains(_readCount),
              errorReads.contains(_readCount),
              _snapshot(addr, len),
            ),
          );
          _readCount++;
        }
      }
      if (wFire) {
        final base = (dt.addr + dt.beat * busBytes) & ~(busBytes - 1);
        final data = top.output('w_wdata_data').value;
        final strb = _out('wdata_strb');
        for (var i = 0; i < busBytes; i++) {
          if ((strb >> i) & 1 == 1) {
            dt.staged[base + i] = data.getRange(8 * i, 8 * i + 8).toInt();
          }
        }
        dt.beat++;
        dt.beatsLeft--;
        if (dt.beatsLeft == 0) dt.respAt = cycle + latency;
        _dataTarget = dt.beatsLeft == 0 ? null : dt;
      }
      if (rFire) {
        if (r.beat == r.len) {
          _reads.remove(r);
          responseCycles.add(cycle);
        } else {
          r.beat++;
        }
      }
      if (bFire) {
        bytes.addAll(b.staged);
        _writes.remove(b);
        responseCycles.add(cycle);
      }
      if (newWrite != null) _writes.add(newWrite);
      maxReads = max(maxReads, _reads.length);
      maxWrites = max(maxWrites, _writes.length);
      await clk.nextPosedge;
    }
  }
}

class _Read {
  final int id;
  final int addr;
  final int len;
  final int readyAt;
  final bool silent;
  final bool error;
  final List<BigInt> beats;
  int beat = 0;
  _Read(
    this.id,
    this.addr,
    this.len,
    this.readyAt,
    this.silent,
    this.error,
    this.beats,
  );
}

class _Write {
  final int id;
  final int addr;
  final int len;
  int beat = 0;
  int beatsLeft;
  int respAt = 1 << 30;
  final Map<int, int> staged = {};
  final bool error;
  final int number;
  _Write(this.id, this.addr, this.len, this.error, this.number)
    : beatsLeft = len + 1;
}

/// A completer bench on a [SlowWaistMemory].
class SlowCompleterBench {
  final Logic clk;
  final Logic reset;
  final HarborPcieMemoryCompleter dut;
  final CompleterWaistTop top;
  final SlowWaistMemory memory;
  final PcieStreamDriver driver;
  final PcieStreamSink sink;
  final int memoryOffset;

  SlowCompleterBench._(
    this.clk,
    this.reset,
    this.dut,
    this.top,
    this.memory,
    this.driver,
    this.sink,
    this.memoryOffset,
  );

  static const barBase = 0xc0000000;

  static Future<SlowCompleterBench> create({
    HarborFabricKind kind = HarborFabricKind.axi4,
    int dataWidth = 64,
    int latency = 40,
    int capacity = 16,
    int? outstandingWrites,
    int? outstandingReads,
    int timeoutCycles = 8192,
    int seed = 1,
    double gapChance = 0.0,
    double readyChance = 1.0,
  }) async {
    const offset = 0x4000;
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset');
    final dut = HarborPcieMemoryCompleter(
      clk: Logic(),
      reset: Logic(),
      maxPayload: Logic(width: 3),
      rcb128: Logic(),
      completerId: Logic(width: 16),
      rx: HarborPcieStream(width: 64, name: 'dut_rx'),
      tx: HarborPcieStream(width: 64, name: 'dut_tx'),
      fabricKind: kind,
      dataWidth: dataWidth,
      addressWidth: kAddressWidth,
      barBytes: kBarBytes,
      memoryOffset: offset,
      barHitBit: HarborPcieStream.userBar2.bitLength - 1,
      timeoutCycles: timeoutCycles,
      outstandingWrites: outstandingWrites,
      outstandingReads: outstandingReads,
    );
    final top = CompleterWaistTop(dut, kind);
    await top.build();
    final rx = HarborPcieStream(width: 64, name: 'rx');
    final tx = HarborPcieStream(width: 64, name: 'tx');
    top.input('clk').srcConnection! <= clk;
    top.input('reset').srcConnection! <= reset;
    final maxPayload = Logic(name: 'max_payload', width: 3);
    final completerId = Logic(name: 'completer_id', width: 16);
    top.input('max_payload').srcConnection! <= maxPayload;
    top.input('rcb_128').srcConnection! <= Const(0);
    top.input('completer_id').srcConnection! <= completerId;
    for (final s in ['data', 'keep', 'last', 'valid', 'user']) {
      top.input('rx_$s').srcConnection! <= _field(rx, s);
      _field(tx, s) <= top.output('tx_$s');
    }
    rx.ready <= top.output('rx_ready');
    top.input('tx_ready').srcConnection! <= tx.ready;
    completerId.inject(kCompleterId);
    maxPayload.inject(1);
    reset.inject(1);
    final memory = SlowWaistMemory(
      top,
      clk,
      latency: latency,
      capacity: capacity,
      fill: (a) => completerFill(a),
    );
    return SlowCompleterBench._(
      clk,
      reset,
      dut,
      top,
      memory,
      PcieStreamDriver(clk: clk, stream: rx, seed: seed, gapChance: gapChance),
      PcieStreamSink(
        clk: clk,
        stream: tx,
        seed: seed + 1,
        readyChance: readyChance,
      ),
      offset,
    );
  }

  static Logic _field(HarborPcieStream s, String f) => switch (f) {
    'data' => s.data,
    'keep' => s.keep,
    'last' => s.last,
    'valid' => s.valid,
    _ => s.user,
  };

  int get writeErrors => top.output('write_errors').value.toInt();
  int get timeoutErrors => top.output('timeout_errors').value.toInt();
  int get wedged => top.output('wedged').value.toInt();

  int get writesAccepted => top.output('writes_accepted').value.toInt();

  int get writesRetired => top.output('writes_retired').value.toInt();

  int fabric(int hostAddress) => memoryOffset + (hostAddress & (kBarBytes - 1));

  Future<void> idle(int cycles) async {
    for (var i = 0; i < cycles; i++) {
      await clk.nextPosedge;
    }
  }

  Future<void> start() async {
    Simulator.setMaxSimTime(40000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    await clk.nextPosedge;
    sink.start();
    unawaited(memory.start());
  }

  Future<void> send(PcieTlp tlp, {int timeoutCycles = 200000}) => driver.send(
    tlp,
    user: HarborPcieStream.userBar2,
    timeoutCycles: timeoutCycles,
  );

  /// Waits until every accepted write is retired, then checks the counters.
  Future<void> drainWrites() async {
    for (var i = 0; i < 20000 && writesAccepted != writesRetired; i++) {
      await clk.nextPosedge;
    }
    expect(writesRetired, writesAccepted, reason: 'writes_retired');
  }

  Future<void> finish() async {
    await drainWrites();
    memory.stop();
    sink.stop();
    await clk.nextPosedge;
    await Simulator.endSimulation();
  }
}
