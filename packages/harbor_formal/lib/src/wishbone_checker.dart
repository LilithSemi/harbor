import 'package:rohd/rohd.dart';

import 'formal_checker.dart';

/// Checks the Wishbone B4 classic rules of [intf] by its Wishbone port
/// names (CYC, STB, WE, ADR, DAT_MOSI, SEL, ACK and the optional ERR, RTY,
/// CTI, BTE, TGA, TGD_MOSI).
///
/// - STB is high only with CYC (`<prefix>stb_cyc`).
/// - ACK, ERR and RTY are high only with CYC and STB (`<prefix>ack_cyc_stb`,
///   `<prefix>err_cyc_stb`, `<prefix>rty_cyc_stb`).
/// - After a cycle with STB high and no ACK, ERR or RTY, CYC and STB stay
///   high (`<prefix>stb_held`), the request does not change
///   (`<prefix>request_stable`), and for a write the data does not change
///   (`<prefix>data_stable`).
class WishboneChecker extends FormalChecker {
  WishboneChecker(
    super.clk,
    super.reset,
    Interface<Enum> intf, {
    String prefix = '',
    super.name = 'wishbone_check',
  }) : super(definitionName: 'HarborWishboneChecker') {
    final ports = {
      for (final MapEntry(:key, :value) in intf.getPorts().entries)
        key: probe(value, key),
    };
    final cyc = ports['CYC']!;
    final stb = ports['STB']!;
    final we = ports['WE']!;
    final ends = [
      for (final n in ['ACK', 'ERR', 'RTY']) ?ports[n],
    ];

    assertAlways(~stb | cyc, '${prefix}stb_cyc');
    for (final n in ['ACK', 'ERR', 'RTY']) {
      final p = ports[n];
      if (p != null) {
        assertAlways(~p | cyc & stb, '$prefix${n.toLowerCase()}_cyc_stb');
      }
    }

    final waited = pastValid & past(cyc & stb & ~ends.concat().or());
    assertAlways(~waited | cyc & stb, '${prefix}stb_held');
    final request = [
      for (final n in ['WE', 'ADR', 'SEL', 'CTI', 'BTE', 'TGA']) ?ports[n],
    ];
    assertAlways(
      ~waited | stable(request.rconcat()),
      '${prefix}request_stable',
    );
    final data = [
      for (final n in ['DAT_MOSI', 'TGD_MOSI']) ?ports[n],
    ];
    assertAlways(
      ~waited | ~we | stable(data.rconcat()),
      '${prefix}data_stable',
    );
  }
}
