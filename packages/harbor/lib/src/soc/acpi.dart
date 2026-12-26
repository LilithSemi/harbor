import '../bus/bus.dart';
import 'cpu.dart';
import 'device_tree.dart';

/// A device nested in a [HarborAcpiDevice], such as the PHY under an MDIO bus.
class HarborAcpiChild {
  /// Four character ACPI name of the device.
  final String name;

  /// Value of `_HID`, or null for a device with no hardware ID.
  final String? hid;

  /// Value of `_ADR`, or null for a device with no address.
  final int? adr;

  /// The I2C connection of the device, written as an `I2cSerialBusV2` in
  /// its `_CRS`.
  final HarborAcpiI2cSerialBus? i2c;

  /// Device properties, emitted as a `_DSD` like [HarborAcpiDevice.properties].
  final Map<String, Object> properties;

  /// Devices nested in this device.
  final List<HarborAcpiChild> children;

  const HarborAcpiChild({
    required this.name,
    this.hid,
    this.adr,
    this.i2c,
    this.properties = const {},
    this.children = const [],
  });
}

/// A `_DSD` property value that points at a nested device.
///
/// [path] holds the names from the owner device down to the target. The
/// generator writes the full path from `\_SB`.
class HarborAcpiReference {
  final List<String> path;

  /// True when [path] starts at `\_SB` and not at the owner device.
  final bool absolute;

  const HarborAcpiReference(this.path) : absolute = false;

  const HarborAcpiReference.absolute(this.path) : absolute = true;
}

/// A window of a PCI host bridge, in the `_CRS` of the bridge.
class HarborAcpiPciWindow {
  /// The span in the CPU address space. PCI addresses are the same.
  final BusAddressRange range;

  /// True for a prefetchable window.
  final bool prefetchable;

  const HarborAcpiPciWindow(this.range, {this.prefetchable = false});
}

/// The PCI host bridge fields of a [HarborAcpiDevice].
class HarborAcpiPciHost {
  /// The PCI segment group, written as `_SEG`.
  final int segment;

  /// The first and the last bus number below the bridge.
  final int busStart;
  final int busEnd;

  /// The memory windows of the bridge.
  final List<HarborAcpiPciWindow> windows;

  const HarborAcpiPciHost({
    this.segment = 0,
    this.busStart = 0,
    this.busEnd = 0,
    this.windows = const [],
  });
}

/// An I2C client connection of a [HarborAcpiChild].
class HarborAcpiI2cSerialBus {
  /// Address of the device on the bus.
  final int address;

  /// Bus speed in Hz.
  final int speed;

  /// The address has 10 bits.
  final bool tenBit;

  /// Names from the owner device down to the bus device. Empty when the
  /// owner device is the bus.
  final List<String> source;

  const HarborAcpiI2cSerialBus({
    required this.address,
    required this.speed,
    this.tenBit = false,
    this.source = const [],
  });
}

class HarborAcpiDevice {
  /// ACPI Hardware ID
  final String hid;

  /// Optional compatible IDs
  final List<String> cid;

  /// The 4 character name of the device in the namespace, or null for a
  /// generated one. A [HarborAcpiReference.absolute] needs this name.
  final String? name;

  /// The PCI host bridge fields, or null for a device that is not a bridge.
  final HarborAcpiPciHost? pci;

  /// Unique device ID
  final int uid;

  /// MMIO regions
  final List<BusAddressRange> memory;

  /// Interrupts
  final List<int> interrupts;

  /// Device properties emitted as an ACPI `_DSD` device-properties package.
  ///
  /// This is the standard mechanism for attaching arbitrary key/value data to
  /// a device. Pairing a `compatible` property here with [hid] `"PRP0001"`
  /// lets an OS reuse its device tree driver for a device that has no native
  /// ACPI hardware ID.
  ///
  /// Values may be [String], [int], [bool], [List<int>] or [List<String>].
  final Map<String, Object> properties;

  /// Additional raw ACPI names emitted as `Name (KEY, value)` entries.
  final Map<String, Object> names;

  /// Devices nested in this device, written after its properties.
  final List<HarborAcpiChild> children;

  const HarborAcpiDevice({
    required this.hid,
    this.cid = const [],
    this.name,
    this.pci,
    this.uid = 0,
    this.memory = const [],
    this.interrupts = const [],
    this.properties = const {},
    this.names = const {},
    this.children = const [],
  });
}

mixin HarborAcpiDeviceProvider {
  /// The ACPI device node for this peripheral, or null when the peripheral has
  /// NO valid ACPI representation and must be left out of the DSDT entirely.
  ///
  /// Null is the right answer when the firmware already describes the hardware
  /// through a static ACPI table. The RISC-V CLINT is the example: the timer
  /// comes from RHCT (`TIMER_ACPI_DECLARE(aclint_mtimer, ACPI_SIG_RHCT, ...)`
  /// in drivers/clocksource/timer-riscv.c) and IPIs come from the SBI IPI
  /// extension, so Linux never needs a CLINT namespace object. Emitting one as
  /// a PRP0001 device-tree shim cannot help either, because the CLINT driver is
  /// registered with `TIMER_OF_DECLARE`, which is matched only against a real
  /// device tree and never through the platform bus.
  ///
  /// Returning null does not affect the device-tree output, which still
  /// describes the peripheral in full.
  HarborAcpiDevice? get acpiDevice;

  /// More ACPI devices for the same peripheral, after [acpiDevice].
  List<HarborAcpiDevice> get extraAcpiDevices => const [];
}

class HarborAcpiGenerator {
  /// OEM ID (6 chars max)
  final String oemId;

  /// OEM Table ID (8 chars max)
  final String oemTableId;

  /// CPU entries.
  final List<HarborCpu> cpus;

  /// Peripheral nodes implementing [HarborAcpiDeviceProvider].
  final List<HarborAcpiDeviceProvider> peripherals;

  /// Interrupt numbers assigned to peripherals by the SoC's allocator, keyed
  /// by provider.
  ///
  /// When a provider has an entry here it overrides the device's own
  /// [HarborAcpiDevice.interrupts], so interrupt numbering lives in one place
  /// rather than being hardcoded per peripheral.
  final Map<HarborAcpiDeviceProvider, List<int>> interrupts;

  /// The global system interrupt (GSI) that interrupt source 0 answers to.
  ///
  /// ACPI calls a system-wide interrupt number a GSI. An OS turns a GSI back
  /// into a controller source with `source = gsi - gsiBase`, so this offset is
  /// the origin of the whole ACPI interrupt number space. It is added to every
  /// number in [interrupts] to make the GSI in a device's `_CRS`, and it is the
  /// value the interrupt controller returns from `_GSB`. One field feeds both,
  /// so the two cannot disagree.
  ///
  /// It must also equal the `GsiBase` field of the MADT record for the same
  /// controller. Linux ties the MADT record to the namespace device by that
  /// pair (`riscv_acpi_create_gsi_map` in drivers/acpi/riscv/irq.c). If they
  /// differ, or if `_GSB` is absent, `riscv_acpi_get_gsi_info` fails and the
  /// interrupt controller never probes.
  ///
  /// `HarborSoC.interruptGsiBase` supplies this value.
  final int gsiBase;

  const HarborAcpiGenerator({
    required this.oemId,
    required this.oemTableId,
    this.cpus = const [],
    this.peripherals = const [],
    this.interrupts = const {},
    this.gsiBase = 0,
  });

  /// ACPI device nodes from the peripherals. Peripherals with no valid ACPI
  /// representation return null and are omitted.
  List<HarborAcpiDevice> get devices => [
    for (final p in peripherals) ...[
      if (p.acpiDevice != null) p.acpiDevice!,
      ...p.extraAcpiDevices,
    ],
  ];

  /// Generates the DSDT ASL source as a string.
  ///
  /// The output is intended to be fed to an ASL compiler such as `iasl`.
  String generate() {
    final buf = StringBuffer();

    buf.writeln(
      'DefinitionBlock ("", "DSDT", 2, "$oemId", "$oemTableId", 0x00000001)',
    );
    buf.writeln('{');
    buf.writeln('    Scope (\\_SB)');
    buf.writeln('    {');

    for (var i = 0; i < cpus.length; i++) {
      if (i > 0) buf.writeln();
      _writeCpu(buf, cpus[i]);
    }

    if (cpus.isNotEmpty && peripherals.isNotEmpty) buf.writeln();

    // Skip peripherals with no ACPI representation (see acpiDevice above).
    final entries = [
      for (final p in peripherals) ...[
        if (p.acpiDevice != null) (p, p.acpiDevice!, true),
        for (final extra in p.extraAcpiDevices) (p, extra, false),
      ],
    ];
    for (var i = 0; i < entries.length; i++) {
      if (i > 0) buf.writeln();
      final (provider, dev, primary) = entries[i];
      _writeDevice(
        buf,
        dev,
        i,
        primary ? (interrupts[provider] ?? dev.interrupts) : dev.interrupts,
        primary && _isInterruptController(provider),
      );
    }

    buf.writeln('    }');
    buf.writeln('}');
    return buf.toString();
  }

  void _writeCpu(StringBuffer buf, HarborCpu cpu) {
    final name = _nameSeg('C', cpu.hartId);
    buf.writeln('        Device ($name)');
    buf.writeln('        {');
    buf.writeln('            Name (_HID, "ACPI0007")');
    buf.writeln('            Name (_UID, ${_hex(cpu.hartId)})');
    buf.writeln('            Name (_STA, 0x0F)');

    final props = <MapEntry<String, Object>>[
      MapEntry('riscv,isa', cpu.isa),
      if (cpu.mmu != null) MapEntry('mmu-type', cpu.mmu!),
      if (cpu.clockFrequency != null)
        MapEntry('clock-frequency', cpu.clockFrequency!),
    ];
    _writeDsd(buf, props, indent: '            ');

    buf.writeln('        }');
  }

  /// Whether [provider] is the interrupt controller and not a device that
  /// sources interrupts.
  ///
  /// The answer comes from the device tree node's `interrupt-controller`, the
  /// same flag `HarborSoC.interruptAssignments` uses to decide which
  /// peripherals get no source number. A device therefore gets a `_GSB` if and
  /// only if the allocator hands it no interrupt, so the two views of the same
  /// topology cannot drift apart.
  static bool _isInterruptController(HarborAcpiDeviceProvider provider) =>
      provider is HarborDeviceTreeNodeProvider &&
      (provider as HarborDeviceTreeNodeProvider).dtNode.interruptController;

  void _writeDevice(
    StringBuffer buf,
    HarborAcpiDevice dev,
    int index,
    List<int> irqs,
    bool isController,
  ) {
    final name = dev.name ?? _nameSeg('D', index);
    buf.writeln('        Device ($name)');
    buf.writeln('        {');
    buf.writeln('            Name (_HID, "${dev.hid}")');

    if (dev.cid.length == 1) {
      buf.writeln('            Name (_CID, "${dev.cid.first}")');
    } else if (dev.cid.length > 1) {
      final list = dev.cid.map((c) => '"$c"').join(', ');
      buf.writeln('            Name (_CID, Package () { $list })');
    }

    buf.writeln('            Name (_UID, ${_hex(dev.uid)})');
    buf.writeln('            Name (_STA, 0x0F)');
    if (dev.pci case final pci?) {
      buf.writeln('            Name (_SEG, ${_hex(pci.segment)})');
      buf.writeln('            Name (_BBN, ${_hex(pci.busStart)})');
    }

    // _GSB: the first global system interrupt this controller owns. Linux
    // reads it to attach the controller's MADT record to this namespace
    // device, and refuses to probe the controller without it.
    if (isController) {
      buf.writeln('            Method (_GSB, 0, NotSerialized)');
      buf.writeln('            {');
      buf.writeln('                Return (${_hex(gsiBase)})');
      buf.writeln('            }');
    }

    if (dev.memory.isNotEmpty || irqs.isNotEmpty || dev.pci != null) {
      buf.writeln('            Name (_CRS, ResourceTemplate ()');
      buf.writeln('            {');
      if (dev.pci case final pci?) _writePciHost(buf, pci);
      for (final region in dev.memory) {
        _writeMemory(buf, region);
      }
      if (irqs.isNotEmpty) {
        // The allocator gives a source number. The GSI is that number offset
        // by the controller's base, the same base _GSB reports.
        final irqList = irqs.map((n) => _hex(gsiBase + n)).join(', ');
        buf.writeln(
          '                Interrupt (ResourceConsumer, Level, ActiveHigh, '
          'Exclusive)',
        );
        buf.writeln('                {');
        buf.writeln('                    $irqList');
        buf.writeln('                }');
      }
      buf.writeln('            })');
    }

    _writeDsd(
      buf,
      dev.properties.entries.toList(),
      indent: '            ',
      owner: name,
    );

    for (final child in dev.children) {
      _writeChild(buf, child, '            ', name);
    }

    for (final entry in dev.names.entries) {
      buf.writeln(
        '            Name (${_nameSegFromKey(entry.key)}, '
        '${_formatValue(entry.value)})',
      );
    }

    buf.writeln('        }');
  }

  void _writeChild(
    StringBuffer buf,
    HarborAcpiChild child,
    String indent,
    String owner,
  ) {
    buf.writeln('${indent}Device (${child.name})');
    buf.writeln('$indent{');
    if (child.hid != null) {
      buf.writeln('$indent    Name (_HID, "${child.hid}")');
    }
    if (child.adr != null) {
      buf.writeln('$indent    Name (_ADR, ${_hex(child.adr!)})');
    }
    buf.writeln('$indent    Name (_STA, 0x0F)');
    if (child.i2c case final i2c?) {
      final source = ['\\\\_SB', owner, ...i2c.source].join('.');
      final mode = i2c.tenBit ? 'AddressingMode10Bit' : 'AddressingMode7Bit';
      buf.writeln('$indent    Name (_CRS, ResourceTemplate ()');
      buf.writeln('$indent    {');
      buf.writeln(
        '$indent        I2cSerialBusV2 (${_hex16(i2c.address)}, '
        'ControllerInitiated, ${_hex32(i2c.speed)}, $mode, "$source", '
        '0x00, ResourceConsumer, , Exclusive, )',
      );
      buf.writeln('$indent    })');
    }
    _writeDsd(
      buf,
      child.properties.entries.toList(),
      indent: '$indent    ',
      owner: owner,
    );
    for (final nested in child.children) {
      _writeChild(buf, nested, '$indent    ', owner);
    }
    buf.writeln('$indent}');
  }

  void _writePciHost(StringBuffer buf, HarborAcpiPciHost pci) {
    buf.writeln(
      '                WordBusNumber (ResourceProducer, MinFixed, MaxFixed, '
      'PosDecode,',
    );
    buf.writeln('                    0x0000, // Granularity');
    buf.writeln(
      '                    ${_hex16(pci.busStart)}, // Range Minimum',
    );
    buf.writeln('                    ${_hex16(pci.busEnd)}, // Range Maximum');
    buf.writeln('                    0x0000, // Translation Offset');
    buf.writeln(
      '                    ${_hex16(pci.busEnd - pci.busStart + 1)}, // Length',
    );
    buf.writeln('                    )');
    for (final w in pci.windows) {
      final r = w.range;
      final cache = w.prefetchable ? 'Prefetchable' : 'NonCacheable';
      if (r.end <= 0x100000000) {
        buf.writeln(
          '                DWordMemory (ResourceProducer, PosDecode, '
          'MinFixed, MaxFixed, $cache, ReadWrite,',
        );
        buf.writeln('                    0x00000000, // Granularity');
        buf.writeln('                    ${_hex32(r.start)}, // Range Minimum');
        buf.writeln(
          '                    ${_hex32(r.end - 1)}, // Range Maximum',
        );
        buf.writeln('                    0x00000000, // Translation Offset');
        buf.writeln('                    ${_hex32(r.size)}, // Length');
      } else {
        buf.writeln(
          '                QWordMemory (ResourceProducer, PosDecode, '
          'MinFixed, MaxFixed, $cache, ReadWrite,',
        );
        buf.writeln('                    0x0000000000000000, // Granularity');
        buf.writeln('                    ${_hex64(r.start)}, // Range Minimum');
        buf.writeln(
          '                    ${_hex64(r.end - 1)}, // Range Maximum',
        );
        buf.writeln(
          '                    0x0000000000000000, // Translation Offset',
        );
        buf.writeln('                    ${_hex64(r.size)}, // Length');
      }
      buf.writeln('                    )');
    }
  }

  void _writeMemory(StringBuffer buf, BusAddressRange region) {
    // Use the compact 32-bit descriptor when the whole range fits, otherwise
    // fall back to the 64-bit QWord descriptor.
    if (region.end <= 0x100000000) {
      buf.writeln(
        '                Memory32Fixed (ReadWrite, '
        '${_hex32(region.start)}, ${_hex32(region.size)})',
      );
      return;
    }

    buf.writeln(
      '                QWordMemory (ResourceConsumer, PosDecode, MinFixed, '
      'MaxFixed, NonCacheable, ReadWrite,',
    );
    buf.writeln('                    0x0000000000000000, // Granularity');
    buf.writeln(
      '                    ${_hex64(region.start)}, // Range Minimum',
    );
    buf.writeln(
      '                    ${_hex64(region.end - 1)}, // Range Maximum',
    );
    buf.writeln(
      '                    0x0000000000000000, // Translation Offset',
    );
    buf.writeln('                    ${_hex64(region.size)}, // Length');
    buf.writeln('                    )');
  }

  void _writeDsd(
    StringBuffer buf,
    List<MapEntry<String, Object>> props, {
    required String indent,
    String? owner,
  }) {
    if (props.isEmpty) return;
    // Standard ACPI device-properties UUID for _DSD.
    buf.writeln('${indent}Name (_DSD, Package ()');
    buf.writeln('$indent{');
    buf.writeln('$indent    ToUUID ("daffd814-6eba-4d8c-8a91-bc9bbf4aa301"),');
    buf.writeln('$indent    Package ()');
    buf.writeln('$indent    {');
    for (final p in props) {
      buf.writeln(
        '$indent        Package () { "${p.key}", '
        '${_formatValue(p.value, owner)} },',
      );
    }
    buf.writeln('$indent    }');
    buf.writeln('$indent})');
  }

  /// Builds a 4-character ACPI NameSeg from a [prefix] and numeric [index].
  String _nameSeg(String prefix, int index) {
    final hex = index.toRadixString(16).toUpperCase();
    final room = 4 - prefix.length;
    final tail = hex.length >= room
        ? hex.substring(hex.length - room)
        : hex.padLeft(room, '0');
    return '$prefix$tail';
  }

  /// Sanitizes an arbitrary [key] into a valid 4-character ACPI NameSeg.
  String _nameSegFromKey(String key) {
    var s = key.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9_]'), '_');
    if (s.isEmpty) s = '_';
    if (RegExp(r'[0-9]').hasMatch(s[0])) s = '_$s';
    if (s.length > 4) s = s.substring(0, 4);
    return s.padRight(4, '_');
  }

  String _hex(int v) => '0x${v.toRadixString(16).toUpperCase()}';

  String _hex16(int v) =>
      '0x${v.toRadixString(16).toUpperCase().padLeft(4, '0')}';

  String _hex32(int v) =>
      '0x${v.toRadixString(16).toUpperCase().padLeft(8, '0')}';

  String _hex64(int v) =>
      '0x${v.toRadixString(16).toUpperCase().padLeft(16, '0')}';

  String _formatValue(Object value, [String? owner]) {
    if (value is HarborAcpiReference) {
      if (value.absolute) return '\\_SB.${value.path.join('.')}';
      return '\\_SB.$owner.${value.path.join('.')}';
    }
    if (value is String) return '"$value"';
    if (value is bool) return value ? 'One' : 'Zero';
    if (value is int) return _hex(value);
    if (value is List<int>) {
      return 'Package () { ${value.map(_hex).join(', ')} }';
    }
    if (value is List<String>) {
      return 'Package () { ${value.map((s) => '"$s"').join(', ')} }';
    }
    if (value is List) {
      return 'Package () { '
          '${value.map((e) => _formatValue(e as Object, owner)).join(', ')} }';
    }
    return '"$value"';
  }
}

/// An ACPI data table other than the DSDT, as iasl data table source.
class HarborAcpiTable {
  /// The 4 character signature, such as `MCFG`.
  final String signature;

  /// The iasl source text.
  final String text;

  const HarborAcpiTable(this.signature, this.text);
}

/// A peripheral that has ACPI data tables besides its DSDT device.
mixin HarborAcpiTableProvider {
  /// The tables of this peripheral. [oemId] and [oemTableId] are the ones of
  /// the DSDT.
  List<HarborAcpiTable> acpiDataTables({
    required String oemId,
    required String oemTableId,
  });
}

/// One ECAM region of an MCFG table.
class HarborAcpiMcfgRegion {
  /// Base address of the ECAM space of [busStart].
  final int base;

  /// The PCI segment group.
  final int segment;

  /// The first and the last bus number of the region.
  final int busStart;
  final int busEnd;

  const HarborAcpiMcfgRegion({
    required this.base,
    this.segment = 0,
    this.busStart = 0,
    this.busEnd = 0,
  });
}

/// Makes the iasl source of an MCFG table with [regions].
HarborAcpiTable harborAcpiMcfg({
  required String oemId,
  required String oemTableId,
  required List<HarborAcpiMcfgRegion> regions,
}) {
  String hex(int v, int digits) =>
      v.toRadixString(16).toUpperCase().padLeft(digits, '0');
  String offset(int o) => '[${hex(o, 3)}h ${o.toString().padLeft(4, '0')}';
  final length = 44 + 16 * regions.length;
  final buf = StringBuffer()
    ..writeln(
      '${offset(0)}   4]                    Signature : "MCFG"    '
      '[Memory Mapped Configuration Table]',
    )
    ..writeln(
      '${offset(4)}   4]                 Table Length : ${hex(length, 8)}',
    )
    ..writeln('${offset(8)}   1]                     Revision : 01')
    ..writeln('${offset(9)}   1]                     Checksum : 00')
    ..writeln('${offset(10)}   6]                       Oem ID : "$oemId"')
    ..writeln('${offset(16)}   8]                 Oem Table ID : "$oemTableId"')
    ..writeln('${offset(24)}   4]                 Oem Revision : 00000001')
    ..writeln('${offset(28)}   4]              Asl Compiler ID : "INTL"')
    ..writeln('${offset(32)}   4]        Asl Compiler Revision : 20230628')
    ..writeln()
    ..writeln(
      '${offset(36)}   8]                     Reserved : 0000000000000000',
    );
  var at = 44;
  for (final r in regions) {
    buf
      ..writeln()
      ..writeln(
        '${offset(at)}   8]                 Base Address : ${hex(r.base, 16)}',
      )
      ..writeln(
        '${offset(at + 8)}   2]         Segment Group Number : ${hex(r.segment, 4)}',
      )
      ..writeln(
        '${offset(at + 10)}   1]             Start Bus Number : ${hex(r.busStart, 2)}',
      )
      ..writeln(
        '${offset(at + 11)}   1]               End Bus Number : ${hex(r.busEnd, 2)}',
      )
      ..writeln(
        '${offset(at + 12)}   4]                     Reserved : 00000000',
      );
    at += 16;
  }
  return HarborAcpiTable('MCFG', buf.toString());
}

/// One hart in a MADT, as a RISC-V Interrupt Controller (RINTC) structure.
class HarborAcpiRintc {
  /// The hart ID. The ACPI processor UID is the same value, as the `_UID` of
  /// the processor device.
  final int hartId;

  /// The External Interrupt Controller ID: the PLIC or APLIC ID in bits 31:24
  /// and the PLIC context or the APLIC IDC of the hart in bits 15:0.
  final int externalInterruptControllerId;

  /// Address of the supervisor interrupt file of the hart, or 0 with no IMSIC.
  final int imsicBase;

  /// Size of that interrupt file and its guest files.
  final int imsicSize;

  const HarborAcpiRintc({
    required this.hartId,
    this.externalInterruptControllerId = 0,
    this.imsicBase = 0,
    this.imsicSize = 0,
  });
}

/// The incoming MSI controller (IMSIC) structure of a MADT.
class HarborAcpiImsic {
  final int supervisorIdentities;
  final int guestIdentities;
  final int guestIndexBits;
  final int hartIndexBits;
  final int groupIndexBits;
  final int groupIndexShift;

  const HarborAcpiImsic({
    required this.supervisorIdentities,
    required this.guestIdentities,
    required this.guestIndexBits,
    required this.hartIndexBits,
    required this.groupIndexBits,
    required this.groupIndexShift,
  });
}

/// The PLIC structure of a MADT.
class HarborAcpiPlic {
  final int id;
  final int sources;
  final int maxPriority;
  final int base;
  final int size;

  /// The GSI of source 0. It is the `_GSB` of the PLIC device in the DSDT.
  final int gsiBase;

  const HarborAcpiPlic({
    this.id = 0,
    required this.sources,
    required this.maxPriority,
    required this.base,
    required this.size,
    required this.gsiBase,
  });
}

/// The APLIC structure of a MADT.
class HarborAcpiAplic {
  final int id;

  /// The interrupt delivery controls, or 0 for MSI delivery.
  final int idcs;
  final int sources;
  final int base;
  final int size;

  /// The GSI of source 0. It is the `_GSB` of the APLIC device in the DSDT.
  final int gsiBase;

  const HarborAcpiAplic({
    this.id = 0,
    required this.idcs,
    required this.sources,
    required this.base,
    required this.size,
    required this.gsiBase,
  });
}

/// Makes the iasl source of a MADT (signature `APIC`) with one RINTC for each
/// of [harts], then the IMSIC, APLIC and PLIC structures that are set.
HarborAcpiTable harborAcpiMadt({
  required String oemId,
  required String oemTableId,
  required List<HarborAcpiRintc> harts,
  HarborAcpiImsic? imsic,
  HarborAcpiAplic? aplic,
  HarborAcpiPlic? plic,
}) {
  String hex(int v, int digits) =>
      v.toRadixString(16).toUpperCase().padLeft(digits, '0');
  String field(int at, int bytes, String name, String value) =>
      '[${hex(at, 3)}h ${at.toString().padLeft(4, '0')} '
      '${bytes.toString().padLeft(3)}] ${name.padLeft(32)} : $value';
  const rintcBytes = 36;
  const imsicBytes = 16;
  const plicBytes = 36;
  const aplicBytes = 36;
  final length =
      44 +
      rintcBytes * harts.length +
      (imsic == null ? 0 : imsicBytes) +
      (aplic == null ? 0 : aplicBytes) +
      (plic == null ? 0 : plicBytes);
  final buf = StringBuffer()
    ..writeln(
      '${field(0, 4, 'Signature', '"APIC"')}    '
      '[Multiple APIC Description Table (MADT)]',
    )
    ..writeln(field(4, 4, 'Table Length', hex(length, 8)))
    ..writeln(field(8, 1, 'Revision', '06'))
    ..writeln(field(9, 1, 'Checksum', '00'))
    ..writeln(field(10, 6, 'Oem ID', '"$oemId"'))
    ..writeln(field(16, 8, 'Oem Table ID', '"$oemTableId"'))
    ..writeln(field(24, 4, 'Oem Revision', '00000001'))
    ..writeln(field(28, 4, 'Asl Compiler ID', '"INTL"'))
    ..writeln(field(32, 4, 'Asl Compiler Revision', '20230628'))
    ..writeln()
    ..writeln(field(36, 4, 'Local Apic Address', '00000000'))
    ..writeln(field(40, 4, 'Flags (decoded below)', '00000000'))
    ..writeln('${' ' * 23}PC-AT Compatibility : 0');
  var at = 44;
  void head(int type, String what, int bytes) => buf
    ..writeln()
    ..writeln('${field(at, 1, 'Subtable Type', hex(type, 2))} [$what]')
    ..writeln(field(at + 1, 1, 'Length', hex(bytes, 2)))
    ..writeln(field(at + 2, 1, 'Version', '01'));
  for (final h in harts) {
    head(0x18, 'RISC-V Interrupt Controller', rintcBytes);
    buf
      ..writeln(field(at + 3, 1, 'Reserved', '00'))
      ..writeln(field(at + 4, 4, 'Flags', '00000001'))
      ..writeln(field(at + 8, 8, 'HartId', hex(h.hartId, 16)))
      ..writeln(field(at + 16, 4, 'Uid', hex(h.hartId, 8)))
      ..writeln(
        field(at + 20, 4, 'ExtIntcId', hex(h.externalInterruptControllerId, 8)),
      )
      ..writeln(field(at + 24, 8, 'ImsicAddr', hex(h.imsicBase, 16)))
      ..writeln(field(at + 32, 4, 'ImsicSize', hex(h.imsicSize, 8)));
    at += rintcBytes;
  }
  if (imsic != null) {
    head(0x19, 'RISC-V Incoming MSI Controller', imsicBytes);
    buf
      ..writeln(field(at + 3, 1, 'Reserved', '00'))
      ..writeln(field(at + 4, 4, 'Flags', '00000000'))
      ..writeln(field(at + 8, 2, 'NumIds', hex(imsic.supervisorIdentities, 4)))
      ..writeln(field(at + 10, 2, 'NumGuestIds', hex(imsic.guestIdentities, 4)))
      ..writeln(
        field(at + 12, 1, 'GuestIndexBits', hex(imsic.guestIndexBits, 2)),
      )
      ..writeln(field(at + 13, 1, 'HartIndexBits', hex(imsic.hartIndexBits, 2)))
      ..writeln(
        field(at + 14, 1, 'GroupIndexBits', hex(imsic.groupIndexBits, 2)),
      )
      ..writeln(
        field(at + 15, 1, 'GroupIndexShift', hex(imsic.groupIndexShift, 2)),
      );
    at += imsicBytes;
  }
  if (aplic != null) {
    head(0x1A, 'RISC-V APLIC Interrupt Controller', aplicBytes);
    buf
      ..writeln(field(at + 3, 1, 'Id', hex(aplic.id, 2)))
      ..writeln(field(at + 4, 4, 'Flags', '00000000'))
      ..writeln(field(at + 8, 8, 'HwId', hex(0, 16)))
      ..writeln(field(at + 16, 2, 'NumIdcs', hex(aplic.idcs, 4)))
      ..writeln(field(at + 18, 2, 'NumSources', hex(aplic.sources, 4)))
      ..writeln(field(at + 20, 4, 'GsiBase', hex(aplic.gsiBase, 8)))
      ..writeln(field(at + 24, 8, 'BaseAddr', hex(aplic.base, 16)))
      ..writeln(field(at + 32, 4, 'Size', hex(aplic.size, 8)));
    at += aplicBytes;
  }
  if (plic != null) {
    head(0x1B, 'RISC-V PLIC Interrupt Controller', plicBytes);
    buf
      ..writeln(field(at + 3, 1, 'Id', hex(plic.id, 2)))
      ..writeln(field(at + 4, 8, 'HwId', hex(0, 16)))
      ..writeln(field(at + 12, 2, 'NumIrqs', hex(plic.sources, 4)))
      ..writeln(field(at + 14, 2, 'MaxPrio', hex(plic.maxPriority, 4)))
      ..writeln(field(at + 16, 4, 'Flags', '00000000'))
      ..writeln(field(at + 20, 4, 'Size', hex(plic.size, 8)))
      ..writeln(field(at + 24, 8, 'BaseAddr', hex(plic.base, 16)))
      ..writeln(field(at + 32, 4, 'GsiBase', hex(plic.gsiBase, 8)));
    at += plicBytes;
  }
  return HarborAcpiTable('APIC', buf.toString());
}
