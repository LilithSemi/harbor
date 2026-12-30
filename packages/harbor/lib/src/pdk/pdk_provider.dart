import 'analog_block.dart';
import 'pad_library.dart';
import 'standard_cell_library.dart';

/// Abstract interface for PDK-specific configuration.
///
/// Each PDK provides standard cell libraries, analog block
/// definitions (IO pads, SRAM macros), and process-specific
/// parameters needed for synthesis and tapeout.
///
/// Implementations:
/// - [Sky130Provider] - SkyWater 130nm
/// - [Gf180mcuProvider] - GlobalFoundries 180nm
///
/// ```dart
/// final pdk = Sky130Provider(pdkRoot: '/path/to/sky130');
/// final ioCell = pdk.ioCell(index: 0);
/// final lib = pdk.standardCellLibrary;
/// ```
abstract class PdkProvider {
  /// Human-readable PDK name.
  String get name;

  /// Process node description (e.g., `'130nm'`, `'180nm'`).
  String get node;

  /// The primary standard cell library.
  StandardCellLibrary get standardCellLibrary;

  /// Additional standard cell libraries (e.g., high-density, high-speed).
  List<StandardCellLibrary> get additionalLibraries => const [];

  /// Returns an IO pad cell descriptor for pad [index].
  AnalogBlock ioCell({required int index});

  /// Whether this PDK ships a PLL cell.
  bool get hasPll => false;

  /// Returns a PLL/clock generator descriptor for instance [index]. Throws an
  /// [UnsupportedError] when [hasPll] is false.
  AnalogBlock pll({required int index}) =>
      throw UnsupportedError('The $name PDK has no PLL cell.');

  /// Returns an ESD protection cell descriptor for pad [index].
  AnalogBlock? esdCell({required int index}) => null;

  /// Returns a power pad cell descriptor.
  AnalogBlock? powerPad({required String net}) => null;

  /// Pad cells for a generated pad ring. Null when the PDK has no
  /// verified pad cells.
  HarborPadLibrary? get padLibrary => null;

  /// Core power ring for a generated pad ring. Null when [padLibrary] is
  /// null.
  HarborCoreRing? get coreRing => null;

  /// Returns an eFuse macro descriptor for OTP storage.
  ///
  /// [bits] is the number of fuse bits requested. Throws an
  /// [UnsupportedError] when [hasEfuse] is false.
  AnalogBlock efuse({required int bits}) =>
      throw UnsupportedError('The $name PDK has no eFuse cell.');

  /// Whether this PDK supports eFuse macros.
  bool get hasEfuse => false;

  /// Returns a bandgap temperature sensor descriptor. Throws an
  /// [UnsupportedError] when [hasTemperatureSensor] is false.
  AnalogBlock temperatureSensor() => throw UnsupportedError(
    'The $name PDK has no temperature sensor cell with pins.',
  );

  /// Whether this PDK provides an on-die temperature sensor.
  bool get hasTemperatureSensor => false;

  /// Returns the SRAM macro of [words] entries of [width] bits.
  ///
  /// Returns `null` if the PDK does not provide SRAM macros. A PDK with
  /// macros throws an [ArgumentError] for a shape that is not in
  /// [sramMacroShapes].
  AnalogBlock? sramMacro({required int words, required int width}) => null;

  /// The shape of [sramMacroShapes] with [words] entries of [width] bits.
  /// Throws an [ArgumentError] when the PDK does not ship that shape.
  HarborSramMacroShape shippedSramMacroShape(int words, int width) {
    for (final s in sramMacroShapes) {
      if (s.words == words && s.width == width) return s;
    }
    throw ArgumentError(
      'The $name PDK has no SRAM macro of $words words of $width bits. Its '
      'macros are ${sramMacroShapes.join(', ')}.',
    );
  }

  /// Whether this PDK provides SRAM macros.
  bool get hasSramMacro => false;

  /// Whether port 0 of the [sramMacro] of [words] entries of [width] bits
  /// keeps its read data until the next read. When false, the SRAM keeps the
  /// word in a register.
  bool sramHoldsOutput({required int words, required int width}) => false;

  /// The [sramMacro] shapes that the PDK ships. Empty when the PDK does not
  /// list them.
  List<HarborSramMacroShape> get sramMacroShapes => const [];

  /// Library of the [sramMacro] cells. A cell name is the library name,
  /// `__` and the macro name. Null when the cell names have no library
  /// prefix.
  String? get sramLibName => null;

  /// The [sramMacro] cell names of [sramMacroShapes].
  List<String> get sramMacroCells => [
    for (final s in sramMacroShapes)
      sramMacro(words: s.words, width: s.width)!.properties['name']!,
  ];

  /// Supply pins of the [sramMacro] cells on the core power net.
  List<String> get sramPowerPins => const [];

  /// Supply pins of the [sramMacro] cells on the core ground net.
  List<String> get sramGroundPins => const [];

  /// The two layers that connect the [sramMacro] supply pins to the core
  /// power grid.
  List<String> get sramPdnLayers => const [];

  /// Halo around an [sramMacro] cell (um). The `MACRO_HALO` env var
  /// overrides it.
  double get sramHaloUm => 10;

  /// Space between two [sramMacro] cells (um). The core flow also keeps this
  /// space between the core edge and a macro.
  double get sramChannelUm => 20;

  /// The [sramMacro] liberty corner for each `LIB_CORNER` of the standard
  /// cells. Null when the SRAM liberty files use the `LIB_CORNER` name.
  Map<String, String>? get sramLibCorners => null;

  /// The liberty file name of the [sramMacro] [cell] at [corner].
  String sramLibertyFile(String cell, String corner) => '${cell}__$corner.lib';

  /// Number of metal layers available for routing.
  int get metalLayers;

  /// Supply voltage in volts.
  double get supplyVoltage;

  /// All available standard cell libraries (primary + additional).
  List<StandardCellLibrary> get allLibraries => [
    standardCellLibrary,
    ...additionalLibraries,
  ];
}

/// The shape of one SRAM macro of a PDK.
class HarborSramMacroShape {
  /// Number of words.
  final int words;

  /// Data width in bits.
  final int width;

  /// The macro has a second port that only reads, on a clock of its own.
  final bool readPort;

  const HarborSramMacroShape({
    required this.words,
    required this.width,
    this.readPort = false,
  });

  /// The macros of this shape that tile [depth] words of [bits] bits.
  int tiles(int depth, int bits) =>
      ((depth + words - 1) ~/ words) * ((bits + width - 1) ~/ width);

  /// The shape of [shapes] that tiles [depth] words of [bits] bits with the
  /// fewest macros, then the fewest unused bits.
  static HarborSramMacroShape fewest(
    Iterable<HarborSramMacroShape> shapes,
    int depth,
    int bits,
  ) {
    int waste(HarborSramMacroShape s) =>
        s.tiles(depth, bits) * s.words * s.width - depth * bits;
    return shapes.reduce((a, b) {
      final byCount = a.tiles(depth, bits).compareTo(b.tiles(depth, bits));
      if (byCount != 0) return byCount < 0 ? a : b;
      return waste(a) <= waste(b) ? a : b;
    });
  }

  @override
  String toString() => '${width}x$words ${readPort ? '1rw1r' : '1rw'}';
}
