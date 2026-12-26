import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

/// A register slave on plain ports, for the `forward` master of the bridge.
/// The access is `stb`, `addr`, `we`, `data` and `sel`. The model answers
/// with `ack`, `err` and `rdata`.
class ForwardShell extends BridgeModule {
  ForwardShell(HarborFabricKind kind, int addressWidth, int dataWidth)
    : super(
        'HostBridgeForwardShell_${kind.name}_a${addressWidth}_d$dataWidth',
        name: 'fs',
      ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final port = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: kind,
      addressWidth: addressWidth,
      dataWidth: dataWidth,
      clk: input('clk'),
      reset: input('reset'),
      useErr: true,
    );
    addOutput('w_stb') <= port.stb;
    addOutput('w_addr', width: port.addr.width) <= port.addr;
    addOutput('w_we') <= port.we;
    addOutput('w_data', width: dataWidth) <= port.dataIn;
    addOutput('w_sel', width: dataWidth ~/ 8) <= port.sel;
    port.ack <= addInput('w_ack', Logic());
    port.err! <= addInput('w_err', Logic());
    port.dataOut <=
        addInput('w_rdata', Logic(width: dataWidth), width: dataWidth);
  }
}

/// A register master on plain ports, for the `status` slave of the bridge.
class StatusShell extends BridgeModule {
  StatusShell(HarborFabricKind kind)
    : super('HostBridgeStatusShell_${kind.name}', name: 'ss') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final port = BusMasterPort.create(
      module: this,
      name: 'bus',
      kind: kind,
      addressWidth: 12,
      dataWidth: 32,
      clk: input('clk'),
      reset: input('reset'),
      useErr: true,
    );
    port.stb <= addInput('w_stb', Logic());
    port.addr <= addInput('w_addr', Logic(width: 12), width: 12);
    port.we <= addInput('w_we', Logic());
    port.dataOut <= addInput('w_data', Logic(width: 32), width: 32);
    port.sel <= addInput('w_sel', Logic(width: 4), width: 4);
    addOutput('w_ack') <= port.ack;
    addOutput('w_err') <= port.err;
    addOutput('w_rdata', width: 32) <= port.dataIn;
  }
}

/// One write that the forward master made.
class ForwardWrite {
  /// The cycle in which the access was first seen.
  final int cycle;
  final int address;
  final int data;
  final int sel;
  final bool write;

  /// Cycle of the answer.
  int ackCycle = 0;
  ForwardWrite(this.cycle, this.address, this.data, this.sel, this.write);

  @override
  String toString() =>
      '@$cycle 0x${address.toRadixString(16)} = 0x'
      '${data.toRadixString(16)}';
}

/// The slave behind the `forward` port. It answers each access after
/// [delay] cycles and records it.
class ForwardSlave {
  final Module top;
  final Logic clk;
  final String prefix;
  final int Function() cycle;
  final Map<String, Logic> _in = {};
  final List<ForwardWrite> writes = [];

  /// Cycles to wait before the answer.
  int delay = 0;

  /// True to hold every answer.
  bool hold = false;

  /// True to answer with an error.
  bool error = false;
  bool _running = true;

  ForwardSlave(this.top, this.clk, this.prefix, this.cycle) {
    for (final n in ['ack', 'err', 'rdata']) {
      final p = top.input('$prefix$n');
      final l = Logic(name: 'tb_$prefix$n', width: p.width);
      p.srcConnection! <= l;
      l.inject(0);
      _in[n] = l;
    }
  }

  bool _high(String n) {
    final v = top.output('$prefix$n').value;
    return v.isValid && v.toBool();
  }

  int _int(String n) => top.output('$prefix$n').value.toInt();

  void start() => unawaited(_run());
  void stop() => _running = false;

  Future<void> _run() async {
    var waited = 0;
    ForwardWrite? open;
    while (_running) {
      await clk.nextNegedge;
      _in['ack']!.inject(0);
      _in['err']!.inject(0);
      if (!_high('stb')) {
        waited = 0;
        open = null;
        continue;
      }
      if (open == null) {
        final sel = top.output('${prefix}sel').value.toBigInt();
        var lane = 0;
        while ((sel >> (4 * lane)) & BigInt.from(0xf) == BigInt.zero) {
          lane++;
        }
        final data = top.output('${prefix}data').value.toBigInt();
        open = ForwardWrite(
          cycle(),
          _int('addr') + 4 * lane,
          ((data >> (32 * lane)) & BigInt.from(0xffffffff)).toInt(),
          ((sel >> (4 * lane)) & BigInt.from(0xf)).toInt(),
          _high('we'),
        );
        writes.add(open);
      }
      if (hold || waited < delay) {
        waited++;
        continue;
      }
      _in['ack']!.inject(1);
      _in['err']!.inject(error ? 1 : 0);
      open.ackCycle = cycle();
      waited = 0;
      open = null;
    }
  }
}

/// A master behind the `status` port.
class StatusMaster {
  final Module top;
  final Logic clk;
  final String prefix;
  final Map<String, Logic> _in = {};

  StatusMaster(this.top, this.clk, this.prefix) {
    for (final n in ['stb', 'addr', 'we', 'data', 'sel']) {
      final p = top.input('$prefix$n');
      final l = Logic(name: 'tb_$prefix$n', width: p.width);
      p.srcConnection! <= l;
      l.inject(0);
      _in[n] = l;
    }
  }

  /// A read of the register at [offset].
  Future<int> read(int offset) async {
    await clk.nextNegedge;
    _in['addr']!.inject(offset);
    _in['we']!.inject(0);
    _in['sel']!.inject(0xf);
    _in['stb']!.inject(1);
    for (var i = 0; i < 200; i++) {
      await clk.nextNegedge;
      final ack = top.output('${prefix}ack').value;
      if (ack.isValid && ack.toBool()) {
        final v = top.output('${prefix}rdata').value.toInt();
        _in['stb']!.inject(0);
        await clk.nextPosedge;
        return v;
      }
    }
    throw StateError('no answer to the status read at 0x$offset');
  }

  /// A write of [value] to the register at [offset].
  Future<void> write(int offset, int value) async {
    await clk.nextNegedge;
    _in['addr']!.inject(offset);
    _in['we']!.inject(1);
    _in['data']!.inject(value);
    _in['sel']!.inject(0xf);
    _in['stb']!.inject(1);
    for (var i = 0; i < 200; i++) {
      await clk.nextNegedge;
      final ack = top.output('${prefix}ack').value;
      if (ack.isValid && ack.toBool()) {
        _in['stb']!.inject(0);
        await clk.nextPosedge;
        return;
      }
    }
    throw StateError('no answer to the status write at 0x$offset');
  }
}
