import '../peripherals/register_map.dart';
import 'cpu.dart';

/// An interrupt sourced by a peripheral, as described in a CMSIS-SVD file.
class HarborSvdInterrupt {
  /// Interrupt name (a valid identifier).
  final String name;

  /// Interrupt number.
  final int value;

  /// Optional human-readable description.
  final String? description;

  const HarborSvdInterrupt({
    required this.name,
    required this.value,
    this.description,
  });
}

/// A peripheral as described in a CMSIS-SVD file.
///
/// This is an immutable value object. Devices implement
/// [HarborSvdPeripheralProvider] and return one of these from
/// [HarborSvdPeripheralProvider.svdPeripheral].
///
/// The register-level detail is carried by an optional [HarborRegisterMap],
/// the same register description the peripheral uses to implement its MMIO
/// logic. Each register in that map becomes a `<register>` in the SVD output.
class HarborSvdPeripheral {
  /// Peripheral name (a valid identifier, e.g. `UART0`).
  final String name;

  /// Optional description.
  final String? description;

  /// MMIO base address.
  final int baseAddress;

  /// Size of the peripheral's address block, in bytes.
  final int size;

  /// Optional group name used to share register definitions between
  /// peripherals of the same type (e.g. `UART`).
  final String? groupName;

  /// Interrupts this peripheral sources.
  final List<HarborSvdInterrupt> interrupts;

  /// Register map of the peripheral. The SVD has one register for each map
  /// register and one field for each map field.
  final HarborRegisterMap? registers;

  const HarborSvdPeripheral({
    required this.name,
    required this.baseAddress,
    required this.size,
    this.description,
    this.groupName,
    this.interrupts = const [],
    this.registers,
  });
}

/// Interface for devices that contribute a peripheral to a CMSIS-SVD file.
///
/// Implement this on any peripheral module to enable automatic SVD
/// generation. The getter is independent of [dtNode] / `acpiDevice`: each
/// generator reads its own neutral description, none adapts another.
///
/// ```dart
/// class MyUart extends Module with HarborSvdPeripheralProvider {
///   @override
///   HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
///     name: 'UART0',
///     baseAddress: 0x10000000,
///     size: 0x1000,
///     registers: harborUartRegisters(regShift: 0, dataWidth: 8),
///   );
/// }
/// ```
mixin HarborSvdPeripheralProvider {
  /// The SVD peripheral description for this device.
  HarborSvdPeripheral get svdPeripheral;

  /// More SVD peripherals for the same device, after [svdPeripheral].
  List<HarborSvdPeripheral> get extraSvdPeripherals => const [];
}

/// Generates a CMSIS-SVD (System View Description) file from a list of
/// [HarborSvdPeripheralProvider] peripherals and [HarborCpu] entries.
///
/// The output is consumed by debuggers (peripheral register views) and by
/// header generators such as `svdconv`.
///
/// ```dart
/// final svd = HarborSvdGenerator(
///   vendor: 'Lilith Semiconductor',
///   name: 'Creek V1',
///   version: '1.0',
///   cpus: [HarborCpu(hartId: 0, isa: 'rv64imac')],
///   peripherals: [uart, clint],
/// ).generate();
/// ```
class HarborSvdGenerator {
  /// Device vendor name.
  final String vendor;

  /// Device name.
  final String name;

  /// Device version string.
  final String version;

  /// Optional device description.
  final String? description;

  /// Default register width, in bits.
  final int width;

  /// CPU entries. The first is used for the single SVD `<cpu>` block.
  final List<HarborCpu> cpus;

  /// Peripheral nodes implementing [HarborSvdPeripheralProvider].
  final List<HarborSvdPeripheralProvider> peripherals;

  /// Interrupt numbers assigned to peripherals by the SoC's allocator, keyed
  /// by provider.
  ///
  /// When a provider has an entry here, those numbers are emitted as
  /// `<interrupt>` elements (named after the peripheral) instead of the
  /// peripheral's own [HarborSvdPeripheral.interrupts], so interrupt numbering
  /// lives in one place rather than being hardcoded per peripheral.
  final Map<HarborSvdPeripheralProvider, List<int>> interrupts;

  const HarborSvdGenerator({
    required this.vendor,
    required this.name,
    this.version = '1.0',
    this.description,
    this.width = 32,
    this.cpus = const [],
    this.peripherals = const [],
    this.interrupts = const {},
  });

  /// SVD peripheral descriptions from the peripherals.
  List<HarborSvdPeripheral> get devices => [
    for (final p in peripherals) ...[p.svdPeripheral, ...p.extraSvdPeripherals],
  ];

  /// Generates the CMSIS-SVD XML source as a string.
  String generate() {
    final buf = StringBuffer();

    buf.writeln('<?xml version="1.0" encoding="utf-8"?>');
    buf.writeln(
      '<device schemaVersion="1.3" '
      'xmlns:xs="http://www.w3.org/2001/XMLSchema-instance" '
      'xs:noNamespaceSchemaLocation="CMSIS-SVD.xsd">',
    );
    buf.writeln('  <vendor>${_esc(vendor)}</vendor>');
    buf.writeln('  <name>${_ident(name)}</name>');
    buf.writeln('  <version>${_esc(version)}</version>');
    buf.writeln('  <description>${_esc(description ?? name)}</description>');
    buf.writeln('  <addressUnitBits>8</addressUnitBits>');
    buf.writeln('  <width>$width</width>');
    buf.writeln('  <size>$width</size>');
    buf.writeln('  <access>read-write</access>');
    buf.writeln('  <resetValue>0x0</resetValue>');
    buf.writeln('  <resetMask>${_mask(width)}</resetMask>');

    _writeCpu(buf);

    buf.writeln('  <peripherals>');
    for (final provider in peripherals) {
      final dev = provider.svdPeripheral;
      _writePeripheral(buf, dev, _interruptsFor(provider, dev));
      for (final extra in provider.extraSvdPeripherals) {
        _writePeripheral(buf, extra, extra.interrupts);
      }
    }
    buf.writeln('  </peripherals>');

    buf.writeln('</device>');
    return buf.toString();
  }

  void _writeCpu(StringBuffer buf) {
    if (cpus.isEmpty) return;
    final cpu = cpus.first;
    buf.writeln('  <cpu>');
    // SVD has no RISC-V enum value, so the generic "other" name is used and the
    // ISA string is carried in the description.
    buf.writeln('    <name>other</name>');
    buf.writeln('    <revision>r0p0</revision>');
    buf.writeln('    <endian>little</endian>');
    buf.writeln('    <mpuPresent>${cpu.mmu != null}</mpuPresent>');
    buf.writeln('    <fpuPresent>${_hasFpu(cpu.isa)}</fpuPresent>');
    buf.writeln('    <nvicPrioBits>0</nvicPrioBits>');
    buf.writeln('    <vendorSystickConfig>false</vendorSystickConfig>');
    buf.writeln('  </cpu>');
  }

  /// The interrupts to emit for [dev]. SoC-allocated numbers (named after the
  /// peripheral) take precedence over any the peripheral declared itself.
  List<HarborSvdInterrupt> _interruptsFor(
    HarborSvdPeripheralProvider provider,
    HarborSvdPeripheral dev,
  ) {
    final assigned = interrupts[provider];
    if (assigned == null || assigned.isEmpty) return dev.interrupts;
    if (assigned.length == 1) {
      return [
        HarborSvdInterrupt(name: _ident(dev.name), value: assigned.first),
      ];
    }
    return [
      for (var i = 0; i < assigned.length; i++)
        HarborSvdInterrupt(name: '${_ident(dev.name)}$i', value: assigned[i]),
    ];
  }

  void _writePeripheral(
    StringBuffer buf,
    HarborSvdPeripheral dev,
    List<HarborSvdInterrupt> irqs,
  ) {
    buf.writeln('    <peripheral>');
    buf.writeln('      <name>${_ident(dev.name)}</name>');
    if (dev.groupName != null) {
      buf.writeln('      <groupName>${_ident(dev.groupName!)}</groupName>');
    }
    if (dev.description != null) {
      buf.writeln('      <description>${_esc(dev.description!)}</description>');
    }
    buf.writeln('      <baseAddress>${_hex(dev.baseAddress)}</baseAddress>');

    buf.writeln('      <addressBlock>');
    buf.writeln('        <offset>0</offset>');
    buf.writeln('        <size>${_hex(dev.size)}</size>');
    buf.writeln('        <usage>registers</usage>');
    buf.writeln('      </addressBlock>');

    for (final irq in irqs) {
      buf.writeln('      <interrupt>');
      buf.writeln('        <name>${_ident(irq.name)}</name>');
      if (irq.description != null) {
        buf.writeln(
          '        <description>${_esc(irq.description!)}</description>',
        );
      }
      buf.writeln('        <value>${irq.value}</value>');
      buf.writeln('      </interrupt>');
    }

    final regs = dev.registers;
    if (regs != null &&
        (regs.registers.isNotEmpty || regs.windows.isNotEmpty)) {
      buf.writeln('      <registers>');
      final first = <int, String>{};
      for (final r in regs.registers) {
        _writeRegister(buf, regs, r, first[r.offset]);
        first.putIfAbsent(r.offset, () => r.name);
      }
      for (final w in regs.windows) {
        buf.writeln('        <register>');
        buf.writeln('          <dim>${w.size ~/ 4}</dim>');
        buf.writeln('          <dimIncrement>0x4</dimIncrement>');
        buf.writeln('          <name>${_ident(w.name)}[%s]</name>');
        buf.writeln(
          '          <description>${_esc(w.description)}</description>',
        );
        buf.writeln(
          '          <addressOffset>${_hex(w.offset)}</addressOffset>',
        );
        buf.writeln('          <size>32</size>');
        buf.writeln('          <access>${w.access.svdAccess}</access>');
        buf.writeln('        </register>');
      }
      buf.writeln('      </registers>');
    }

    buf.writeln('    </peripheral>');
  }

  void _writeRegister(
    StringBuffer buf,
    HarborRegisterMap map,
    HarborRegister r,
    String? alternate,
  ) {
    buf.writeln('        <register>');
    if (r.count > 1) {
      buf.writeln('          <dim>${r.count}</dim>');
      buf.writeln('          <dimIncrement>${_hex(r.stride)}</dimIncrement>');
    }
    buf.writeln(
      '          <name>${_ident(r.name)}${r.count > 1 ? '[%s]' : ''}</name>',
    );
    buf.writeln('          <description>${_esc(r.description)}</description>');
    if (alternate != null) {
      buf.writeln(
        '          <alternateRegister>${_ident(alternate)}</alternateRegister>',
      );
    }
    buf.writeln('          <addressOffset>${_hex(r.offset)}</addressOffset>');
    buf.writeln('          <size>${map.widthOf(r)}</size>');
    final access = !r.writable
        ? 'read-only'
        : (!r.readable ? 'write-only' : 'read-write');
    buf.writeln('          <access>$access</access>');
    buf.writeln(
      '          <resetValue>0x${map.resetOf(r).toRadixString(16).toUpperCase()}</resetValue>',
    );
    buf.writeln('          <fields>');
    for (final f in r.fields) {
      buf.writeln('            <field>');
      buf.writeln('              <name>${_ident(f.name)}</name>');
      buf.writeln(
        '              <description>${_esc(f.description)}</description>',
      );
      buf.writeln('              <bitOffset>${f.bit}</bitOffset>');
      buf.writeln('              <bitWidth>${f.width}</bitWidth>');
      buf.writeln('              <access>${f.access.svdAccess}</access>');
      if (f.access.svdModifiedWriteValues case final m?) {
        buf.writeln(
          '              <modifiedWriteValues>$m</modifiedWriteValues>',
        );
      }
      final readAction = f.hook.onRead
          ? 'modify'
          : switch (f.access) {
              HarborAccess.rc => 'clear',
              HarborAccess.rs => 'set',
              _ => null,
            };
      if (readAction != null)
        buf.writeln('              <readAction>$readAction</readAction>');
      if (f.values.isNotEmpty) {
        buf.writeln('              <enumeratedValues>');
        for (final v in f.values) {
          buf.writeln('                <enumeratedValue>');
          buf.writeln('                  <name>${_ident(v.name)}</name>');
          buf.writeln(
            '                  <description>${_esc(v.description)}</description>',
          );
          buf.writeln('                  <value>${_hex(v.value)}</value>');
          buf.writeln('                </enumeratedValue>');
        }
        buf.writeln('              </enumeratedValues>');
      }
      buf.writeln('            </field>');
    }
    buf.writeln('          </fields>');
    buf.writeln('        </register>');
  }

  /// Whether the ISA string carries a floating-point extension.
  bool _hasFpu(String isa) {
    final base = isa.toLowerCase().split('_').first;
    return base.contains('f') || base.contains('d') || base.contains('q');
  }

  String _hex(int v) => '0x${v.toRadixString(16).toUpperCase()}';

  String _mask(int bits) {
    final value = bits >= 64 ? -1 : (1 << bits) - 1;
    final hex = value
        .toUnsigned(bits)
        .toRadixString(16)
        .toUpperCase()
        .padLeft(bits ~/ 4, 'F');
    return '0x$hex';
  }

  /// Escapes XML special characters in free text.
  String _esc(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  /// Sanitizes an arbitrary string into a valid SVD identifier.
  String _ident(String s) {
    var out = s.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_');
    if (out.isEmpty) out = '_';
    if (RegExp(r'[0-9]').hasMatch(out[0])) out = '_$out';
    return out;
  }
}
