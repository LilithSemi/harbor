// The APLIC in direct delivery mode, with the IDC structures of AIA 4.8.

import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

const domaincfg = 0x0000;
const setip = 0x1C00;
const setipnum = 0x1CDC;
const inClrip = 0x1D00;
const clripnum = 0x1DDC;
const setie = 0x1E00;
const setienum = 0x1EDC;
const clrie = 0x1F00;
const clrienum = 0x1FDC;
const genmsi = 0x3000;

/// The offset of the supervisor domain.
const sDomain = 0x8000;

const simTimeout = Timeout(Duration(minutes: 3));

const edge1 = 4;
const edge0 = 5;
const level1 = 6;
const level0 = 7;

int sourcecfg(int i) => 4 * i;
int target(int i) => 0x3000 + 4 * i;
int targetValue(int hart, int prio) => (hart << 18) | prio;
int idelivery(int h) => 0x4000 + 32 * h;
int iforce(int h) => 0x4004 + 32 * h;
int ithreshold(int h) => 0x4008 + 32 * h;
int topi(int h) => 0x4018 + 32 * h;
int claimi(int h) => 0x401C + 32 * h;
int topiValue(int id, int prio) => (id << 16) | prio;

class Bench {
  final HarborAplic dut;
  final Logic clk;
  final Logic reset = Logic(name: 'reset');
  final RegBus bus;
  final List<Logic> src;

  Bench._(this.dut, this.clk, this.bus, this.src);

  static Future<Bench> start({
    int sources = 8,
    int harts = 2,
    int priorityBits = 8,
    bool supervisor = false,
    bool resetDelegated = true,
    HarborFabricKind kind = HarborFabricKind.wishbone,
  }) async {
    final dut = HarborAplic(
      baseAddress: 0x0C000000,
      sources: sources,
      harts: harts,
      priorityBits: priorityBits,
      direct: HarborAplicDirectConfig(
        supervisor: supervisor,
        resetDelegated: resetDelegated,
      ),
      fabricKind: kind,
    );
    final clk = SimpleClockGenerator(10).clk;
    final bus = RegBus.attach(dut, clk, kind: kind);
    final src = [for (var i = 0; i < sources; i++) Logic(name: 'drv_src_$i')];
    for (var i = 0; i < sources; i++) {
      dut.input('src_irq_$i').srcConnection! <= src[i];
    }
    final b = Bench._(dut, clk, bus, src);
    b.reset.inject(1);
    dut.input('clk').srcConnection! <= clk;
    dut.input('reset').srcConnection! <= b.reset;
    await dut.build();
    bus.idle();
    for (final s in src) {
      s.inject(0);
    }
    Simulator.setMaxSimTime(2000000);
    unawaited(Simulator.run());
    await b.cycles(4);
    b.reset.inject(0);
    await b.cycles(2);
    return b;
  }

  Future<void> cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  Future<void> write(int addr, int data) => bus.write(addr, data);
  Future<int> read(int addr) => bus.read(addr);

  int _bits(Logic? l) {
    final v = l!.value;
    return v.isValid ? v.toInt() : -1;
  }

  int get meip => _bits(dut.meip);
  int get seip => _bits(dut.seip);

  /// Sets source [i] to [mode] in the domain at [base], with target [hart]
  /// and [prio], and enables it.
  Future<void> source(
    int i,
    int mode, {
    int hart = 0,
    int prio = 1,
    int base = 0,
  }) async {
    await write(base + sourcecfg(i), mode);
    await write(base + target(i), targetValue(hart, prio));
    await write(base + setienum, i);
  }

  /// Sets IE of the domain at [base] and idelivery of each hart.
  Future<void> deliver({int base = 0, int harts = 2}) async {
    await write(base + domaincfg, 0x100);
    for (var h = 0; h < harts; h++) {
      await write(base + idelivery(h), 1);
    }
  }

  Future<void> pulse(int i) async {
    src[i].inject(1);
    await cycles(2);
    src[i].inject(0);
    await cycles(2);
  }
}

void main() {
  group('build', () {
    test('defaults give a machine and a supervisor domain', () {
      final aplic = HarborAplic(baseAddress: 0x0D000000);
      expect(aplic.delivery, HarborAplicDelivery.direct);
      expect(aplic.hasSupervisor, isTrue);
      expect(aplic.sourceInterrupt, hasLength(32));
      expect(aplic.externalInterrupt, hasLength(1));
      expect(aplic.meip!.width, 1);
      expect(aplic.seip!.width, 1);
      expect(aplic.regionSize, 0x10000);
      expect(aplic.msiBus, isNull);
    });

    test('a machine only APLIC has no SEIP line', () {
      final aplic = HarborAplic(
        baseAddress: 0x0D000000,
        harts: 2,
        direct: const HarborAplicDirectConfig(supervisor: false),
      );
      expect(aplic.hasSupervisor, isFalse);
      expect(aplic.externalInterrupt, isEmpty);
      expect(aplic.meip!.width, 2);
      expect(aplic.seip, isNull);
      expect(aplic.regionSize, 0x8000);
    });

    test('a supervisor domain follows the machine domain', () {
      final aplic = HarborAplic(
        baseAddress: 0x0D000000,
        sources: 64,
        harts: 4,
        direct: const HarborAplicDirectConfig(supervisor: true),
      );
      expect(aplic.regionSize, 0x10000);
      expect(aplic.machineRange, const BusAddressRange(0x0D000000, 0x8000));
      expect(aplic.supervisorRange, const BusAddressRange(0x0D008000, 0x8000));
      expect(aplic.meip!.width, 4);
      expect(aplic.seip!.width, 4);
      expect(aplic.externalInterrupt, hasLength(4));
    });

    test('bad parameters throw', () {
      expect(
        () =>
            HarborAplic(baseAddress: 0, harts: HarborAplic.maxDirectHarts + 1),
        throwsRangeError,
      );
      expect(
        () => HarborAplic(baseAddress: 0, priorityBits: 0),
        throwsRangeError,
      );
      expect(
        () => HarborAplic(baseAddress: 0, priorityBits: 9),
        throwsRangeError,
      );
      expect(() => HarborAplic(baseAddress: 0, sources: 1), throwsRangeError);
      expect(() => HarborAplic(baseAddress: 0x4000), throwsArgumentError);
      expect(
        () => HarborAplic(
          baseAddress: 0x8000,
          direct: const HarborAplicDirectConfig(supervisor: true),
        ),
        throwsArgumentError,
      );
    });

    test('different params get different definition names', () {
      final a = HarborAplic(baseAddress: 0x0D000000, sources: 32);
      final b = HarborAplic(baseAddress: 0x0D000000, sources: 64);
      final c = HarborAplic(
        baseAddress: 0x0D000000,
        direct: const HarborAplicDirectConfig(supervisor: false),
      );
      final d = HarborAplic(
        baseAddress: 0x0D000000,
        direct: const HarborAplicDirectConfig(
          supervisor: true,
          resetDelegated: false,
        ),
      );
      final names = {
        for (final x in [a, b, c, d]) x.definitionName,
      };
      expect(names, hasLength(4));
    });

    test('machine only device tree node', () {
      final aplic = HarborAplic(
        baseAddress: 0x0D000000,
        sources: 128,
        harts: 2,
        direct: const HarborAplicDirectConfig(supervisor: false),
      );
      final dt = aplic.dtNode;
      expect(dt.compatible, ['harbor,aplic', 'riscv,aplic']);
      expect(dt.interruptController, isTrue);
      expect(dt.interruptCells, 2);
      expect(dt.msiDelivery, isFalse);
      expect(dt.reg, const BusAddressRange(0x0D000000, 0x8000));
      expect(dt.properties['riscv,num-sources'], 127);
      expect(dt.hartInterrupts.map((c) => (c.hartId, c.cause)), [
        (0, 11),
        (1, 11),
      ]);
      expect(aplic.extraDtNodes, isEmpty);
    });

    test('device tree with a supervisor child', () {
      final aplic = HarborAplic(
        baseAddress: 0x0C000000,
        sources: 8,
        harts: 2,
        direct: const HarborAplicDirectConfig(supervisor: true),
      );
      final dts = HarborDeviceTreeGenerator(
        model: 'Test SoC',
        compatible: 'test,soc-v1',
        cpus: [
          HarborCpu(hartId: 0, isa: 'rv64imac'),
          HarborCpu(hartId: 1, isa: 'rv64imac'),
        ],
        peripherals: [aplic],
        interruptContexts: const [
          HarborInterruptContext.machine(0),
          HarborInterruptContext.machine(1),
        ],
      ).generate();
      String body(String name) {
        final node = dts.substring(dts.indexOf(name));
        return node.substring(0, node.indexOf('};'));
      }

      final s = body('aplic_s: interrupt-controller@c008000');
      expect(s, contains('reg = <0xc008000 0x8000>;'));
      expect(s, contains('riscv,num-sources = <7>;'));
      expect(
        s,
        contains('interrupts-extended = <&cpu0_intc 0x9 &cpu1_intc 0x9>;'),
      );
      expect(s, isNot(contains('0xb')));
      expect(s, isNot(contains('msi-parent')));

      final m = body('aplic_m: interrupt-controller@c000000');
      expect(m, contains('reg = <0xc000000 0x8000>;'));
      expect(
        m,
        contains('interrupts-extended = <&cpu0_intc 0xb &cpu1_intc 0xb>;'),
      );
      expect(m, contains('riscv,children = <&aplic_s>;'));
      expect(m, contains('riscv,delegation = <&aplic_s 1 7>;'));
      expect(dts, contains('interrupt-parent = <&aplic_s>;'));
    });

    // Firmware sets the D bits from the delegation list, so the list stays
    // when the reset value of the D bits is 0.
    test('device tree without reset delegation keeps the delegation list', () {
      final aplic = HarborAplic(
        baseAddress: 0x0C000000,
        sources: 8,
        harts: 2,
        direct: const HarborAplicDirectConfig(resetDelegated: false),
      );
      final m = aplic.extraDtNodes.single.properties;
      expect((m['riscv,children']! as HarborDeviceTreeRef).label, 'aplic_s');
      final cells = (m['riscv,delegation']! as HarborDeviceTreeCells).cells;
      expect((cells[0] as HarborDeviceTreeRef).label, 'aplic_s');
      expect(cells.skip(1), [1, 7]);
    });
  });

  group('registers', () {
    tearDown(() async {
      await Simulator.reset();
    });

    for (final kind in HarborFabricKind.values) {
      test('register map (${kind.name})', () async {
        final b = await Bench.start(kind: kind, sources: 40, priorityBits: 3);
        expect(await b.read(domaincfg), 0x80000000);
        // DM and BE are fixed at 0, and IE is the only writable bit.
        await b.write(domaincfg, 0xFFFFFFFF);
        expect(await b.read(domaincfg), 0x80000100);

        expect(await b.read(sourcecfg(1)), 0);
        await b.write(sourcecfg(1), 0xFFFFF004);
        expect(await b.read(sourcecfg(1)), edge1);
        // Reserved modes 2 and 3 become Inactive, and a leaf domain takes no D.
        await b.write(sourcecfg(2), 2);
        expect(await b.read(sourcecfg(2)), 0);
        await b.write(sourcecfg(2), 0x406);
        expect(await b.read(sourcecfg(2)), 0);
        await b.write(sourcecfg(39), level0);
        expect(await b.read(sourcecfg(39)), level0);
        expect(await b.read(sourcecfg(40)), 0);

        // An inactive source has a read-only zero target.
        await b.write(target(2), targetValue(1, 3));
        expect(await b.read(target(2)), 0);
        // IPRIO is WARL: the low IPRIOLEN bits, and 0 becomes 1.
        expect(await b.read(target(1)), targetValue(0, 1));
        await b.write(target(1), 0xFFFFFFFF & ~(0x3FFF << 18) | (1 << 18));
        expect(await b.read(target(1)), targetValue(1, 7));
        await b.write(target(1), targetValue(0, 8));
        expect(await b.read(target(1)), targetValue(0, 1));
        await b.write(target(1), targetValue(1, 6));
        expect(await b.read(target(1)), targetValue(1, 6));
        // Hart Index is WLRL: an index with no hart keeps the old one.
        await b.write(target(1), targetValue(2, 5));
        expect(await b.read(target(1)), targetValue(1, 5));

        for (final h in [0, 1]) {
          await b.write(idelivery(h), 0xFFFFFFFF);
          await b.write(iforce(h), 0xFFFFFFFF);
          await b.write(ithreshold(h), 0xFFFFFFFF);
          expect(await b.read(idelivery(h)), 1);
          expect(await b.read(iforce(h)), 1);
          expect(await b.read(ithreshold(h)), 7);
          await b.write(topi(h), 0xFFFFFFFF);
          expect(await b.read(topi(h)), 0);
        }
        // No MSI registers in a direct mode domain.
        expect(await b.read(genmsi), 0);
        expect(await b.read(0x1BC0), 0);
        expect(await b.read(0x1BC4), 0);
        // No IDC for a hart index with no hart.
        await b.write(idelivery(2), 1);
        expect(await b.read(idelivery(2)), 0);
        await Simulator.endSimulation();
      }, timeout: simTimeout);
    }
  });

  group('direct delivery', () {
    tearDown(() async {
      await Simulator.reset();
    });

    test('source 1 is line 1 and a claim clears the edge', () async {
      final b = await Bench.start();
      await b.deliver();
      await b.source(1, edge1, prio: 4);
      await b.pulse(0);
      expect(await b.read(setip), 0);
      expect(b.meip, 0);

      await b.pulse(1);
      expect(await b.read(setip), 1 << 1);
      expect(b.meip, 1);
      expect(await b.read(topi(0)), topiValue(1, 4));
      expect(await b.read(topi(1)), 0);
      expect(await b.read(claimi(0)), topiValue(1, 4));
      await b.cycles(2);
      expect(await b.read(setip), 0);
      expect(b.meip, 0);
      expect(await b.read(claimi(0)), 0);
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test('an Edge0 source pends on the falling edge', () async {
      final b = await Bench.start();
      await b.deliver();
      b.src[2].inject(1);
      await b.source(2, edge0);
      await b.cycles(2);
      expect(await b.read(setip), 0);
      expect(await b.read(inClrip), 0);
      b.src[2].inject(0);
      await b.cycles(2);
      expect(await b.read(inClrip), 1 << 2);
      expect(await b.read(setip), 1 << 2);
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test('sources above 31 use the second word', () async {
      final b = await Bench.start(sources: 40);
      await b.deliver();
      await b.write(sourcecfg(35), 1);
      await b.write(target(35), targetValue(1, 9));
      await b.write(setie + 4, 1 << 3);
      expect(await b.read(setie + 4), 1 << 3);
      await b.write(setip + 4, 1 << 3);
      expect(await b.read(setip + 4), 1 << 3);
      expect(await b.read(setip), 0);
      expect(b.meip, 2);
      expect(await b.read(claimi(1)), topiValue(35, 9));
      await b.cycles(2);
      expect(await b.read(setip + 4), 0);

      await b.write(setipnum, 35);
      expect(await b.read(setip + 4), 1 << 3);
      await b.write(clripnum, 35);
      expect(await b.read(setip + 4), 0);
      await b.write(setip + 4, 1 << 3);
      await b.write(inClrip + 4, 1 << 3);
      expect(await b.read(setip + 4), 0);
      await b.write(clrie + 4, 1 << 3);
      expect(await b.read(setie + 4), 0);
      await b.write(setienum, 35);
      expect(await b.read(setie + 4), 1 << 3);
      await b.write(clrienum, 35);
      expect(await b.read(setie + 4), 0);
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test('ithreshold holds priority numbers at or above it', () async {
      final b = await Bench.start();
      await b.deliver();
      await b.source(3, 1, prio: 5);
      await b.write(setipnum, 3);
      await b.cycles(2);
      expect(await b.read(topi(0)), topiValue(3, 5));
      expect(b.meip, 1);

      await b.write(ithreshold(0), 5);
      await b.cycles(2);
      expect(await b.read(topi(0)), 0);
      expect(await b.read(claimi(0)), 0);
      expect(await b.read(setip), 1 << 3);
      expect(b.meip, 0);

      await b.write(ithreshold(0), 6);
      await b.cycles(2);
      expect(await b.read(topi(0)), topiValue(3, 5));
      expect(b.meip, 1);

      await b.write(ithreshold(0), 1);
      await b.cycles(2);
      expect(b.meip, 0);
      await b.write(ithreshold(0), 0);
      await b.cycles(2);
      expect(await b.read(topi(0)), topiValue(3, 5));
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test('claims with no idle cycles see each earlier access', () async {
      final b = await Bench.start();
      await b.deliver();
      await b.source(2, 1, prio: 3);
      await b.source(3, 1, prio: 2);
      await b.source(4, 1, prio: 2);
      // The claims follow the setip write and each other at the fastest rate
      // of the slave, so topi must be current with no wait.
      await b.write(setip, 0x1C);
      expect(await b.read(claimi(0)), topiValue(3, 2));
      expect(await b.read(claimi(0)), topiValue(4, 2));
      expect(await b.read(claimi(0)), topiValue(2, 3));
      expect(await b.read(claimi(0)), 0);
      expect(await b.read(setip), 0);
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test(
      'the lowest priority number wins, then the lowest source',
      () async {
        final b = await Bench.start();
        await b.deliver();
        await b.source(2, 1, prio: 3);
        await b.source(3, 1, prio: 2);
        await b.source(4, 1, prio: 2);
        await b.source(5, 1, prio: 1, hart: 1);
        await b.write(setip, 0x3C);
        await b.cycles(2);
        expect(await b.read(topi(1)), topiValue(5, 1));
        expect(await b.read(claimi(0)), topiValue(3, 2));
        await b.cycles(2);
        expect(await b.read(claimi(0)), topiValue(4, 2));
        await b.cycles(2);
        expect(await b.read(claimi(0)), topiValue(2, 3));
        await b.cycles(2);
        expect(await b.read(claimi(0)), 0);
        expect(await b.read(setip), 1 << 5);
        await Simulator.endSimulation();
      },
      timeout: simTimeout,
    );

    test('a level source is pending while its input is high', () async {
      final b = await Bench.start();
      await b.deliver();
      await b.source(6, level1, prio: 2);
      await b.write(setipnum, 6);
      expect(await b.read(setip), 0);

      b.src[6].inject(1);
      await b.cycles(3);
      expect(await b.read(setip), 1 << 6);
      expect(await b.read(claimi(0)), topiValue(6, 2));
      await b.cycles(2);
      await b.write(clripnum, 6);
      await b.write(inClrip, 1 << 6);
      expect(await b.read(setip), 1 << 6);
      expect(b.meip, 1);

      b.src[6].inject(0);
      await b.cycles(3);
      expect(await b.read(setip), 0);
      expect(b.meip, 0);

      // Level0 is pending while the input is low.
      await b.write(sourcecfg(6), level0);
      await b.cycles(2);
      expect(await b.read(setip), 1 << 6);
      expect(await b.read(inClrip), 1 << 6);
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test('iforce gives a spurious interrupt that claimi ends', () async {
      final b = await Bench.start();
      await b.write(iforce(1), 1);
      await b.cycles(2);
      expect(b.meip, 0);
      await b.deliver();
      expect(b.meip, 2);
      expect(await b.read(topi(1)), 0);
      expect(await b.read(claimi(1)), 0);
      expect(await b.read(iforce(1)), 0);
      expect(b.meip, 0);
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test('IE and idelivery hold the interrupt', () async {
      final b = await Bench.start();
      await b.source(1, 1);
      await b.write(setipnum, 1);
      await b.write(idelivery(0), 1);
      await b.cycles(2);
      expect(await b.read(topi(0)), topiValue(1, 1));
      expect(b.meip, 0);
      await b.write(domaincfg, 0x100);
      expect(b.meip, 1);
      await b.write(idelivery(0), 0);
      expect(b.meip, 0);
      await b.write(idelivery(0), 1);
      await b.write(clrienum, 1);
      await b.cycles(2);
      expect(b.meip, 0);
      expect(await b.read(topi(0)), 0);
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test('a wired edge reaches meip after 2 cycles', () async {
      final b = await Bench.start();
      await b.deliver();
      await b.source(1, edge1);
      await b.cycles(1);
      b.src[1].inject(1);
      var n = 0;
      while (b.meip == 0 && n < 10) {
        await b.cycles(1);
        await b.clk.nextNegedge;
        n++;
      }
      expect(n, 2);
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test('the supervisor domain takes the delegated sources', () async {
      final b = await Bench.start(supervisor: true);
      expect(await b.read(sourcecfg(1)), 0x400);
      expect(await b.read(sDomain + sourcecfg(1)), 0);
      await b.deliver();
      await b.deliver(base: sDomain);
      await b.source(1, edge1, prio: 2, hart: 1, base: sDomain);
      expect(await b.read(sDomain + sourcecfg(1)), edge1);
      // The machine domain sees the source as inactive.
      expect(await b.read(target(1)), 0);
      await b.write(setienum, 1);
      expect(await b.read(setie), 0);
      expect(await b.read(sDomain + setie), 1 << 1);

      await b.pulse(1);
      expect(b.seip, 2);
      expect(b.dut.externalInterrupt[1].value.toInt(), 1);
      expect(b.meip, 0);
      expect(await b.read(setip), 0);
      expect(await b.read(claimi(1)), 0);
      expect(await b.read(sDomain + claimi(1)), topiValue(1, 2));
      await b.cycles(2);
      expect(b.seip, 0);

      // The root takes the source back, and the child sees it as absent.
      await b.write(sourcecfg(1), edge1);
      expect(await b.read(sDomain + sourcecfg(1)), 0);
      await b.source(1, edge1, prio: 3);
      await b.pulse(1);
      expect(b.meip, 1);
      expect(b.seip, 0);
      expect(await b.read(claimi(0)), topiValue(1, 3));
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test('without resetDelegated the root owns each source', () async {
      final b = await Bench.start(supervisor: true, resetDelegated: false);
      expect(await b.read(sourcecfg(1)), 0);
      await b.write(sDomain + sourcecfg(1), edge1);
      expect(await b.read(sDomain + sourcecfg(1)), 0);
      await b.write(sourcecfg(1), 0x400);
      expect(await b.read(sourcecfg(1)), 0x400);
      await b.write(sDomain + sourcecfg(1), edge1);
      expect(await b.read(sDomain + sourcecfg(1)), edge1);
      await Simulator.endSimulation();
    }, timeout: simTimeout);
  });
}
