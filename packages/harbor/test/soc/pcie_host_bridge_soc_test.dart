// The PCIe host bridge on a SoC: the address map, the device tree and ACPI
// text, the tag split and the build checks.

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/pcie_host_bridge_soc_rig.dart';

void main() {
  tearDown(() async => Simulator.reset());

  group('the SoC map', () {
    test('the windows sit where the options put them', () {
      final rig = HostBridgeRig.make();
      final bridge = hostBridgeOf(rig);
      expect(rig.soc.validate(), isEmpty);
      expect(bridge.dtNode.reg, const BusAddressRange(hbEcamBase, 1 << 20));
      expect(bridge.secondarySlaves, [
        (
          busInterfaceName: 'mem',
          range: const BusAddressRange(hbMemBase, hbWindow),
        ),
        (
          busInterfaceName: 'pref',
          range: const BusAddressRange(hbPrefBase, hbWindow),
        ),
        (
          busInterfaceName: 'status',
          range: const BusAddressRange(hbStatusBase, 0x1000),
        ),
      ]);
    });

    test('a window over the PCIe status page is an overlap', () {
      final rig = HostBridgeRig.make(
        options: const HarborPcieHostBridgeOptions(
          ecamBase: hbEcamBase,
          memBase: hbPcieStatusBase,
          memBytes: 0x10000,
          prefBytes: 0,
          statusBase: hbStatusBase,
        ),
      );
      expect(rig.soc.validate(), contains(contains('overlaps')));
    });

    test('the forward is the one master the bridge adds', () {
      final with_ = HostBridgeRig.make();
      final without = HostBridgeRig.make(options: null);
      expect(with_.soc.masters.length, without.soc.masters.length + 1);
      expect(with_.soc.masters, contains(hostBridgeOf(with_)));
      expect(hostBridgeOf(with_).forwardDepth, 8);
      expect(with_.block.hostBridge, isNotNull);
      expect(without.block.hostBridge, isNull);
    });

    test('the map validates with one host bridge', () {
      final rig = HostBridgeRig.make();
      expect(rig.soc.validate(), isEmpty);
      expect(
        rig.soc.peripherals.whereType<HarborPcieHostBridge>(),
        hasLength(1),
      );
    });
  });

  group('the tags', () {
    test('the DMA takes 0 to 27 and the bridge 28 to 31', () {
      final rig = HostBridgeRig.make();
      expect(rig.block.dma!.completionTags, (first: 0, count: 28));
      expect(hostBridgeOf(rig).completionTags, (first: 28, count: 4));
      final clients = {
        for (final c in rig.block.router.clients) c.name: c.completionTags,
      };
      expect(clients['dma'], (first: 0, count: 28));
      expect(clients['hb'], (first: 28, count: 4));
      expect(clients['mem'], isNull);
    });

    test('a range past tag 31 fails the build', () {
      expect(
        () => HostBridgeRig.make(
          options: const HarborPcieHostBridgeOptions(
            ecamBase: hbEcamBase,
            memBase: hbMemBase,
            memBytes: hbWindow,
            prefBytes: 0,
            statusBase: hbStatusBase,
            firstTag: 30,
          ),
        ),
        throwsRangeError,
      );
    });

    test('BAR4 must hold the bridge registers', () {
      expect(() => HostBridgeRig.make(bar4Bytes: 0), throwsArgumentError);
    });
  });

  group('the MSI target', () {
    test('the forward range is the span of the supervisor files only', () {
      final rig = HostBridgeRig.make();
      final imsic = rig.imsic!;
      expect(rig.soc.validate(), isEmpty);
      expect(rig.soc.peripherals, contains(imsic));
      expect(hostBridgeOf(rig).msiTarget, same(imsic));
      expect(hostBridgeOf(rig).forwardRanges, [
        const BusAddressRange(hbImsicBase, 0x1000),
      ]);
      expect(imsic.mRange, const BusAddressRange(hbImsicMBase, 0x1000));
      expect(imsic.fabricAddressWidth, 32);
    });

    test('a bridge with no IMSIC fails the build', () {
      expect(
        () => HostBridgeRig.make(withImsic: false),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('needs one HarborImsic'),
          ),
        ),
      );
    });

    test('a bridge needs AIA routing', () {
      for (final make in [
        () => HostBridgeRig.make(withPlic: true),
        () => HostBridgeRig.make(msiAplic: false),
      ]) {
        expect(
          make,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('needs AIA interrupt routing'),
            ),
          ),
        );
      }
      final rig = HostBridgeRig.make();
      final routing = HarborInterruptRouting.forSoC(rig.soc)!;
      expect(routing.aplic!.delivery, HarborAplicDelivery.msi);
      expect(routing.imsic, same(rig.imsic));
      expect(rig.soc.masters, contains(routing.aplic));
    });

    test('the depth must be 1 to 255', () {
      HarborPcieHostBridgeOptions options(int depth) =>
          HarborPcieHostBridgeOptions(
            ecamBase: hbEcamBase,
            memBase: hbMemBase,
            memBytes: hbWindow,
            prefBytes: 0,
            statusBase: hbStatusBase,
            forwardDepth: depth,
          );
      for (final depth in [0, 256]) {
        expect(
          () => HostBridgeRig.make(options: options(depth)),
          throwsA(
            isA<RangeError>().having(
              (e) => e.name,
              'name',
              'hostBridge.forwardDepth',
            ),
          ),
        );
      }
      expect(
        hostBridgeOf(HostBridgeRig.make(options: options(3))).forwardDepth,
        3,
      );
    });
  });

  group('the device tree', () {
    late String dts;

    setUp(() => dts = HostBridgeRig.make().soc.generateDts());

    test('the host bridge node', () {
      expect(dts, contains('pci@30000000 {'));
      expect(dts, contains('compatible = "pci-host-ecam-generic";'));
      expect(dts, contains('reg = <0x30000000 0x100000>;'));
      expect(dts, contains('device_type = "pci";'));
      expect(dts, contains('#address-cells = <3>;'));
      expect(dts, contains('#size-cells = <2>;'));
      expect(dts, contains('bus-range = <0 0>;'));
      expect(
        dts,
        contains(
          'ranges = <0x2000000 0x0 0x40000000 0x40000000 0x0 0x10000000 '
          '0x43000000 0x0 0x50000000 0x50000000 0x0 0x10000000>;',
        ),
      );
      expect(
        dts,
        contains(
          'dma-ranges = <0x43000000 0x0 0x80000000 0x80000000 0x0 0x2000>;',
        ),
      );
      expect(dts, contains('msi-parent = <&imsic_s>;'));
    });

    test('the msi-parent is the supervisor imsics node', () {
      expect(dts, contains('imsic_s: interrupt-controller@28000000 {'));
      expect(dts, contains('compatible = "harbor,imsics", "riscv,imsics";'));
      expect(dts, contains('msi-controller;'));
    });

    test('the status page has a node', () {
      expect(
        dts,
        contains('pcie_host_bridge_status: bridge-status@20001000 {'),
      );
      expect(dts, contains('compatible = "harbor,pcie-host-bridge-status";'));
      expect(dts, contains('reg = <0x20001000 0x1000>;'));
    });

    test('a PREF window above 4 GiB gives two address cells', () {
      final soc = HostBridgeRig.make(options: hbHighPref).soc;
      expect(soc.validate(), isEmpty);
      final wide = soc.generateDts();
      expect(wide, contains('#address-cells = <2>;'));
      expect(wide, contains('pci@30000000 {'));
      expect(wide, contains('reg = <0x0 0x30000000 0x100000>;'));
      expect(
        wide,
        contains(
          'ranges = <0x2000000 0x0 0x40000000 0x0 0x40000000 0x0 0x10000000 '
          '0x43000000 0x1 0x0 0x1 0x0 0x0 0x10000000>;',
        ),
      );
      expect(
        wide,
        contains(
          'dma-ranges = <0x43000000 0x0 0x80000000 0x0 0x80000000 '
          '0x0 0x2000>;',
        ),
      );
    });

    test('a SoC below 4 GiB keeps its one address cell text', () {
      expect(dts, contains('#address-cells = <1>;'));
      expect(dts, isNot(contains('#address-cells = <2>;')));
    });

    test('a MEM window above 4 GiB takes the 64 bit memory space code', () {
      final soc = HostBridgeRig.make(
        options: const HarborPcieHostBridgeOptions(
          ecamBase: hbEcamBase,
          memBase: 0x100000000,
          memBytes: hbWindow,
          prefBytes: 0,
          statusBase: hbStatusBase,
        ),
      ).soc;
      expect(
        soc.generateDts(),
        contains('ranges = <0x3000000 0x1 0x0 0x1 0x0 0x0 0x10000000>;'),
      );
    });
  });

  group('ACPI', () {
    test('the DSDT has the host bridge', () {
      final soc = HostBridgeRig.make().soc;
      final asl = soc.generateAcpi();
      expect(asl, contains('Device (PCI0)'));
      expect(asl, contains('Name (_HID, "PNP0A08")'));
      expect(asl, contains('Name (_CID, "PNP0A03")'));
      expect(asl, contains('Name (_SEG, 0x0)'));
      expect(asl, contains('Name (_BBN, 0x0)'));
      expect(asl, contains('WordBusNumber (ResourceProducer'));
      expect(
        asl,
        contains(
          'DWordMemory (ResourceProducer, PosDecode, MinFixed, MaxFixed, '
          'NonCacheable, ReadWrite,',
        ),
      );
      expect(asl, contains('0x40000000, // Range Minimum'));
      expect(asl, contains('0x4FFFFFFF, // Range Maximum'));
      expect(asl, contains('Prefetchable, ReadWrite,'));
      expect(asl, contains('0x50000000, // Range Minimum'));
      expect(asl, isNot(contains('msi-parent')));
    });

    test('the MCFG table has one region of bus 0', () {
      final tables = HostBridgeRig.make().soc.generateAcpiTables();
      expect(tables.keys, ['APIC', 'MCFG']);
      final text = tables['MCFG']!.text;
      expect(text, contains('Signature : "MCFG"'));
      expect(text, contains('Table Length : 0000003C'));
      expect(text, contains('Base Address : 0000000030000000'));
      expect(text, contains('Segment Group Number : 0000'));
      expect(text, contains('Start Bus Number : 00'));
      expect(text, contains('End Bus Number : 00'));
      expect(RegExp(r'Base Address').allMatches(text), hasLength(1));
    });

    test('the SoC MADT has the RINTC, the IMSIC and the APLIC', () {
      final soc = HostBridgeRig.make().soc;
      final text = soc.generateAcpiTables()['APIC']!.text;
      expect(text, contains('Signature : "APIC"'));
      expect(text, contains('Table Length : 00000084'));
      expect(text, contains('Revision : 06'));
      expect(text, contains('Oem ID : "LILSEM"'));
      expect(
        text,
        contains('Subtable Type : 18 [RISC-V Interrupt Controller]'),
      );
      expect(text, contains('Length : 24'));
      expect(text, isNot(contains('Processor Enabled')));
      expect(text, contains('HartId : 0000000000000000'));
      expect(text, contains('Uid : 00000000'));
      expect(text, contains('ExtIntcId : 00000000'));
      expect(text, contains('ImsicAddr : 0000000028000000'));
      expect(text, contains('ImsicSize : 00001000'));
      expect(
        text,
        contains('Subtable Type : 19 [RISC-V Incoming MSI Controller]'),
      );
      expect(text, contains('Length : 10'));
      expect(text, contains('NumIds : 003F'));
      expect(text, contains('HartIndexBits : 00'));
      expect(text, contains('GroupIndexShift : 18'));
      // The APLIC sends MSIs, so it has no IDC. The entry is its S domain,
      // the same as the DT node, and its GSI base is the _GSB.
      expect(
        text,
        contains('Subtable Type : 1A [RISC-V APLIC Interrupt Controller]'),
      );
      expect(text, contains('HwId : 0000000000000000'));
      expect(text, contains('NumIdcs : 0000'));
      expect(text, contains('NumSources : 001F'));
      expect(text, contains('GsiBase : 00000000'));
      expect(text, contains('BaseAddr : 000000000C004000'));
      expect(text, contains('Size : 00004000'));
      final dts = soc.generateDts();
      expect(dts, contains('aplic_s: interrupt-controller@c004000'));
      expect(dts, contains('riscv,num-sources = <31>;'));
      expect(RegExp('Subtable Type').allMatches(text), hasLength(3));
      expect(soc.generateAcpi(), contains('Return (0x0)'));
    });

    test('acpiTables false writes no host bridge table', () {
      final soc = HostBridgeRig.make(
        options: const HarborPcieHostBridgeOptions(
          ecamBase: hbEcamBase,
          memBase: hbMemBase,
          memBytes: hbWindow,
          prefBase: hbPrefBase,
          prefBytes: hbWindow,
          statusBase: hbStatusBase,
          acpiTables: false,
        ),
      ).soc;
      final asl = soc.generateAcpi();
      expect(asl, isNot(contains('PNP0A08')));
      expect(asl, isNot(contains('PCI0')));
      expect(soc.generateAcpiTables().keys, ['APIC']);
      final dts = soc.generateDts();
      expect(dts, contains('pci-host-ecam-generic'));
      expect(dts, contains('msi-parent = <&imsic_s>;'));
      expect(dts, contains('"harbor,pcie-host-bridge-status"'));
    });
  });

  group('the build checks', () {
    test('a host bridge build is not a VGA controller', () {
      expect(
        () => HostBridgeRig.make(
          classCode: HarborPcieEndpointConfig.defaultClassCode,
        ),
        throwsArgumentError,
      );
      final rig = HostBridgeRig.make();
      expect(rig.link.config.classCode, 0x058000);
    });

    test('a second host bridge fails the build', () {
      final rig = HostBridgeRig.make();
      expect(
        () => rig.soc.addPcieFunctions(
          link: rig.link,
          baseAddress: 0x21000000,
          bar2Memory: hbSramBase,
          dmaChannels: 0,
          memoryRanges: const [BusAddressRange(hbSramBase, hbSramSize)],
          hostBridge: hbOptions,
          name: 'pcie2',
        ),
        throwsStateError,
      );
    });

    test('dma-ranges and INB_SIZE are the BAR2 window, not the range', () {
      final rig = HostBridgeRig.make(rangeBytes: 0x4000);
      expect(
        rig.soc.generateDts(),
        contains(
          'dma-ranges = <0x43000000 0x0 0x80000000 0x80000000 0x0 0x2000>;',
        ),
      );
      expect(hostBridgeOf(rig).dramBytes, 0x2000);
    });

    test('BAR2 that covers all of DRAM gives the DRAM size', () {
      final rig = HostBridgeRig.make();
      expect(hostBridgeOf(rig).dramBytes, hbSramSize);
      expect(
        rig.soc.generateDts(),
        contains(
          'dma-ranges = <0x43000000 0x0 0x80000000 0x80000000 0x0 0x2000>;',
        ),
      );
    });

    test('a BAR2 past the memory range fails the build', () {
      expect(() => HostBridgeRig.make(rangeBytes: 0x1000), throwsArgumentError);
    });

    test('a module on its own clock needs a crossing to the fabric', () {
      HarborSoC make({required bool cross}) {
        final soc = HarborSoC(
          name: 'OwnClockSoc',
          compatible: 'test,own-clock',
          fabricKind: HarborFabricKind.axi4,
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
        soc.addPeripheral(
          HarborPcieHostBridge(
            clk: soc.addInput('other_clk', SimpleClockGenerator(16).clk),
            reset: soc.addInput('other_reset', Logic()),
            completerId: Logic(width: 16),
            maxPayload: Logic(width: 3),
            maxReadRequest: Logic(width: 3),
            busMasterEnable: Logic(),
            cplUnclaimed: Logic(width: 16),
            rx: HarborPcieStream(width: 64, name: 'own_rx'),
            tx: HarborPcieStream(width: 64, name: 'own_tx'),
            clockHz: 62500000,
            addressWidth: 32,
            memBytes: hbWindow,
            prefBytes: 0,
            ecamBase: hbEcamBase,
            memBase: hbMemBase,
            forwardRanges: const [BusAddressRange(hbImsicBase, 0x1000)],
            ownClock: true,
            crossFabricClock: cross,
          ),
        );
        soc.addMaster(HostBridgeSocCpu()).pullUp(soc);
        return soc;
      }

      expect(() => make(cross: false).buildFabric(), throwsStateError);
      make(cross: true).buildFabric();
    });
  });

  group('the user clock is the fabric clock', () {
    test('the bridge ports cross to the fabric clock', () {
      final rig = HostBridgeRig.make(sameClock: true);
      expect(rig.soc.validate(), isEmpty);
      rig.soc.buildFabric();
      final crossed = harborCrossedPorts(hostBridgeOf(rig));
      expect(crossed['mem'], isNotNull);
      expect(crossed['pref'], isNotNull);
      expect(crossed['bus'], isNotNull);
    });
  });

  group('Wishbone', () {
    test('a shared Wishbone grant for the BAR2 completer fails the build', () {
      expect(
        () => HostBridgeRig.make(
          kind: HarborFabricKind.wishbone,
          fabricTopology: HarborFabricTopology.shared,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('own channel'), contains('AXI4')),
          ),
        ),
      );
      expect(
        HostBridgeRig.make(kind: HarborFabricKind.wishbone).soc.validate(),
        isEmpty,
      );
      expect(
        HostBridgeRig.make(
          fabricTopology: HarborFabricTopology.shared,
        ).soc.validate(),
        isEmpty,
      );
    });

    test('memoryRanges over a bridge window fails the build', () {
      const sram = BusAddressRange(hbSramBase, hbSramSize);
      for (final kind in HarborFabricKind.values) {
        expect(
          () => HostBridgeRig.make(
            kind: kind,
            memoryRanges: const [sram, BusAddressRange(hbMemBase, 0x1000)],
          ),
          throwsA(
            isA<ArgumentError>().having((e) => e.name, 'name', 'memoryRanges'),
          ),
          reason: kind.name,
        );
      }
      final rig = HostBridgeRig.make(
        kind: HarborFabricKind.wishbone,
        memoryRanges: const [
          sram,
          BusAddressRange(hbEcamBase - 0x1000, 0x1000),
        ],
      );
      expect(
        rig.soc.peripherals.whereType<HarborPcieHostBridge>(),
        hasLength(1),
      );
    });

    test(
      'the helper builds on a Wishbone fabric',
      () async {
        final rig = HostBridgeRig.make(kind: HarborFabricKind.wishbone);
        expect(rig.soc.validate(), isEmpty);
        final routing = HarborInterruptRouting.forSoC(rig.soc)!;
        rig.soc.buildFabric();
        routing.connectSoCSources(rig.soc);
        rig.soc.input('clk').srcConnection! <= rig.sysClk;
        final reset = Logic(name: 'reset')..inject(0);
        rig.soc.input('reset').srcConnection! <= reset;
        await rig.soc.build();
        expect(rig.soc.generateDts(), contains('pci-host-ecam-generic'));
        expect(rig.soc.generateAcpi(), contains('PNP0A08'));
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  });

  group('ACPI above 4 GiB', () {
    test('a PREF window above 4 GiB is a QWordMemory', () {
      final asl = HostBridgeRig.make(options: hbHighPref).soc.generateAcpi();
      expect(
        asl,
        contains(
          'QWordMemory (ResourceProducer, PosDecode, MinFixed, MaxFixed, '
          'Prefetchable, ReadWrite,',
        ),
      );
      expect(asl, contains('0x0000000100000000, // Range Minimum'));
      expect(asl, contains('0x000000010FFFFFFF, // Range Maximum'));
      expect(asl, contains('0x0000000010000000, // Length'));
      expect(
        asl,
        contains(
          'DWordMemory (ResourceProducer, PosDecode, MinFixed, MaxFixed, '
          'NonCacheable, ReadWrite,',
        ),
        reason: 'the MEM window stays a DWord descriptor',
      );
    });
  });
}
