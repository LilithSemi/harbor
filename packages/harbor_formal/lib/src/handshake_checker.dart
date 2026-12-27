import 'package:rohd/rohd.dart';

import 'formal_checker.dart';

/// Checks one valid and ready channel: [valid] stays high until [ready],
/// and [payload] does not change while [valid] is high and [ready] is low.
///
/// The properties are `<prefix>valid_held` and, with a payload,
/// `<prefix>payload_stable`.
class HandshakeChecker extends FormalChecker {
  HandshakeChecker(
    super.clk,
    super.reset, {
    required Logic valid,
    required Logic ready,
    List<Logic> payload = const [],
    String prefix = '',
    super.name = 'handshake_check',
  }) : super(definitionName: 'HarborHandshakeChecker') {
    handshake(probe(valid, 'valid'), probe(ready, 'ready'), [
      for (var i = 0; i < payload.length; i++) probe(payload[i], 'payload$i'),
    ], prefix);
  }
}
