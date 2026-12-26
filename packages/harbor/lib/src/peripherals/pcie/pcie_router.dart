import 'package:rohd/rohd.dart';

import 'pcie_stream.dart';

/// One client of a [HarborPcieRouter].
class HarborPcieRouterClient {
  /// Prefix of the client ports on the router.
  final String name;

  /// Bits of the 22 bit `user` that this client claims, for example
  /// [HarborPcieStream.userBar0]. Only bits 8:2 are allowed.
  final int barMask;

  /// True when this client receives completions.
  final bool takesCompletions;

  /// The completion tags of this client, `first` to `first + count - 1`.
  /// Null with [takesCompletions] makes this client the default. It then gets
  /// each completion whose tag is in no range of another client.
  final ({int first, int count})? completionTags;

  /// Packets the router sends to the client.
  final HarborPcieStream rx;

  /// Packets the client sends to the router.
  final HarborPcieStream tx;

  HarborPcieRouterClient({
    required this.name,
    required this.barMask,
    required this.rx,
    required this.tx,
    this.takesCompletions = false,
    this.completionTags,
  });
}

/// Routes the packets of a PCIe endpoint stream to clients.
///
/// The router decides on the first beat of each packet. A completion goes to
/// the client whose `completionTags` hold its tag, else to the default
/// completion client. Other packets go to the client whose `barMask` matches
/// `rx_user`. A non-posted request that no client claims gets an Unsupported
/// Request completion from the router. Other unclaimed packets are dropped.
/// `cpl_unclaimed` counts the dropped completions. A packet is never split
/// between clients.
///
/// At width 64 the completion tag is in the second beat. When a client has
/// `completionTags`, the router holds the first beat of a completion until
/// the second beat is valid. This adds one cycle to each completion.
///
/// Packets from the clients and from the router go to the upstream TX with a
/// round robin arbiter. The arbiter keeps a grant until the last beat.
class HarborPcieRouter extends Module {
  /// Data width in bits, 64 or 128.
  final int width;

  /// The clients of this router.
  final List<HarborPcieRouterClient> clients;

  /// Count of the completions that no client takes. It stops at its maximum.
  Logic get cplUnclaimed => output('cpl_unclaimed');

  /// Creates a router. [upstreamRx] carries packets from the endpoint and
  /// [upstreamTx] carries packets to the endpoint.
  HarborPcieRouter({
    required Logic clk,
    required Logic reset,
    required this.width,
    required Logic completerId,
    required HarborPcieStream upstreamRx,
    required HarborPcieStream upstreamTx,
    required this.clients,
    super.name = 'pcie_router',
  }) : super(definitionName: _definitionName(width, clients)) {
    _validate(width, clients, upstreamRx, upstreamTx);
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    completerId = addInput('completer_id', completerId, width: 16);

    final rx = HarborPcieStream.addSink(this, upstreamRx);
    final tx = HarborPcieStream.addSource(this, upstreamTx);
    final toClient = [
      for (final c in clients)
        HarborPcieStream.addSource(this, c.rx, prefix: '${c.name}_rx_'),
    ];
    final fromClient = [
      for (final c in clients)
        HarborPcieStream.addSink(this, c.tx, prefix: '${c.name}_tx_'),
    ];

    final urRequest = _buildRx(clk, reset, rx, toClient);
    _buildTx(clk, reset, completerId, tx, fromClient, urRequest);
  }

  static String _definitionName(int width, List<HarborPcieRouterClient> cs) =>
      'HarborPcieRouter_W${width}_'
      '${cs.map((c) => '${c.name}_${c.barMask.toRadixString(16)}'
          '${c.takesCompletions ? 'c' : 'n'}${_tagsName(c)}').join('_')}';

  static String _tagsName(HarborPcieRouterClient c) {
    final tags = c.completionTags;
    return tags == null ? '' : 't${tags.first}_${tags.count}';
  }

  static void _validate(
    int width,
    List<HarborPcieRouterClient> clients,
    HarborPcieStream upstreamRx,
    HarborPcieStream upstreamTx,
  ) {
    final names = <String>{};
    var claimed = 0;
    var defaultClients = 0;
    final tagOwner = List<String?>.filled(256, null);
    for (final c in clients) {
      if (!names.add(c.name)) {
        throw ArgumentError('duplicate client name ${c.name}');
      }
      for (final s in [c.rx, c.tx, upstreamRx, upstreamTx]) {
        if (s.width != width) {
          throw ArgumentError('stream width ${s.width} differs from $width');
        }
      }
      if (c.barMask & ~0x1fc != 0) {
        throw ArgumentError('barMask of ${c.name} is outside user[8:2]');
      }
      if (c.barMask & claimed != 0) {
        throw ArgumentError('barMask of ${c.name} overlaps another client');
      }
      claimed |= c.barMask;
      final tags = c.completionTags;
      if (tags == null) {
        if (c.takesCompletions) defaultClients++;
        continue;
      }
      if (!c.takesCompletions) {
        throw ArgumentError(
          'completionTags of ${c.name} need takesCompletions',
        );
      }
      if (tags.count < 1 || tags.first < 0 || tags.first + tags.count > 256) {
        throw ArgumentError('completionTags of ${c.name} are outside 0 to 255');
      }
      for (var t = tags.first; t < tags.first + tags.count; t++) {
        final owner = tagOwner[t];
        if (owner != null) {
          throw ArgumentError('completionTags of ${c.name} overlap $owner');
        }
        tagOwner[t] = c.name;
      }
    }
    if (defaultClients > 1) {
      throw ArgumentError(
        'more than one client takes completions without completionTags',
      );
    }
  }

  static Logic _or(Iterable<Logic> signals) =>
      signals.isEmpty ? Const(0) : signals.reduce((a, b) => a | b);

  /// Builds the RX side. Returns the pending UR request as
  /// (pending, requester ID, tag).
  (Logic, Logic, Logic, Logic, Logic) _buildRx(
    Logic clk,
    Logic reset,
    HarborPcieStream rx,
    List<HarborPcieStream> toClient,
  ) {
    final n = clients.length;
    final ranged = clients.any((c) => c.completionTags != null);
    // At width 64 the tag is in beat 1, so the router holds beat 0.
    final lookahead = width == 64 && ranged;
    final inPacket = Logic(name: 'rx_in_packet');
    final selReg = Logic(name: 'rx_sel_reg', width: n + 2);
    final urPending = Logic(name: 'ur_pending');
    final urRequester = Logic(name: 'ur_requester', width: 16);
    final urTag = Logic(name: 'ur_tag', width: 8);
    final urTc = Logic(name: 'ur_tc', width: 3);
    final urAttr = Logic(name: 'ur_attr', width: 2);
    final unclaimed = Logic(name: 'cpl_unclaimed_count', width: 16);
    addOutput('cpl_unclaimed', width: 16) <= unclaimed;
    final holding = Logic(name: 'rx_holding');
    final heldData = Logic(name: 'rx_held_data', width: width);
    final heldUser = Logic(name: 'rx_held_user', width: rx.user.width);

    final first = ~inPacket;
    final fmt = rx.data.slice(31, 29);
    final type = rx.data.slice(28, 24);
    final isCplIn = type.eq(0x0a) & ~fmt[2] & ~fmt[0];
    final isCpl = lookahead ? holding : isCplIn;
    final capture = lookahead ? first & isCplIn : Const(0);
    final decide = lookahead ? holding | first & ~isCplIn : first;
    final hasData = fmt[1];
    final nonPosted =
        (type.eq(0) | type.eq(1)) & ~hasData |
        type.eq(2) |
        type.eq(4) |
        type.eq(5) |
        (type.eq(0x0c) | type.eq(0x0d) | type.eq(0x0e)) & hasData;

    final tag = width == 128 ? rx.data.slice(79, 72) : rx.data.slice(15, 8);
    Logic inRange(({int first, int count}) tags) {
      final last = tags.first + tags.count - 1;
      final low = tags.first == 0
          ? Const(1)
          : tag.gte(Const(tags.first, width: 8));
      final high = last == 255 ? Const(1) : tag.lte(Const(last, width: 8));
      return low & high;
    }

    final rangeHits = [
      for (final c in clients)
        c.completionTags == null ? null : inRange(c.completionTags!),
    ];
    final anyRange = _or(rangeHits.nonNulls);
    final hits = <Logic>[];
    Logic earlier = Const(0);
    for (var i = 0; i < n; i++) {
      final c = clients[i];
      final barHit = c.barMask == 0
          ? Const(0)
          : (rx.user & Const(c.barMask, width: HarborPcieStream.userWidth))
                .or();
      final cplHit =
          rangeHits[i] ?? (c.takesCompletions ? ~anyRange : Const(0));
      final raw = mux(isCpl, cplHit, barHit);
      hits.add(raw & ~earlier);
      earlier = earlier | raw;
    }
    final anyHit = _or(hits);
    final ur = ~anyHit & nonPosted & ~isCpl;
    final drop = ~anyHit & ~ur;
    final decoded = [...hits, ur, drop].rconcat();
    final sel = mux(decide, decoded, selReg);
    final selUr = sel[n];
    final selDrop = sel[n + 1];

    final taken = _or([
      for (var i = 0; i < n; i++) sel[i] & toClient[i].ready,
      selDrop,
    ]);
    final readyTerms = <Logic>[taken, selUr & (~first | ~urPending)];
    if (lookahead) {
      rx.ready <= capture | ~holding & _or(readyTerms);
    } else {
      rx.ready <= _or(readyTerms);
    }

    for (var i = 0; i < n; i++) {
      if (lookahead) {
        toClient[i].data <= mux(holding, heldData, rx.data);
        toClient[i].keep <=
            mux(holding, ~Const(0, width: rx.keep.width), rx.keep);
        toClient[i].last <= ~holding & rx.last;
        toClient[i].user <= mux(holding, heldUser, rx.user);
      } else {
        toClient[i].data <= rx.data;
        toClient[i].keep <= rx.keep;
        toClient[i].last <= rx.last;
        toClient[i].user <= rx.user;
      }
      toClient[i].valid <= rx.valid & sel[i] & ~capture;
    }

    final fire = rx.valid & rx.ready;
    final heldFire = lookahead ? holding & rx.valid & taken : Const(0);
    // The capture cycle of a completion has no decision, so sel is stale.
    final decideFirst = lookahead ? first & ~capture : first;
    final cplDropped = lookahead
        ? heldFire & selDrop
        : fire & first & isCplIn & selDrop;
    Sequential(clk, [
      If(
        reset,
        then: [
          inPacket < 0,
          selReg < 0,
          urPending < 0,
          unclaimed < 0,
          if (lookahead) holding < 0,
        ],
        orElse: [
          If(
            fire,
            then: [
              If(rx.last, then: [inPacket < 0], orElse: [inPacket < 1]),
              If(decideFirst, then: [selReg < decoded]),
              If(
                decideFirst & selUr,
                then: [
                  urPending < 1,
                  urRequester < rx.data.slice(63, 48),
                  urTag < rx.data.slice(47, 40),
                  urTc < rx.data.slice(22, 20),
                  urAttr < rx.data.slice(13, 12),
                ],
              ),
            ],
          ),
          if (lookahead) ...[
            If(
              capture & fire,
              then: [holding < 1, heldData < rx.data, heldUser < rx.user],
            ),
            If(heldFire, then: [holding < 0, selReg < decoded]),
          ],
          If(cplDropped & ~unclaimed.and(), then: [unclaimed < unclaimed + 1]),
          If(_urDone, then: [urPending < 0]),
        ],
      ),
    ]);
    return (urPending, urRequester, urTag, urTc, urAttr);
  }

  final Logic _urDone = Logic(name: 'ur_done');

  void _buildTx(
    Logic clk,
    Logic reset,
    Logic completerId,
    HarborPcieStream tx,
    List<HarborPcieStream> fromClient,
    (Logic, Logic, Logic, Logic, Logic) urRequest,
  ) {
    final (urPending, urRequester, urTag, urTc, urAttr) = urRequest;
    final n = clients.length + 1;

    // The UR slot is the last source.
    final urBeat = Logic(name: 'ur_beat');
    final dw0 = [
      Const(0x0a, width: 8),
      Const(0, width: 1),
      urTc,
      Const(0, width: 6),
      urAttr,
      Const(0, width: 12),
    ].concat();
    final dw1 = [completerId, Const(1 << 13 | 4, width: 16)].concat();
    final dw2 = [urRequester, urTag, Const(0, width: 8)].concat();
    final Logic urData;
    final Logic urKeep;
    final Logic urLast;
    if (width == 64) {
      urData = mux(
        urBeat,
        [Const(0, width: 32), dw2].concat(),
        [dw1, dw0].concat(),
      );
      urKeep = mux<Logic>(urBeat, Const(0x0f, width: 8), Const(0xff, width: 8));
      urLast = urBeat;
    } else {
      urData = [Const(0, width: 32), dw2, dw1, dw0].concat();
      urKeep = Const(0x0fff, width: 16);
      urLast = Const(1);
    }

    final valid = [for (final s in fromClient) s.valid, urPending];
    final datas = [for (final s in fromClient) s.data, urData];
    final keeps = [for (final s in fromClient) s.keep, urKeep];
    final lasts = [for (final s in fromClient) s.last, urLast];
    final users = [
      for (final s in fromClient) s.user,
      Const(0, width: HarborPcieStream.userWidth),
    ];

    final locked = Logic(name: 'tx_locked');
    final grant = Logic(name: 'tx_grant', width: n);
    final lastGrant = Logic(name: 'tx_last_grant', width: n);

    // Round robin: the source after [base] has top priority.
    List<Logic> pickAfter(Logic base) => [
      for (var i = 0; i < n; i++)
        _or([
          for (var l = 0; l < n; l++)
            () {
              final distance = (i - l) % n == 0 ? n : (i - l) % n;
              Logic blocked = Const(0);
              for (var k = 1; k < distance; k++) {
                blocked = blocked | valid[(l + k) % n];
              }
              return base[l] & valid[i] & ~blocked;
            }(),
        ]),
    ];
    // The grant is a register, so the client ready does not depend on the
    // client valids. A new grant starts one cycle after the pick.
    final current = [for (var i = 0; i < n; i++) grant[i]];

    Logic select(List<Logic> sources) => _or([
      for (var i = 0; i < n; i++)
        mux(current[i], sources[i], Const(0, width: sources[i].width)),
    ]);

    tx.data <= select(datas);
    tx.keep <= select(keeps);
    tx.last <= select(lasts);
    tx.user <= select(users);
    tx.valid <= _or([for (var i = 0; i < n; i++) current[i] & valid[i]]);

    for (var i = 0; i < fromClient.length; i++) {
      fromClient[i].ready <= current[i] & tx.ready;
    }
    final urFire = current[n - 1] & urPending & tx.ready;
    _urDone <= urFire & urLast;

    final fire = tx.valid & tx.ready;
    final pickNext = pickAfter(grant).rconcat();
    final pickIdle = pickAfter(lastGrant).rconcat();
    Sequential(clk, [
      If(
        reset,
        then: [
          locked < 0,
          grant < 0,
          lastGrant < Const(1 << (n - 1), width: n),
          urBeat < 0,
        ],
        orElse: [
          If.block([
            Iff(fire & tx.last, [
              locked < 0,
              lastGrant < grant,
              grant < pickNext,
            ]),
            ElseIf(fire, [locked < 1]),
            // A source that is not mid packet and shows nothing loses the
            // grant. A packet keeps it through valid gaps.
            ElseIf(~locked & ~tx.valid, [grant < pickIdle]),
          ]),
          If(
            urFire,
            then: [
              If(urLast, then: [urBeat < 0], orElse: [urBeat < 1]),
            ],
          ),
        ],
      ),
    ]);
  }
}
