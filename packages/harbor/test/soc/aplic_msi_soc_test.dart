// An APLIC in MSI mode and an IMSIC in a HarborSoC. Wired interrupts must
// reach the IMSIC files of harts in group 0 and group 1 through the fabric.

import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

const aplicBase = 0x0C000000;
const sDomain = 0x4000;
const simTimeout = Timeout(Duration(minutes: 4));

class _Cpu extends BridgeModule {
  _Cpu(HarborFabricKind kind)
    : super('AplicMsiSocCpu_${kind.name}', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final PairInterface intf = switch (kind) {
      HarborFabricKind.wishbone => WishboneInterface(
        WishboneConfig(addressWidth: 32, dataWidth: 32, useErr: true),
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

/// A device whose `interrupt` output is a flop on its own clock that follows
/// the `fire` input.
class _IrqDevice extends BridgeModule with HarborDeviceTreeNodeProvider {
  _IrqDevice(HarborFabricKind kind)
    : super('AplicMsiIrqDevice_${kind.name}', name: 'irqdev') {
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
      fabricClock: BusSlavePort.fabricClockInputs(this, cross: true),
    );
    Sequential(input('clk'), reset: bus.reset, [
      bus.ack < (bus.stb & ~bus.ack),
      bus.dataOut < 0,
    ]);
    final fire = addInput('fire', Logic());
    final q = Logic(name: 'irq_q');
    Sequential(input('clk'), reset: input('reset'), [q < fire]);
    addOutput('interrupt') <= q;
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,irqdev'],
    reg: BusAddressRange(0x10005000, 0x1000),
  );
}

class _Soc {
  final HarborSoC soc;
  final HarborImsic imsic;
  final HarborAplic aplic;
  final Logic clk;
  final RegBus bus;
  final List<Logic> src;
  final Map<String, Logic> csr;
  final Logic? fire;
  final HarborInterruptRouting routing;

  _Soc(
    this.soc,
    this.imsic,
    this.aplic,
    this.clk,
    this.bus,
    this.src,
    this.csr,
    this.fire,
    this.routing,
  );

  /// With [device], a device on the `dev` clock domain drives the sources
  /// through the SoC. With [aplicDomain], the APLIC is on the `apl` clock
  /// domain and crosses to the fabric clock.
  static Future<_Soc> start({
    HarborFabricKind kind = HarborFabricKind.wishbone,
    bool supervisor = true,
    bool locked = true,
    bool device = false,
    bool aplicDomain = false,
  }) async {
    final soc = HarborSoC(
      name: 'aplic_msi',
      compatible: 'test,aplic-msi',
      fabricKind: kind,
      target: const HarborSimTarget(frequency: 50000000),
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 50000000,
          sourceFrequency: 50000000,
          isPrimary: true,
        ),
        if (device)
          HarborClockConfig.fixed(
            name: 'dev',
            frequency: 30000000,
            sourceFrequency: 50000000,
          ),
        if (aplicDomain)
          HarborClockConfig.fixed(
            name: 'apl',
            frequency: 40000000,
            sourceFrequency: 50000000,
          ),
      ],
    );
    final cpu = soc.addMaster(_Cpu(kind));
    // Two harts in each group, and group 1 at address bit 24.
    final hookup = soc.addImsic(
      harts: 4,
      levels: HarborImsicLevels.supervisorAndMachine,
      sBase: 0x28000000,
      mBase: 0x24000000,
      hartIndexBits: 1,
      groupIndexBits: 1,
      ports: HarborImsicPorts.internal,
      sameClock: true,
    );
    final imsic = hookup.imsic;
    final aplic = soc.addPeripheral(
      HarborAplic(
        baseAddress: aplicBase,
        sources: 8,
        harts: 4,
        delivery: HarborAplicDelivery.msi,
        msi: HarborAplicMsiConfig.forImsic(
          imsic,
          supervisor: supervisor,
          locked: locked,
        ),
        fabricKind: kind,
        crossFabricClock: aplicDomain,
      ),
      clockDomainName: aplicDomain ? 'apl' : null,
    );
    final dev = device
        ? soc.addPeripheral(_IrqDevice(kind), clockDomainName: 'dev')
        : null;
    if (dev != null) soc.exposePin(dev, 'fire');
    final routing = HarborInterruptRouting.forSoC(soc)!;
    expect(routing.imsic, same(imsic));
    routing.addMsiMaster(soc);
    cpu.pullUp(soc);
    soc.buildFabric();
    if (dev != null) {
      routing.connectSoCSources(soc);
      // The line crosses from the dev clock through the sync flops.
      final n = routing.sourceIndexOf(dev.name)!;
      expect(
        aplic.input('src_irq_$n').srcConnection!.srcConnection,
        isNot(same(dev.output('interrupt'))),
      );
    }

    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset')..inject(1);
    soc.input('clk').srcConnection! <= clk;
    soc.input('reset').srcConnection! <= reset;
    if (device)
      soc.input('dev_clk').srcConnection! <= SimpleClockGenerator(14).clk;
    if (aplicDomain) {
      soc.input('apl_clk').srcConnection! <= SimpleClockGenerator(12).clk;
    }
    final csr = <String, Logic>{};
    for (final h in hookup.harts) {
      for (final (port, net) in [
        ('req_valid', h.reqValid),
        ('req_level', h.reqLevel),
        ('req_op', h.reqOp),
        ('req_isel', h.reqIsel),
        ('req_wdata', h.reqWdata),
        ('resp_ready', h.respReady),
        ('core_reset', h.coreReset),
      ]) {
        final key = 'csr${h.hart}_$port';
        final l = Logic(name: 'drv_$key', width: net.width);
        net <= l;
        l.inject(port == 'resp_ready' ? 1 : 0);
        csr[key] = l;
      }
    }
    final src = [for (var i = 0; i < 8; i++) Logic(name: 'drv_src_$i')];
    Logic? fire;
    if (dev == null) {
      for (var i = 0; i < 8; i++) {
        aplic.input('src_irq_$i').srcConnection! <= src[i];
        src[i].inject(0);
      }
    } else {
      fire = Logic(name: 'drv_fire')..inject(0);
      soc.input('irqdev_fire').srcConnection! <= fire;
    }
    final bus = RegBus.attach(soc, clk, name: 'cpu', kind: kind);
    await soc.build();

    bus.idle();
    Simulator.setMaxSimTime(4000000);
    unawaited(Simulator.run());
    final s = _Soc(soc, imsic, aplic, clk, bus, src, csr, fire, routing);
    await s.cycles(8);
    reset.inject(0);
    await s.cycles(12);
    return s;
  }

  Future<void> cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  Future<void> write(int off, int v) async {
    expect(
      (await bus.access(aplicBase + off, write: true, data: v)).err,
      isFalse,
    );
  }

  int eip(int hart, String level) => imsic.signals
      .singleWhere((s) => s.name == 'h${hart}_${level}_eip_0')
      .value
      .toInt();

  int get errors => soc.output('aplic_msi_error_count').value.toInt();

  // Writes [v] to the IMSIC register [isel] of [hart] by its CSR port.
  Future<void> csrWrite(
    int hart,
    int isel,
    int v, {
    bool machine = false,
  }) async {
    void set(String p, int x) => csr['csr${hart}_$p']!.inject(x);
    set('req_level', machine ? 1 : 0);
    set('req_op', HarborImsicCsrOp.write.code);
    set('req_isel', isel);
    set('req_wdata', v);
    set('req_valid', 1);
    for (var i = 0; ; i++) {
      expect(i, lessThan(100));
      await clk.nextNegedge;
      final ready = imsic.output('csr${hart}_req_ready').value.toInt() == 1;
      await clk.nextPosedge;
      if (ready) break;
    }
    set('req_valid', 0);
    await cycles(8);
  }

  Future<void> end() async {
    await clk.nextPosedge;
    await Simulator.endSimulation();
  }
}

// Delegates sources 1 and 2 to the supervisor domain and sends them to hart
// 3 (group 1) at identity 5 and hart 2 at identity 7.
Future<void> supervisorSources(_Soc s) async {
  await s.csrWrite(3, 0x70, 1);
  await s.csrWrite(3, 0xC0, 1 << 5);
  await s.write(4 * 1, 0x400);
  await s.write(4 * 2, 0x400);
  await s.write(sDomain + 0x0000, 0x100);
  await s.write(sDomain + 4 * 1, 4);
  await s.write(sDomain + 0x3000 + 4 * 1, (3 << 18) | 5);
  await s.write(sDomain + 0x1EDC, 1);
  await s.write(sDomain + 4 * 2, 6);
  await s.write(sDomain + 0x3000 + 4 * 2, (2 << 18) | 7);
  await s.write(sDomain + 0x1EDC, 2);
  expect(s.imsic.seip.value.toInt(), 0);
}

Future<void> expectSupervisorFiles(_Soc s) async {
  expect(s.eip(3, 's'), 1 << 5);
  expect(s.eip(2, 's'), 1 << 7);
  for (final (h, l) in [(0, 's'), (1, 's'), (0, 'm'), (1, 'm'), (2, 'm')]) {
    expect(s.eip(h, l), 0, reason: 'hart $h level $l');
  }
  expect(s.eip(3, 'm'), 0);
  expect(s.imsic.seip.value.toInt(), 1 << 3);
  expect(s.imsic.ignoredMsiCount.value.toInt(), 0);
  expect(s.errors, 0);
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final kind in HarborFabricKind.values) {
    test(
      'delegated sources reach supervisor files (${kind.name})',
      () async {
        final s = await _Soc.start(kind: kind);
        await supervisorSources(s);
        s.src[1].inject(1);
        s.src[2].inject(1);
        await s.cycles(60);
        await expectSupervisorFiles(s);

        // genmsi of the supervisor domain to hart 0.
        await s.write(sDomain + 0x3000, (0 << 18) | 9);
        await s.cycles(30);
        expect(s.eip(0, 's'), 1 << 9);
        await s.end();
      },
      timeout: simTimeout,
    );
  }

  test('the APLIC on its own clock crosses to the fabric', () async {
    final s = await _Soc.start(aplicDomain: true);
    await supervisorSources(s);
    s.src[1].inject(1);
    s.src[2].inject(1);
    await s.cycles(80);
    await expectSupervisorFiles(s);
    await s.end();
  }, timeout: simTimeout);

  test('a device on another clock reaches the IMSIC', () async {
    final s = await _Soc.start(device: true);
    final n = s.routing.sourceIndexOf('irqdev')!;
    await s.csrWrite(1, 0x70, 1);
    await s.csrWrite(1, 0xC0, 1 << 6);
    await s.write(4 * n, 0x400);
    await s.write(sDomain + 0x0000, 0x100);
    await s.write(sDomain + 4 * n, 4);
    await s.write(sDomain + 0x3000 + 4 * n, (1 << 18) | 6);
    await s.write(sDomain + 0x1EDC, n);
    s.fire!.inject(1);
    await s.cycles(60);
    expect(s.eip(1, 's'), 1 << 6);
    expect(s.imsic.seip.value.toInt(), 1 << 1);
    await s.end();
  }, timeout: simTimeout);

  test('a machine domain sends to the machine files', () async {
    final s = await _Soc.start(supervisor: false);
    await s.csrWrite(1, 0x70, 1, machine: true);
    await s.csrWrite(1, 0xC0, 1 << 4, machine: true);
    await s.write(0x0000, 0x100);
    await s.write(4 * 3, 6);
    await s.write(0x3000 + 4 * 3, (1 << 18) | 4);
    await s.write(0x1EDC, 3);
    s.src[3].inject(1);
    await s.cycles(60);
    expect(s.eip(1, 'm'), 1 << 4);
    expect(s.eip(1, 's'), 0);
    expect(s.imsic.meip!.value.toInt(), 1 << 1);
    expect(s.imsic.seip.value.toInt(), 0);
    await s.end();
  }, timeout: simTimeout);

  test('an MSI outside the IMSIC is a counted bus error', () async {
    final s = await _Soc.start(locked: false);
    // RAM or another slave is not an IMSIC file, so the MSI channel does
    // not reach it.
    await s.write(0x1BC0, 0x0C000);
    await s.write(0x0000, 0x100);
    await s.write(4 * 1, 1);
    await s.write(0x3000 + 4 * 1, 3);
    await s.write(0x1EDC, 1);
    await s.write(0x1CDC, 1);
    await s.cycles(60);
    expect(s.errors, 1);
    expect(s.aplic.msiErrorCount!.value.toInt(), 1);
    // The next MSI after the error still goes out.
    await s.write(0x1BC0, 0x24000);
    await s.write(0x1CDC, 1);
    await s.cycles(60);
    expect(s.eip(0, 'm'), 1 << 3);
    expect(s.errors, 1);
    await s.end();
  }, timeout: simTimeout);
}
