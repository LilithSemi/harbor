/// A 7-series block RAM cell.
enum XilinxBramCell {
  /// RAMB18E1, one 18 Kb half of a block RAM site.
  ramb18,

  /// RAMB36E1, a full 36 Kb block RAM site.
  ramb36,
}

/// One port aspect ratio of a 7-series block RAM, from UG473 tables 1-11 to
/// 1-14. The parity bits are not used, so a x9 port holds 8 data bits.
class XilinxBramShape {
  final XilinxBramCell cell;

  /// The UG473 port width: 1, 2, 4, 9, 18, 36 or 72.
  final int portWidth;

  /// True for simple dual-port mode (RAMB18E1 x36, RAMB36E1 x72).
  final bool sdp;

  /// Number of address bits of one word.
  final int depthBits;

  const XilinxBramShape(this.cell, this.portWidth, this.depthBits)
    : sdp =
          (cell == XilinxBramCell.ramb18 && portWidth == 36) || portWidth == 72;

  /// Data bits of one word.
  int get dataBits => portWidth >= 9 ? portWidth ~/ 9 * 8 : portWidth;

  int get depth => 1 << depthBits;

  /// Size in RAMB18E1 halves.
  int get halves => cell == XilinxBramCell.ramb36 ? 2 : 1;

  /// Number of byte write enable bits that this width uses.
  int get writeEnables => portWidth >= 9 ? dataBits ~/ 8 : 1;

  @override
  String toString() =>
      '${cell == XilinxBramCell.ramb36 ? 'RAMB36E1' : 'RAMB18E1'} '
      '${depth}x$portWidth${sdp ? ' SDP' : ''}';
}

/// The shapes from UG473 tables 1-11 (RAMB18E1 TDP), 1-12 (RAMB18E1 SDP),
/// 1-13 (RAMB36E1 TDP) and 1-14 (RAMB36E1 SDP). The order sets the choice
/// when two plans cost the same.
const xilinxBramShapes = [
  XilinxBramShape(XilinxBramCell.ramb36, 72, 9),
  XilinxBramShape(XilinxBramCell.ramb36, 36, 10),
  XilinxBramShape(XilinxBramCell.ramb36, 18, 11),
  XilinxBramShape(XilinxBramCell.ramb36, 9, 12),
  XilinxBramShape(XilinxBramCell.ramb36, 4, 13),
  XilinxBramShape(XilinxBramCell.ramb36, 2, 14),
  XilinxBramShape(XilinxBramCell.ramb36, 1, 15),
  XilinxBramShape(XilinxBramCell.ramb18, 36, 9),
  XilinxBramShape(XilinxBramCell.ramb18, 18, 10),
  XilinxBramShape(XilinxBramCell.ramb18, 9, 11),
  XilinxBramShape(XilinxBramCell.ramb18, 4, 12),
  XilinxBramShape(XilinxBramCell.ramb18, 2, 13),
  XilinxBramShape(XilinxBramCell.ramb18, 1, 14),
];

/// How a register file array tiles one block RAM shape. Each read port gets
/// its own copy of the array.
class XilinxBramPlan {
  final XilinxBramShape shape;
  final int widthTiles;
  final int depthTiles;
  final int readPorts;
  final int width;

  const XilinxBramPlan(
    this.shape, {
    required this.widthTiles,
    required this.depthTiles,
    required this.readPorts,
    required this.width,
  });

  /// Number of cells.
  int get blocks => widthTiles * depthTiles * readPorts;

  /// Size in RAMB18E1 halves, the first cost.
  int get halves => blocks * shape.halves;

  /// LUTs of the depth read mux and the depth write decode, the second
  /// cost. A LUT6 is a 4:1 mux of one bit.
  int get luts {
    if (depthTiles == 1) return 0;
    final mux = (depthTiles - 1 + 2) ~/ 3;
    return readPorts * width * mux + depthTiles;
  }

  @override
  String toString() =>
      '$shape, $widthTiles wide x $depthTiles deep x $readPorts reads: '
      '$blocks blocks, $halves halves, $luts LUTs';
}

/// The plan of [depth] words of [width] bits with [readPorts] read ports.
/// It takes the fewest RAMB18E1 halves, then the fewest LUTs, then the
/// fewest cells. A narrow tile holds bits of one byte only, so every shape
/// can take [byteWrite].
XilinxBramPlan xilinxBramPlan({
  required int depth,
  required int width,
  int readPorts = 1,
  bool byteWrite = false,
}) {
  if (depth < 1 || width < 1 || readPorts < 1) {
    throw ArgumentError(
      'depth, width and readPorts must be positive (got $depth, $width, '
      '$readPorts).',
    );
  }
  if (byteWrite && width % 8 != 0) {
    throw ArgumentError('byteWrite needs a width of whole bytes (got $width).');
  }
  XilinxBramPlan? best;
  for (final s in xilinxBramShapes) {
    final plan = XilinxBramPlan(
      s,
      widthTiles: (width + s.dataBits - 1) ~/ s.dataBits,
      depthTiles: (depth + s.depth - 1) >> s.depthBits,
      readPorts: readPorts,
      width: width,
    );
    if (best == null ||
        plan.halves < best.halves ||
        (plan.halves == best.halves &&
            (plan.luts < best.luts ||
                (plan.luts == best.luts && plan.blocks < best.blocks)))) {
      best = plan;
    }
  }
  return best!;
}
