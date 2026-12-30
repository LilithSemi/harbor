import '../util/pretty_string.dart';

/// A CPU hart description shared across all SoC generators.
///
/// This is the single source of truth consumed by the device tree, ACPI and
/// topology graph generators. Generators read these fields and emit them in
/// their own format. There is no conversion between generator-specific CPU
/// types.
class HarborCpu with HarborPrettyString {
  /// Hart ID.
  final int hartId;

  /// ISA string, e.g. `"rv64imac"`.
  final String isa;

  /// Base ISA for the device tree `riscv,isa-base`, e.g. `"rv64i"`. The
  /// binding pairs it with [isaExtensions] and modern Linux reads the pair
  /// first, falling back to [isa] only without it.
  final String? isaBase;

  /// Extension names for the device tree `riscv,isa-extensions`, lowercase.
  /// Unlike [isa] this form has no ordering limit, so it can name every
  /// extension a hart has.
  final List<String> isaExtensions;

  /// MMU type, e.g. `"riscv,sv39"` (optional).
  final String? mmu;

  /// Clock frequency in Hz (optional). When it is null, a SoC with clock
  /// domains uses the real rate of [clockDomain]. A value that is not that
  /// rate makes the SoC throw.
  final int? clockFrequency;

  /// Timer (`mtime`) tick rate in Hz, emitted as the device tree
  /// `timebase-frequency` (optional). The Harbor CLINT increments `mtime`
  /// once per clock of its domain, so this equals the rate of that domain.
  /// RISC-V requires it for the timer, so a DTS without it leaves an OS with
  /// no working time source. When it is null, the SoC uses the real rate of
  /// the CLINT domain. A value that is not that rate makes the SoC throw.
  final int? timebaseFrequency;

  /// Name of the SoC clock domain the hart runs on. Null is the fabric
  /// domain.
  final String? clockDomain;

  /// Product name for the device tree `model` property (optional).
  final String? model;

  /// Vendor compatible strings placed before `"riscv"` in the device tree
  /// `compatible` property, e.g. `["lilith,river-rc1f"]`.
  final List<String> compatible;

  /// Boolean device tree properties on the cpu node, written as `name;`
  /// after `mmu-type`, e.g. `["lilith,store-bus-error-irq"]`.
  final List<String> flags;

  /// L1 instruction cache geometry for the device tree `i-cache-*`
  /// properties (optional).
  final HarborCpuCache? icache;

  /// L1 data cache geometry for the device tree `d-cache-*` properties
  /// (optional).
  final HarborCpuCache? dcache;

  /// The bus master port that runs this hart (optional): the module name of
  /// the master, or `module.busInterface` when the module has more than one
  /// master port. The manual block diagram uses it to join the hart to its
  /// master. The SoC throws when it matches no master port or more than one.
  final String? master;

  /// The address of the first fetch after reset (optional). The caller passes
  /// the same value its core uses, from one source. The manual shows it. The
  /// SoC throws when a boot sequencer with a load has another vector.
  final int? resetVector;

  const HarborCpu({
    required this.hartId,
    required this.isa,
    this.isaBase,
    this.isaExtensions = const [],
    this.mmu,
    this.clockFrequency,
    this.timebaseFrequency,
    this.clockDomain,
    this.model,
    this.compatible = const [],
    this.flags = const [],
    this.icache,
    this.dcache,
    this.master,
    this.resetVector,
  });

  /// A copy of this hart with the given fields changed.
  HarborCpu copyWith({
    int? clockFrequency,
    int? timebaseFrequency,
    String? clockDomain,
  }) => HarborCpu(
    hartId: hartId,
    isa: isa,
    isaBase: isaBase,
    isaExtensions: isaExtensions,
    mmu: mmu,
    clockFrequency: clockFrequency ?? this.clockFrequency,
    timebaseFrequency: timebaseFrequency ?? this.timebaseFrequency,
    clockDomain: clockDomain ?? this.clockDomain,
    model: model,
    compatible: compatible,
    flags: flags,
    icache: icache,
    dcache: dcache,
    master: master,
    resetVector: resetVector,
  );

  @override
  String toString() => 'HarborCpu(hart$hartId, $isa)';

  @override
  String toPrettyString([
    HarborPrettyStringOptions options = const HarborPrettyStringOptions(),
  ]) {
    final p = options.prefix;
    final c = options.childPrefix;
    final buf = StringBuffer('${p}HarborCpu(\n');
    buf.writeln('${c}hartId: $hartId,');
    buf.writeln('${c}isa: $isa,');
    if (isaBase != null) buf.writeln('${c}isaBase: $isaBase,');
    if (isaExtensions.isNotEmpty)
      buf.writeln('${c}isaExtensions: ${isaExtensions.join(" ")},');
    if (mmu != null) buf.writeln('${c}mmu: $mmu,');
    if (clockFrequency != null)
      buf.writeln('${c}clockFrequency: $clockFrequency,');
    if (timebaseFrequency != null)
      buf.writeln('${c}timebaseFrequency: $timebaseFrequency,');
    if (clockDomain != null) buf.writeln('${c}clockDomain: $clockDomain,');
    if (model != null) buf.writeln('${c}model: $model,');
    if (compatible.isNotEmpty)
      buf.writeln('${c}compatible: ${compatible.join(" ")},');
    if (flags.isNotEmpty) buf.writeln('${c}flags: ${flags.join(" ")},');
    if (icache != null) buf.writeln('${c}icache: $icache,');
    if (dcache != null) buf.writeln('${c}dcache: $dcache,');
    if (master != null) buf.writeln('${c}master: $master,');
    if (resetVector != null)
      buf.writeln('${c}resetVector: 0x${resetVector!.toRadixString(16)},');
    buf.write('$p)');
    return buf.toString();
  }
}

/// Geometry of one L1 cache of a hart.
class HarborCpuCache {
  /// Total size in bytes.
  final int size;

  /// Line size in bytes.
  final int lineSize;

  /// Number of sets. A direct-mapped cache has `size ~/ lineSize` sets.
  final int sets;

  const HarborCpuCache({
    required this.size,
    required this.lineSize,
    required this.sets,
  });

  /// Number of ways, or null when [size] is not a whole number of
  /// `lineSize * sets` blocks.
  int? get ways {
    final block = lineSize * sets;
    if (size <= 0 || lineSize <= 0 || sets <= 0 || size % block != 0) {
      return null;
    }
    return size ~/ block;
  }

  @override
  String toString() => 'HarborCpuCache($size B, $lineSize B lines, $sets sets)';
}
