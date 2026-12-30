// The APLIC in MSI delivery mode, with a model slave on the MSI port.

import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

const domaincfg = 0x0000;
const mmsiaddrcfg = 0x1BC0;
const mmsiaddrcfgh = 0x1BC4;
const smsiaddrcfg = 0x1BC8;
const smsiaddrcfgh = 0x1BCC;
const setip = 0x1C00;
const setipnum = 0x1CDC;
const inClrip = 0x1D00;
const clripnum = 0x1DDC;
const setie = 0x1E00;
const setienum = 0x1EDC;
const clrie = 0x1F00;
const setipnumLe = 0x2000;
const genmsi = 0x3000;

/// The offset of the supervisor domain.
const sDomain = 0x4000;

const simTimeout = Timeout(Duration(minutes: 3));

int sourcecfg(int i) => 4 * i;
int target(int i) => 0x3000 + 4 * i;
int targetValue(int hart, int eiid) => (hart << 18) | eiid;

HarborAplicMsiConfig config({bool supervisor = false, bool locked = true}) =>
    HarborAplicMsiConfig(
      basePpn: 0x24000,
      lhxw: 1,
      hhxw: 1,
      hhxs: 0,
      sBasePpn: supervisor ? 0x28000 : null,
      sMsiParentLabel: supervisor ? 'imsic_s' : null,
      eiidBits: 6,
      locked: locked,
      msiParentLabel: 'imsic_m',
    );

class Bench {
  final HarborAplic dut;
  final Logic clk;
  final Logic reset = Logic(name: 'reset');
  final Logic systemReset = Logic(name: 'system_reset');
  final RegBus bus;
  final List<Logic> src;
  final Map<String, Logic> msiIn;

  /// The MSI writes that the model slave took: address and data.
  final writes = <(int, int)>[];

  /// The posedge count at the first cycle of each MSI request.
  final starts = <int>[];

  /// Cycles the model slave waits before its ack.
  int ackDelay = 0;

  /// The model slave ends each write with ERR.
  bool error = false;

  /// The model slave ends each write of this data with ERR.
  int? errorData;

  int cycle = 0;

  Bench._(this.dut, this.clk, this.bus, this.src, this.msiIn);

  static Future<Bench> start({
    HarborAplicMsiConfig? msi,
    int sources = 8,
    int harts = 4,
    HarborFabricKind kind = HarborFabricKind.wishbone,
  }) async {
    final dut = HarborAplic(
      baseAddress: 0x0C000000,
      sources: sources,
      harts: harts,
      delivery: HarborAplicDelivery.msi,
      msi: msi ?? config(),
      fabricKind: kind,
    );
    final clk = SimpleClockGenerator(10).clk;
    final bus = RegBus.attach(dut, clk, kind: kind);
    final src = [for (var i = 0; i < sources; i++) Logic(name: 'drv_src_$i')];
    for (var i = 0; i < sources; i++) {
      dut.input('src_irq_$i').srcConnection! <= src[i];
    }
    final msiIn = <String, Logic>{};
    for (final e in dut.inputs.entries) {
      if (!e.key.startsWith('msi_')) continue;
      final l = Logic(name: 'drv_${e.key}', width: e.value.width);
      dut.input(e.key).srcConnection! <= l;
      msiIn[e.key.substring(4)] = l;
    }
    final b = Bench._(dut, clk, bus, src, msiIn);
    b.reset.inject(1);
    b.systemReset.inject(1);
    dut.input('clk').srcConnection! <= clk;
    dut.input('reset').srcConnection! <= b.reset;
    for (final p in dut.systemResetInputs) {
      dut.input(p).srcConnection! <= b.systemReset;
    }
    await dut.build();
    bus.idle();
    for (final s in src) {
      s.inject(0);
    }
    for (final l in msiIn.values) {
      l.inject(0);
    }
    Simulator.setMaxSimTime(2000000);
    unawaited(Simulator.run());
    clk.posedge.listen((_) => b.cycle++);
    if (kind == HarborFabricKind.wishbone) unawaited(b._serve());
    await b.cycles(4);
    b.reset.inject(0);
    b.systemReset.inject(0);
    await b.cycles(2);
    return b;
  }

  bool _high(String port) {
    final v = dut.output('msi_$port').value;
    return v.isValid && v.toInt() == 1;
  }

  // A Wishbone slave that takes one write at a time.
  Future<void> _serve() async {
    var wait = -1;
    var seen = false;
    while (Simulator.simulationHasEnded == false) {
      await clk.nextNegedge;
      if (msiIn['ACK']!.value.toInt() == 1 ||
          msiIn['ERR']!.value.toInt() == 1) {
        msiIn['ACK']!.inject(0);
        msiIn['ERR']!.inject(0);
        seen = false;
        continue;
      }
      if (!_high('STB') || !_high('CYC')) continue;
      if (!seen) {
        seen = true;
        starts.add(cycle);
        wait = ackDelay;
      }
      if (wait > 0) {
        wait--;
        continue;
      }
      final data = dut.output('msi_DAT_MOSI').value.toInt();
      final err = error || data == errorData;
      if (!err) writes.add((dut.output('msi_ADR').value.toInt(), data));
      expect(dut.output('msi_WE').value.toInt(), 1);
      expect(dut.output('msi_SEL').value.toInt(), 0xF);
      msiIn[err ? 'ERR' : 'ACK']!.inject(1);
    }
  }

  Future<void> cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  Future<void> write(int off, int v) => bus.write(off, v);
  Future<int> read(int off) => bus.read(off);

  /// Makes source [i] active in [mode], enabled, with [hart] and [eiid], in
  /// the domain at [domain].
  Future<void> source(
    int i,
    int mode,
    int hart,
    int eiid, {
    int domain = 0,
  }) async {
    await write(domain + sourcecfg(i), mode);
    await write(domain + target(i), targetValue(hart, eiid));
    await write(domain + setienum, i);
  }

  Logic signal(String name) => dut.signals.singleWhere((s) => s.name == name);

  int get errors => dut.msiErrorCount!.value.toInt();

  Future<void> end() async {
    await clk.nextPosedge;
    await Simulator.endSimulation();
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  group('build', () {
    test('MSI mode has no IDC and a 16 KiB region for each domain', () {
      final a = HarborAplic(
        baseAddress: 0x0C000000,
        sources: 8,
        harts: 2,
        delivery: HarborAplicDelivery.msi,
        msi: config(),
      );
      expect(a.regionSize, 0x4000);
      expect(a.supervisorRange, isNull);
      expect(a.externalInterrupt, isEmpty);
      expect(a.msiBus, isNotNull);
      expect(a.outputs.keys.where((k) => k.startsWith('ext_irq')), isEmpty);
      expect(a.systemResetInputs, isEmpty);
      final direct = HarborAplic(baseAddress: 0x0C000000, sources: 8);
      expect(a.definitionName, isNot(direct.definitionName));
      expect(direct.msiBus, isNull);
      expect(direct.msiErrorCount, isNull);
      final s = HarborAplic(
        baseAddress: 0x0C000000,
        sources: 8,
        harts: 2,
        delivery: HarborAplicDelivery.msi,
        msi: config(supervisor: true, locked: false),
      );
      expect(s.regionSize, 0x8000);
      expect(s.busRange, const BusAddressRange(0x0C000000, 0x8000));
      expect(s.supervisorRange, const BusAddressRange(0x0C004000, 0x4000));
      expect(s.systemResetInputs, [HarborAplic.systemResetPort]);
      expect(s.definitionName, isNot(a.definitionName));
    });

    test('MSI mode needs a config, and direct mode takes none', () {
      expect(
        () => HarborAplic(
          baseAddress: 0x0C000000,
          delivery: HarborAplicDelivery.msi,
        ),
        throwsArgumentError,
      );
      expect(
        () => HarborAplic(baseAddress: 0x0C000000, msi: config()),
        throwsArgumentError,
      );
    });

    test('the config must hold the harts', () {
      expect(
        () => HarborAplic(
          baseAddress: 0x0C000000,
          harts: 8,
          delivery: HarborAplicDelivery.msi,
          msi: config(),
        ),
        throwsRangeError,
      );
      expect(
        () => HarborAplic(
          baseAddress: 0x0C000000,
          delivery: HarborAplicDelivery.msi,
          msi: const HarborAplicMsiConfig(
            basePpn: 0x24000,
            sBasePpn: 0x28000,
            msiParentLabel: 'imsic_m',
          ),
        ),
        throwsArgumentError,
      );
    });

    test('forImsic takes the IMSIC layout', () {
      final imsic = HarborImsic(
        harts: 4,
        sBase: 0x28000000,
        mBase: 0x20000000,
        levels: HarborImsicLevels.supervisorAndMachine,
        hartIndexBits: 1,
        groupIndexBits: 1,
        groupIndexShift: 26,
        guestIndexBits: 2,
        identities: 127,
      );
      final c = HarborAplicMsiConfig.forImsic(imsic);
      expect(c.basePpn, 0x20000);
      expect(c.sBasePpn, 0x28000);
      expect(c.lhxw, 1);
      expect(c.hhxw, 1);
      expect(c.hhxs, 2);
      expect(c.lhxs, 0);
      expect(c.sLhxs, 2);
      expect(c.eiidBits, 7);
      expect(c.msiParentLabel, 'imsic_m');
      expect(c.sMsiParentLabel, 'imsic_s');
      expect(c.address(1), 0x20001000);
      expect(
        c.address(3, HarborAplicLevel.supervisor),
        0x28000000 | (1 << 26) | (1 << 14),
      );
      expect(c.mismatch(imsic, 4), isNull);
      final m = HarborAplicMsiConfig.forImsic(imsic, supervisor: false);
      expect(m.hasSupervisor, isFalse);
      expect(m.mismatch(imsic, 4), isNull);
      expect(config().mismatch(imsic, 4), isNotNull);
      // The root domain needs machine files.
      expect(
        () => HarborAplicMsiConfig.forImsic(
          HarborImsic(harts: 4, sBase: 0x28000000),
        ),
        throwsArgumentError,
      );
    });

    test('forImsic needs a group shift of 24 or more', () {
      final imsic = HarborImsic(
        harts: 4,
        sBase: 0x28000000,
        mBase: 0x24000000,
        levels: HarborImsicLevels.supervisorAndMachine,
        hartIndexBits: 1,
        groupIndexBits: 1,
        groupIndexShift: 16,
      );
      expect(() => HarborAplicMsiConfig.forImsic(imsic), throwsArgumentError);
    });

    test('device tree has a machine root and a supervisor child', () {
      final imsic = HarborImsic(
        harts: 2,
        sBase: 0x28000000,
        mBase: 0x24000000,
        levels: HarborImsicLevels.supervisorAndMachine,
      );
      final aplic = HarborAplic(
        baseAddress: 0x0C000000,
        sources: 8,
        harts: 2,
        delivery: HarborAplicDelivery.msi,
        msi: HarborAplicMsiConfig.forImsic(imsic),
      );
      final dt = aplic.dtNode;
      expect(dt.compatible, ['harbor,aplic', 'riscv,aplic']);
      expect(dt.reg, const BusAddressRange(0x0C004000, 0x4000));
      expect(dt.msiDelivery, isTrue);
      expect(dt.properties['riscv,num-sources'], 7);
      expect(aplic.extraDtNodes.single.reg.start, 0x0C000000);
      final dts = HarborDeviceTreeGenerator(
        model: 'Test SoC',
        compatible: 'test,soc-v1',
        cpus: [
          HarborCpu(hartId: 0, isa: 'rv64imac'),
          HarborCpu(hartId: 1, isa: 'rv64imac'),
        ],
        peripherals: [imsic, aplic],
        interruptContexts: const [
          HarborInterruptContext.supervisor(0),
          HarborInterruptContext.supervisor(1),
        ],
      ).generate();
      String body(String name) {
        final node = dts.substring(dts.indexOf(name));
        return node.substring(0, node.indexOf('};'));
      }

      final s = body('aplic_s: interrupt-controller@c004000');
      expect(s, contains('compatible = "harbor,aplic", "riscv,aplic";'));
      expect(s, contains('msi-parent = <&imsic_s>;'));
      expect(s, contains('#interrupt-cells = <2>;'));
      expect(s, isNot(contains('interrupts-extended')));
      expect(s, isNot(contains('riscv,children')));
      final m = body('aplic_m: interrupt-controller@c000000');
      expect(m, contains('compatible = "harbor,aplic", "riscv,aplic";'));
      expect(m, contains('interrupt-controller;'));
      expect(m, contains('#interrupt-cells = <2>;'));
      expect(m, contains('msi-parent = <&imsic_m>;'));
      expect(m, contains('riscv,children = <&aplic_s>;'));
      expect(m, contains('riscv,delegation = <&aplic_s 1 7>;'));
      expect(m, isNot(contains('interrupts-extended')));
      expect(dts, contains('interrupt-parent = <&aplic_s>;'));

      final root = HarborAplic(
        baseAddress: 0x0C000000,
        sources: 8,
        harts: 2,
        delivery: HarborAplicDelivery.msi,
        msi: HarborAplicMsiConfig.forImsic(imsic, supervisor: false),
      );
      expect(root.extraDtNodes, isEmpty);
      expect(root.dtNode.reg, const BusAddressRange(0x0C000000, 0x4000));
      expect(
        root.dtNode.properties['msi-parent'],
        isA<HarborDeviceTreeRef>().having((r) => r.label, 'label', 'imsic_m'),
      );
      expect(root.dtNode.properties, isNot(contains('riscv,children')));
    });

    // Firmware sets the D bits from the delegation list, so the list stays
    // when the reset value of the D bits is 0.
    test('device tree without reset delegation keeps the delegation list', () {
      final aplic = HarborAplic(
        baseAddress: 0x0C000000,
        sources: 8,
        harts: 2,
        delivery: HarborAplicDelivery.msi,
        msi: HarborAplicMsiConfig.forImsic(
          HarborImsic(
            harts: 2,
            sBase: 0x28000000,
            mBase: 0x24000000,
            levels: HarborImsicLevels.supervisorAndMachine,
          ),
          resetDelegated: false,
        ),
      );
      final m = aplic.extraDtNodes.single.properties;
      expect((m['riscv,children']! as HarborDeviceTreeRef).label, 'aplic_s');
      final cells = (m['riscv,delegation']! as HarborDeviceTreeCells).cells;
      expect((cells[0] as HarborDeviceTreeRef).label, 'aplic_s');
      expect(cells.skip(1), [1, 7]);
    });
  });

  for (final kind in HarborFabricKind.values) {
    test('register map of the machine domain (${kind.name})', () async {
      final b = await Bench.start(kind: kind);
      expect(await b.read(domaincfg), 0x80000004);
      await b.write(domaincfg, 0x100);
      expect(await b.read(domaincfg), 0x80000104);
      // DM is fixed at 1.
      await b.write(domaincfg, 0);
      expect(await b.read(domaincfg), 0x80000004);

      await b.write(sourcecfg(1), 6);
      expect(await b.read(sourcecfg(1)), 6);
      // Reserved modes become Inactive, and D set clears the register of a
      // leaf domain.
      await b.write(sourcecfg(2), 2);
      expect(await b.read(sourcecfg(2)), 0);
      await b.write(sourcecfg(2), 0x400 | 4);
      expect(await b.read(sourcecfg(2)), 0);
      // Source 8 is not implemented with 8 source inputs.
      await b.write(sourcecfg(8), 4);
      expect(await b.read(sourcecfg(8)), 0);

      // An inactive target reads 0. An active one keeps hart index and EIID.
      await b.write(target(2), 0xFFFFFFFF);
      expect(await b.read(target(2)), 0);
      await b.write(target(1), targetValue(3, 0x3F) | 0x3F000);
      expect(await b.read(target(1)), targetValue(3, 0x3F));

      // A byte write is ignored.
      await b.bus.write(target(1), 0, sel: 0x1);
      expect(await b.read(target(1)), targetValue(3, 0x3F));

      expect(await b.read(mmsiaddrcfg), 0x24000);
      expect(await b.read(mmsiaddrcfgh), 0x80000000 | (1 << 16) | (1 << 12));
      await b.write(mmsiaddrcfg, 0x12345);
      await b.write(mmsiaddrcfgh, 0);
      expect(await b.read(mmsiaddrcfg), 0x24000);
      expect(await b.read(mmsiaddrcfgh) >> 31, 1);
      // No supervisor domain: smsiaddrcfg reads 0.
      expect(await b.read(smsiaddrcfg), 0);
      expect(await b.read(smsiaddrcfgh), 0);
      expect(await b.read(genmsi), 0);
      // No IDC: the words after the targets read 0.
      expect(await b.read(0x3FFC), 0);
      await b.end();
    }, timeout: simTimeout);
  }

  test('a hart index above harts - 1 keeps the old index', () async {
    final b = await Bench.start(harts: 3);
    await b.write(sourcecfg(1), 1);
    await b.write(target(1), targetValue(2, 4));
    await b.write(target(1), targetValue(3, 5));
    expect(await b.read(target(1)), targetValue(2, 5));
    await b.write(target(1), targetValue(0x2000, 6));
    expect(await b.read(target(1)), targetValue(2, 6));
    b.ackDelay = 20;
    await b.write(genmsi, targetValue(1, 1));
    await b.cycles(40);
    await b.write(genmsi, targetValue(3, 2));
    expect(await b.read(genmsi) & ~(1 << 12), targetValue(1, 2));
    await b.end();
  }, timeout: simTimeout);

  test('the supervisor domain takes the delegated sources', () async {
    final b = await Bench.start(msi: config(supervisor: true));
    expect(await b.read(sDomain + domaincfg), 0x80000004);
    expect(await b.read(smsiaddrcfg), 0x28000);
    expect(await b.read(smsiaddrcfgh), 0);
    // The supervisor domain has no MSI address registers.
    for (final r in [mmsiaddrcfg, mmsiaddrcfgh, smsiaddrcfg, smsiaddrcfgh]) {
      expect(await b.read(sDomain + r), 0);
    }

    // Each source starts delegated to the child, with SM Inactive there.
    for (var i = 1; i < 8; i++) {
      expect(await b.read(sourcecfg(i)), 0x400);
      expect(await b.read(sDomain + sourcecfg(i)), 0);
    }
    // A source that is not delegated reads 0 in the child.
    await b.write(sourcecfg(1), 0);
    expect(await b.read(sourcecfg(1)), 0);
    await b.write(sDomain + sourcecfg(1), 4);
    expect(await b.read(sDomain + sourcecfg(1)), 0);
    await b.write(sourcecfg(1), 0x400 | 3);
    expect(await b.read(sourcecfg(1)), 0x400);
    expect(await b.read(sDomain + sourcecfg(1)), 0);
    await b.source(1, 4, 1, 3, domain: sDomain);
    expect(await b.read(sDomain + sourcecfg(1)), 4);
    expect(await b.read(sDomain + target(1)), targetValue(1, 3));
    expect(await b.read(sDomain + setie), 1 << 1);
    // The root domain sees the delegated source as inactive.
    expect(await b.read(target(1)), 0);
    expect(await b.read(setie), 0);
    await b.write(setienum, 1);
    await b.write(target(1), targetValue(2, 9));
    expect(await b.read(sDomain + target(1)), targetValue(1, 3));

    // The machine IE does not hold a supervisor source.
    await b.write(sDomain + domaincfg, 0x100);
    b.src[1].inject(1);
    await b.cycles(8);
    expect(b.writes, [(0x28001000, 3)]);
    expect(await b.read(sDomain + inClrip), 1 << 1);
    expect(await b.read(inClrip), 0);

    // genmsi of the child sends to the supervisor file of group 1.
    await b.write(sDomain + genmsi, targetValue(2, 4));
    await b.cycles(8);
    expect(b.writes.last, (0x28000000 | (1 << 24), 4));
    expect(await b.read(sDomain + genmsi), targetValue(2, 4));

    // Taking the source back makes it inactive in the child, and the root
    // starts with pending and enable at 0.
    await b.write(sDomain + domaincfg, 0);
    await b.write(sDomain + setipnum, 1);
    expect(await b.read(sDomain + setip), 1 << 1);
    await b.write(sourcecfg(1), 1);
    expect(await b.read(sDomain + sourcecfg(1)), 0);
    expect(await b.read(sourcecfg(1)), 1);
    expect(await b.read(setip), 0);
    expect(await b.read(setie), 0);
    await b.write(domaincfg, 0x100);
    await b.write(target(1), targetValue(1, 7));
    await b.write(setienum, 1);
    await b.write(setipnum, 1);
    await b.cycles(8);
    expect(b.writes.last, (0x24001000, 7));
    expect(b.writes, hasLength(3));
    await b.end();
  }, timeout: simTimeout);

  test('a second delegation keeps the state of the child', () async {
    final b = await Bench.start(msi: config(supervisor: true));
    await b.write(sourcecfg(1), 0x400);
    await b.source(1, 4, 1, 3, domain: sDomain);
    await b.write(sDomain + setipnum, 1);
    expect(await b.read(sDomain + setip), 1 << 1);
    // The firmware writes riscv,delegation again.
    await b.write(sourcecfg(1), 0x400);
    expect(await b.read(sourcecfg(1)), 0x400);
    expect(await b.read(sDomain + sourcecfg(1)), 4);
    expect(await b.read(sDomain + setie), 1 << 1);
    expect(await b.read(sDomain + setip), 1 << 1);
    expect(await b.read(sDomain + target(1)), targetValue(1, 3));
    await b.write(sDomain + domaincfg, 0x100);
    await b.cycles(8);
    expect(b.writes, [(0x28001000, 3)]);
    await b.end();
  }, timeout: simTimeout);

  test('without resetDelegated the root owns each source', () async {
    final b = await Bench.start(
      msi: const HarborAplicMsiConfig(
        basePpn: 0x24000,
        lhxw: 1,
        hhxw: 1,
        sBasePpn: 0x28000,
        sMsiParentLabel: 'imsic_s',
        eiidBits: 6,
        msiParentLabel: 'imsic_m',
        resetDelegated: false,
      ),
    );
    expect(await b.read(sourcecfg(1)), 0);
    await b.write(sDomain + sourcecfg(1), 4);
    expect(await b.read(sDomain + sourcecfg(1)), 0);
    await b.write(sourcecfg(1), 4);
    expect(await b.read(sourcecfg(1)), 4);
    await b.end();
  }, timeout: simTimeout);

  test('an unlocked Base PPN is writable until L is set', () async {
    final b = await Bench.start(msi: config(supervisor: true, locked: false));
    expect(await b.read(mmsiaddrcfgh), (1 << 16) | (1 << 12));
    await b.write(mmsiaddrcfg, 0x30000);
    expect(await b.read(mmsiaddrcfg), 0x30000);
    await b.write(smsiaddrcfg, 0x38000);
    expect(await b.read(smsiaddrcfg), 0x38000);
    await b.write(mmsiaddrcfgh, 0x80000000);
    expect(await b.read(mmsiaddrcfgh), 0x80000000 | (1 << 16) | (1 << 12));
    await b.write(mmsiaddrcfg, 0x40000);
    await b.write(smsiaddrcfg, 0x40000);
    await b.write(mmsiaddrcfgh, 0);
    expect(await b.read(mmsiaddrcfg), 0x30000);
    expect(await b.read(smsiaddrcfg), 0x38000);
    expect(await b.read(mmsiaddrcfgh) >> 31, 1);

    // A local reset of the APLIC does not unlock the registers.
    b.reset.inject(1);
    await b.cycles(3);
    b.reset.inject(0);
    await b.cycles(2);
    expect(await b.read(mmsiaddrcfgh) >> 31, 1);
    expect(await b.read(mmsiaddrcfg), 0x30000);

    await b.write(domaincfg, 0x100);
    await b.source(1, 4, 1, 3);
    b.src[1].inject(1);
    await b.cycles(8);
    expect(b.writes, [(0x30001000, 3)]);
    await b.write(sDomain + genmsi, targetValue(1, 2));
    await b.cycles(8);
    expect(b.writes.last, (0x38001000, 2));

    // The system reset unlocks them again.
    b.systemReset.inject(1);
    await b.cycles(3);
    b.systemReset.inject(0);
    await b.cycles(2);
    expect(await b.read(mmsiaddrcfgh) >> 31, 0);
    expect(await b.read(mmsiaddrcfg), 0x24000);
    await b.end();
  }, timeout: simTimeout);

  test('an edge source sends one MSI for each edge', () async {
    final b = await Bench.start();
    await b.write(domaincfg, 0x100);
    // Hart 3 is group 1, hart 1: Base PPN | 1 << 12 | 1, then << 12.
    await b.source(3, 4, 3, 5);
    await b.clk.nextPosedge;
    b.src[3].inject(1);
    final raised = b.cycle;
    await b.cycles(8);
    expect(b.writes, [(0x24000000 | (1 << 24) | (1 << 12), 5)]);
    // Wire edge to the first cycle of the request.
    expect(b.starts.single - raised, 2);
    expect(await b.read(setip), 0);
    // A high level is not a new edge.
    await b.cycles(8);
    expect(b.writes, hasLength(1));
    b.src[3].inject(0);
    await b.cycles(2);
    b.src[3].inject(1);
    await b.cycles(8);
    expect(b.writes, hasLength(2));

    // Edge0 takes the falling edge.
    await b.source(2, 5, 0, 9);
    b.src[2].inject(1);
    await b.cycles(8);
    expect(b.writes, hasLength(2));
    b.src[2].inject(0);
    await b.cycles(8);
    expect(b.writes.last, (0x24000000, 9));
    await b.end();
  }, timeout: simTimeout);

  test('an edge in the cycle of its forward stays pending', () async {
    final b = await Bench.start();
    await b.source(1, 4, 0, 6);
    await b.write(setipnum, 1);
    final start = b.signal('msi_start_src');
    final watch = () async {
      for (var i = 0; i < 100; i++) {
        await b.clk.nextNegedge;
        if (start.value.toInt() == 1) {
          b.src[1].inject(1);
          return true;
        }
      }
      return false;
    }();
    await b.write(domaincfg, 0x100);
    expect(await watch, isTrue);
    await b.cycles(12);
    expect(b.writes, [(0x24000000, 6), (0x24000000, 6)]);
    expect(await b.read(setip), 0);
    await b.end();
  }, timeout: simTimeout);

  test('a level source sends again only after setipnum', () async {
    final b = await Bench.start();
    await b.write(domaincfg, 0x100);
    await b.source(4, 6, 1, 7);
    b.src[4].inject(1);
    await b.cycles(8);
    expect(b.writes, [(0x24001000, 7)]);
    expect(await b.read(inClrip), 1 << 4);
    await b.cycles(8);
    expect(b.writes, hasLength(1));
    // AIA 4.9.2: setipnum sets the pending bit again while the input is high.
    await b.write(setipnum, 4);
    await b.cycles(8);
    expect(b.writes, hasLength(2));
    b.src[4].inject(0);
    await b.cycles(2);
    expect(await b.read(inClrip), 0);
    await b.write(setipnumLe, 4);
    await b.write(setip, 1 << 4);
    await b.cycles(8);
    expect(b.writes, hasLength(2));
    expect(await b.read(setip), 0);
    await b.end();
  }, timeout: simTimeout);

  test('IE and the enable bits hold pending sources', () async {
    final b = await Bench.start();
    await b.write(sourcecfg(1), 1);
    await b.write(target(1), targetValue(0, 2));
    await b.write(setipnum, 1);
    await b.cycles(4);
    expect(await b.read(setip), 1 << 1);
    await b.write(domaincfg, 0x100);
    await b.cycles(4);
    expect(b.writes, isEmpty);
    await b.write(setie, 1 << 1);
    expect(await b.read(setie), 1 << 1);
    await b.cycles(6);
    expect(b.writes, [(0x24000000, 2)]);
    await b.write(clrie, 1 << 1);
    expect(await b.read(setie), 0);
    await b.write(setipnum, 1);
    await b.cycles(6);
    expect(b.writes, hasLength(1));
    await b.write(clripnum, 1);
    expect(await b.read(setip), 0);
    await b.write(setienum, 1);
    await b.cycles(6);
    expect(b.writes, hasLength(1));
    await b.end();
  }, timeout: simTimeout);

  test('Inactive clears pending and enable', () async {
    final b = await Bench.start();
    await b.source(2, 1, 0, 3);
    await b.write(setipnum, 2);
    expect(await b.read(setip), 1 << 2);
    expect(await b.read(setie), 1 << 2);
    await b.write(sourcecfg(2), 0);
    expect(await b.read(setip), 0);
    expect(await b.read(setie), 0);
    await b.write(sourcecfg(2), 1);
    expect(await b.read(setip), 0);
    expect(await b.read(setie), 0);
    await b.write(domaincfg, 0x100);
    await b.cycles(6);
    expect(b.writes, isEmpty);
    await b.end();
  }, timeout: simTimeout);

  test('sources take turns with a slow ack', () async {
    final b = await Bench.start();
    b.ackDelay = 10;
    for (var i = 1; i <= 3; i++) {
      await b.source(i, 1, 0, i);
    }
    await b.write(setip, 0xE);
    // Source 1 is pending again before each of its MSIs ends.
    var storm = true;
    final again = () async {
      while (storm) {
        await b.write(setipnum, 1);
        await b.cycles(2);
      }
    }();
    await b.write(domaincfg, 0x100);
    await b.cycles(80);
    storm = false;
    await again;
    await b.cycles(30);
    final eiids = [for (final w in b.writes) w.$2];
    expect(eiids.take(4), [1, 2, 3, 1]);
    expect(eiids.where((e) => e == 2), hasLength(1));
    expect(eiids.where((e) => e == 3), hasLength(1));
    expect(eiids.skip(3), everyElement(1));
    expect(await b.read(setip), 0);
    await b.end();
  }, timeout: simTimeout);

  test('genmsi sends an MSI with IE clear and shows Busy', () async {
    final b = await Bench.start();
    b.ackDelay = 30;
    await b.write(genmsi, targetValue(2, 11));
    final busy = await b.read(genmsi);
    expect(busy, targetValue(2, 11) | (1 << 12));
    // A write while Busy is ignored.
    await b.write(genmsi, targetValue(1, 1));
    await b.cycles(40);
    expect(await b.read(genmsi), targetValue(2, 11));
    expect(b.writes, [(0x24000000 | (1 << 24), 11)]);
    await b.end();
  }, timeout: simTimeout);

  test('a bus error is counted and genmsi stays Busy', () async {
    final b = await Bench.start();
    b.error = true;
    await b.write(domaincfg, 0x100);
    await b.source(1, 4, 0, 1);
    b.src[1].inject(1);
    await b.cycles(8);
    expect(b.errors, 1);
    // AIA 4.9.3: Busy clears only when the MSI reached the IMSIC, so the
    // APLIC sends the extempore MSI again after an error.
    await b.write(genmsi, targetValue(0, 2));
    await b.cycles(12);
    expect(b.errors, greaterThan(2));
    expect(await b.read(genmsi) >> 12 & 1, 1);
    // A source that fires while genmsi fails still goes out.
    b.error = false;
    b.errorData = 2;
    b.src[1].inject(0);
    await b.cycles(2);
    b.src[1].inject(1);
    await b.cycles(12);
    expect(b.writes, [(0x24000000, 1)]);
    expect(await b.read(genmsi) >> 12 & 1, 1);
    b.errorData = null;
    await b.cycles(6);
    expect(await b.read(genmsi) >> 12 & 1, 0);
    expect(b.writes.last, (0x24000000, 2));
    await b.end();
  }, timeout: simTimeout);
}
