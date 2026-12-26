/// Copies of the waist test helpers in test/bus/port, built on the bus
/// sources only. `package:harbor/harbor.dart` does not load while the SoC
/// file is mid rework.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'package:harbor/src/bus/port/memory_waist.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

/// [v] as a Dart int. A 64-bit value keeps all its bits, as a negative int
/// when bit 63 is set.
int _int(LogicValue v) =>
    v.width == 64 ? v.toBigInt().toSigned(64).toInt() : v.toInt();

/// Brings a memory waist out to ports named `<name>_*`.
void exposeWaist(
  BridgeModule m,
  HarborMemoryWaist waist,
  String name,
  PairRole role,
) {
  final intf = m
      .addInterface(HarborMemoryWaist(waist.config), name: name, role: role)
      .internalInterface!;
  final out = role == PairRole.provider
      ? PairDirection.fromProvider
      : PairDirection.fromConsumer;
  for (final p in waist.getPorts([out]).keys) {
    intf.port(p) <= waist.port(p);
  }
  final inDir = role == PairRole.provider
      ? PairDirection.fromConsumer
      : PairDirection.fromProvider;
  for (final p in waist.getPorts([inDir]).keys) {
    waist.port(p) <= intf.port(p);
  }
}

/// Runs a top-level module with a clock.
///
/// Test code changes inputs only from edge callbacks, so a change never lands
/// on a rising edge. [onFall] callbacks drive inputs, [onRise] callbacks
/// sample with [pre].
class Sim {
  final BridgeModule dut;
  final Logic clk;
  final List<void Function()> _fall = [];
  final List<void Function()> _rise = [];

  /// Edge callbacks run only while this is set.
  bool running = false;

  /// Uses [clk] when given, else a clock with a period of 10.
  Sim(this.dut, {Logic? clk}) : clk = clk ?? SimpleClockGenerator(10).clk;

  /// Builds and runs [dut], then releases reset.
  Future<void> start() async {
    for (final input in dut.inputs.values) {
      if (input.name != 'clk') input.srcConnection!.put(0);
    }
    dut.input('clk').srcConnection! <= clk;
    await dut.build();
    dut.input('reset').srcConnection!.put(1);
    final ready = Completer<void>();
    var falls = 0;
    clk.negedge.listen((_) {
      falls++;
      if (falls == 3) set('reset', 0);
      if (falls == 4) {
        running = true;
        ready.complete();
      }
    });
    attach();
    Simulator.setMaxSimTime(100000);
    watchEnd();
    unawaited(Simulator.run());
    await ready.future;
  }

  /// Hooks the edge callbacks to [clk]. [start] calls it.
  void attach() {
    clk.negedge.listen((_) {
      if (running) {
        for (final f in _fall) {
          f();
        }
      }
    });
    clk.posedge.listen((_) {
      if (running) {
        for (final f in _rise) {
          f();
        }
      }
    });
  }

  final List<Completer<Object?>> _open = [];

  /// Fails every [track]ed completer still open when the simulation ends.
  void watchEnd() {
    unawaited(
      Simulator.simulationEnded.then((_) {
        for (final c in _open) {
          if (!c.isCompleted) {
            c.completeError(StateError('simulation ran out of time'));
          }
        }
      }),
    );
  }

  /// Fails [c] if the simulation runs out of time first.
  Completer<T> track<T>(Completer<T> c) {
    _open.add(c as Completer<Object?>);
    return c;
  }

  void onFall(void Function() f) => _fall.add(f);
  void onRise(void Function() f) => _rise.add(f);

  /// Drives input [port]. Call it from an edge callback. Sim must be the only
  /// inject writer of each port it sets.
  void set(String port, int value) {
    final l = dut.input(port).srcConnection!;
    final v = LogicValue.ofBigInt(
      BigInt.from(value).toUnsigned(l.width),
      l.width,
    );
    // An inject that changes nothing still costs one extra simulator tick.
    if (_last[port] == v && l.value == v) return;
    _last[port] = v;
    l.inject(v);
  }

  final Map<String, LogicValue> _last = {};

  /// Value of [port] (input or output) just before the current edge.
  int pre(String port) {
    final s = dut.tryOutput(port) ?? dut.input(port).srcConnection!;
    return _int(s.previousValue!);
  }

  /// Waits for [n] falling edges.
  Future<void> cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextNegedge;
    }
  }

  Future<void> stop() => Simulator.endSimulation();
}

/// One burst request.
class Burst {
  final int id;
  final bool write;
  final int addr;
  final int len;
  final int size;
  final int burst;
  final List<int> data;
  final List<int> strb;

  Burst({
    required this.id,
    required this.write,
    required this.addr,
    required this.len,
    required this.size,
    required this.burst,
    this.data = const [],
    this.strb = const [],
  });

  int get beats => len + 1;

  @override
  String toString() =>
      '${write ? 'W' : 'R'}(id $id addr 0x${addr.toRadixString(16)} '
      'len $len size $size burst $burst)';
}

/// Byte address of every beat of a burst, by the AXI4 rules.
List<int> beatAddrs(int addr, int len, int size, int burst) {
  final bytes = 1 << size;
  final n = len + 1;
  final aligned = addr & ~(bytes - 1);
  if (burst == 0) return List.filled(n, addr);
  if (burst == 2) {
    final total = n * bytes;
    final lower = addr & ~(total - 1);
    return [
      for (var i = 0; i < n; i++) lower + ((addr - lower + i * bytes) % total),
    ];
  }
  return [for (var i = 0; i < n; i++) i == 0 ? addr : aligned + i * bytes];
}

/// True when the burst breaks the AXI4 burst rules for a bus of [busBytes].
bool illegalBurst(Burst b, int busBytes) {
  final bytes = 1 << b.size;
  if (bytes > busBytes || b.burst == 3) return true;
  if (b.burst == 0) return b.len > 15;
  if (b.burst == 2) {
    return ![1, 3, 7, 15].contains(b.len) || b.addr % bytes != 0;
  }
  final start = (b.addr & 0xfff) & ~(bytes - 1);
  return start + b.beats * bytes > 4096;
}

/// Word memory with a known start value at every word.
/// Drives a valid/ready channel from a queue. VALID goes low between items
/// with probability [idle], and the payload holds until it is taken.
class Source {
  final Sim s;
  final String valid;
  final String ready;
  final Random rng;
  double idle;
  final Queue<Map<String, int>> queue = Queue();
  Map<String, int>? _cur;

  /// Called on the rising edge where an item is taken.
  void Function(Map<String, int> item)? onFire;

  Source(this.s, this.valid, this.ready, this.rng, {this.idle = 0}) {
    s.onRise(() {
      if (_cur != null && s.pre(valid) == 1 && s.pre(ready) == 1) {
        onFire?.call(_cur!);
        _cur = null;
      }
    });
    s.onFall(() {
      if (_cur == null && queue.isNotEmpty && rng.nextDouble() >= idle) {
        _cur = queue.removeFirst();
        _cur!.forEach(s.set);
      }
      s.set(valid, _cur == null ? 0 : 1);
    });
  }

  bool get idleNow => _cur == null && queue.isEmpty;

  /// Drops the item in progress and the queue.
  void reset() {
    _cur = null;
    queue.clear();
  }
}

/// Takes from a valid/ready channel. READY is low with probability [stall]
/// and always low while [gate] returns false.
class Sink {
  final Sim s;
  final String valid;
  final String ready;
  final List<String> fields;
  final Random rng;
  double stall;
  bool Function()? gate;
  final void Function(Map<String, int> item) onData;

  /// Reads the payload at the falling edge instead of with [Sim.pre]. Use
  /// it when the design drives the payload from registers only, since
  /// [Sim.pre] can return a stale value for a port that has not changed yet
  /// in the current tick.
  final bool latchOnFall;
  Map<String, int?> _latched = {};

  Sink(
    this.s,
    this.valid,
    this.ready,
    this.fields,
    this.rng,
    this.onData, {
    this.stall = 0,
    this.gate,
    this.latchOnFall = false,
  }) {
    s.onRise(() {
      if (s.pre(valid) == 1 && s.pre(ready) == 1) {
        onData({
          for (final f in fields)
            f: latchOnFall
                ? _latched[f] ?? (throw StateError('$f is not valid'))
                : s.pre(f),
        });
      }
    });
    s.onFall(() {
      final open = (gate?.call() ?? true) && rng.nextDouble() >= stall;
      s.set(ready, open ? 1 : 0);
      if (latchOnFall) {
        _latched = {for (final f in fields) f: _now(f)};
      }
    });
  }

  int? _now(String port) {
    final v = (s.dut.tryOutput(port) ?? s.dut.input(port).srcConnection!).value;
    return v.isValid ? _int(v) : null;
  }
}

/// Checks that a channel the design drives keeps VALID and its payload
/// steady until READY.
class WaistRequester {
  final Sim s;
  final String p;
  final Random rng;
  final List<String> errors;
  late final Source req;
  late final Source wdata;
  late final Sink rdata;
  late final Sink wresp;
  final bool earlyData;

  /// Keeps RDATA_READY low while set.
  bool holdRead = false;
  final List<Burst> reads = [];
  final List<Burst> writes = [];

  /// Read beats as (id, data, err, last) per read, indexed the same as
  /// [reads] no matter which order the reads complete in.
  final List<List<(int, int, int, int)>> readResp = [];

  /// Write responses as (id, err), in receipt order. Different IDs may
  /// interleave. Responses that share an ID stay in issue order.
  final List<(int, int)> writeResp = [];
  final Queue<Burst> _issued = Queue();

  /// Read slot indices still waiting on their last beat, per ID, oldest
  /// first.
  final Map<int, Queue<int>> _pendingReads = {};
  int _readsDone = 0;
  int _dataDone = 0;

  // Requests taken and not yet answered. RDATA_READY and WRESP_READY stay
  // low while their count is 0.
  int _readsOut = 0;
  int _writesOut = 0;

  WaistRequester(
    this.s,
    this.p,
    this.rng, {
    required this.errors,
    this.earlyData = false,
    double idle = 0.2,
    double stall = 0.3,
  }) {
    req = Source(s, '${p}_REQ_VALID', '${p}_REQ_READY', rng, idle: idle)
      ..onFire = (_) {
        final b = _issued.removeFirst();
        if (b.write) {
          _writesOut++;
        } else {
          _readsOut++;
        }
        if (b.write && !earlyData) _queueData(b);
      };
    wdata = Source(s, '${p}_WDATA_VALID', '${p}_WDATA_READY', rng, idle: idle)
      ..onFire = (f) {
        if (f['${p}_WDATA_LAST'] == 1) _dataDone++;
      };
    rdata = Sink(
      s,
      '${p}_RDATA_VALID',
      '${p}_RDATA_READY',
      ['${p}_RDATA_ID', '${p}_RDATA_DATA', '${p}_RDATA_ERR', '${p}_RDATA_LAST'],
      rng,
      _onRdata,
      stall: stall,
      gate: () => _readsOut > 0 && !holdRead,
    );
    wresp = Sink(
      s,
      '${p}_WRESP_VALID',
      '${p}_WRESP_READY',
      ['${p}_WRESP_ID', '${p}_WRESP_ERR'],
      rng,
      (f) {
        // Writes send their data in order, so a WRESP needs one more
        // write with all its data sent.
        if (writeResp.length >= _dataDone) {
          errors.add('WRESP before the data of its write');
        }
        writeResp.add((f['${p}_WRESP_ID']!, f['${p}_WRESP_ERR']!));
        if (_writesOut > 0) _writesOut--;
      },
      stall: stall,
      gate: () => _writesOut > 0,
    );
  }

  void _queueData(Burst b) {
    for (var i = 0; i < b.beats; i++) {
      wdata.queue.add({
        '${p}_WDATA_DATA': b.data[i],
        '${p}_WDATA_STRB': b.strb[i],
        '${p}_WDATA_LAST': i == b.len ? 1 : 0,
      });
    }
  }

  void send(Burst b) {
    (b.write ? writes : reads).add(b);
    if (!b.write) {
      _pendingReads.putIfAbsent(b.id, () => Queue()).add(readResp.length);
      readResp.add([]);
    }
    _issued.add(b);
    req.queue.add({
      '${p}_REQ_ID': b.id,
      '${p}_REQ_WRITE': b.write ? 1 : 0,
      '${p}_REQ_ADDR': b.addr,
      '${p}_REQ_LEN': b.len,
      '${p}_REQ_SIZE': b.size,
      '${p}_REQ_BURST': b.burst,
    });
    if (b.write && earlyData) _queueData(b);
  }

  void _onRdata(Map<String, int> f) {
    final id = f['${p}_RDATA_ID']!;
    final q = _pendingReads[id];
    if (q == null || q.isEmpty) {
      errors.add('read data with no read in flight for id $id');
      return;
    }
    final last = f['${p}_RDATA_LAST']!;
    readResp[q.first].add((
      id,
      f['${p}_RDATA_DATA']!,
      f['${p}_RDATA_ERR']!,
      last,
    ));
    if (last == 1) {
      q.removeFirst();
      _readsDone++;
      if (_readsOut > 0) _readsOut--;
    }
  }

  bool get done =>
      _readsDone == reads.length && writeResp.length == writes.length;

  /// Forgets every request and response, as a device reset does.
  void reset() {
    req.reset();
    wdata.reset();
    _issued.clear();
    _pendingReads.clear();
    reads.clear();
    writes.clear();
    readResp.clear();
    writeResp.clear();
    _readsDone = 0;
    _dataDone = 0;
    _readsOut = 0;
    _writesOut = 0;
  }
}

/// Random bursts for a bus of [busBytes] below [span] bytes.
class BurstGen {
  final Random rng;
  final int busBytes;
  final int idWidth;
  final int span;
  final int errBase;

  /// Chance of a request that breaks the burst rules.
  final double illegal;

  /// Chance of a request in the error range.
  final double errors;

  /// Chance of a 256 beat INCR burst.
  final double long;

  BurstGen(
    this.rng, {
    required this.busBytes,
    required this.idWidth,
    this.span = 0x2000,
    this.errBase = 0xf000,
    this.illegal = 0,
    this.errors = 0,
    this.long = 0.03,
  });

  int get _busSize => busBytes.bitLength - 1;

  int _data() => busBytes == 8
      ? (rng.nextInt(1 << 32) << 32) | rng.nextInt(1 << 32)
      : rng.nextInt(1 << (busBytes * 8));

  /// Lanes a beat at [addr] of [size] may use.
  int _lanes(int addr, int size) {
    final bytes = 1 << size;
    final lo = addr % busBytes;
    final hi = (addr & ~(bytes - 1)) % busBytes + bytes;
    var m = 0;
    for (var i = lo; i < hi; i++) {
      m |= 1 << i;
    }
    return m;
  }

  Burst next({required bool write, int? id}) {
    final bid = id ?? rng.nextInt(1 << idWidth);
    Burst? b;
    while (b == null) {
      final kind = rng.nextInt(3);
      final size = rng.nextInt(4) == 0 ? rng.nextInt(_busSize + 1) : _busSize;
      final bytes = 1 << size;
      final len = switch (kind) {
        0 => rng.nextInt(16),
        2 => [1, 3, 7, 15][rng.nextInt(4)],
        _ => rng.nextDouble() < long ? 255 : rng.nextInt(16),
      };
      var addr = rng.nextInt(span);
      if (kind == 2) addr &= ~(bytes - 1);
      if (rng.nextDouble() < errors) {
        addr = errBase + rng.nextInt(2) * 0x800 + (addr & 0xff);
      }
      final c = Burst(
        id: bid,
        write: write,
        addr: addr,
        len: len,
        size: size,
        burst: kind,
      );
      if (!illegalBurst(c, busBytes)) b = c;
    }
    if (rng.nextDouble() < illegal) b = _breakRules(b);
    if (!write) return b;
    final addrs = beatAddrs(b.addr, b.len, b.size, b.burst);
    final strbMask = (1 << busBytes) - 1;
    return Burst(
      id: b.id,
      write: true,
      addr: b.addr,
      len: b.len,
      size: b.size,
      burst: b.burst,
      data: [for (var i = 0; i < b.beats; i++) _data()],
      strb: [
        for (final a in addrs)
          if (b.size > _busSize)
            strbMask
          else if (rng.nextBool())
            _lanes(a, b.size)
          else
            _lanes(a, b.size) & rng.nextInt(strbMask + 1),
      ],
    );
  }

  Burst _breakRules(Burst b) {
    final pick = rng.nextInt(6);
    int addr = b.addr, len = b.len, size = b.size, burst = b.burst;
    switch (pick) {
      case 0:
        burst = 2;
        len = 2;
        size = _busSize;
        addr &= ~(busBytes - 1);
      case 1:
        burst = 2;
        len = 3;
        size = _busSize;
        addr = (addr & ~(busBytes - 1)) | 1;
      case 2:
        burst = 1;
        size = _busSize;
        len = 15;
        addr = (addr | 0xfff) & ~(busBytes - 1);
      case 3:
        size = _busSize + 1;
      case 4:
        burst = 3;
      default:
        burst = 0;
        len = 16 + rng.nextInt(8);
    }
    return Burst(
      id: b.id,
      write: b.write,
      addr: addr,
      len: len,
      size: size,
      burst: burst,
    );
  }
}

/// An AXI4 manager on the ports `<p>_*` of a subordinate.
///
/// AW, W and AR run from their own queues, so W often runs ahead of AW.
/// Records the order AW and AR are taken and every B and R.
Future<void> waitUntil(Sim s, bool Function() done, {int limit = 50000}) async {
  for (var i = 0; i < limit; i++) {
    if (done()) return;
    await s.cycles(1);
  }
  throw StateError('timed out after $limit cycles');
}

Future<void> endAndReset() async {
  if (Simulator.time > 0 && !Simulator.simulationHasEnded) {
    await Simulator.endSimulation();
  }
  await Simulator.reset();
}
