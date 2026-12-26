import 'package:harbor/harbor.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

class _MockAcpiDevice with HarborAcpiDeviceProvider {
  @override
  final HarborAcpiDevice acpiDevice;
  _MockAcpiDevice(this.acpiDevice);
}

/// A peripheral that is both an ACPI device and an interrupt controller, the
/// shape the PLIC and the APLIC have.
class _MockIntc with HarborAcpiDeviceProvider, HarborDeviceTreeNodeProvider {
  @override
  final HarborAcpiDevice acpiDevice;

  @override
  final HarborDeviceTreeNode dtNode;

  _MockIntc(this.acpiDevice, this.dtNode);

  factory _MockIntc.plic({int base = 0xC000000, int size = 0x4000000}) =>
      _MockIntc(
        HarborAcpiDevice(
          hid: 'RSCV0001',
          memory: [BusAddressRange(base, size)],
        ),
        HarborDeviceTreeNode(
          compatible: const ['sifive,plic-1.0.0'],
          reg: BusAddressRange(base, size),
          interruptController: true,
          interruptCells: 1,
        ),
      );
}

void main() {
  group('HarborAcpiGenerator', () {
    test('generates a DSDT with CPUs and peripherals', () {
      final uart = _MockAcpiDevice(
        const HarborAcpiDevice(
          hid: 'HISI0031',
          cid: ['PNP0501'],
          uid: 0,
          memory: [BusAddressRange(0x10000000, 0x1000)],
          interrupts: [10],
          names: {'clock-frequency': 48000000},
        ),
      );

      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        cpus: [HarborCpu(hartId: 0, isa: 'rv64imac', mmu: 'riscv,sv39')],
        peripherals: [uart],
      ).generate();

      expect(asl, contains('DefinitionBlock'));
      expect(asl, contains('"DSDT"'));
      expect(asl, contains('"MDSTLL"'));
      expect(asl, contains('"CREEKV1"'));
      expect(asl, contains('Scope (\\_SB)'));

      // CPU as ACPI0007 processor device.
      expect(asl, contains('Device (C000)'));
      expect(asl, contains('Name (_HID, "ACPI0007")'));
      expect(asl, contains('"riscv,isa", "rv64imac"'));
      expect(asl, contains('"mmu-type", "riscv,sv39"'));
      expect(asl, contains('ToUUID ("daffd814-6eba-4d8c-8a91-bc9bbf4aa301")'));

      // Peripheral device.
      expect(asl, contains('Device (D000)'));
      expect(asl, contains('Name (_HID, "HISI0031")'));
      expect(asl, contains('Name (_CID, "PNP0501")'));
      expect(
        asl,
        contains('Memory32Fixed (ReadWrite, 0x10000000, 0x00001000)'),
      );
      expect(asl, contains('Interrupt (ResourceConsumer, Level, ActiveHigh'));
      expect(asl, contains('0xA'));
      expect(asl, contains('Name (CLOC, 0x2DC6C00)'));
    });

    test('uses QWordMemory for 64-bit ranges', () {
      final dev = _MockAcpiDevice(
        const HarborAcpiDevice(
          hid: 'MEMS0001',
          memory: [BusAddressRange(0x100000000, 0x40000000)],
        ),
      );

      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        peripherals: [dev],
      ).generate();

      expect(asl, contains('QWordMemory'));
      expect(asl, contains('0x0000000100000000, // Range Minimum'));
      expect(asl, contains('0x000000013FFFFFFF, // Range Maximum'));
      expect(asl, contains('0x0000000040000000, // Length'));
      expect(asl, isNot(contains('Memory32Fixed')));
    });

    test('emits multiple compatible IDs as a Package', () {
      final dev = _MockAcpiDevice(
        const HarborAcpiDevice(hid: 'ABCD0001', cid: ['PNP0501', 'PNP0500']),
      );

      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        peripherals: [dev],
      ).generate();

      expect(asl, contains('Name (_CID, Package () { "PNP0501", "PNP0500" })'));
    });

    test('generates a minimal table with no CPUs or peripherals', () {
      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
      ).generate();

      expect(asl, contains('DefinitionBlock'));
      expect(asl, contains('Scope (\\_SB)'));
      expect(asl, isNot(contains('Device (')));
    });

    test('handles multi-hart setups', () {
      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        cpus: [
          HarborCpu(hartId: 0, isa: 'rv64imac'),
          HarborCpu(hartId: 1, isa: 'rv64imac'),
        ],
      ).generate();

      expect(asl, contains('Device (C000)'));
      expect(asl, contains('Device (C001)'));
    });

    test('emits device properties as a _DSD package', () {
      final dev = _MockAcpiDevice(
        const HarborAcpiDevice(
          hid: 'PRP0001',
          memory: [BusAddressRange(0x10000000, 0x1000)],
          properties: {
            'compatible': ['harbor,gpio', 'sifive,gpio0'],
            'ngpios': 32,
            'gpio-controller': true,
          },
        ),
      );

      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        peripherals: [dev],
      ).generate();

      expect(asl, contains('Name (_HID, "PRP0001")'));
      expect(asl, contains('ToUUID ("daffd814-6eba-4d8c-8a91-bc9bbf4aa301")'));
      expect(
        asl,
        contains(
          'Package () { "compatible", Package () { "harbor,gpio", '
          '"sifive,gpio0" } }',
        ),
      );
      expect(asl, contains('Package () { "ngpios", 0x20 }'));
      expect(asl, contains('Package () { "gpio-controller", One }'));
    });

    test('a nested I2C client gets a _HID and an I2cSerialBusV2', () {
      final dev = _MockAcpiDevice(
        const HarborAcpiDevice(
          hid: 'PRP0001',
          children: [
            HarborAcpiChild(
              name: 'I074',
              hid: 'PRP0001',
              i2c: HarborAcpiI2cSerialBus(address: 0x74, speed: 100000),
              children: [
                HarborAcpiChild(
                  name: 'CH02',
                  adr: 2,
                  children: [
                    HarborAcpiChild(
                      name: 'I250',
                      hid: 'PRP0001',
                      i2c: HarborAcpiI2cSerialBus(
                        address: 0x250,
                        speed: 400000,
                        tenBit: true,
                        source: ['I074', 'CH02'],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );

      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        peripherals: [dev],
      ).generate();

      expect(
        asl,
        contains(
          'I2cSerialBusV2 (0x0074, ControllerInitiated, 0x000186A0, '
          'AddressingMode7Bit, "\\\\_SB.D000", 0x00, ResourceConsumer, , '
          'Exclusive, )',
        ),
      );
      expect(
        asl,
        contains(
          'I2cSerialBusV2 (0x0250, ControllerInitiated, 0x00061A80, '
          'AddressingMode10Bit, "\\\\_SB.D000.I074.CH02", 0x00, '
          'ResourceConsumer, , Exclusive, )',
        ),
      );
      final mux = asl.substring(asl.indexOf('Device (I074)'));
      expect(
        mux,
        startsWith(
          'Device (I074)\n            {\n'
          '                Name (_HID, "PRP0001")',
        ),
      );
      expect(
        asl.substring(asl.indexOf('Device (CH02)')),
        contains('Name (_ADR, 0x2)'),
      );
    });
  });

  group('HarborAcpiDeviceProvider peripherals', () {
    test('UART exposes a native ACPI HID', () {
      final uart = HarborUart(
        baseAddress: 0x10000000,
        clockFrequency: 48000000,
      );
      final dev = uart.acpiDevice;
      expect(dev.hid, equals('RSCV0003'));
      expect(dev.cid, isEmpty);
      expect(dev.memory.single.start, equals(0x10000000));
    });

    test('UART ASL binds by _HID RSCV0003 with no _CID', () {
      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        peripherals: [
          HarborUart(baseAddress: 0x10000000, clockFrequency: 48000000),
        ],
      ).generate();
      expect(asl, contains('Name (_HID, "RSCV0003")'));
      expect(asl, isNot(contains('_CID')));
      expect(asl, isNot(contains('PNP0501')));
    });

    test('SRAM flows through the generator', () {
      final sram = HarborSram(
        baseAddress: 0x80000000,
        size: 0x10000,
        target: const HarborSimTarget(),
      );
      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        peripherals: [sram],
      ).generate();

      expect(asl, contains('Name (_HID, "PRP0001")'));
      expect(asl, contains('"compatible"'));
      expect(asl, contains('"harbor,sram"'));
    });
  });

  group('_GSB on the interrupt controller', () {
    test('the RSCV0001 PLIC gets a _GSB that returns the GSI base', () {
      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        peripherals: [_MockIntc.plic()],
      ).generate();

      expect(asl, contains('Name (_HID, "RSCV0001")'));
      expect(asl, contains('Method (_GSB, 0, NotSerialized)'));
      expect(asl, contains('Return (0x0)'));
    });

    test('_GSB follows the GSI base and so do the device GSIs', () {
      final uart = _MockAcpiDevice(
        const HarborAcpiDevice(
          hid: 'RSCV0003',
          memory: [BusAddressRange(0x10000000, 0x1000)],
        ),
      );

      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        peripherals: [_MockIntc.plic(), uart],
        interrupts: {
          uart: const [1],
        },
        gsiBase: 0x20,
      ).generate();

      // One base moves both the controller's _GSB and the consumer's GSI, so
      // the OS still reads source 1 back out of GSI 0x21.
      expect(asl, contains('Return (0x20)'));
      expect(asl, contains('0x21'));
    });

    test('a device that is not an interrupt controller gets no _GSB', () {
      final uart = _MockAcpiDevice(
        const HarborAcpiDevice(
          hid: 'RSCV0003',
          memory: [BusAddressRange(0x10000000, 0x1000)],
          interrupts: [1],
        ),
      );

      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        peripherals: [uart],
      ).generate();

      expect(asl, isNot(contains('_GSB')));
    });

    test('the real PLIC peripheral emits a _GSB', () {
      final plic = HarborPlic(baseAddress: 0xC000000, sources: 32, contexts: 2);
      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        peripherals: [plic],
      ).generate();

      expect(asl, contains('Name (_HID, "RSCV0001")'));
      expect(asl, contains('Method (_GSB, 0, NotSerialized)'));
      expect(asl, contains('Return (0x0)'));
    });

    test('the real APLIC peripheral emits a _GSB', () {
      final aplic = HarborAplic(baseAddress: 0xC000000, sources: 32, harts: 1);
      final asl = HarborAcpiGenerator(
        oemId: 'MDSTLL',
        oemTableId: 'CREEKV1',
        peripherals: [aplic],
      ).generate();

      expect(asl, contains('Name (_HID, "RSCV0002")'));
      expect(asl, contains('Method (_GSB, 0, NotSerialized)'));
      expect(asl, contains('Return (0x0)'));
    });
  });

  group('the SoC MADT', () {
    HarborSoC soc({
      List<int> harts = const [0, 1],
      List<HarborInterruptContext> contexts = const [],
      int gsiBase = 0,
    }) => HarborSoC(
      name: 'madt_soc',
      compatible: 'test,madt',
      interruptGsiBase: gsiBase,
      interruptContexts: contexts,
      cpus: [for (final h in harts) HarborCpu(hartId: h, isa: 'rv64imac')],
    );

    String madt(HarborSoC s) => s.generateAcpiTables()['APIC']!.text;

    test('a PLIC SoC has a RINTC for each hart and the PLIC', () {
      final s = soc(gsiBase: 0x20);
      s.addPeripheral(
        HarborPlic(baseAddress: 0x0C000000, sources: 32, contexts: 2),
      );
      final text = madt(s);
      expect(text, contains('Table Length : 00000098'));
      expect(text, contains('HartId : 0000000000000001'));
      expect(text, contains('Uid : 00000001'));
      expect(text, contains('ExtIntcId : 00000001'));
      expect(
        text,
        contains('Subtable Type : 1B [RISC-V PLIC Interrupt Controller]'),
      );
      expect(text, contains('Id : 00'));
      expect(text, contains('HwId : 0000000000000000'));
      expect(text, contains('NumIrqs : 0020'));
      expect(text, contains('MaxPrio : 0007'));
      expect(text, contains('Size : 04000000'));
      expect(text, contains('BaseAddr : 000000000C000000'));
      expect(text, contains('GsiBase : 00000020'));
      expect(text, contains('ImsicAddr : 0000000000000000'));
      expect(text, isNot(contains('Subtable Type : 19')));
      // The DSDT has the same GSI base and processor UIDs.
      final asl = s.generateAcpi();
      expect(asl, contains('Return (0x20)'));
      expect(asl, contains('Name (_UID, 0x1)'));
    });

    test('the PLIC context of a hart is its supervisor context', () {
      final s = soc(
        contexts: const [
          HarborInterruptContext.machine(0),
          HarborInterruptContext.supervisor(0),
          HarborInterruptContext.machine(1),
          HarborInterruptContext.supervisor(1),
        ],
      );
      s.addPeripheral(
        HarborPlic(baseAddress: 0x0C000000, sources: 32, contexts: 4),
      );
      final ids = RegExp(
        r'ExtIntcId : (\w+)',
      ).allMatches(madt(s)).map((m) => m.group(1));
      expect(ids, ['00000001', '00000003']);
    });

    List<String?> hartIds(String text) => RegExp(
      r'HartId : (\w+)',
    ).allMatches(text).map((m) => m.group(1)).toList();

    test('an M-only PLIC hart has no RINTC', () {
      final s = soc(
        contexts: const [
          HarborInterruptContext.machine(0),
          HarborInterruptContext.supervisor(0),
          HarborInterruptContext.machine(1),
        ],
      );
      s.addPeripheral(
        HarborPlic(baseAddress: 0x0C000000, sources: 32, contexts: 3),
      );
      final text = madt(s);
      expect(hartIds(text), ['0000000000000000']);
      expect(text, contains('ExtIntcId : 00000001'));
      expect(text, contains('Table Length : 00000074'));

      final mOnly = soc(
        harts: const [0],
        contexts: const [HarborInterruptContext.machine(0)],
      );
      mOnly.addPeripheral(
        HarborPlic(baseAddress: 0x0C000000, sources: 32, contexts: 1),
      );
      expect(mOnly.generateAcpiTables(), isEmpty);
    });

    test('a wired APLIC has an IDC for each hart', () {
      final s = soc();
      s.addPeripheral(HarborAplic(baseAddress: 0x0C000000, harts: 2));
      final text = madt(s);
      expect(text, contains('Id : 00'));
      expect(text, contains('NumIdcs : 0002'));
      expect(text, contains('NumSources : 001F'));
      expect(text, contains('ExtIntcId : 00000001'));
      // The entry is the S domain, the same as the DT node and the DSDT.
      expect(text, contains('BaseAddr : 000000000C008000'));
      expect(text, contains('Size : 00008000'));
      expect(s.generateDts(), contains('interrupt-controller@c008000'));
      expect(s.generateAcpi(), contains('0x0C008000'));
    });

    test('an M-only hart beside a wired APLIC has no RINTC', () {
      final s = soc();
      s.addPeripheral(HarborAplic(baseAddress: 0x0C000000));
      expect(hartIds(madt(s)), ['0000000000000000']);

      final mOnly = soc();
      mOnly.addPeripheral(
        HarborAplic(
          baseAddress: 0x0C000000,
          harts: 2,
          direct: const HarborAplicDirectConfig(supervisor: false),
        ),
      );
      expect(mOnly.generateAcpiTables(), isEmpty);
    });

    test('an MSI APLIC entry is its S domain with no IDC', () {
      final s = soc();
      final imsic = s
          .addImsic(
            harts: 1,
            sBase: 0x28000000,
            mBase: 0x24000000,
            levels: HarborImsicLevels.supervisorAndMachine,
            fabricAddressWidth: 32,
          )
          .imsic;
      s.addPeripheral(
        HarborAplic(
          baseAddress: 0x0C000000,
          delivery: HarborAplicDelivery.msi,
          msi: HarborAplicMsiConfig.forImsic(imsic),
        ),
      );
      final text = madt(s);
      // Hart 1 has no interrupt file, so it is M-only.
      expect(hartIds(text), ['0000000000000000']);
      expect(text, contains('ExtIntcId : 00000000'));
      expect(text, contains('ImsicAddr : 0000000028000000'));
      expect(text, contains('NumIdcs : 0000'));
      expect(text, contains('NumSources : 001F'));
      expect(text, contains('BaseAddr : 000000000C004000'));
      expect(text, contains('Size : 00004000'));
      expect(s.generateDts(), contains('interrupt-controller@c004000'));
    });

    test('each hart has its own interrupt file', () {
      final s = soc(harts: const [0, 1, 2, 3]);
      s.addImsic(
        harts: 4,
        sBase: 0x28000000,
        hartIndexBits: 1,
        groupIndexBits: 1,
        groupIndexShift: 16,
        guestIndexBits: 1,
        fabricAddressWidth: 32,
      );
      final text = madt(s);
      expect(text, contains('Table Length : 000000CC'));
      for (final (h, base) in [
        (0, 0x28000000),
        (1, 0x28002000),
        (2, 0x28010000),
        (3, 0x28012000),
      ]) {
        expect(
          text,
          contains('HartId : ${h.toRadixString(16).padLeft(16, '0')}'),
        );
        expect(
          text,
          contains(
            'ImsicAddr : '
            '${base.toRadixString(16).toUpperCase().padLeft(16, '0')}',
          ),
        );
      }
      expect(text, contains('ImsicSize : 00002000'));
      expect(text, contains('GuestIndexBits : 01'));
      expect(text, contains('HartIndexBits : 01'));
      expect(text, contains('GroupIndexBits : 01'));
      expect(text, contains('GroupIndexShift : 10'));
    });

    test('a hart ID used twice fails', () {
      final s = soc(harts: const [0, 0]);
      s.addImsic(harts: 2, sBase: 0x28000000, fabricAddressWidth: 32);
      expect(s.generateAcpiTables, throwsStateError);
    });

    test('a SoC with no CPU has no MADT', () {
      final s = soc(harts: const []);
      expect(s.generateAcpiTables(), isEmpty);
    });

    test('two tables with one signature fail', () {
      final s = soc();
      s.addPeripheral(
        HarborPlic(baseAddress: 0x0C000000, sources: 32, contexts: 2),
      );
      s.addPeripheral(_ApicMaker());
      expect(
        s.generateAcpiTables,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('ACPI table APIC'),
          ),
        ),
      );
    });
  });
}

/// A peripheral that makes a second MADT.
class _ApicMaker extends BridgeModule
    with HarborDeviceTreeNodeProvider, HarborAcpiTableProvider {
  _ApicMaker() : super('ApicMaker', name: 'apic_maker') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
  }

  @override
  HarborDeviceTreeNode get dtNode => const HarborDeviceTreeNode(
    compatible: ['test,apic'],
    reg: BusAddressRange(0x10010000, 0x1000),
  );

  @override
  List<HarborAcpiTable> acpiDataTables({
    required String oemId,
    required String oemTableId,
  }) => [const HarborAcpiTable('APIC', '')];
}
