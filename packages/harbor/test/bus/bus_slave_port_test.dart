import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

int _fnv(String s) {
  var h = 0xcbf29ce484222325;
  for (final c in s.codeUnits) {
    h ^= c;
    h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return h;
}

// FNV-1a and length of the netlist of a crossed GPIO built before
// registerRequest was added, for AXI4 after the access flops were added,
// and after the GPIO decode moved to a register block. A crossed port
// without the flag must keep it.
const _crossedGpio = {
  HarborFabricKind.wishbone: ('275907c2ed9dbec1', 25828),
  HarborFabricKind.axi4: ('5f1d93ba88cef54a', 29295),
  HarborFabricKind.tilelink: ('-1b8c7aec81039a37', 31285),
};

BusSlavePort _create(
  BridgeModule mod,
  HarborFabricKind kind, {
  int addressWidth = 16,
  int dataWidth = 32,
  bool useErr = false,
}) {
  mod.createPort('clk', PortDirection.input);
  mod.createPort('reset', PortDirection.input);
  return BusSlavePort.create(
    module: mod,
    name: 'bus',
    kind: kind,
    addressWidth: addressWidth,
    dataWidth: dataWidth,
    clk: mod.input('clk'),
    reset: mod.input('reset'),
    useErr: useErr,
  );
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  _liteTests();

  group('BusSlavePort', () {
    for (final kind in HarborFabricKind.values) {
      test('creates a ${kind.name} port with the same waist', () {
        final mod = BridgeModule('test_${kind.name}', name: 'test');
        final port = _create(mod, kind);
        expect(port.kind, equals(kind));
        expect(port.addr.width, equals(16));
        expect(port.dataIn.width, equals(32));
        expect(port.dataOut.width, equals(32));
        expect(port.sel.width, equals(4));
        expect(port.stb.width, equals(1));
        expect(port.we.width, equals(1));
        expect(port.ack.width, equals(1));
        expect(port.err, isNull);
        expect(port.interfaceRef, isNotNull);
      });
    }

    test('native interface type follows the kind', () {
      final wb = _create(
        BridgeModule('a', name: 'a'),
        HarborFabricKind.wishbone,
      );
      final axi = _create(BridgeModule('b', name: 'b'), HarborFabricKind.axi4);
      final tl = _create(
        BridgeModule('c', name: 'c'),
        HarborFabricKind.tilelink,
      );
      expect(wb.interfaceRef.internalInterface, isA<WishboneInterface>());
      expect(axi.interfaceRef.internalInterface, isA<Axi4LiteInterface>());
      expect(tl.interfaceRef.internalInterface, isA<TileLinkInterface>());
    });

    test('useErr adds err and the Wishbone ERR port', () {
      final mod = BridgeModule('test_err', name: 'test');
      final port = _create(mod, HarborFabricKind.wishbone, useErr: true);
      expect(port.err, isNotNull);
      expect(mod.tryOutput('bus_ERR'), isNotNull);
    });
  });

  group('BusSlavePort TileLink D_READY backpressure', () {
    test('holds D_VALID until D_READY and runs each request once', () async {
      final mod = BridgeModule('test_tl_dready', name: 'test');
      final port = _create(mod, HarborFabricKind.tilelink, addressWidth: 8);

      var execCount = 0;
      Sequential(mod.input('clk'), reset: mod.input('reset'), [
        If(
          port.stb & ~port.ack,
          then: [port.ack < Const(1), port.dataOut < Const(0x1234, width: 32)],
          orElse: [port.ack < Const(0)],
        ),
      ]);
      port.ack.posedge.listen((_) => execCount++);

      final clk = SimpleClockGenerator(10).clk;
      mod.input('clk').srcConnection! <= clk;
      final reset = Logic(name: 'ext_reset');
      mod.input('reset').srcConnection! <= reset;

      final aValid = Logic(name: 'a_valid');
      final dReady = Logic(name: 'd_ready');
      mod.input('bus_A_VALID').srcConnection! <= aValid;
      mod.input('bus_A_OPCODE').srcConnection! <= Const(4, width: 3);
      mod.input('bus_A_PARAM').srcConnection! <= Const(0, width: 3);
      mod.input('bus_A_SIZE').srcConnection! <= Const(2, width: 3);
      mod.input('bus_A_SOURCE').srcConnection! <= Const(0, width: 1);
      mod.input('bus_A_ADDRESS').srcConnection! <= Const(0x10, width: 8);
      mod.input('bus_A_MASK').srcConnection! <= Const(0xf, width: 4);
      mod.input('bus_A_DATA').srcConnection! <= Const(0, width: 32);
      mod.input('bus_A_CORRUPT').srcConnection! <= Const(0);
      mod.input('bus_D_READY').srcConnection! <= dReady;

      await mod.build();

      reset.inject(1);
      aValid.inject(0);
      dReady.inject(0);
      Simulator.setMaxSimTime(20000);
      unawaited(Simulator.run());
      for (var i = 0; i < 4; i++) {
        await clk.nextPosedge;
      }
      reset.inject(0);
      await clk.nextNegedge;

      // One request, taken on the next edge, with D_READY withheld.
      aValid.inject(1);
      await clk.nextNegedge;
      aValid.inject(0);
      for (var i = 0; i < 8; i++) {
        await clk.nextNegedge;
      }

      expect(mod.output('bus_D_VALID').value, equals(LogicValue.one));
      expect(mod.output('bus_D_DATA').value.toInt(), equals(0x1234));
      expect(execCount, equals(1));

      dReady.inject(1);
      await clk.nextNegedge;
      expect(mod.output('bus_D_VALID').value, equals(LogicValue.zero));
      expect(execCount, equals(1));

      await Simulator.endSimulation();
    });
  });

  group('BusSlavePort crossing without registerRequest', () {
    for (final kind in HarborFabricKind.values) {
      test('${kind.name}: a crossed GPIO keeps its netlist', () async {
        final g = HarborGpio(
          baseAddress: 0x10003000,
          busAddressWidth: 32,
          fabricKind: kind,
          crossFabricClock: true,
        );
        await g.build();
        final sv = SynthBuilder(
          g,
          SystemVerilogSynthesizer(),
        ).getSynthFileContents().map((f) => f.contents).join('\n');
        expect((_fnv(sv).toRadixString(16), sv.length), _crossedGpio[kind]);
      });
    }
  });

  group('HarborFabricKind', () {
    test('enum values', () {
      expect(HarborFabricKind.values, hasLength(3));
      expect(
        HarborFabricKind.values.map((k) => k.name),
        equals(['wishbone', 'axi4', 'tilelink']),
      );
    });
  });
}

// Returns the names of the signals that reach [start] with no flop between.
Set<String> _combinationalCone(Logic start) {
  final seen = <Logic>{};
  final names = <String>{};
  final stack = [start];
  while (stack.isNotEmpty) {
    final l = stack.removeLast();
    if (!seen.add(l)) continue;
    names.add(l.name);
    final src = l.srcConnection;
    if (src != null) stack.add(src);
    final m = l.parentModule;
    if (m != null && l.isOutput && m is! Sequential && m is! FlipFlop) {
      stack.addAll(m.inputs.values);
    }
  }
  return names;
}

class _Access {
  final bool write;
  final int addr;
  final int sel;
  final int cycle;
  _Access(this.write, this.addr, this.sel, this.cycle);
}

// An AXI4-Lite port in front of a device that raises ACK [ackDelay] clocks
// after STB. A read returns the address plus 0x1000. Address 0xf0 fails.
class _LiteBench {
  final mod = BridgeModule('test_lite', name: 'test');
  late final BusSlavePort port;
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'ext_reset');
  final inputs = <String, Logic>{};
  final accesses = <_Access>[];
  var cycle = 0;

  _LiteBench({int ackDelay = 1}) {
    port = _create(mod, HarborFabricKind.axi4, addressWidth: 8, useErr: true);
    final count = Logic(name: 'ack_count', width: 4);
    Sequential(mod.input('clk'), reset: mod.input('reset'), [
      If(
        port.stb & ~port.ack,
        then: [
          If(
            count.eq(ackDelay - 1),
            then: [port.ack < Const(1), count < Const(0, width: 4)],
            orElse: [port.ack < Const(0), count < count + 1],
          ),
        ],
        orElse: [port.ack < Const(0), count < Const(0, width: 4)],
      ),
    ]);
    port.dataOut <= port.addr.zeroExtend(32) + Const(0x1000, width: 32);
    port.err! <= port.addr.eq(Const(0xf0, width: 8));
    mod.input('clk').srcConnection! <= clk;
    mod.input('reset').srcConnection! <= reset;
    for (final (n, w) in [
      ('AWADDR', 8),
      ('AWPROT', 3),
      ('AWVALID', 1),
      ('WDATA', 32),
      ('WSTRB', 4),
      ('WVALID', 1),
      ('BREADY', 1),
      ('ARADDR', 8),
      ('ARPROT', 3),
      ('ARVALID', 1),
      ('RREADY', 1),
    ]) {
      final l = Logic(name: 'm_$n', width: w);
      mod.input('bus_$n').srcConnection! <= l;
      inputs[n] = l;
    }
  }

  Logic out(String n) => mod.output('bus_$n');

  Future<void> start() async {
    await mod.build();
    for (final l in inputs.values) {
      l.inject(0);
    }
    inputs['BREADY']!.inject(1);
    inputs['RREADY']!.inject(1);
    reset.inject(1);
    clk.posedge.listen((_) {
      cycle++;
      if (port.stb.value.toBool() && port.ack.value.toBool()) {
        accesses.add(
          _Access(
            port.we.value.toBool(),
            port.addr.value.toInt(),
            port.sel.value.toInt(),
            cycle,
          ),
        );
      }
    });
    Simulator.setMaxSimTime(100000);
    unawaited(Simulator.run());
    for (var i = 0; i < 3; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    await clk.nextNegedge;
  }

  // Presents AR and returns the clock count of its handshake.
  Future<int> read(int addr) async {
    inputs['ARADDR']!.inject(addr);
    inputs['ARVALID']!.inject(1);
    while (!out('ARREADY').value.toBool()) {
      await clk.nextNegedge;
    }
    await clk.nextNegedge;
    inputs['ARVALID']!.inject(0);
    return cycle;
  }

  // Waits for RVALID and returns its data, response and clock count.
  Future<(int, int, int)> readResp() async {
    while (!out('RVALID').value.toBool()) {
      await clk.nextNegedge;
    }
    return (out('RDATA').value.toInt(), out('RRESP').value.toInt(), cycle);
  }

  Future<int> bResp() async {
    while (!out('BVALID').value.toBool()) {
      await clk.nextNegedge;
    }
    return cycle;
  }
}

void _liteTests() {
  group('BusSlavePort AXI4-Lite', () {
    test('device sees only flops for stb, addr, we and sel', () async {
      final mod = BridgeModule('test_lite_cone', name: 'test');
      final port = _create(mod, HarborFabricKind.axi4, addressWidth: 8);
      Sequential(mod.input('clk'), [port.ack < port.stb & ~port.ack]);
      port.dataOut <= Const(0, width: 32);
      await mod.build();
      for (final s in [port.stb, port.addr, port.we, port.sel]) {
        final cone = _combinationalCone(s);
        for (final held in [
          'bus_r_valid',
          'bus_b_valid',
          'bus_ar_held',
          'bus_aw_held',
          'bus_w_held',
        ]) {
          expect(cone, isNot(contains(held)), reason: '${s.name} <- $held');
        }
      }
    });

    test('back-to-back reads take four clocks each', () async {
      final b = _LiteBench();
      await b.start();
      // ARVALID stays high, so each AR is taken as soon as the hold is free.
      b.inputs['ARADDR']!.inject(0x10);
      b.inputs['ARVALID']!.inject(1);
      final hs = <int>[];
      final rv = <int>[];
      for (var i = 0; i < 12 * 2; i++) {
        if (b.out('ARREADY').value.toBool()) hs.add(b.cycle + 1);
        if (b.out('RVALID').value.toBool()) {
          rv.add(b.cycle);
          expect(b.out('RDATA').value.toInt(), equals(0x1010));
        }
        await b.clk.nextNegedge;
      }
      b.inputs['ARVALID']!.inject(0);
      // Handshake, lock, ACK, RVALID: three clocks from AR to RVALID.
      expect(rv.first - hs.first, equals(3));
      expect(hs[1] - hs[0], equals(4));
      expect(rv[1] - rv[0], equals(4));
      expect(b.accesses.every((a) => !a.write), isTrue);
      await Simulator.endSimulation();
    });

    test('back-to-back writes take four clocks each', () async {
      final b = _LiteBench();
      await b.start();
      b.inputs['AWADDR']!.inject(0x20);
      b.inputs['AWVALID']!.inject(1);
      b.inputs['WDATA']!.inject(0xdead);
      b.inputs['WSTRB']!.inject(0x3);
      b.inputs['WVALID']!.inject(1);
      final bv = <int>[];
      for (var i = 0; i < 12; i++) {
        if (b.out('BVALID').value.toBool()) {
          bv.add(b.cycle);
          expect(b.out('BRESP').value.toInt(), equals(0));
        }
        await b.clk.nextNegedge;
      }
      expect(bv, hasLength(greaterThanOrEqualTo(2)));
      expect(bv[1] - bv[0], equals(4));
      expect(
        b.accesses.every((a) => a.write && a.addr == 0x20 && a.sel == 0x3),
        isTrue,
      );
      expect(b.port.dataIn.value.toInt(), equals(0xdead));
      await Simulator.endSimulation();
    });

    test('a write waits for both AW and W', () async {
      final b = _LiteBench();
      await b.start();
      b.inputs['AWADDR']!.inject(0x24);
      b.inputs['AWVALID']!.inject(1);
      await b.clk.nextNegedge;
      b.inputs['AWVALID']!.inject(0);
      for (var i = 0; i < 6; i++) {
        expect(b.port.stb.value.toBool(), isFalse);
        await b.clk.nextNegedge;
      }
      expect(b.accesses, isEmpty);
      b.inputs['WDATA']!.inject(0x55);
      b.inputs['WSTRB']!.inject(0xf);
      b.inputs['WVALID']!.inject(1);
      final w = b.cycle + 1;
      await b.clk.nextNegedge;
      b.inputs['WVALID']!.inject(0);
      final done = await b.bResp();
      expect(done - w, equals(3));
      expect(b.accesses, hasLength(1));
      expect(b.accesses.single.write, isTrue);
      expect(b.accesses.single.addr, equals(0x24));
      await Simulator.endSimulation();
    });

    test('read and write ready together take turns', () async {
      final b = _LiteBench(ackDelay: 3);
      await b.start();
      b.inputs['AWADDR']!.inject(0x30);
      b.inputs['AWVALID']!.inject(1);
      b.inputs['WDATA']!.inject(1);
      b.inputs['WSTRB']!.inject(0xf);
      b.inputs['WVALID']!.inject(1);
      b.inputs['ARADDR']!.inject(0x34);
      b.inputs['ARVALID']!.inject(1);
      (bool, int, int)? held;
      for (var i = 0; i < 60; i++) {
        // The presented access stays the same until ACK.
        if (b.port.stb.value.toBool()) {
          final now = (
            b.port.we.value.toBool(),
            b.port.addr.value.toInt(),
            b.port.sel.value.toInt(),
          );
          if (held != null) expect(now, equals(held));
          held = b.port.ack.value.toBool() ? null : now;
        } else {
          held = null;
        }
        await b.clk.nextNegedge;
      }
      final dirs = [for (final a in b.accesses) a.write];
      expect(dirs.length, greaterThanOrEqualTo(4));
      for (var i = 1; i < dirs.length; i++) {
        expect(dirs[i], isNot(equals(dirs[i - 1])));
      }
      for (final a in b.accesses) {
        expect(a.addr, equals(a.write ? 0x30 : 0x34));
        expect(a.sel, equals(0xf));
      }
      await Simulator.endSimulation();
    });

    test('an error gives SLVERR on reads and writes', () async {
      final b = _LiteBench();
      await b.start();
      await b.read(0xf0);
      final (_, rresp, _) = await b.readResp();
      expect(rresp, equals(2));
      await b.clk.nextNegedge;
      await b.read(0x10);
      final (data, ok, _) = await b.readResp();
      expect((data, ok), equals((0x1010, 0)));
      b.inputs['AWADDR']!.inject(0xf0);
      b.inputs['AWVALID']!.inject(1);
      b.inputs['WSTRB']!.inject(0xf);
      b.inputs['WVALID']!.inject(1);
      await b.clk.nextNegedge;
      b.inputs['AWVALID']!.inject(0);
      b.inputs['WVALID']!.inject(0);
      await b.bResp();
      expect(b.out('BRESP').value.toInt(), equals(2));
      await Simulator.endSimulation();
    });
  });
}
