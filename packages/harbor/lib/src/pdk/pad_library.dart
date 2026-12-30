/// Function of a pad cell in the pad ring.
enum HarborPadKind {
  input,
  clockInput,
  output,
  bidir,
  analog,
  ioPower,
  ioGround,
  corePower,
  coreGround,

  /// A tied-off pad cell on a slot position that no signal or power uses.
  spare;

  /// True for the supply and ground pads.
  bool get isPower =>
      this == ioPower ||
      this == ioGround ||
      this == corePower ||
      this == coreGround;
}

/// Pull resistor of a pad input.
enum HarborPadPull { none, up, down }

/// Pad cells of a PDK I/O library.
class HarborPadLibrary {
  /// I/O library name, which is also the cell name prefix.
  final String libName;

  /// Cell name for each pad kind, without the library prefix.
  final Map<HarborPadKind, String> master;

  /// Pins that get a constant value, as Verilog literals, for each kind.
  final Map<HarborPadKind, Map<String, String>> tieOffs;

  /// Pins that a pull sets, for each pad kind that has a pull. These
  /// replace the same pins of [tieOffs].
  final Map<HarborPadKind, Map<HarborPadPull, Map<String, String>>> pullTieOffs;

  /// Cell of the Schmitt input for each pad kind that has it in another
  /// cell, without the library prefix.
  final Map<HarborPadKind, String> schmittMaster;

  /// Pins that select the Schmitt input, for each pad kind that has it in
  /// the same cell. These replace the same pins of [tieOffs].
  final Map<HarborPadKind, Map<String, String>> schmittTieOffs;

  /// Pad pin that goes off the chip.
  final String padPin;

  /// Pin that sends the pad value into the core.
  final String inPin;

  /// Pin that the core drives out through the pad.
  final String outPin;

  /// Output enable pin.
  final String oePin;

  /// Pad pin of the analog cell.
  final String analogPin;

  /// Distance from cell x = 0 to the center of the pad opening (um).
  final double? openingOffsetUm;

  /// Distance from the outer cell edge (cell y = 0) to the pad opening (um).
  final double? openingEdgeUm;

  const HarborPadLibrary({
    required this.libName,
    required this.master,
    required this.tieOffs,
    this.pullTieOffs = const {},
    this.schmittMaster = const {},
    this.schmittTieOffs = const {},
    required this.padPin,
    required this.inPin,
    required this.outPin,
    required this.oePin,
    required this.analogPin,
    this.openingOffsetUm,
    this.openingEdgeUm,
  });

  /// Full cell name for [kind].
  String cellName(HarborPadKind kind) {
    final m = master[kind];
    if (m == null) {
      throw ArgumentError('$libName has no pad cell for ${kind.name}');
    }
    return '${libName}__$m';
  }

  /// Full cell name of a signal pad of [kind] with a [schmitt] input.
  String padCellName(HarborPadKind kind, {bool schmitt = false}) {
    if (!schmitt) return cellName(kind);
    final m = schmittMaster[kind];
    if (m != null) return '${libName}__$m';
    if (schmittTieOffs.containsKey(kind)) return cellName(kind);
    throw ArgumentError('$libName has no Schmitt input on ${kind.name} pads');
  }

  /// Tie-offs of a signal pad of [kind] with [pull] and a [schmitt] input.
  Map<String, String> padTieOffs(
    HarborPadKind kind, {
    HarborPadPull pull = HarborPadPull.none,
    bool schmitt = false,
  }) {
    padCellName(kind, schmitt: schmitt);
    final ties = {...?tieOffs[kind]};
    if (schmitt) ties.addAll(schmittTieOffs[kind] ?? const {});
    if (pull != HarborPadPull.none) {
      final p = pullTieOffs[kind]?[pull];
      if (p == null) {
        throw ArgumentError(
          '$libName has no pull ${pull.name} on ${kind.name} pads',
        );
      }
      ties.addAll(p);
    }
    return ties;
  }
}

/// Core power ring between the pad ring and the core.
class HarborCoreRing {
  /// Space from the core edge to the ring (um).
  final double offsetUm;

  /// Width of each ring wire (um).
  final double widthUm;

  /// Space between the power wire and the ground wire (um).
  final double spaceUm;

  /// Space from the inner edge of the pad cells to the ring (um).
  final double padClearanceUm;

  /// The two ring layers.
  final List<String> layers;

  /// Layer of the pad supply pins that the ring connects to.
  final String padLayer;

  /// Pad cell supply pins on the core power net.
  final List<String> padPowerPins;

  /// Pad cell supply pins on the core ground net.
  final List<String> padGroundPins;

  /// Space from the south core edge to the south SRAM macros (um). The
  /// antenna repair needs free sites below the macro pins.
  final double sramLiftUm;

  const HarborCoreRing({
    required this.offsetUm,
    required this.widthUm,
    required this.spaceUm,
    required this.padClearanceUm,
    required this.layers,
    required this.padLayer,
    required this.padPowerPins,
    required this.padGroundPins,
    this.sramLiftUm = 40,
  });
}
