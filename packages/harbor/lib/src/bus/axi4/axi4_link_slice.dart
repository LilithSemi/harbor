import 'package:rohd/rohd.dart';

import '../port/waist_arbiter.dart';
import 'axi4_interface.dart';
import 'axi4_lite_interface.dart';

/// A register slice on all five channels of an AXI4 or AXI4-Lite link.
///
/// [manager] is the port that sends the requests and [subordinate] the port
/// that sends the responses. Both are of the same type and widths. AW, AR
/// and W go from [manager] to [subordinate], and B and R go back, each
/// through a [harborRegSlice]. So VALID, READY and the payload of each
/// channel come from flops on both sides. Each channel takes one more
/// cycle and still passes one beat per cycle.
class HarborAxi4LinkSlice extends Module {
  /// The channels from the manager to the subordinate.
  static const forward = ['AW', 'AR', 'W'];

  /// The channels from the subordinate to the manager.
  static const back = ['B', 'R'];

  HarborAxi4LinkSlice({
    required Logic clk,
    required Logic reset,
    required PairInterface manager,
    required PairInterface subordinate,
    super.name = 'axi4_link_slice',
  }) : super(definitionName: 'HarborAxi4LinkSlice_${_tag(manager)}') {
    if (_tag(subordinate) != _tag(manager)) {
      throw ArgumentError(
        'the subordinate port ${_tag(subordinate)} does not match the '
        'manager port ${_tag(manager)}',
      );
    }
    final c = addInput('clk', clk);
    final r = addInput('reset', reset);
    final up = manager.clone()
      ..pairConnectIO(
        this,
        manager,
        PairRole.consumer,
        uniquify: (n) => 'm_$n',
      );
    final down = subordinate.clone()
      ..pairConnectIO(
        this,
        subordinate,
        PairRole.provider,
        uniquify: (n) => 's_$n',
      );

    void slice(String ch, PairInterface from, PairInterface to, bool fwd) {
      final dir = fwd ? PairDirection.fromProvider : PairDirection.fromConsumer;
      final fields = [
        for (final k in from.getPorts([dir]).keys)
          if (_channel(k) == ch && k != '${ch}VALID') k,
      ];
      final s = harborRegSlice(
        c,
        r,
        ch.toLowerCase(),
        inValid: from.port('${ch}VALID'),
        inData: [for (final f in fields) from.port(f)].rconcat(),
        outReady: to.port('${ch}READY'),
      );
      from.port('${ch}READY') <= s.ready;
      to.port('${ch}VALID') <= s.valid;
      var lo = 0;
      for (final f in fields) {
        final w = to.port(f).width;
        to.port(f) <= s.data.getRange(lo, lo + w);
        lo += w;
      }
    }

    for (final ch in forward) {
      slice(ch, up, down, true);
    }
    for (final ch in back) {
      slice(ch, down, up, false);
    }
  }

  /// The channel of AXI4 port [port]: AW, AR, W, B or R.
  static String _channel(String port) =>
      port.startsWith('AW') || port.startsWith('AR')
      ? port.substring(0, 2)
      : port[0];

  static String _tag(PairInterface p) => switch (p) {
    final Axi4Interface a => 'a${a.addressWidth}_d${a.dataWidth}_i${a.idWidth}',
    final Axi4LiteInterface l => 'lite_a${l.addressWidth}_d${l.dataWidth}',
    _ => throw ArgumentError(
      'an AXI4 link slice takes an AXI4 or AXI4-Lite port, got '
      '${p.runtimeType}',
    ),
  };

  /// Gives each signal of [intf] the name `<prefix>_<PORT>`, so the nets of
  /// a link in the parent module carry the name of their link.
  static void nameLink(PairInterface intf, String prefix) {
    for (final MapEntry(:key, :value) in intf.getPorts().entries) {
      Logic(
            name: '${prefix}_$key',
            width: value.width,
            naming: Naming.renameable,
          ) <=
          value;
    }
  }
}
