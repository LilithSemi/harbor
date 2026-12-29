import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

HarborImsic aiaImsic(
  int harts, {
  int sBase = 0x28000000,
  int mBase = 0x24000000,
  int guestIndexBits = 0,
  int identities = 63,
}) => HarborImsic(
  harts: harts,
  sBase: sBase,
  mBase: mBase,
  levels: HarborImsicLevels.supervisorAndMachine,
  guestIndexBits: guestIndexBits,
  identities: identities,
);

HarborAplic msiAplic(HarborImsic imsic, {int sources = 32}) => HarborAplic(
  baseAddress: 0x0C000000,
  sources: sources,
  harts: imsic.harts,
  delivery: HarborAplicDelivery.msi,
  msi: HarborAplicMsiConfig.forImsic(imsic),
);

void main() {
  group('HarborInterruptRouting', () {
    test('PLIC-based routing', () {
      final plic = HarborPlic(
        baseAddress: 0x0C000000,
        sources: 32,
        contexts: 2,
      );
      final routing = HarborInterruptRouting.plic(plic: plic);
      expect(routing.numHarts, equals(2));
    });

    test('APLIC wired routing', () {
      final aplic = HarborAplic(baseAddress: 0x0C000000, sources: 64, harts: 4);
      final routing = HarborInterruptRouting.aplicWired(aplic: aplic);
      expect(routing.numHarts, equals(4));
    });

    test('APLIC wired routing gives the line of each level', () {
      final mOnly = HarborAplic(
        baseAddress: 0x0C000000,
        harts: 2,
        direct: const HarborAplicDirectConfig(supervisor: false),
      );
      final m = HarborInterruptRouting.aplicWired(aplic: mOnly);
      // The machine line must never become SEIP.
      expect(
        () => m.hartInterrupt(1),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('no supervisor domain'),
          ),
        ),
      );
      expect(m.hartMachineInterrupt(1), isNotNull);

      final both = HarborAplic(
        baseAddress: 0x0C000000,
        harts: 2,
        direct: const HarborAplicDirectConfig(supervisor: true),
      );
      final s = HarborInterruptRouting.aplicWired(aplic: both);
      expect(s.hartInterrupt(1), same(both.externalInterrupt[1]));
      expect(s.hartMachineInterrupt(1), isNotNull);
      expect(() => s.hartInterrupt(2), throwsRangeError);
    });

    test('AIA routing with IMSIC', () {
      final imsic = aiaImsic(2, sBase: 0x28000000);
      final aplic = msiAplic(imsic, sources: 64);
      final routing = HarborInterruptRouting.aia(aplic: aplic, imsic: imsic);
      expect(routing.numHarts, equals(2));
    });

    test('aia needs the same hart count in the APLIC and the IMSIC', () {
      final aplic = msiAplic(aiaImsic(2, sBase: 0x28000000));
      expect(
        () => HarborInterruptRouting.aia(
          aplic: aplic,
          imsic: aiaImsic(4, sBase: 0x28000000),
        ),
        throwsArgumentError,
      );
    });

    test('aia needs an APLIC in MSI mode', () {
      expect(
        () => HarborInterruptRouting.aia(
          aplic: HarborAplic(baseAddress: 0x0C000000, sources: 64, harts: 2),
          imsic: aiaImsic(2, sBase: 0x28000000),
        ),
        throwsArgumentError,
      );
    });

    test('aia needs the MSI layout of the IMSIC', () {
      final aplic = msiAplic(aiaImsic(2, sBase: 0x28000000));
      for (final imsic in [
        aiaImsic(2, sBase: 0x2C000000),
        aiaImsic(2, sBase: 0x28000000, guestIndexBits: 1),
        aiaImsic(2, sBase: 0x28000000, identities: 127),
        aiaImsic(2, mBase: 0x20000000),
      ]) {
        expect(
          () => HarborInterruptRouting.aia(aplic: aplic, imsic: imsic),
          throwsArgumentError,
        );
      }
    });

    test('connectSource assigns incrementing indices', () {
      final plic = HarborPlic(
        baseAddress: 0x0C000000,
        sources: 32,
        contexts: 1,
      );
      final routing = HarborInterruptRouting.plic(plic: plic);

      final uart = HarborUart(baseAddress: 0x10000000);
      final gpio = HarborGpio(baseAddress: 0x10001000);

      final uartIdx = routing.connectSource(uart);
      final gpioIdx = routing.connectSource(gpio);

      expect(uartIdx, equals(1)); // source 0 is reserved
      expect(gpioIdx, equals(2));
      expect(routing.sourceCount, equals(3));
    });

    test('connectSources skips interrupt controllers', () {
      final plic = HarborPlic(
        baseAddress: 0x0C000000,
        sources: 32,
        contexts: 1,
      );
      final routing = HarborInterruptRouting.plic(plic: plic);

      final uart = HarborUart(baseAddress: 0x10000000);
      final result = routing.connectSources([plic, uart]);

      // PLIC itself should be skipped
      expect(result, isNot(contains('plic')));
      expect(result.containsKey(uart.name), isTrue);
    });

    test('hartInterrupt returns PLIC ext_irq', () {
      final plic = HarborPlic(
        baseAddress: 0x0C000000,
        sources: 32,
        contexts: 2,
      );
      final routing = HarborInterruptRouting.plic(plic: plic);

      final irq0 = routing.hartInterrupt(0);
      final irq1 = routing.hartInterrupt(1);
      expect(irq0.width, equals(1));
      expect(irq1.width, equals(1));
    });

    test('hartInterrupt with IMSIC returns seip', () {
      final imsic = aiaImsic(1, sBase: 0x28000000);
      final aplic = msiAplic(imsic);
      final routing = HarborInterruptRouting.aia(aplic: aplic, imsic: imsic);

      final irq = routing.hartInterrupt(0);
      expect(irq.width, equals(1));
    });

    test('hartMachineInterrupt only with IMSIC', () {
      final plic = HarborPlic(
        baseAddress: 0x0C000000,
        sources: 32,
        contexts: 1,
      );
      final plicRouting = HarborInterruptRouting.plic(plic: plic);
      expect(plicRouting.hartMachineInterrupt(0), isNull);

      final imsic = aiaImsic(1);
      final aplic = msiAplic(imsic);
      final aiaRouting = HarborInterruptRouting.aia(aplic: aplic, imsic: imsic);
      expect(aiaRouting.hartMachineInterrupt(0), isNotNull);
    });

    test('hartInterrupt out of range throws', () {
      final plic = HarborPlic(
        baseAddress: 0x0C000000,
        sources: 32,
        contexts: 1,
      );
      final routing = HarborInterruptRouting.plic(plic: plic);
      expect(() => routing.hartInterrupt(5), throwsRangeError);
    });

    test('source overflow throws', () {
      final plic = HarborPlic(baseAddress: 0x0C000000, sources: 3, contexts: 1);
      final routing = HarborInterruptRouting.plic(plic: plic);

      routing.connectSource(HarborUart(baseAddress: 0x10000000));
      routing.connectSource(HarborGpio(baseAddress: 0x10001000));
      expect(
        () =>
            routing.connectSource(HarborSpiController(baseAddress: 0x10002000)),
        throwsStateError,
      );
    });
  });

  group('HarborInterruptRouting SoC wiring', () {
    HarborSoC buildSoC() {
      final soc = HarborSoC(name: 'irq_soc', compatible: 'lilith,irq-soc');
      soc.addPeripheral(
        HarborUart(
          baseAddress: 0x10000000,
          busAddressWidth: 64,
          busDataWidth: 64,
        ),
      );
      soc.addPeripheral(
        HarborGpio(
          baseAddress: 0x10001000,
          busAddressWidth: 64,
          busDataWidth: 64,
        ),
      );
      soc.addPeripheral(
        HarborPlic(
          baseAddress: 0x0C000000,
          sources: 8,
          contexts: 1,
          busAddressWidth: 64,
          busDataWidth: 64,
        ),
      );
      return soc;
    }

    test('an APLIC in MSI mode gives AIA routing with the SoC IMSIC', () {
      final soc = HarborSoC(name: 'aia_soc', compatible: 'lilith,aia-soc');
      final imsic = soc
          .addImsic(
            harts: 2,
            sBase: 0x28000000,
            mBase: 0x24000000,
            levels: HarborImsicLevels.supervisorAndMachine,
            fabricAddressWidth: 32,
          )
          .imsic;
      final aplic = soc.addPeripheral(msiAplic(imsic));
      final routing = HarborInterruptRouting.forSoC(soc)!;
      expect(routing.aplic, same(aplic));
      expect(routing.imsic, same(imsic));

      final alone = HarborSoC(name: 'msi_soc', compatible: 'lilith,msi-soc')
        ..addPeripheral(msiAplic(aiaImsic(2, sBase: 0x28000000)));
      expect(() => HarborInterruptRouting.forSoC(alone), throwsStateError);
    });

    test('a direct APLIC takes source n on src_irq_n', () {
      final soc = HarborSoC(
        name: 'aplic_soc',
        compatible: 'lilith,aplic-soc',
        cpus: [
          for (var h = 0; h < 2; h++) HarborCpu(hartId: h, isa: 'rv64imac'),
        ],
      );
      final uart = soc.addPeripheral(HarborUart(baseAddress: 0x10000000));
      final gpio = soc.addPeripheral(HarborGpio(baseAddress: 0x10001000));
      final aplic = soc.addPeripheral(
        HarborAplic(
          baseAddress: 0x0C000000,
          sources: 8,
          harts: 2,
          direct: const HarborAplicDirectConfig(supervisor: true),
        ),
      );
      final routing = HarborInterruptRouting.forSoC(soc)!;
      expect(routing.aplic, same(aplic));
      expect(routing.imsic, isNull);
      routing.connectSoCSources(soc);
      Logic driver(int i) =>
          aplic.input('src_irq_$i').srcConnection!.srcConnection!;
      expect(driver(1), same(uart.output('interrupt')));
      expect(driver(2), same(gpio.output('interrupt')));
      expect(driver(0), isA<Const>());

      final dts = soc.generateDts();
      expect(dts, contains('interrupt-parent = <&aplic_s>;'));
      expect(dts, contains('interrupts = <0x1 4>;'));
      expect(dts, contains('interrupts = <0x2 4>;'));
      expect(
        dts,
        contains('interrupts-extended = <&cpu0_intc 0x9 &cpu1_intc 0x9>;'),
      );
      expect(
        dts,
        contains('interrupts-extended = <&cpu0_intc 0xb &cpu1_intc 0xb>;'),
      );
      expect(dts, contains('riscv,delegation = <&aplic_s 1 7>;'));
    });

    test('finds the SoC interrupt controller', () {
      final routing = HarborInterruptRouting.forSoC(buildSoC());
      expect(routing, isNotNull);
      expect(routing!.plic, isNotNull);
    });

    test('a direct APLIC beside an IMSIC stays wired', () {
      final soc = HarborSoC(name: 'aia_soc', compatible: 'lilith,aia-soc');
      final aplic = soc.addPeripheral(HarborAplic(baseAddress: 0x0C000000));
      soc.addImsic(harts: 1, sBase: 0x28000000, fabricAddressWidth: 32);
      final routing = HarborInterruptRouting.forSoC(soc)!;
      expect(routing.aplic, same(aplic));
      expect(routing.imsic, isNull);
    });

    test('wires the numbers the device tree reports', () {
      final soc = buildSoC();
      final routing = HarborInterruptRouting.forSoC(soc)!;
      final assigned = routing.connectSoCSources(soc);

      // The peripheral order gives the uart source 1 and the gpio source 2.
      // The device tree must report exactly the same numbers: one allocator
      // feeds both the wires and the tables.
      expect(assigned.length, equals(2));
      expect(routing.sourceIndexOf('uart'), equals(1));
      expect(routing.sourceIndexOf('gpio'), equals(2));

      final dts = soc.generateDts();
      expect(dts, contains('ns16550a@10000000'));
      expect(dts, contains('interrupts = <0x1>'));
      expect(dts, contains('interrupts = <0x2>'));
    });

    test('never assigns source 0', () {
      final soc = buildSoC();
      final routing = HarborInterruptRouting.forSoC(soc)!;
      final assigned = routing.connectSoCSources(soc);
      expect(assigned.values, everyElement(greaterThanOrEqualTo(1)));
    });

    test('a line from another clock domain gets a sync', () {
      final soc = HarborSoC(
        name: 'sync_soc',
        compatible: 'lilith,sync-soc',
        target: const HarborSimTarget(frequency: 50000000),
        clocks: [
          HarborClockConfig.fixed(
            name: 'sys',
            frequency: 50000000,
            sourceFrequency: 50000000,
            isPrimary: true,
          ),
          HarborClockConfig.fixed(
            name: 'dev',
            frequency: 30000000,
            sourceFrequency: 50000000,
          ),
        ],
      );
      final uart = soc.addPeripheral(
        HarborUart(baseAddress: 0x10000000),
        clockDomainName: 'dev',
      );
      final gpio = soc.addPeripheral(HarborGpio(baseAddress: 0x10001000));
      final plic = soc.addPeripheral(
        HarborPlic(baseAddress: 0x0C000000, sources: 8, contexts: 1),
      );
      HarborInterruptRouting.forSoC(soc)!.connectSoCSources(soc);
      Logic driver(int i) =>
          plic.input('src_irq_$i').srcConnection!.srcConnection!;
      expect(driver(1), isNot(same(uart.output('interrupt'))));
      expect(driver(2), same(gpio.output('interrupt')));
    });

    HarborSoC twoDomains() => HarborSoC(
      name: 'sync_soc',
      compatible: 'lilith,sync-soc',
      target: const HarborSimTarget(frequency: 50000000),
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 50000000,
          sourceFrequency: 50000000,
          isPrimary: true,
        ),
        HarborClockConfig.fixed(
          name: 'dev',
          frequency: 30000000,
          sourceFrequency: 50000000,
        ),
      ],
    );

    for (final cross in [false, true]) {
      test('interrupt lines to a controller with cross $cross', () {
        final soc = twoDomains();
        final gpio = soc.addPeripheral(HarborGpio(baseAddress: 0x10001000));
        soc.addInterruptLines(gpio, Logic(name: 'lines', width: 2));
        final plic = soc.addPeripheral(
          HarborPlic(
            baseAddress: 0x0C000000,
            sources: 8,
            contexts: 1,
            crossFabricClock: cross,
          ),
          clockDomainName: cross ? 'dev' : null,
        );
        HarborInterruptRouting.forSoC(soc)!.connectSoCSources(soc);
        for (final i in [1, 2]) {
          final driver = plic.input('src_irq_$i').srcConnection!.srcConnection!;
          expect(
            driver.name,
            cross ? 'gpio_line${i - 1}_irq_sync_q' : isNot(contains('sync')),
          );
        }
      });
    }

    test('the interrupt of an own-clock module gets a sync', () {
      final soc = twoDomains();
      final own = soc.addPeripheral(_OwnClockIrq());
      final plic = soc.addPeripheral(
        HarborPlic(baseAddress: 0x0C000000, sources: 8, contexts: 1),
      );
      HarborInterruptRouting.forSoC(soc)!.connectSoCSources(soc);
      final driver = plic.input('src_irq_1').srcConnection!.srcConnection!;
      expect(driver.name, 'own_irq_sync_q');
      expect(own.ownClock, isTrue);
    });

    test('a crossing line with logic gets a flop on its source clock', () {
      final soc = twoDomains();
      final gpio = soc.addPeripheral(
        HarborGpio(baseAddress: 0x10001000),
        clockDomainName: 'dev',
      );
      final plic = soc.addPeripheral(
        HarborPlic(baseAddress: 0x0C000000, sources: 8, contexts: 1),
      );
      HarborInterruptRouting.forSoC(soc)!.connectSoCSources(soc);
      final src = _syncInput(plic.input('src_irq_1'));
      expect(src.name, 'gpio_irq_src');
      final flop = _flopOf(src)!;
      final loads = flop.inputs.values.map((p) => p.srcConnection);
      expect(loads, contains(same(soc.clockDomain('dev')!.clk)));
      expect(loads, contains(same(gpio.output('interrupt'))));
    });

    for (final cross in [false, true]) {
      test('a device with cross $cross drives its interrupt', () {
        final devices = <BridgeModule>[
          HarborSdioController(baseAddress: 0, crossFabricClock: cross),
          HarborGpio(baseAddress: 0, crossFabricClock: cross),
          HarborSpiController(baseAddress: 0, crossFabricClock: cross),
          HarborI2cController(baseAddress: 0, crossFabricClock: cross),
          HarborWatchdog(baseAddress: 0, crossFabricClock: cross),
          HarborPwmTimer(baseAddress: 0, crossFabricClock: cross),
          HarborDmaController(baseAddress: 0, crossFabricClock: cross),
        ];
        for (final d in devices) {
          final flop = _flopOf(d.output('interrupt'));
          expect(flop, cross ? isNotNull : isNull, reason: d.name);
          if (flop != null) {
            final loads = flop.inputs.values.map((p) => p.srcConnection);
            expect(loads, contains(same(d.input('clk'))), reason: d.name);
          }
        }
      });
    }

    test('the sdio SystemVerilog drives interrupt from a flop', () async {
      final sdio = HarborSdioController(baseAddress: 0, crossFabricClock: true);
      await sdio.build();
      final sv = SynthBuilder(
        sdio,
        SystemVerilogSynthesizer(),
      ).getSynthFileContents().map((f) => f.contents).join('\n');
      expect(sv, contains('assign interrupt = interrupt_q;'));
      expect(
        RegExp(
          r'always_ff @\(posedge clk\) begin\s+if\(core_reset\) begin\s+'
          r'interrupt_q <=',
        ).hasMatch(sv),
        isTrue,
      );
    });

    test('the sdio interrupt on its own clock leaves from an sd flop', () {
      final soc = twoDomains();
      final sdio = soc.addPeripheral(
        HarborSdioController(baseAddress: 0x10002000, crossFabricClock: true),
        clockDomainName: 'dev',
      );
      final plic = soc.addPeripheral(
        HarborPlic(baseAddress: 0x0C000000, sources: 8, contexts: 1),
      );
      HarborInterruptRouting.forSoC(soc)!.connectSoCSources(soc);
      final src = _syncInput(plic.input('src_irq_1'));
      expect(src, same(sdio.output('interrupt')));
      final flop = _flopOf(src)!;
      final loads = flop.inputs.values.map((p) => p.srcConnection);
      expect(loads, contains(same(sdio.input('clk'))));
      expect(
        sdio.input('clk').srcConnection!.srcConnection,
        same(soc.clockDomain('dev')!.clk),
      );
    });

    test('the interrupt controller is not its own source', () {
      final soc = buildSoC();
      final routing = HarborInterruptRouting.forSoC(soc)!;
      final assigned = routing.connectSoCSources(soc);
      expect(assigned.keys.map((m) => m.name), isNot(contains('plic')));
    });

    test('overflow of the source count throws', () {
      final soc = HarborSoC(
        name: 'small_irq_soc',
        compatible: 'lilith,small-irq-soc',
      );
      soc.addPeripheral(
        HarborUart(
          baseAddress: 0x10000000,
          busAddressWidth: 64,
          busDataWidth: 64,
        ),
      );
      soc.addPeripheral(
        HarborGpio(
          baseAddress: 0x10001000,
          busAddressWidth: 64,
          busDataWidth: 64,
        ),
      );
      // Two sources need indices 1 and 2, so a 2-source controller is one short.
      soc.addPeripheral(
        HarborPlic(
          baseAddress: 0x0C000000,
          sources: 2,
          contexts: 1,
          busAddressWidth: 64,
          busDataWidth: 64,
        ),
      );
      final routing = HarborInterruptRouting.forSoC(soc)!;
      expect(() => routing.connectSoCSources(soc), throwsStateError);
    });
  });

  group('interrupt-controller device tree', () {
    HarborSoC socWith({
      required bool withPlic,
      List<HarborInterruptContext> contexts = const [],
      int harts = 1,
    }) {
      final soc = HarborSoC(
        name: 'dt_soc',
        compatible: 'lilith,dt-soc',
        interruptContexts: contexts,
        cpus: [
          for (var h = 0; h < harts; h++) HarborCpu(hartId: h, isa: 'rv64imac'),
        ],
      );
      soc.addPeripheral(
        HarborUart(
          baseAddress: 0x10000000,
          busAddressWidth: 64,
          busDataWidth: 64,
        ),
      );
      if (withPlic) {
        soc.addPeripheral(
          HarborPlic(
            baseAddress: 0x0C000000,
            sources: 8,
            contexts: contexts.isEmpty ? 1 : contexts.length,
            busAddressWidth: 64,
            busDataWidth: 64,
          ),
        );
      }
      return soc;
    }

    test('a controller gets a phandle, a parent and its contexts', () {
      final dts = socWith(
        withPlic: true,
        contexts: const [
          HarborInterruptContext.machine(0),
          HarborInterruptContext.supervisor(0),
        ],
      ).generateDts();

      // Without a hart-local controller to point at, an OS has nothing to bind
      // the platform controller's contexts to.
      expect(dts, contains('cpu0_intc: interrupt-controller {'));
      expect(dts, contains('compatible = "riscv,cpu-intc"'));

      // Without these two an `interrupts = <n>` on a device resolves to nothing.
      expect(dts, contains('interrupt-parent = <&intc0>;'));
      expect(dts, contains('intc0: plic-1-0-0@c000000 {'));

      // Machine context first, then supervisor, matching the wiring order.
      expect(
        dts,
        contains('interrupts-extended = <&cpu0_intc 0xb>, <&cpu0_intc 0x9>;'),
      );
    });

    test('every phandle a reference names is defined', () {
      final dts = socWith(
        withPlic: true,
        contexts: const [
          HarborInterruptContext.machine(0),
          HarborInterruptContext.supervisor(0),
        ],
      ).generateDts();

      // A reference to a label with no `phandle` property is what makes a
      // consumer's lookup return null and silently drop the interrupt.
      final referenced = RegExp(
        r'&([A-Za-z_][A-Za-z0-9_]*)',
      ).allMatches(dts).map((m) => m.group(1)!).toSet();
      final defined = RegExp(
        r'([A-Za-z_][A-Za-z0-9_]*): [^\s]+ \{',
      ).allMatches(dts).map((m) => m.group(1)!).toSet();
      expect(referenced, isNotEmpty);
      expect(referenced.difference(defined), isEmpty);
      for (final label in referenced) {
        final node = dts.substring(dts.indexOf('$label: '));
        expect(
          node.substring(0, node.indexOf('};')),
          contains('phandle = <'),
          reason: '$label is referenced but carries no phandle',
        );
      }
    });

    test('one cpu-intc per hart', () {
      final dts = socWith(
        withPlic: true,
        harts: 2,
        contexts: const [
          HarborInterruptContext.machine(0),
          HarborInterruptContext.supervisor(0),
          HarborInterruptContext.machine(1),
          HarborInterruptContext.supervisor(1),
        ],
      ).generateDts();

      expect(dts, contains('cpu0_intc: interrupt-controller {'));
      expect(dts, contains('cpu1_intc: interrupt-controller {'));
      expect(
        dts,
        contains(
          'interrupts-extended = <&cpu0_intc 0xb>, <&cpu0_intc 0x9>, '
          '<&cpu1_intc 0xb>, <&cpu1_intc 0x9>;',
        ),
      );
    });

    test('a SoC with no interrupt controller stays plain', () {
      final dts = socWith(withPlic: false).generateDts();

      // Nothing to reference, so none of this belongs in the tree.
      expect(dts, isNot(contains('interrupt-parent')));
      expect(dts, isNot(contains('cpu-intc')));
      expect(dts, isNot(contains('phandle')));
    });
  });
}

/// A device on its own clock, with an `interrupt` output from that clock.
/// The flop that drives [s] through wires only.
Sequential? _flopOf(Logic s) {
  for (Logic? x = s; x != null; x = x.srcConnection) {
    if (x.isOutput && x.parentModule is Sequential) {
      return x.parentModule! as Sequential;
    }
  }
  return null;
}

/// The output port of a module that drives [s] through wires only.
Logic _portOf(Logic s) {
  var x = s;
  while (!x.isOutput && x.srcConnection != null) {
    x = x.srcConnection!;
  }
  return x;
}

/// The signal that the first stage of the interrupt synchronizer in front of
/// the controller input [irq] loads. Only wires and a concatenation are
/// between them.
Logic _syncInput(Logic irq) {
  final stage1 = _portOf(irq.srcConnection!);
  final sync = stage1.parentModule!.inputs.values.single.srcConnection!;
  final flop = _flopOf(sync)!;
  final concat = flop.inputs.values
      .map((p) => _portOf(p.srcConnection!))
      .singleWhere((s) => s.parentModule is Concat);
  final parts = concat.parentModule!.inputs.values
      .map((p) => p.srcConnection!)
      .toList();
  return parts.firstWhere((s) => _portOf(s).parentModule is! BusSubset);
}

class _OwnClockIrq extends BridgeModule
    with HarborDeviceTreeNodeProvider, HarborOwnClockModule {
  _OwnClockIrq() : super('RoutingOwnClockIrq', name: 'own') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: HarborFabricKind.wishbone,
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
    addOutput('interrupt') <= bus.ack;
  }

  @override
  bool get ownClock => true;

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,own'],
    reg: BusAddressRange(0x10006000, 0x1000),
  );
}
