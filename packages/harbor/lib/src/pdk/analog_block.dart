import 'package:rohd/rohd.dart';

import '../util/pretty_string.dart';

/// Describes an analog block's symbol and pin mapping for a specific PDK.
///
/// Used by [PdkProvider] to map canonical Harbor pin names to
/// PDK-specific cell/symbol names.
class AnalogBlock with HarborPrettyString {
  /// Symbol or cell path (e.g., xschem `.sym`, LEF macro name).
  final String symbolPath;

  /// The LEF macro name of the cell, or null when the block names no cell.
  final String? cell;

  /// Maps canonical pin names to PDK-specific pin names.
  ///
  /// Keys are Harbor names (e.g., `'padIn'`, `'fabricOut'`).
  /// Values are the PDK pin names (e.g., `'PAD'`, `'A'`).
  final Map<String, String> pinMapping;

  /// PDK pins that get a constant value, as Verilog literals.
  final Map<String, String> tieOffs;

  /// PDK input pins that connect to an output pin of the same cell, such as
  /// a high voltage enable that the pad tie-high output drives.
  final Map<String, String> selfTies;

  /// Additional instance properties (key=value pairs).
  final Map<String, String> properties;

  /// Harbor pin names whose PDK pin is active low. A driver inverts these,
  /// so each PDK states its own convention.
  final Set<String> activeLow;

  /// Integer parameters of the block. An SRAM with a `writeMask` pin gives
  /// `writeMaskBits`, the data bits that each mask bit covers.
  final Map<String, int> params;

  const AnalogBlock({
    required this.symbolPath,
    required this.pinMapping,
    this.cell,
    this.tieOffs = const {},
    this.selfTies = const {},
    this.properties = const {},
    this.activeLow = const {},
    this.params = const {},
  });

  /// Drives [active] on Harbor pin [name] at the level the PDK pin wants.
  Logic level(String name, Logic active) =>
      activeLow.contains(name) ? ~active : active;

  @override
  String toString() => 'AnalogBlock($symbolPath)';

  @override
  String toPrettyString([
    HarborPrettyStringOptions options = const HarborPrettyStringOptions(),
  ]) {
    final p = options.prefix;
    final c = options.childPrefix;
    final buf = StringBuffer('${p}AnalogBlock(\n');
    buf.writeln('${c}symbol: $symbolPath,');
    if (cell != null) buf.writeln('${c}cell: $cell,');
    buf.writeln('${c}pins: {');
    for (final entry in pinMapping.entries) {
      final low = activeLow.contains(entry.key) ? ' (active low)' : '';
      buf.writeln(
        '${options.nested().childPrefix}${entry.key} -> ${entry.value}$low,',
      );
    }
    buf.writeln('$c},');
    if (tieOffs.isNotEmpty) buf.writeln('${c}tieOffs: $tieOffs,');
    if (selfTies.isNotEmpty) buf.writeln('${c}selfTies: $selfTies,');
    if (properties.isNotEmpty) {
      buf.writeln('${c}properties: $properties,');
    }
    buf.write('$p)');
    return buf.toString();
  }
}
