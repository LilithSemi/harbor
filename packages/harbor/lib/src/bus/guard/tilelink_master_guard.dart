import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../../arith/fpu_config.dart' show harborStableDefinitionName;
import '../tilelink/tilelink_interface.dart';
import '../tilelink/tilelink_message.dart';
import 'master_guard.dart';

/// The [HarborMasterGuard] for a TileLink master with only the A and D
/// channels (TL-UL or TL-UH). A port with B, C or E channels throws an
/// [ArgumentError].
///
/// The guard keeps a slot for each message in flight, up to [outstanding].
/// A slot keeps the source, the size, the D opcode and the D beats left. A
/// source has one message in flight at most, so the guard matches D to a
/// slot by its source when the fabric sends D out of order.
///
/// When fabric_reset rises, the guard answers every message in flight with
/// all its D beats as denied, and AccessAckData beats are also corrupt. It
/// takes the remaining A beats of an open Put first. A D message already
/// started ends with corrupt beats and keeps the denied value of its first
/// beat. If a drain times out, the guard keeps a waiting A beat on `down`
/// from latched values, ends an open A message with corrupt beats, and does
/// not send the late D beats to `up`.
class HarborTileLinkMasterGuard extends HarborMasterGuard {
  static String _definitionName(
    TileLinkConfig c,
    HarborMasterGuardConfig g,
    int outstanding,
  ) => harborStableDefinitionName('HarborTileLinkMasterGuard', [
    'A${c.addressWidth}',
    'D${c.dataWidth}',
    'Z${c.sizeWidth}',
    'S${c.sourceWidth}',
    'K${c.sinkWidth}',
    'O$outstanding',
    'T${g.drainTimeout}',
    'H${g.minHold}',
  ]);

  @override
  final TileLinkInterface down;

  /// Messages in flight that the guard can track.
  final int outstanding;

  HarborTileLinkMasterGuard(
    TileLinkInterface port, {
    HarborMasterGuardConfig config = const HarborMasterGuardConfig(),
    this.outstanding = 4,
    String name = 'master_guard',
  }) : down = port.clone(),
       super(_definitionName(port.config, config, outstanding), name: name) {
    if (port.bValid != null || port.cValid != null || port.eValid != null) {
      throw ArgumentError(
        'HarborTileLinkMasterGuard: the port has B, C or E channels, the '
        'guard supports TL-UL and TL-UH only',
      );
    }
    final errors = config.validate();
    if (outstanding < 1) errors.add('outstanding must be >= 1');
    if (errors.isNotEmpty) {
      throw ArgumentError('Invalid HarborTileLinkMasterGuard config: $errors');
    }
    final n = outstanding;
    final cfg = port.config;
    final beatLog2 = (cfg.dataWidth ~/ 8).bitLength - 1;
    final cw = ((1 << cfg.sizeWidth) - 1 - beatLog2).clamp(1, 64);

    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('fabric_reset', PortDirection.input);
    createPort('reset_request', PortDirection.input);
    final clk = input('clk');
    final reset = input('reset');
    final fabricReset = input('fabric_reset');
    final resetRequest = input('reset_request');
    final fabricOk = ~fabricReset;

    final up =
        addInterface(
              port.clone(),
              name: 'up',
              role: PairRole.consumer,
            ).internalInterface
            as TileLinkInterface;
    final dn =
        addInterface(
              port.clone(),
              name: 'down',
              role: PairRole.provider,
            ).internalInterface
            as TileLinkInterface;

    for (final e in port.getPorts([PairDirection.fromProvider]).entries) {
      input('up_${e.key}').srcConnection! <= e.value;
    }
    for (final e in port.getPorts([PairDirection.fromConsumer]).entries) {
      e.value <= output('up_${e.key}');
    }
    for (final e in down.getPorts([PairDirection.fromProvider]).entries) {
      e.value <= output('down_${e.key}');
    }
    for (final e in down.getPorts([PairDirection.fromConsumer]).entries) {
      input('down_${e.key}').srcConnection! <= e.value;
    }

    const run = 0;
    const drain = 1;
    const hold = 2;
    const release = 3;
    final state = Logic(name: 'state', width: 2);
    Logic isState(int s) => state.eq(Const(s, width: 2));
    final inRun = isState(run).named('in_run');
    final inDrain = isState(drain).named('in_drain');
    final inHold = isState(hold).named('in_hold');
    final inRelease = isState(release).named('in_release');

    final timerWidth = [
      config.drainTimeout,
      config.minHold,
    ].reduce((a, b) => a > b ? a : b).bitLength;
    final timer = Logic(name: 'timer', width: timerWidth);
    Logic timerIs(int v) => timer.eq(Const(v, width: timerWidth));
    final timedOut = Logic(name: 'drain_timed_out_r');

    Logic any(List<Logic> l) => l.reduce((a, b) => a | b);
    Logic all(List<Logic> l) => l.reduce((a, b) => a & b);
    Logic pick(List<Logic> sel, List<Logic> v) =>
        any([for (var i = 0; i < n; i++) v[i] & sel[i].replicate(v[i].width)]);
    List<Logic> regs(String p, [int width = 1]) => [
      for (var i = 0; i < n; i++) Logic(name: '${p}_$i', width: width),
    ];
    List<Logic> first(List<Logic> c) => [
      for (var i = 0; i < n; i++) i == 0 ? c[0] : c[i] & ~any(c.sublist(0, i)),
    ];
    Logic allowed(Logic waiting) => inRun | inRelease | (inDrain & waiting);

    final drained = Logic(name: 'drained');
    final timeoutNow =
        (fabricOk & inDrain & ~drained & timerIs(config.drainTimeout - 1))
            .named('timeout_now');

    final seq = <Conditional>[];
    final resets = <Conditional>[];
    void flop(Logic r, Logic next) {
      seq.add(r < next);
      resets.add(r < 0);
    }

    final live = regs('live');
    final cut = regs('cut');
    final orph = regs('orphan');
    final src = regs('source', cfg.sourceWidth);
    final size = regs('size', cfg.sizeWidth);
    final rOp = regs('d_op', 3);
    final dLeft = regs('d_left', cw);
    final dMid = regs('d_mid');
    final dDen = regs('d_denied');
    final cutShown = regs('cut_shown');
    final aOwn = regs('a_own');

    // The open A message: beats taken, beats less one, and whether the
    // guard takes its beats (cut) or sends them itself (orphan).
    final aBeat = Logic(name: 'a_beat', width: cw);
    final aLen = Logic(name: 'a_len', width: cw);
    final aCut = Logic(name: 'a_cut');
    final aOrph = Logic(name: 'a_orphan');
    final aForce = Logic(name: 'a_force');
    final aWaiting = Logic(name: 'a_waiting');
    final aOpen = aBeat.neq(0).named('a_open');

    final freeSel = first([for (final l in live) ~l]);
    final freeAny = ~all(live);
    final orphAny =
        (any([for (var i = 0; i < n; i++) live[i] & orph[i]]) | aOrph).named(
          'orphan_any',
        );

    // An A beat of a cut message is taken from `up` and not sent on.
    final aSwallow = (aOpen & ~aOrph & (aCut | fabricReset)).named('a_swallow');
    final aDrive = (aOpen & aOrph & ~aForce).named('a_drive');
    final passA =
        (fabricOk &
                ~aForce &
                ~orphAny &
                ~aSwallow &
                (aOpen | freeAny) &
                allowed(aWaiting | aOpen))
            .named('pass_a');

    const aNames = [
      'A_OPCODE',
      'A_PARAM',
      'A_SIZE',
      'A_SOURCE',
      'A_ADDRESS',
      'A_MASK',
      'A_DATA',
      'A_CORRUPT',
    ];
    // A beat that waits on `down` at a timeout stays there from these
    // latched values until the fabric takes it.
    final forceL = <String, Logic>{};
    // The fields of the last beat on `down`, for the beats the guard sends.
    final msgL = <String, Logic>{};
    for (final f in aNames) {
      final w = dn.port(f).width;
      forceL[f] = Logic(name: '${f.toLowerCase()}_l', width: w);
      msgL[f] = Logic(name: '${f.toLowerCase()}_m', width: w);
    }
    final drive = <String, Logic>{
      for (final f in aNames) f: msgL[f]!,
      'A_MASK': mux(
        msgL['A_OPCODE']!.eq(TileLinkAOpcode.putPartialData.value),
        Const(0, width: cfg.maskWidth),
        msgL['A_MASK']!,
      ),
      'A_DATA': Const(0, width: cfg.dataWidth),
      'A_CORRUPT': Const(1),
    };
    for (final f in aNames) {
      dn.port(f) <= mux(aForce, forceL[f]!, mux(aDrive, drive[f]!, up.port(f)));
    }
    dn.aValid <= fabricOk & (aForce | aDrive | (up.aValid & passA));
    up.aReady <= (passA & dn.aReady) | aSwallow;
    final aDownFire = (dn.aValid & dn.aReady).named('a_down_fire');
    final aFire = (aDownFire | (aSwallow & up.aValid)).named('a_fire');
    seq.add(
      If(~aForce, then: [for (final f in aNames) forceL[f]! < dn.port(f)]),
    );
    seq.add(
      If(aDownFire, then: [for (final f in aNames) msgL[f]! < dn.port(f)]),
    );

    final aLenIn = tileLinkBeatsLess1(
      tileLinkAHasData(dn.aOpcode),
      dn.aSize,
      beatLog2,
      cw,
    ).named('a_len_in');
    final aLastIn = aBeat.eq(mux(aOpen, aLen, aLenIn)).named('a_last');
    final alloc = (aFire & ~aOpen).named('alloc');

    // D side.
    final effCut = [
      for (var i = 0; i < n; i++)
        (live[i] & ~orph[i] & (cut[i] | fabricReset)).named('cut_e$i'),
    ];
    final cutAny = any(effCut).named('cut_any');
    // A cut message is answered when all its A beats are in. A D message
    // that started goes first, and a cut beat on `up` stays until taken.
    final cutIn = [for (var i = 0; i < n; i++) effCut[i] & ~(aOpen & aOwn[i])];
    final midCut = any([for (var i = 0; i < n; i++) effCut[i] & dMid[i]]);
    final shownAny = any([for (var i = 0; i < n; i++) cutShown[i] & live[i]]);
    final cutCand = [
      for (var i = 0; i < n; i++)
        cutIn[i] & mux(shownAny, cutShown[i], mux(midCut, dMid[i], Const(1))),
    ];
    final cutReady = any(cutCand).named('cut_ready');
    final cutSel = first(cutCand);

    final dPend = Logic(name: 'd_pend');
    final useHeld = (dPend & (fabricReset | cutAny)).named('d_use_held');
    const dNames = [
      'D_OPCODE',
      'D_PARAM',
      'D_SIZE',
      'D_SOURCE',
      'D_SINK',
      'D_DATA',
      'D_CORRUPT',
      'D_DENIED',
    ];
    final dL = <String, Logic>{
      for (final f in dNames)
        f: Logic(name: '${f.toLowerCase()}_l', width: dn.port(f).width),
    };
    seq.add(If(~useHeld, then: [for (final f in dNames) dL[f]! < dn.port(f)]));

    final dSrcIn = mux(useHeld, dL['D_SOURCE']!, dn.dSource);
    final dSel = first([
      for (var i = 0; i < n; i++) live[i] & src[i].eq(dSrcIn),
    ]);
    final dSelOrph = any([for (var i = 0; i < n; i++) dSel[i] & orph[i]]);
    final fromDown = (fabricOk & ~cutAny & ~useHeld).named('d_from_down');
    final downD = (fromDown & dn.dValid & ~dSelOrph).named('d_pass');

    final cutOp = pick(cutSel, rOp);
    final cutData = cutOp.eq(TileLinkDOpcode.accessAckData.value);
    final cutD = <String, Logic>{
      'D_OPCODE': cutOp,
      'D_PARAM': Const(0, width: dn.dParam.width),
      'D_SIZE': pick(cutSel, size),
      'D_SOURCE': pick(cutSel, src),
      'D_SINK': Const(0, width: cfg.sinkWidth),
      'D_DATA': Const(0, width: cfg.dataWidth),
      'D_CORRUPT': cutData,
      'D_DENIED': mux(pick(cutSel, dMid), pick(cutSel, dDen), Const(1)),
    };
    up.dValid <= useHeld | (cutReady & ~useHeld) | downD;
    for (final f in dNames) {
      up.port(f) <= mux(useHeld, dL[f]!, mux(cutAny, cutD[f]!, dn.port(f)));
    }
    dn.dReady <= fromDown & (dSelOrph | up.dReady);

    final dDownBeat = fromDown & dn.dValid & dn.dReady;
    final dHeldBeat = useHeld & up.dReady;
    final dCutBeat = (~useHeld & cutReady & up.dReady).named('d_cut_beat');
    final dGo = dDownBeat | dHeldBeat | dCutBeat;
    final dLastIn = mux(
      dCutBeat,
      pick(cutSel, dLeft).eq(0),
      pick(dSel, dLeft).eq(0),
    ).named('d_last');
    final dDenIn = mux(
      dCutBeat,
      cutD['D_DENIED']!,
      mux(useHeld, dL['D_DENIED']!, dn.dDenied),
    );
    final dApply = [
      for (var i = 0; i < n; i++) dGo & mux(dCutBeat, cutSel[i], dSel[i]),
    ];
    final cutWait = ~useHeld & cutReady & ~up.dReady;

    flop(dPend, (useHeld | downD) & ~up.dReady);
    flop(aWaiting, dn.aValid & ~dn.aReady);
    flop(
      aForce,
      fabricOk &
          ((aForce & ~dn.aReady) | (timeoutNow & dn.aValid & ~dn.aReady)),
    );

    // The open A message ends at its last beat, or when the guard drops
    // it: an orphan at fabric_reset, a cut message at a timeout.
    final aDropped = (fabricReset & aOrph) | (timeoutNow & aCut);
    final aBeatNext = mux(
      aDropped,
      Const(0, width: cw),
      mux(aFire, mux(aLastIn, Const(0, width: cw), aBeat + 1), aBeat),
    ).named('a_beat_next');
    final aOpenNext = aBeatNext.neq(0);
    flop(aBeat, aBeatNext);
    flop(aOrph, aOpenNext & fabricOk & (aOrph | timeoutNow | (alloc & aForce)));
    flop(aCut, aOpenNext & ~aOrph & (aCut | fabricReset));
    seq.add(If(alloc, then: [aLen < aLenIn]));

    final dOpIn = tileLinkRespOp(dn.aOpcode);
    final dLenIn = tileLinkBeatsLess1(
      dOpIn.eq(TileLinkDOpcode.accessAckData.value),
      dn.aSize,
      beatLog2,
      cw,
    );
    for (var i = 0; i < n; i++) {
      final take = alloc & freeSel[i];
      final free =
          (dApply[i] & dLastIn) |
          (fabricReset & orph[i]) |
          (timeoutNow & cut[i]);
      final next = take | (live[i] & ~free);
      flop(live[i], next);
      flop(cut[i], next & ~take & (cut[i] | fabricReset));
      flop(
        orph[i],
        next & mux(take, aForce | timeoutNow, orph[i] | timeoutNow),
      );
      flop(dMid[i], next & ~take & mux(dApply[i], ~dLastIn, dMid[i]));
      flop(cutShown[i], next & cutWait & cutSel[i]);
      flop(aOwn[i], mux(alloc, freeSel[i], aOwn[i]));
      seq.add(
        If.block([
          Iff(take, [
            src[i] < dn.aSource,
            size[i] < dn.aSize,
            rOp[i] < dOpIn,
            dLeft[i] < dLenIn,
          ]),
          ElseIf(dApply[i], [dLeft[i] < dLeft[i] - 1]),
        ]),
      );
      seq.add(If(dApply[i] & ~dMid[i], then: [dDen[i] < dDenIn]));
    }

    drained <= ~any(live) & ~aOpen & ~aWaiting;

    addOutput('master_reset') <= inHold;
    addOutput('reset_done') <= inRelease;
    addOutput('drain_timed_out') <= timedOut;

    Sequential(clk, [If(reset, then: resets, orElse: seq)]);

    // A hold or release goes on through fabric_reset, so the master still
    // gets its full reset and its reset_done pulse.
    List<CaseItem> holdItems() => [
      CaseItem(Const(hold, width: 2), [
        If.block([
          Iff(timerIs(config.minHold - 1) & ~resetRequest, [state < release]),
          ElseIf(~timerIs(config.minHold - 1), [timer < timer + 1]),
        ]),
      ]),
      CaseItem(Const(release, width: 2), [state < run]),
    ];

    Sequential(clk, [
      If.block([
        Iff(reset, [state < run, timer < 0, timedOut < 0]),
        ElseIf(fabricReset, [
          timedOut < 0,
          Case(state, holdItems(), defaultItem: [state < run, timer < 0]),
        ]),
        Else([
          Case(state, [
            CaseItem(Const(run, width: 2), [
              If(resetRequest, then: [state < drain, timer < 0]),
            ]),
            CaseItem(Const(drain, width: 2), [
              If.block([
                Iff(drained, [state < hold, timer < 0]),
                ElseIf(timeoutNow, [state < hold, timer < 0, timedOut < 1]),
                Else([timer < timer + 1]),
              ]),
            ]),
            ...holdItems(),
          ]),
        ]),
      ]),
    ]);
  }
}
