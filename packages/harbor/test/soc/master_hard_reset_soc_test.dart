import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/bus/guard/axi4_lite_master_guard.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

const _reset = 0x10005000;
const _echo = 0x10006000;
const _slow = 0x10007000;
const _wdog = 0x10008000;

// The AXI4 request signals that the bench drives. The others are tied.
const _axiPins = {
  'AWADDR',
  'AWVALID',
  'WDATA',
  'WSTRB',
  'WVALID',
  'BREADY',
  'ARADDR',
  'ARVALID',
  'RREADY',
};

/// A master with plain `p_<PORT>` pins and a free-running counter `count`
/// on its own reset. With [full], an AXI4 master has a full AXI4 port.
class _Cpu extends BridgeModule {
  _Cpu(HarborFabricKind kind, String name, {bool full = false})
    : super('HardResetCpu_${kind.name}${full ? '_full' : ''}', name: name) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final PairInterface intf = switch (kind) {
      HarborFabricKind.wishbone => WishboneInterface(
        const WishboneConfig(addressWidth: 32, dataWidth: 32, useErr: true),
      ),
      HarborFabricKind.axi4 when full => Axi4Interface(
        addressWidth: 32,
        dataWidth: 32,
        idWidth: 2,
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
      if (full && !_axiPins.contains(e.key)) {
        final tie = switch (e.key) {
          'AWSIZE' || 'ARSIZE' => 2,
          'AWBURST' || 'ARBURST' || 'WLAST' => 1,
          _ => 0,
        };
        e.value <= Const(tie, width: w);
        continue;
      }
      e.value <= addInput('p_${e.key}', Logic(width: w), width: w);
    }
    for (final e in i.getPorts([PairDirection.fromConsumer]).entries) {
      addOutput('p_${e.key}', width: e.value.width) <= e.value;
    }
    final count = Logic(name: 'count_r', width: 16);
    Sequential(input('clk'), reset: input('reset'), [count < count + 1]);
    addOutput('p_count', width: 16) <= count;
  }

  void pullUp(HarborSoC soc) {
    for (final n in [...inputs.keys, ...outputs.keys]) {
      if (!n.startsWith('p_')) continue;
      soc.pullUpPort(port(n), newPortName: '${name}_${n.substring(2)}');
    }
  }
}

/// A slave that reads back the address, after [delay] clocks.
class _Slave extends BridgeModule with HarborDeviceTreeNodeProvider {
  final int base;

  _Slave(HarborFabricKind kind, this.base, int delay, String name)
    : super('HardResetSlave_${kind.name}_$delay', name: name) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: kind,
      addressWidth: 32,
      dataWidth: 32,
      clk: input('clk'),
      reset: input('reset'),
    );
    final wait = Logic(name: 'wait', width: 10);
    final busy = bus.stb & ~bus.ack;
    Sequential(input('clk'), reset: bus.reset, [
      wait < mux(busy, wait + 1, Const(0, width: 10)),
      bus.ack < (busy & wait.gte(delay)),
      bus.dataOut < bus.addr,
    ]);
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,hard-reset-slave'],
    reg: BusAddressRange(base, 0x1000),
  );
}

/// A Wishbone master that crosses to the fabric clock in its own module.
class _Crossed extends BridgeModule {
  _Crossed() : super('HardResetCrossed', name: 'crossed') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final m = BusMasterPort.create(
      module: this,
      name: 'm',
      kind: HarborFabricKind.wishbone,
      addressWidth: 32,
      dataWidth: 32,
      clk: input('clk'),
      reset: input('reset'),
      useErr: true,
      fabricClock: BusSlavePort.fabricClockInputs(this, cross: true),
    );
    m.addr <= Const(0, width: 32);
    m.dataOut <= Const(0, width: 32);
    m.stb <= Const(0);
    m.we <= Const(0);
    m.sel <= Const(0xf, width: 4);
  }
}

/// A TileLink master with the B, C and E channels.
class _TlcCpu extends BridgeModule {
  _TlcCpu() : super('HardResetTlcCpu', name: 'tlc') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    addInterface(
      TileLinkInterface(
        const TileLinkConfig(addressWidth: 32, dataWidth: 32, withBCE: true),
      ),
      name: 'dataBus',
      role: PairRole.provider,
    );
  }
}

class _OwnClockCpu extends _Cpu with HarborOwnClockModule {
  _OwnClockCpu() : super(HarborFabricKind.wishbone, 'own');

  @override
  bool get ownClock => true;
}

HarborSoC _newSoc(
  HarborFabricKind kind, {
  bool softReset = true,
  Logic? resetRequest,
}) => HarborSoC(
  name: 'HardResetSoc',
  compatible: 'test,hard-reset',
  fabricKind: kind,
  softReset: softReset,
  resetRequest: resetRequest,
  target: const HarborSimTarget(frequency: 50000000),
  clocks: [
    HarborClockConfig.fixed(
      name: 'sys',
      frequency: 50000000,
      sourceFrequency: 50000000,
      isPrimary: true,
    ),
  ],
);

// The SystemVerilog of a small SoC with one master on [source], or on the
// default when [source] is null.
Future<String> _sv(
  HarborFabricKind kind,
  HarborMasterResetSource? source, {
  bool softReset = true,
}) async {
  final soc = _newSoc(kind, softReset: softReset);
  final cpu = _Cpu(kind, 'cpu', full: kind == HarborFabricKind.axi4);
  if (source == null) {
    soc.addMaster(cpu);
  } else {
    soc.addMaster(cpu, resetSource: source);
  }
  soc.addPeripheral(_Slave(kind, _echo, 0, 'echo'));
  if (softReset) {
    soc.addResetController(
      HarborResetController(baseAddress: _reset, fabricKind: kind),
    );
  }
  cpu.pullUp(soc);
  soc.buildFabric();
  await soc.build();
  final sv = SynthBuilder(
    soc,
    SystemVerilogSynthesizer(),
  ).getSynthFileContents().map((f) => f.contents).join('\n');
  await Simulator.reset();
  return sv;
}

// The signals that can change [from], through every module on the way.
Set<Logic> _cone(Logic from) {
  final seen = <Logic>{};
  final todo = [from];
  while (todo.isNotEmpty) {
    final l = todo.removeLast();
    if (!seen.add(l)) continue;
    final src = l.srcConnection;
    if (src != null) {
      todo.add(src);
    } else if (l.isOutput && l.parentModule != null) {
      todo.addAll(l.parentModule!.inputs.values);
    }
  }
  return seen;
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final (kind, pipeline, full) in [
    (HarborFabricKind.wishbone, false, false),
    (HarborFabricKind.wishbone, true, false),
    (HarborFabricKind.axi4, false, true),
    (HarborFabricKind.axi4, false, false),
    (HarborFabricKind.tilelink, false, false),
  ]) {
    final port = kind != HarborFabricKind.axi4
        ? ''
        : full
        ? ' full'
        : ' lite';
    final tag = pipeline ? ' with a register stage' : '';
    test(
      '${kind.name}: a hard$port master$tag lives through a soft reset',
      () async {
        final soc = _newSoc(kind);
        final dbg = soc.addMaster(
          _Cpu(kind, 'dbg', full: full),
          pipeline: pipeline,
          resetSource: HarborMasterResetSource.hard,
        );
        final cpu = soc.addMaster(_Cpu(kind, 'cpu'));
        soc.addPeripheral(_Slave(kind, _echo, 0, 'echo'));
        soc.addPeripheral(_Slave(kind, _slow, 600, 'slow'));
        // A shared Wishbone bus is busy with the slow read, so the soft reset
        // comes from the debug input of the controller.
        final debug = Logic(name: 'debug')..inject(0);
        final rc = soc.addResetController(
          HarborResetController(baseAddress: _reset, fabricKind: kind),
          debug: soc.addInput('debug_reset', debug),
        );
        dbg.pullUp(soc);
        cpu.pullUp(soc);
        soc.buildFabric();
        expect(
          soc.subModules.map((m) => m.name),
          allOf(
            contains('dbg_reset_guard'),
            isNot(contains('cpu_reset_guard')),
          ),
        );

        final clk = SimpleClockGenerator(10).clk;
        final reset = Logic(name: 'reset')..inject(1);
        soc.input('clk').srcConnection! <= clk;
        soc.input('reset').srcConnection! <= reset;
        final dbgBus = RegBus.attach(soc, clk, name: 'dbg', kind: kind);
        final cpuBus = RegBus.attach(soc, clk, name: 'cpu', kind: kind);
        await soc.build();
        dbgBus.idle();
        cpuBus.idle();
        Simulator.setMaxSimTime(4000000);
        unawaited(Simulator.run());
        for (var i = 0; i < 8; i++) {
          await clk.nextPosedge;
        }
        reset.inject(0);
        for (var i = 0; i < 300; i++) {
          await clk.nextPosedge;
        }

        int count(String m) => soc.output('${m}_count').value.toInt();
        expect(await dbgBus.read(_echo + 0x40), 0x40);

        var dbgDropped = false;
        var cpuReset = false;
        var last = count('dbg');
        final watch = clk.posedge.listen((_) {
          final now = count('dbg');
          if (now != (last + 1) & 0xffff) dbgDropped = true;
          last = now;
          if (count('cpu') == 0) cpuReset = true;
        });

        final slowRead = dbgBus.access(_slow + 0x10, write: false);
        for (var i = 0; i < 20; i++) {
          await clk.nextPosedge;
        }
        await clk.nextNegedge;
        debug.inject(1);
        for (var i = 0; i < 4; i++) {
          await clk.nextPosedge;
        }
        await clk.nextNegedge;
        debug.inject(0);
        final r = await slowRead;
        expect(r.err, isTrue);
        for (var i = 0; i < 400; i++) {
          await clk.nextPosedge;
        }
        await watch.cancel();
        expect(rc.systemReset.value.toInt(), 0);
        expect(dbgDropped, isFalse);
        expect(cpuReset, isTrue);

        final after = await dbgBus.access(_echo + 0x44, write: false);
        expect(after.err, isFalse);
        expect(after.data, 0x44);
        expect(await cpuBus.read(_echo + 0x48), 0x48);
        await Simulator.endSimulation();
      },
    );
  }

  test('no reset source gives the same SystemVerilog as system', () async {
    final none = await _sv(HarborFabricKind.wishbone, null);
    final system = await _sv(
      HarborFabricKind.wishbone,
      HarborMasterResetSource.system,
    );
    expect(system, none);
    expect(none, isNot(contains('reset_guard')));
  });

  test('hard with no soft reset builds no guard', () async {
    final system = await _sv(
      HarborFabricKind.axi4,
      HarborMasterResetSource.system,
      softReset: false,
    );
    final hard = await _sv(
      HarborFabricKind.axi4,
      HarborMasterResetSource.hard,
      softReset: false,
    );
    expect(hard, system);
  });

  test(
    'a hard master lives through a reset request and a watchdog reset',
    () async {
      const kind = HarborFabricKind.wishbone;
      final request = Logic(name: 'request');
      final soc = _newSoc(kind, resetRequest: request);
      soc.createPort('soc_reset_req', PortDirection.input);
      request <= soc.input('soc_reset_req');
      final dbg = soc.addMaster(
        _Cpu(kind, 'dbg'),
        resetSource: HarborMasterResetSource.hard,
      );
      final cpu = soc.addMaster(_Cpu(kind, 'cpu'));
      soc.addPeripheral(_Slave(kind, _echo, 0, 'echo'));
      soc.addPeripheral(_Slave(kind, _slow, 600, 'slow'));
      final wdt = soc.addPeripheral(
        HarborWatchdog(baseAddress: _wdog, fabricKind: kind),
      );
      final rc = soc.addResetController(
        HarborResetController(baseAddress: _reset, fabricKind: kind),
        watchdog: wdt.resetOut,
      );
      dbg.pullUp(soc);
      cpu.pullUp(soc);
      soc.buildFabric();

      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset')..inject(1);
      final go = Logic(name: 'go')..inject(0);
      soc.input('clk').srcConnection! <= clk;
      soc.input('reset').srcConnection! <= reset;
      soc.input('soc_reset_req').srcConnection! <= go;
      final dbgBus = RegBus.attach(soc, clk, name: 'dbg', kind: kind);
      final cpuBus = RegBus.attach(soc, clk, name: 'cpu', kind: kind);
      await soc.build();

      // Only the pin reaches the hard master. The fabric side of its guard
      // takes the reset request and the watchdog.
      final guard = soc.subModules.singleWhere(
        (s) => s.name == 'dbg_reset_guard',
      );
      final hard = _cone(dbg.input('reset'));
      final fabric = _cone(guard.input('fabric_reset'));
      for (final c in [hard, _cone(guard.input('reset'))]) {
        expect(c, contains(soc.input('reset')));
        expect(c, isNot(contains(soc.input('soc_reset_req'))));
        expect(c, isNot(contains(wdt.resetOut)));
      }
      expect(fabric, contains(soc.input('soc_reset_req')));
      expect(fabric, contains(wdt.resetOut));

      dbgBus.idle();
      cpuBus.idle();
      Simulator.setMaxSimTime(8000000);
      unawaited(Simulator.run());
      for (var i = 0; i < 8; i++) {
        await clk.nextPosedge;
      }
      reset.inject(0);
      for (var i = 0; i < 300; i++) {
        await clk.nextPosedge;
      }

      int count(String m) => soc.output('${m}_count').value.toInt();
      expect(await dbgBus.read(_echo + 0x40), 0x40);

      var dbgDropped = false;
      var cpuReset = false;
      var held = 0;
      var last = count('dbg');
      final watch = clk.posedge.listen((_) {
        final now = count('dbg');
        if (now != (last + 1) & 0xffff) dbgDropped = true;
        last = now;
        if (count('cpu') == 0) cpuReset = true;
        if (rc.systemReset.value.toInt() == 1) held++;
      });

      final slowRead = dbgBus.access(_slow + 0x10, write: false);
      for (var i = 0; i < 20; i++) {
        await clk.nextPosedge;
      }
      await clk.nextNegedge;
      go.inject(1);
      await clk.nextNegedge;
      go.inject(0);
      final r = await slowRead;
      expect(r.err, isTrue);
      for (var i = 0; i < HarborSoC.resetRequestHoldCycles + 200; i++) {
        await clk.nextPosedge;
      }
      expect(dbgDropped, isFalse);
      expect(cpuReset, isTrue);
      expect(await dbgBus.read(_echo + 0x44), 0x44);
      expect(await cpuBus.read(_echo + 0x48), 0x48);

      cpuReset = false;
      held = 0;
      await cpuBus.write(_wdog + 0x10, 200);
      await cpuBus.write(_wdog + 0x00, 0x03);
      for (var i = 0; i < 900; i++) {
        await clk.nextPosedge;
      }
      await watch.cancel();
      expect(held, greaterThan(0));
      expect(rc.systemReset.value.toInt(), 0);
      expect(dbgDropped, isFalse);
      expect(cpuReset, isTrue);
      expect(await dbgBus.read(_echo + 0x4c), 0x4c);
      await Simulator.endSimulation();
    },
  );

  test('hard with a reset request and no soft reset builds a guard', () {
    const kind = HarborFabricKind.axi4;
    final request = Logic(name: 'request');
    final soc = _newSoc(kind, softReset: false, resetRequest: request);
    soc.createPort('soc_reset_req', PortDirection.input);
    request <= soc.input('soc_reset_req');
    soc
        .addMaster(
          _Cpu(kind, 'cpu', full: true),
          resetSource: HarborMasterResetSource.hard,
        )
        .pullUp(soc);
    soc.addPeripheral(_Slave(kind, _echo, 0, 'echo'));
    soc.buildFabric();
    expect(soc.subModules.map((m) => m.name), contains('cpu_reset_guard'));
  });

  test('hard on a TileLink master with a B channel throws', () {
    const kind = HarborFabricKind.tilelink;
    final soc = _newSoc(kind);
    final m = _TlcCpu();
    expect(
      () => soc.addMaster(m, resetSource: HarborMasterResetSource.hard),
      throwsArgumentError,
    );
  });

  test('a hard master on another domain takes the hard resets', () {
    const kind = HarborFabricKind.wishbone;
    final soc = HarborSoC(
      name: 'HardResetDomainSoc',
      compatible: 'test,hard-reset-domain',
      fabricKind: kind,
      fabricClockDomain: 'bus',
      softReset: true,
      target: const HarborSimTarget(frequency: 50000000),
      clocks: [
        HarborClockConfig.fixed(
          name: 'core',
          frequency: 50000000,
          sourceFrequency: 50000000,
          isPrimary: true,
        ),
        HarborClockConfig.fixed(
          name: 'bus',
          frequency: 30000000,
          sourceFrequency: 50000000,
        ),
      ],
    );
    final m = soc.addMaster(
      _Crossed(),
      busInterfaceName: 'm',
      clockDomainName: 'core',
      resetSource: HarborMasterResetSource.hard,
    );
    soc.addPeripheral(_Slave(kind, _echo, 0, 'echo'));
    soc.addResetController(
      HarborResetController(baseAddress: _reset, fabricKind: kind),
    );
    soc.buildFabric();
    final bus = soc.clockDomain('bus')!;
    final reset = m.input('reset').srcConnection!;
    final fabricReset = m.input(BusSlavePort.fabricResetPort).srcConnection!;
    expect(reset.srcConnections, [soc.pinResetOf('core')]);
    expect(fabricReset.srcConnections, [soc.pinResetOf('bus')]);
    final guard = soc.subModules.singleWhere(
      (s) => s.name == 'crossed_reset_guard',
    );
    expect(guard.input('clk').srcConnection!.srcConnections, [bus.clk]);
    expect(guard.input('fabric_reset').srcConnection!.srcConnections, [
      bus.reset,
    ]);
    expect(
      guard.input('reset').srcConnection!.srcConnections,
      fabricReset.srcConnections,
    );
  });

  test('hard on an ownClock master throws', () {
    final soc = _newSoc(HarborFabricKind.wishbone);
    expect(
      () => soc.addMaster(
        _OwnClockCpu(),
        resetSource: HarborMasterResetSource.hard,
      ),
      throwsArgumentError,
    );
  });

  test('hard on an AXI4-Lite master builds a lite guard', () {
    const kind = HarborFabricKind.axi4;
    final soc = _newSoc(kind);
    soc
        .addMaster(_Cpu(kind, 'cpu'), resetSource: HarborMasterResetSource.hard)
        .pullUp(soc);
    soc.addPeripheral(_Slave(kind, _echo, 0, 'echo'));
    soc.addResetController(
      HarborResetController(baseAddress: _reset, fabricKind: kind),
    );
    soc.buildFabric();
    final guard = soc.subModules.singleWhere(
      (s) => s.name == 'cpu_reset_guard',
    );
    expect(guard, isA<HarborAxi4LiteMasterGuard>());
    expect((guard as HarborAxi4LiteMasterGuard).down, isA<Axi4LiteInterface>());
  });

  test('hard on an AXI4-Lite master with no soft reset is legal', () {
    const kind = HarborFabricKind.axi4;
    final soc = _newSoc(kind, softReset: false);
    soc
        .addMaster(_Cpu(kind, 'cpu'), resetSource: HarborMasterResetSource.hard)
        .pullUp(soc);
    soc.addPeripheral(_Slave(kind, _echo, 0, 'echo'));
    soc.buildFabric();
    expect(
      soc.subModules.map((m) => m.name),
      isNot(contains('cpu_reset_guard')),
    );
  });

  test('a hard master that is also a system peripheral throws', () {
    const kind = HarborFabricKind.wishbone;
    final soc = _newSoc(kind);
    final s = _Slave(kind, _echo, 0, 'echo');
    soc.addPeripheral(s);
    expect(
      () => soc.addMaster(
        s,
        busInterfaceName: 'bus',
        resetSource: HarborMasterResetSource.hard,
      ),
      throwsArgumentError,
    );
  });
}
