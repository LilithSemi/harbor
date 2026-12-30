import 'package:rohd/rohd.dart';

import 'tilelink_interface.dart';

/// Beats less one of a message of [size] that carries data when
/// [withData], on a bus of `2^beatLog2` bytes.
Logic tileLinkBeatsLess1(Logic withData, Logic size, int beatLog2, int width) {
  final sw = size.width;
  if (beatLog2 >= (1 << sw) - 1) return Const(0, width: width);
  final over = size.gt(Const(beatLog2, width: sw));
  final shift = size - Const(beatLog2, width: sw);
  final n = (Const(1, width: width) << shift) - 1;
  return mux(withData & over, n, Const(0, width: width));
}

/// Put, ArithmeticData and LogicalData carry data on A.
Logic tileLinkAHasData(Logic op) => ~op[2];

/// The D opcode that answers A opcode [op]: AccessAckData for Get,
/// ArithmeticData (2) and LogicalData (3), HintAck (2) for Intent (5), else
/// AccessAck.
Logic tileLinkRespOp(Logic op) => mux(
  op.eq(TileLinkAOpcode.get.value) | op.eq(2) | op.eq(3),
  Const(TileLinkDOpcode.accessAckData.value, width: 3),
  mux<Logic>(op.eq(5), Const(2, width: 3), Const(0, width: 3)),
);
