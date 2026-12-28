import '../bus/bus.dart';
import '../util/pretty_string.dart';
import 'board_zon.dart' show HarborMemoryInfo;
import 'cpu.dart';

/// A device tree node: an immutable value object describing a device's
/// presence in the device tree.
///
/// Devices don't extend this directly. Instead, they implement
/// [HarborDeviceTreeNodeProvider] and return a [HarborDeviceTreeNode] from
/// [HarborDeviceTreeNodeProvider.dtNode].
/// A raw device-tree child node nested under a peripheral's [HarborDeviceTreeNode].
///
/// Unlike [HarborDeviceTreeNode] it has no required compatible/reg, so it models
/// both container nodes (e.g. `partitions`) and unit-addressed leaves (e.g.
/// `partition@0`, whose `reg` is a `<offset size>` pair under the container's own
/// #address-cells/#size-cells). Values follow the same encoding as node
/// properties: [String] -> "str", [int] -> <n>, [List<int>] -> <0x.. 0x..>,
/// [HarborDeviceTreeRef] -> <&label>.
class HarborDeviceTreeChild {
  /// The literal node name, e.g. `partitions` or `partition@300000`.
  final String name;

  /// Node properties (e.g. `label`, `reg`, `compatible`, `#address-cells`).
  final Map<String, Object> properties;

  /// Nested child nodes, one level deeper.
  final List<HarborDeviceTreeChild> children;

  /// Label of the node, for a [HarborDeviceTreeRef] to it. It must be unique
  /// in the device tree.
  final String? label;

  const HarborDeviceTreeChild({
    required this.name,
    this.properties = const {},
    this.children = const [],
    this.label,
  });
}

/// A property value that refers to the node with [label], written as
/// `<&label>`.
class HarborDeviceTreeRef {
  /// Label of the node.
  final String label;

  const HarborDeviceTreeRef(this.label);
}

/// A property value made of cells that mix numbers and references, such as the
/// `<&gpio 5 1>` of a `reset-gpios` property. A [HarborDeviceTreeRef] writes as
/// `&label` and an [int] writes as a decimal cell.
class HarborDeviceTreeCells {
  /// The cells, in order.
  final List<Object> cells;

  const HarborDeviceTreeCells(this.cells);
}

/// An address and size pair, written in the address and size cells of the
/// root node, like the `reg` of a `memory` node.
class HarborDeviceTreeRegion {
  /// The span.
  final BusAddressRange range;

  const HarborDeviceTreeRegion(this.range);
}

/// One entry of a PCI `ranges` or `dma-ranges` property.
class HarborDeviceTreePciRange {
  /// The PCI space code, in the first cell.
  final int flags;

  /// The address on the PCI side.
  final int pciAddress;

  /// The address on the parent bus. It takes the address cells of the root.
  final int cpuAddress;

  /// The size, always in two cells.
  final int size;

  const HarborDeviceTreePciRange({
    required this.flags,
    required this.pciAddress,
    required this.cpuAddress,
    required this.size,
  });
}

/// The value of a PCI `ranges` or `dma-ranges` property.
class HarborDeviceTreePciRanges {
  /// The entries, in order.
  final List<HarborDeviceTreePciRange> entries;

  const HarborDeviceTreePciRanges(this.entries);
}

/// A clock provider node under `/clocks`, one for each SoC clock domain.
///
/// A root clock is a `fixed-clock` at [hz]. A clock made from another
/// clock is a `fixed-factor-clock`: its rate is the rate of [parent] times
/// [mult] divided by [div].
class HarborDeviceTreeClock {
  /// The clock domain name. It is the `clock-output-names` value, and the
  /// node label is [harborDeviceTreeLabel] of it.
  final String name;

  /// The rate in Hz of a `fixed-clock`, or null for a `fixed-factor-clock`.
  final int? hz;

  /// The clock domain this clock is made from, or null for a `fixed-clock`.
  final String? parent;

  /// Multiplier of a `fixed-factor-clock`.
  final int mult;

  /// Divider of a `fixed-factor-clock`.
  final int div;

  /// A `fixed-clock` at [hz].
  const HarborDeviceTreeClock.fixed(this.name, {required int this.hz})
    : parent = null,
      mult = 1,
      div = 1;

  /// A `fixed-factor-clock` at the rate of [parent] times [mult] / [div].
  const HarborDeviceTreeClock.factor(
    this.name, {
    required String this.parent,
    this.mult = 1,
    this.div = 1,
  }) : hz = null;
}

/// The device tree label of [name]: each character that a label cannot
/// have becomes `_`, and a leading digit gets a `_` before it.
String harborDeviceTreeLabel(String name) {
  final s = name.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_');
  return s.isEmpty || RegExp(r'^[0-9]').hasMatch(s) ? '_$s' : s;
}

/// One context (hart-facing register block) of an interrupt controller.
///
/// A RISC-V PLIC gives each privilege level that claims interrupts its own
/// enable, threshold and claim/complete block. [hartId] names the hart the
/// block belongs to and [cause] names the local interrupt it drives: 11 for
/// machine external, 9 for supervisor external.
///
/// The list order is the hardware context order, so entry N describes the
/// controller's context N. The same list drives the `interrupts-extended`
/// property and the SoC wiring, so the two cannot disagree.
class HarborInterruptContext {
  /// The hart that claims from this context.
  final int hartId;

  /// The hart-local interrupt cause this context drives.
  final int cause;

  const HarborInterruptContext({required this.hartId, required this.cause});

  /// Machine external interrupt (mip.MEIP) of [hartId].
  const HarborInterruptContext.machine(int hartId)
    : this(hartId: hartId, cause: 11);

  /// Supervisor external interrupt (mip.SEIP) of [hartId].
  const HarborInterruptContext.supervisor(int hartId)
    : this(hartId: hartId, cause: 9);

  @override
  String toString() => 'hart $hartId cause $cause';
}

/// The trigger type cell of an interrupt specifier, with the values of the
/// Linux `IRQ_TYPE_` constants.
enum HarborInterruptTrigger {
  edgeRising(1),
  edgeFalling(2),
  levelHigh(4),
  levelLow(8);

  /// The cell value.
  final int cell;

  const HarborInterruptTrigger(this.cell);
}

class HarborDeviceTreeNode with HarborPrettyString {
  /// Device tree `compatible` strings.
  ///
  /// Most-specific first, with generic fallbacks after. Linux
  /// matches the first compatible string it has a driver for.
  ///
  /// Example: `['harbor,sdhci', 'sdhci']`. Linux tries the
  /// harbor-specific driver first, falls back to generic SDHCI.
  final List<String> compatible;

  /// Address range (`reg` property): base address and size.
  final BusAddressRange reg;

  /// More `reg` entries after [reg], in order.
  final List<BusAddressRange> extraReg;

  /// Interrupt numbers this device sources.
  final List<int> interrupts;

  /// Whether this device is an interrupt controller.
  final bool interruptController;

  /// Number of cells in an interrupt specifier for this controller.
  final int interruptCells;

  /// Hart interrupts that this node drives directly, written as its
  /// `interrupts-extended`. They do not make the node the interrupt parent of
  /// the bus. An IMSIC node and a direct mode APLIC node use this. The
  /// interrupt contexts of the SoC are not written for such a node.
  final List<HarborInterruptContext> hartInterrupts;

  /// Additional device tree properties.
  ///
  /// Values can be [int], [String], [List<int>], or [bool].
  final Map<String, Object> properties;

  /// Nested child nodes (e.g. a `partitions` container under a flash node).
  final List<HarborDeviceTreeChild> children;

  /// Label of the node, for a [HarborDeviceTreeRef] to it. It must be unique
  /// in the device tree. An interrupt controller without a label gets a
  /// generated one.
  final String? label;

  /// The number of cells of an interrupt specifier when the node maps its own
  /// interrupts, such as the pin and type of a GPIO controller. The generator
  /// writes `interrupt-controller` and `#interrupt-cells` for it only when the
  /// node has an interrupt, because the driver builds the domain only then.
  final int? interruptDomainCells;

  /// Node name without the unit address, or null to derive it from the first
  /// compatible string.
  final String? name;

  /// True for an interrupt controller that sends MSIs. It gets no
  /// `interrupts-extended` from the interrupt contexts of the SoC.
  final bool msiDelivery;

  /// The trigger of the interrupts of this device, for an interrupt parent
  /// with two cells.
  final HarborInterruptTrigger interruptTrigger;

  const HarborDeviceTreeNode({
    required this.compatible,
    required this.reg,
    this.extraReg = const [],
    this.interrupts = const [],
    this.interruptController = false,
    this.interruptCells = 1,
    this.hartInterrupts = const [],
    this.properties = const {},
    this.children = const [],
    this.label,
    this.interruptDomainCells,
    this.name,
    this.msiDelivery = false,
    this.interruptTrigger = HarborInterruptTrigger.levelHigh,
  });

  /// The primary compatible string (first in the list).
  String get primaryCompatible => compatible.first;

  /// The node name used in the DTS.
  ///
  /// Generated from the first compatible string + hex base address.
  String get nodeName {
    final base =
        name ??
        primaryCompatible.split(',').last.replaceAll(RegExp(r'[^a-z0-9]'), '-');
    return '$base@${reg.start.toRadixString(16)}';
  }

  @override
  String toString() {
    final buf = StringBuffer(
      'HarborDeviceTreeNode(${compatible.join(", ")} @ '
      '0x${reg.start.toRadixString(16)}',
    );
    if (interruptController) buf.write(', interrupt-controller');
    if (interrupts.isNotEmpty) buf.write(', irqs: $interrupts');
    if (properties.isNotEmpty) buf.write(', $properties');
    buf.write(')');
    return buf.toString();
  }

  @override
  String toPrettyString([
    HarborPrettyStringOptions options = const HarborPrettyStringOptions(),
  ]) {
    final p = options.prefix;
    final c = options.childPrefix;
    final buf = StringBuffer('${p}HarborDeviceTreeNode(\n');
    buf.writeln('${c}compatible: ${compatible.join(", ")},');
    buf.writeln(
      '${c}reg: 0x${reg.start.toRadixString(16)} (0x${reg.size.toRadixString(16)}),',
    );
    if (interruptController) buf.writeln('${c}interrupt-controller,');
    if (interruptCells != 1)
      buf.writeln('${c}#interrupt-cells: $interruptCells,');
    if (interrupts.isNotEmpty) buf.writeln('${c}interrupts: $interrupts,');
    for (final entry in properties.entries) {
      buf.writeln('$c${entry.key}: ${entry.value},');
    }
    buf.write('$p)');
    return buf.toString();
  }
}

/// Interface for devices that contribute a node to the device tree.
///
/// Implement this on any peripheral module to enable automatic DTS
/// generation, graph visualization, and introspection.
///
/// ```dart
/// class MyUart extends Module with HarborDeviceTreeNodeProvider {
///   @override
///   HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
///     compatible: 'ns16550a',
///     reg: BusAddressRange(0x10000000, 0x1000),
///   );
/// }
/// ```
mixin HarborDeviceTreeNodeProvider {
  /// The device tree node for this device.
  HarborDeviceTreeNode get dtNode;

  /// More nodes for the same device, emitted after [dtNode]. They get no
  /// interrupts from the SoC.
  List<HarborDeviceTreeNode> get extraDtNodes => const [];

  /// Nodes for the `/chosen` node, such as a `simple-framebuffer` that the
  /// firmware sets up. They get no interrupts from the SoC.
  List<HarborDeviceTreeNode> get chosenDtNodes => const [];
}

/// A peripheral with more than one slave port. [HarborSoC.addPeripheral]
/// maps each port in [secondarySlaves] into the fabric, as
/// [HarborSoC.addPeripheralSlave] does.
mixin HarborSecondarySlaveProvider {
  /// The slave ports after the port named `bus`.
  List<({String busInterfaceName, BusAddressRange range})> get secondarySlaves;

  /// The fabric range of the port named `bus`, or null for the `reg` of the
  /// node. A device whose `reg` has holes in the window of `bus` sets it.
  BusAddressRange? get busRange => null;
}

/// A peripheral that can get its own `clk` and `reset` from the code that builds
/// it, because its device clock is not a clock domain of the SoC. With
/// [ownClock] set, the SoC does not drive these two inputs and does not give
/// the node of the device a `clocks` property. The ports of the device cross
/// to the fabric clock through the `fabric_clk` and `fabric_reset` inputs,
/// which the SoC drives.
mixin HarborOwnClockModule {
  bool get ownClock;
}

/// Interface for devices that back usable system RAM (DRAM, etc.).
///
/// Their spans are emitted as root `memory@<addr>` nodes carrying
/// `device_type = "memory"`, which is where an OS/SBI payload looks for RAM,
/// rather than as an MMIO peripheral under `/soc`. A device implementing this
/// may still be a [HarborDeviceTreeNodeProvider] for its control-register
/// window, the two describe different resources.
mixin HarborSystemMemoryProvider {
  /// The usable RAM span(s) this device backs. Excludes any control-register
  /// window, matching the ACPI memory view.
  List<BusAddressRange> get systemMemory;

  /// The kind, size and data width of this memory, for the firmware board
  /// file.
  HarborMemoryInfo get memoryInfo;
}

/// A span of memory that the OS must not use as normal RAM, emitted as a
/// child of the root `reserved-memory` node.
class HarborReservedMemory {
  /// Label of the node, for a [HarborDeviceTreeRef] from a device node.
  final String label;

  /// Node name without the unit address, for example `framebuffer`.
  final String name;

  /// The reserved span.
  final BusAddressRange range;

  /// Value of the `compatible` property, or null for none. A
  /// `shared-dma-pool` gives a device a private DMA pool.
  final String? compatible;

  /// True for the `no-map` property: the OS does not map the span.
  final bool noMap;

  const HarborReservedMemory({
    required this.label,
    required this.name,
    required this.range,
    this.compatible,
    this.noMap = true,
  });
}

/// Interface for devices that reserve a span of system memory.
mixin HarborReservedMemoryProvider {
  /// The spans this device reserves.
  List<HarborReservedMemory> get reservedMemory;
}

/// Generates a Linux/U-Boot compatible `.dts` file from a list of
/// [HarborDeviceTreeNodeProvider] peripherals and [HarborCpu] entries.
///
/// ```dart
/// final dts = HarborDeviceTreeGenerator(
///   model: 'Lilith Semiconductor Creek V1',
///   compatible: 'lilithsemi,creek-v1',
///   cpus: [HarborCpu(hartId: 0, isa: 'rv64imac')],
///   peripherals: [clint, plic, uart],
/// ).generate();
/// ```
class HarborDeviceTreeGenerator {
  /// Model name for the root `model` property.
  final String model;

  /// Root `compatible` string.
  final String compatible;

  /// Number of address cells.
  final int addressCells;

  /// Number of size cells.
  final int sizeCells;

  /// CPU entries.
  final List<HarborCpu> cpus;

  /// Peripheral nodes implementing [HarborDeviceTreeNodeProvider].
  final List<HarborDeviceTreeNodeProvider> peripherals;

  /// Usable system RAM spans, emitted as root `memory@<addr>` nodes with
  /// `device_type = "memory"`. Without these an OS/SBI payload finds no RAM.
  final List<BusAddressRange> memories;

  /// Spans of memory that the OS must not use as RAM, emitted under a root
  /// `reserved-memory` node.
  final List<HarborReservedMemory> reservedMemories;

  /// Interrupt numbers assigned to peripherals by the SoC's allocator, keyed
  /// by provider.
  ///
  /// When a provider has an entry here it overrides the node's own
  /// [HarborDeviceTreeNode.interrupts], so interrupt numbering lives in one
  /// place rather than being hardcoded per peripheral.
  final Map<HarborDeviceTreeNodeProvider, List<int>> interrupts;

  /// The interrupt controller's contexts, in hardware context order.
  ///
  /// Each entry becomes one `interrupts-extended` pair on the controller node,
  /// pointing at the `riscv,cpu-intc` child of its hart. Empty leaves the
  /// property out, which is what a SoC with no interrupt controller wants.
  final List<HarborInterruptContext> interruptContexts;

  /// The clock providers, emitted under `/clocks`. Empty leaves the node out.
  final List<HarborDeviceTreeClock> clocks;

  /// The clock of each peripheral, by the name of an entry in [clocks]. Each
  /// node of the peripheral gets `clocks = <&label>`, unless the node sets
  /// `clocks` itself. A hart gets the clock of [HarborCpu.clockDomain].
  final Map<HarborDeviceTreeNodeProvider, String> deviceClocks;

  const HarborDeviceTreeGenerator({
    required this.model,
    required this.compatible,
    this.addressCells = 1,
    this.sizeCells = 1,
    this.cpus = const [],
    this.peripherals = const [],
    this.memories = const [],
    this.reservedMemories = const [],
    this.interrupts = const {},
    this.interruptContexts = const [],
    this.clocks = const [],
    this.deviceClocks = const {},
  });

  /// All device tree nodes from the peripherals.
  List<HarborDeviceTreeNode> get nodes => [
    for (final p in peripherals) ...[p.dtNode, ...p.extraDtNodes],
  ];

  /// Encodes [value] as [cells] 32-bit device-tree cells, most-significant
  /// first (big-endian cell order), e.g. cells=2 -> `0x<hi> 0x<lo>`.
  static String _regCells(int value, int cells) {
    final parts = <String>[];
    for (var i = cells - 1; i >= 0; i--) {
      parts.add('0x${((value >> (32 * i)) & 0xffffffff).toRadixString(16)}');
    }
    return parts.join(' ');
  }

  /// Escapes [value] for use inside a DTS string literal.
  static String _str(String value) => value
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('\n', r'\n');

  // A node that ends above 4 GiB needs two address cells. The root keeps its
  // own cell count when no node does.
  bool get _needsWideAddress {
    if (addressCells >= 2) return false;
    const limit = 0x100000000;
    for (final r in [...memories, for (final m in reservedMemories) m.range]) {
      if (r.size != 0 && r.end > limit) return true;
    }
    for (final n in nodes) {
      for (final r in [n.reg, ...n.extraReg]) {
        if (r.size != 0 && r.end > limit) return true;
      }
      for (final v in n.properties.values) {
        if (v is HarborDeviceTreePciRanges &&
            v.entries.any((e) => e.cpuAddress + e.size > limit)) {
          return true;
        }
      }
    }
    return false;
  }

  /// Generates the DTS source as a string.
  ///
  /// A node that ends above 4 GiB makes the root use two address cells.
  String generate() {
    if (_needsWideAddress) {
      return HarborDeviceTreeGenerator(
        model: model,
        compatible: compatible,
        addressCells: 2,
        sizeCells: sizeCells,
        cpus: cpus,
        peripherals: peripherals,
        memories: memories,
        reservedMemories: reservedMemories,
        interrupts: interrupts,
        interruptContexts: interruptContexts,
        clocks: clocks,
        deviceClocks: deviceClocks,
      ).generate();
    }
    _checkLabels();
    final buf = StringBuffer();

    // Phandle plan. An `interrupts` number means nothing to an OS until the
    // node has a resolvable interrupt parent, so every SoC that has an
    // interrupt controller also gets a `riscv,cpu-intc` node per hart, a
    // phandle on each, and an `interrupt-parent` on the bus.
    //
    // Phandles are handed out in a fixed order (harts first, then interrupt
    // controllers) so the same SoC always emits the same numbers.
    final controllers = [
      for (final p in peripherals)
        if (p.dtNode.interruptController) p,
    ];
    final hasIntc =
        controllers.isNotEmpty || nodes.any((n) => n.hartInterrupts.isNotEmpty);
    final cpuIntcPhandle = <int, int>{};
    if (hasIntc) {
      for (final (i, cpu) in cpus.indexed) {
        cpuIntcPhandle[cpu.hartId] = i + 1;
      }
    }
    final controllerPhandle = <HarborDeviceTreeNodeProvider, int>{
      for (final (i, c) in controllers.indexed) c: cpus.length + 1 + i,
    };
    // Nodes carry BOTH a label and an explicit `phandle`. dtc keeps the explicit
    // value, so the numbering stays deterministic, while the `&label` references
    // below are the conventional source form that dtc can check.
    String cpuIntcLabel(int hartId) => 'cpu${hartId}_intc';
    String controllerLabel(HarborDeviceTreeNodeProvider c) =>
        c.dtNode.label ?? 'intc${controllers.indexOf(c)}';

    buf.writeln('/dts-v1/;');
    buf.writeln();
    buf.writeln('/ {');
    buf.writeln('    model = "${_str(model)}";');
    buf.writeln('    compatible = "${_str(compatible)}";');
    buf.writeln('    #address-cells = <$addressCells>;');
    buf.writeln('    #size-cells = <$sizeCells>;');

    if (clocks.isNotEmpty) {
      buf.writeln();
      buf.writeln('    clocks {');
      for (final c in clocks) {
        buf.writeln();
        buf.writeln(
          '        ${harborDeviceTreeLabel(c.name)}: ${_clockNodeName(c.name)} {',
        );
        final parent = c.parent;
        if (parent == null) {
          buf.writeln('            compatible = "fixed-clock";');
          buf.writeln('            #clock-cells = <0>;');
          buf.writeln('            clock-frequency = <${c.hz}>;');
        } else {
          buf.writeln('            compatible = "fixed-factor-clock";');
          buf.writeln('            #clock-cells = <0>;');
          buf.writeln(
            '            clocks = <&${harborDeviceTreeLabel(parent)}>;',
          );
          buf.writeln('            clock-mult = <${c.mult}>;');
          buf.writeln('            clock-div = <${c.div}>;');
        }
        buf.writeln('            clock-output-names = "${_str(c.name)}";');
        buf.writeln('        };');
      }
      buf.writeln('    };');
    }

    if (cpus.isNotEmpty) {
      buf.writeln();
      buf.writeln('    cpus {');
      buf.writeln('        #address-cells = <1>;');
      buf.writeln('        #size-cells = <0>;');
      // Linux reads the timebase from /cpus only. The binding allows one
      // value there when every hart shares it.
      final timebases = {
        for (final cpu in cpus)
          if (cpu.timebaseFrequency != null) cpu.timebaseFrequency,
      };
      if (timebases.length > 1) {
        throw ArgumentError.value(
          timebases.toList(),
          'cpus',
          'harts have different timebase-frequency values',
        );
      }
      if (timebases.isNotEmpty) {
        buf.writeln('        timebase-frequency = <${timebases.single}>;');
      }
      for (final cpu in cpus) {
        buf.writeln();
        buf.writeln('        cpu@${cpu.hartId} {');
        buf.writeln('            device_type = "cpu";');
        if (cpu.model != null) {
          buf.writeln('            model = "${_str(cpu.model!)}";');
        }
        final cpuCompat = [...cpu.compatible, 'riscv'];
        buf.writeln(
          '            compatible = ${cpuCompat.map((c) => '"${_str(c)}"').join(', ')};',
        );
        buf.writeln('            reg = <0x${cpu.hartId.toRadixString(16)}>;');
        // riscv,isa is deprecated and cannot name an extension past the
        // single letters in every case, so the isa-base and isa-extensions
        // pair goes out with it. An OS reads the pair first.
        buf.writeln('            riscv,isa = "${cpu.isa}";');
        if (cpu.isaBase != null && cpu.isaExtensions.isNotEmpty) {
          buf.writeln('            riscv,isa-base = "${cpu.isaBase}";');
          final list = cpu.isaExtensions.map((e) => '"$e"').join(', ');
          buf.writeln('            riscv,isa-extensions = $list;');
        }
        if (cpu.mmu != null) {
          buf.writeln('            mmu-type = "${cpu.mmu}";');
        }
        for (final flag in cpu.flags) {
          if (!RegExp(r'^[0-9a-zA-Z,._+?#-]{1,31}$').hasMatch(flag)) {
            throw ArgumentError.value(
              flag,
              'cpus',
              'hart ${cpu.hartId} flag is not a device tree property name',
            );
          }
          buf.writeln('            $flag;');
        }
        for (final (prefix, cache) in [('i', cpu.icache), ('d', cpu.dcache)]) {
          if (cache == null) continue;
          if (cache.ways == null) {
            throw ArgumentError.value(
              cache,
              'cpus',
              'hart ${cpu.hartId} ${prefix}cache size is not a whole number '
                  'of line size times sets',
            );
          }
          buf.writeln('            $prefix-cache-size = <${cache.size}>;');
          buf.writeln(
            '            $prefix-cache-line-size = <${cache.lineSize}>;',
          );
          buf.writeln('            $prefix-cache-sets = <${cache.sets}>;');
        }
        if (cpu.clockFrequency != null) {
          buf.writeln('            clock-frequency = <${cpu.clockFrequency}>;');
        }
        if (cpu.clockDomain case final domain?) {
          buf.writeln(
            '            clocks = <&${harborDeviceTreeLabel(domain)}>;',
          );
        }
        if (cpu.timebaseFrequency != null) {
          buf.writeln(
            '            timebase-frequency = <${cpu.timebaseFrequency}>;',
          );
        }
        buf.writeln('            status = "okay";');
        // The hart's own interrupt controller. `interrupts-extended` on the
        // platform controller points here, which is how an OS learns which
        // hart-local cause each context drives.
        final intc = cpuIntcPhandle[cpu.hartId];
        if (intc != null) {
          buf.writeln();
          buf.writeln(
            '            ${cpuIntcLabel(cpu.hartId)}: interrupt-controller {',
          );
          buf.writeln('                #interrupt-cells = <1>;');
          buf.writeln('                compatible = "riscv,cpu-intc";');
          buf.writeln('                interrupt-controller;');
          buf.writeln(
            '                phandle = <0x${intc.toRadixString(16)}>;',
          );
          buf.writeln('            };');
        }
        buf.writeln('        };');
      }
      buf.writeln('    };');
    }

    for (final region in memories) {
      buf.writeln();
      buf.writeln('    memory@${region.start.toRadixString(16)} {');
      buf.writeln('        device_type = "memory";');
      // The memory node is a root child, so its reg is encoded in the ROOT's
      // #address-cells/#size-cells. RV64 SoCs use 2/2 (64-bit base+size), a
      // parser that reads 64-bit cells (e.g. Ferrite's SBI dtb.parseMemory) then
      // sees the right span. Emit exactly [addressCells] + [sizeCells] cells.
      buf.writeln(
        '        reg = <${_regCells(region.start, addressCells)} '
        '${_regCells(region.size, sizeCells)}>;',
      );
      buf.writeln('    };');
    }

    if (reservedMemories.isNotEmpty) {
      buf.writeln();
      buf.writeln('    reserved-memory {');
      buf.writeln('        #address-cells = <$addressCells>;');
      buf.writeln('        #size-cells = <$sizeCells>;');
      buf.writeln('        ranges;');
      for (final r in reservedMemories) {
        buf.writeln();
        buf.writeln(
          '        ${r.label}: ${r.name}@${r.range.start.toRadixString(16)} {',
        );
        if (r.compatible != null) {
          buf.writeln('            compatible = "${_str(r.compatible!)}";');
        }
        buf.writeln(
          '            reg = <${_regCells(r.range.start, addressCells)} '
          '${_regCells(r.range.size, sizeCells)}>;',
        );
        if (r.noMap) buf.writeln('            no-map;');
        buf.writeln('        };');
      }
      buf.writeln('    };');
    }

    final chosenNodes = [for (final p in peripherals) ...p.chosenDtNodes];
    if (chosenNodes.isNotEmpty) {
      buf.writeln();
      buf.writeln('    chosen {');
      buf.writeln('        #address-cells = <$addressCells>;');
      buf.writeln('        #size-cells = <$sizeCells>;');
      for (final node in chosenNodes) {
        buf.writeln();
        final label = node.label == null ? '' : '${node.label}: ';
        buf.writeln('        $label${node.nodeName} {');
        final compatStr = node.compatible.map((c) => '"$c"').join(', ');
        buf.writeln('            compatible = $compatStr;');
        buf.writeln(
          '            reg = <${_regCells(node.reg.start, addressCells)} '
          '${_regCells(node.reg.size, sizeCells)}>;',
        );
        for (final entry in node.properties.entries) {
          _emitProperty(buf, '            ', entry.key, entry.value);
        }
        buf.writeln('        };');
      }
      buf.writeln('    };');
    }

    if (peripherals.isNotEmpty) {
      buf.writeln();
      buf.writeln('    soc {');
      buf.writeln('        compatible = "simple-bus";');
      buf.writeln('        #address-cells = <$addressCells>;');
      buf.writeln('        #size-cells = <$sizeCells>;');
      buf.writeln('        ranges;');
      // Every device under this bus inherits the controller as its interrupt
      // parent, so a plain `interrupts = <n>` resolves without repeating the
      // property on each node.
      if (controllers.isNotEmpty) {
        buf.writeln(
          '        interrupt-parent = <&${controllerLabel(controllers.first)}>;',
        );
      }
      final parentCells = controllers.isEmpty
          ? 1
          : controllers.first.dtNode.interruptCells;

      final entries = [
        for (final p in peripherals) ...[
          (p, p.dtNode, true),
          for (final extra in p.extraDtNodes) (p, extra, false),
        ],
      ];
      for (final (p, node, primary) in entries) {
        final irqList = primary
            ? (interrupts[p] ?? node.interrupts)
            : node.interrupts;
        buf.writeln();
        final label = primary && node.interruptController
            ? '${controllerLabel(p)}: '
            : node.label == null
            ? ''
            : '${node.label}: ';
        buf.writeln('        $label${node.nodeName} {');
        final compatStr = node.compatible.map((c) => '"$c"').join(', ');
        buf.writeln('            compatible = $compatStr;');
        buf.writeln(
          '            reg = <${[
            for (final r in [node.reg, ...node.extraReg]) '${_regCells(r.start, addressCells)} ${_regCells(r.size, sizeCells)}',
          ].join(' ')}>;',
        );

        if (primary && node.interruptController) {
          buf.writeln('            interrupt-controller;');
          buf.writeln(
            '            #interrupt-cells = <${node.interruptCells}>;',
          );
          buf.writeln(
            '            phandle = '
            '<0x${controllerPhandle[p]!.toRadixString(16)}>;',
          );
          // One pair per hardware context, in context order: the hart's
          // cpu-intc phandle and the cause that context drives. A controller
          // that sends MSIs has no hart wires, and a node with its own hart
          // interrupts writes them below.
          final pairs = [
            if (!node.msiDelivery && node.hartInterrupts.isEmpty)
              for (final ctx in interruptContexts)
                if (cpuIntcPhandle[ctx.hartId] != null)
                  '<&${cpuIntcLabel(ctx.hartId)} '
                      '0x${ctx.cause.toRadixString(16)}>',
          ];
          if (pairs.isNotEmpty) {
            buf.writeln(
              '            interrupts-extended = ${pairs.join(', ')};',
            );
          }
        }

        if (node.hartInterrupts.isNotEmpty) {
          // The position of an entry can be the hart index of the node, so a
          // missing hart must not move the entries after it.
          for (final ctx in node.hartInterrupts) {
            if (cpuIntcPhandle[ctx.hartId] == null) {
              throw ArgumentError.value(
                ctx.hartId,
                'hartInterrupts',
                '${node.nodeName} needs hart ${ctx.hartId}, which has no cpu '
                    'node',
              );
            }
          }
          final cells = [
            for (final ctx in node.hartInterrupts)
              '&${cpuIntcLabel(ctx.hartId)} '
                  '0x${ctx.cause.toRadixString(16)}',
          ];
          buf.writeln(
            '            interrupts-extended = <${cells.join(' ')}>;',
          );
        }

        if (irqList.isNotEmpty) {
          // A parent with two cells takes the trigger type after each number.
          final irqs = irqList
              .map(
                (i) => parentCells == 2
                    ? '0x${i.toRadixString(16)} ${node.interruptTrigger.cell}'
                    : '0x${i.toRadixString(16)}',
              )
              .join(' ');
          buf.writeln('            interrupts = <$irqs>;');
          if (!node.interruptController && node.interruptDomainCells != null) {
            buf.writeln('            interrupt-controller;');
            buf.writeln(
              '            #interrupt-cells = <${node.interruptDomainCells}>;',
            );
          }
        }

        final clock = deviceClocks[p];
        if (clock != null && !node.properties.containsKey('clocks')) {
          buf.writeln(
            '            clocks = <&${harborDeviceTreeLabel(clock)}>;',
          );
        }

        for (final entry in node.properties.entries) {
          _emitProperty(buf, '            ', entry.key, entry.value);
        }

        for (final child in node.children) {
          _emitChild(buf, child, '            ');
        }

        buf.writeln('        };');
      }

      buf.writeln('    };');
    }

    buf.writeln('};');
    return buf.toString();
  }

  // The node name of the clock [name] under `/clocks`.
  static String _clockNodeName(String name) =>
      'clock-${name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '-')}';

  /// Throws when two nodes share a label or a reference names no label.
  void _checkLabels() {
    final seen = <String>{};
    final clockLabels = {
      for (final c in clocks) harborDeviceTreeLabel(c.name): c.name,
    };
    void add(String? label) {
      if (label == null) return;
      if (!seen.add(label)) {
        if (clockLabels[label] case final clock?) {
          throw ArgumentError.value(
            label,
            'label',
            'clock domain "$clock" has the label "$label", which another '
                'node also has. Rename the domain or the node',
          );
        }
        throw ArgumentError.value(
          label,
          'label',
          'more than one device tree node has this label',
        );
      }
    }

    void addChild(HarborDeviceTreeChild c) {
      add(c.label);
      c.children.forEach(addChild);
    }

    final nodes = [
      for (final p in peripherals) ...[
        p.dtNode,
        ...p.extraDtNodes,
        ...p.chosenDtNodes,
      ],
    ];
    for (final n in nodes) {
      add(n.label);
      n.children.forEach(addChild);
    }
    for (final r in reservedMemories) {
      add(r.label);
    }
    final clockNodes = <String>{};
    for (final c in clocks) {
      if (c.mult < 1 || c.div < 1) {
        throw ArgumentError.value(
          c.name,
          'clocks',
          'clock-mult and clock-div must be 1 or more, not ${c.mult} and '
              '${c.div}',
        );
      }
      add(harborDeviceTreeLabel(c.name));
      if (!clockNodes.add(_clockNodeName(c.name))) {
        throw ArgumentError.value(
          c.name,
          'clocks',
          'more than one clock has the node name ${_clockNodeName(c.name)}',
        );
      }
    }
    final clockNames = {for (final c in clocks) c.name};
    for (final name in [
      for (final c in clocks) ?c.parent,
      for (final cpu in cpus) ?cpu.clockDomain,
      ...deviceClocks.values,
    ]) {
      if (!clockNames.contains(name)) {
        throw ArgumentError.value(name, 'clocks', 'no clock has this name');
      }
    }
    for (final cpu in cpus) {
      if (nodes.any(
        (n) => n.interruptController || n.hartInterrupts.isNotEmpty,
      )) {
        add('cpu${cpu.hartId}_intc');
      }
    }
    for (final (i, p)
        in peripherals.where((p) => p.dtNode.interruptController).indexed) {
      if (p.dtNode.label == null) add('intc$i');
    }

    // A reference must name a node that exists.
    void check(Object value) {
      final refs = value is HarborDeviceTreeRef
          ? [value]
          : value is HarborDeviceTreeCells
          ? value.cells.whereType<HarborDeviceTreeRef>()
          : const <HarborDeviceTreeRef>[];
      for (final r in refs) {
        if (!seen.contains(r.label)) {
          throw ArgumentError.value(
            r.label,
            'HarborDeviceTreeRef',
            'no device tree node has this label',
          );
        }
      }
    }

    void checkChild(HarborDeviceTreeChild c) {
      c.properties.values.forEach(check);
      c.children.forEach(checkChild);
    }

    for (final n in nodes) {
      n.properties.values.forEach(check);
      n.children.forEach(checkChild);
    }
  }

  /// Recursively emits a nested [HarborDeviceTreeChild] at [indent].
  void _emitChild(StringBuffer buf, HarborDeviceTreeChild c, String indent) {
    final label = c.label == null ? '' : '${c.label}: ';
    buf.writeln('$indent$label${c.name} {');
    for (final entry in c.properties.entries) {
      _emitProperty(buf, '$indent    ', entry.key, entry.value);
    }
    for (final child in c.children) {
      _emitChild(buf, child, '$indent    ');
    }
    buf.writeln('$indent};');
  }

  /// Emits one property line. A DTS boolean is the bare property name (its
  /// presence means true); a false boolean is omitted entirely. Everything
  /// else is `key = <value>;`.
  void _emitProperty(
    StringBuffer buf,
    String indent,
    String key,
    Object value,
  ) {
    if (value is bool) {
      if (value) buf.writeln('$indent$key;');
      return;
    }
    buf.writeln('$indent$key = ${_formatValue(value)};');
  }

  String _formatValue(Object value) {
    if (value is String) return '"$value"';
    if (value is int) return '<$value>';
    if (value is HarborDeviceTreeRef) return '<&${value.label}>';
    if (value is HarborDeviceTreeRegion) {
      return '<${_regCells(value.range.start, addressCells)} '
          '${_regCells(value.range.size, sizeCells)}>';
    }
    if (value is HarborDeviceTreePciRanges) {
      String hex(int v) => '0x${v.toRadixString(16)}';
      final cells = [
        for (final e in value.entries) ...[
          hex(e.flags),
          hex(e.pciAddress >> 32),
          hex(e.pciAddress & 0xffffffff),
          _regCells(e.cpuAddress, addressCells),
          hex(e.size >> 32),
          hex(e.size & 0xffffffff),
        ],
      ];
      return '<${cells.join(' ')}>';
    }
    if (value is HarborDeviceTreeCells) {
      final cells = [
        for (final c in value.cells)
          if (c is HarborDeviceTreeRef) '&${c.label}' else '$c',
      ];
      return '<${cells.join(' ')}>';
    }
    if (value is List<int>) {
      return '<${value.map((v) => '0x${v.toRadixString(16)}').join(' ')}>';
    }
    if (value is List<String>) return value.map((v) => '"$v"').join(', ');
    return '"$value"';
  }
}

/// A peripheral whose driver cannot work without knowing the rate of the clock
/// it is wired to: a UART picks a baud divisor from it, an SPI or SDIO
/// controller picks a bus-clock divider, an I2C controller a prescaler.
///
/// These all used to take the rate as a constructor argument defaulting to 0,
/// and quietly OMIT the property when nobody passed one. The node then looked
/// well-formed but the Linux driver refused to probe (`no controller clock
/// rate`). The SoC knows the answer, so it fills it in: see
/// `HarborSoC.addPeripheral`. An explicitly supplied rate is never overridden.
mixin HarborInputClockConsumer {
  /// Rate in Hz, 0 when still unknown.
  int get inputClockHz;

  /// Called by the SoC with the rate of the clock domain this peripheral was
  /// wired to. Implementations must not change a rate that is already known.
  /// They can throw when the two rates differ.
  void provideInputClockHz(int hz);
}
