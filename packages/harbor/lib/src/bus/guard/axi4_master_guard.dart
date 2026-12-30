import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../../arith/fpu_config.dart' show harborStableDefinitionName;
import '../axi4/axi4_interface.dart';
import 'master_guard.dart';

/// The [HarborMasterGuard] for a full AXI4 master.
///
/// The guard keeps a slot for each read and each write in flight, up to
/// [outstanding] of each. A slot keeps the ID, the beats left and its age, so
/// the guard can match R and B by ID when the fabric sends them out of order.
/// A write slot starts at its AW or at its first W beat, whichever comes
/// first, and the other one joins the oldest slot that needs it.
///
/// When fabric_reset rises, the guard answers every read and write in flight.
/// A read gets its remaining beats with SLVERR and RLAST on the last. A write
/// gets one B with SLVERR after the guard takes its remaining W beats. If a
/// drain times out, the guard keeps a waiting request on `down` from latched
/// values, ends an open W burst with beats that have no strobes, and does not
/// send the late responses to `up`.
class HarborAxi4MasterGuard extends HarborMasterGuard {
  static String _definitionName(
    Axi4Interface p,
    HarborMasterGuardConfig g,
    int outstanding,
  ) => harborStableDefinitionName('HarborAxi4MasterGuard', [
    'A${p.addressWidth}',
    'D${p.dataWidth}',
    'I${p.idWidth}',
    'O$outstanding',
    'T${g.drainTimeout}',
    'H${g.minHold}',
  ]);

  @override
  final Axi4Interface down;

  /// Reads and writes in flight that the guard can track, each.
  final int outstanding;

  HarborAxi4MasterGuard(
    Axi4Interface port, {
    HarborMasterGuardConfig config = const HarborMasterGuardConfig(),
    this.outstanding = 4,
    String name = 'master_guard',
  }) : down = port.clone(),
       super(_definitionName(port, config, outstanding), name: name) {
    final errors = config.validate();
    if (outstanding < 1) errors.add('outstanding must be >= 1');
    if (errors.isNotEmpty) {
      throw ArgumentError('Invalid HarborAxi4MasterGuard config: $errors');
    }
    final n = outstanding;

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
            as Axi4Interface;
    final dn =
        addInterface(
              port.clone(),
              name: 'down',
              role: PairRole.provider,
            ).internalInterface
            as Axi4Interface;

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
    // The oldest candidate. Bit j of older[i] is 1 when slot j is older.
    List<Logic> oldest(List<Logic> cand, List<Logic> older) => [
      for (var i = 0; i < n; i++)
        n == 1
            ? cand[i]
            : cand[i] &
                  ~any([
                    for (var j = 0; j < n; j++)
                      if (j != i) cand[j] & older[i][j],
                  ]),
    ];
    List<Logic> lowestFree(List<Logic> live) => [
      for (var i = 0; i < n; i++)
        i == 0 ? ~live[0] : ~live[i] & all(live.sublist(0, i)),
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

    // A request that waits on `down` at a timeout stays there from these
    // latched values until the fabric takes it.
    List<Logic> latch(List<String> names, Logic force, Axi4Interface src) {
      final out = <Logic>[];
      for (final f in names) {
        final r = Logic(name: '${f.toLowerCase()}_l', width: dn.port(f).width);
        seq.add(If(~force, then: [r < src.port(f)]));
        out.add(r);
      }
      return out;
    }

    // Read side.
    final rLive = regs('r_live');
    final rCut = regs('r_cut');
    final rOrph = regs('r_orphan');
    final rId = regs('r_id', up.idWidth);
    final rLeft = regs('r_left', Axi4Interface.lenWidth);
    final rOlder = regs('r_older', n);
    final arForce = Logic(name: 'ar_force');
    final arWaiting = Logic(name: 'ar_waiting');

    final rFree = lowestFree(rLive);
    final rOrphAny = any([for (var i = 0; i < n; i++) rLive[i] & rOrph[i]]);
    final passAr =
        (fabricOk & ~arForce & ~rOrphAny & ~all(rLive) & allowed(arWaiting))
            .named('pass_ar');
    const arNames = [
      'ARID',
      'ARADDR',
      'ARLEN',
      'ARSIZE',
      'ARBURST',
      'ARLOCK',
      'ARCACHE',
      'ARPROT',
      'ARQOS',
    ];
    final arL = latch(arNames, arForce, dn);
    for (var k = 0; k < arNames.length; k++) {
      dn.port(arNames[k]) <= mux(arForce, arL[k], up.port(arNames[k]));
    }
    dn.arValid <= fabricOk & (arForce | (up.arValid & passAr));
    up.arReady <= passAr & dn.arReady;
    final arFire = (dn.arValid & dn.arReady).named('ar_fire');

    final effCutR = [
      for (var i = 0; i < n; i++)
        (rLive[i] & ~rOrph[i] & (rCut[i] | fabricReset)).named('r_cut_e$i'),
    ];
    final rCutAny = any(effCutR).named('r_cut_any');
    final rCutSel = oldest(effCutR, rOlder);
    final rPend = Logic(name: 'r_pend');
    final useHeldR = (rPend & (fabricReset | rCutAny)).named('r_use_held');
    final rIdL = Logic(name: 'rid_l', width: up.idWidth);
    final rDataL = Logic(name: 'rdata_l', width: up.dataWidth);
    final rRespL = Logic(name: 'rresp_l', width: Axi4Interface.respWidth);
    final rLastL = Logic(name: 'rlast_l');
    final rIdIn = mux(useHeldR, rIdL, dn.rId);
    final rSel = oldest([
      for (var i = 0; i < n; i++) rLive[i] & rId[i].eq(rIdIn),
    ], rOlder);
    final rSelOrph = any([for (var i = 0; i < n; i++) rSel[i] & rOrph[i]]);
    final fromDownR = (fabricOk & ~rCutAny & ~useHeldR).named('r_from_down');
    final rCutLast = pick(rCutSel, rLeft).eq(0);
    final slvErr = Const(2, width: Axi4Interface.respWidth);

    final downR = (fromDownR & dn.rValid & ~rSelOrph).named('r_pass');
    up.rValid <= useHeldR | rCutAny | downR;
    up.rId <= mux(useHeldR, rIdL, mux(rCutAny, pick(rCutSel, rId), dn.rId));
    up.rData <=
        mux(
          useHeldR,
          rDataL,
          mux(rCutAny, Const(0, width: up.dataWidth), dn.rData),
        );
    up.rResp <= mux(useHeldR, rRespL, mux(rCutAny, slvErr, dn.rResp));
    up.rLast <= mux(useHeldR, rLastL, mux(rCutAny, rCutLast, dn.rLast));
    dn.rReady <= fromDownR & (rSelOrph | up.rReady);

    final rDownBeat = fromDownR & dn.rValid & dn.rReady;
    final rHeldBeat = useHeldR & up.rReady;
    final rCutBeat = ~useHeldR & rCutAny & up.rReady;
    final rGo = rDownBeat | rHeldBeat | rCutBeat;
    final rLastIn = mux(rCutBeat, rCutLast, mux(useHeldR, rLastL, dn.rLast));
    final rApply = [
      for (var i = 0; i < n; i++) rGo & mux(rCutBeat, rCutSel[i], rSel[i]),
    ];

    seq.add(
      If(
        ~useHeldR,
        then: [
          rIdL < dn.rId,
          rDataL < dn.rData,
          rRespL < dn.rResp,
          rLastL < dn.rLast,
        ],
      ),
    );
    flop(rPend, (useHeldR | downR) & ~up.rReady);
    flop(arWaiting, dn.arValid & ~dn.arReady);
    flop(
      arForce,
      fabricOk &
          ((arForce & ~arFire) | (timeoutNow & dn.arValid & ~dn.arReady)),
    );
    final rLiveVec = rLive.rconcat();
    final rAllocVec = [for (final f in rFree) f & arFire].rconcat();
    for (var i = 0; i < n; i++) {
      final alloc = arFire & rFree[i];
      final free =
          (rApply[i] & rLastIn) |
          (fabricReset & rOrph[i]) |
          (timeoutNow & rCut[i]);
      final live = alloc | (rLive[i] & ~free);
      flop(rLive[i], live);
      flop(rCut[i], live & ~alloc & (rCut[i] | fabricReset));
      flop(
        rOrph[i],
        live & mux(alloc, arForce | timeoutNow, rOrph[i] | timeoutNow),
      );
      seq.add(
        If.block([
          Iff(alloc, [
            rId[i] < mux(arForce, arL[0], up.arId),
            rLeft[i] < mux(arForce, arL[2], up.arLen),
            rOlder[i] < rLiveVec,
          ]),
          Else([
            If(rApply[i], then: [rLeft[i] < rLeft[i] - 1]),
            rOlder[i] < (rOlder[i] & ~rAllocVec),
          ]),
        ]),
      );
    }

    // Write side.
    final wLive = regs('w_live');
    final wCut = regs('w_cut');
    final wOrph = regs('w_orphan');
    final wAw = regs('w_aw_seen');
    final wDone = regs('w_done');
    final wId = regs('w_id', up.idWidth);
    final wLen = regs('w_len', Axi4Interface.lenWidth);
    final wOlder = regs('w_older', n);
    final wBeat = Logic(name: 'w_beat', width: Axi4Interface.lenWidth);
    final awForce = Logic(name: 'aw_force');
    final wForce = Logic(name: 'w_force');
    final awWaiting = Logic(name: 'aw_waiting');
    final wWaiting = Logic(name: 'w_waiting');

    final wFree = lowestFree(wLive);
    final wFreeAny = ~all(wLive);
    final effCutW = [
      for (var i = 0; i < n; i++)
        (wLive[i] & ~wOrph[i] & (wCut[i] | fabricReset)).named('w_cut_e$i'),
    ];
    final wOrphAny =
        (any([for (var i = 0; i < n; i++) wLive[i] & wOrph[i]]) |
                awForce |
                wForce)
            .named('w_orphan_any');
    final awOwn = oldest([
      for (var i = 0; i < n; i++) wLive[i] & ~wAw[i],
    ], wOlder);
    final awOwnAny = any(awOwn).named('aw_owner');
    final awOwnCut = any([for (var i = 0; i < n; i++) awOwn[i] & effCutW[i]]);
    final wOwn = oldest([
      for (var i = 0; i < n; i++) wLive[i] & ~wDone[i],
    ], wOlder);
    final wOwnAny = any(wOwn).named('w_owner');
    final wOwnCut = any([for (var i = 0; i < n; i++) wOwn[i] & effCutW[i]]);
    final wOwnOrph = any([for (var i = 0; i < n; i++) wOwn[i] & wOrph[i]]);
    final wOwnAw = any([for (var i = 0; i < n; i++) wOwn[i] & wAw[i]]);

    // An AW or W of a cut write is taken from `up` and not sent on.
    final swallowAw = (awOwnAny & awOwnCut).named('aw_swallow');
    final passAw =
        (fabricOk &
                ~wOrphAny &
                ~swallowAw &
                (awOwnAny | wFreeAny) &
                allowed(awWaiting | awOwnAny))
            .named('pass_aw');
    const awNames = [
      'AWID',
      'AWADDR',
      'AWLEN',
      'AWSIZE',
      'AWBURST',
      'AWLOCK',
      'AWCACHE',
      'AWPROT',
      'AWQOS',
    ];
    final awL = latch(awNames, awForce, dn);
    for (var k = 0; k < awNames.length; k++) {
      dn.port(awNames[k]) <= mux(awForce, awL[k], up.port(awNames[k]));
    }
    dn.awValid <= fabricOk & (awForce | (up.awValid & passAw));
    up.awReady <= (passAw & dn.awReady) | swallowAw;
    final awFire = ((dn.awValid & dn.awReady) | (swallowAw & up.awValid)).named(
      'aw_fire',
    );
    final awIdIn = mux(awForce, awL[0], up.awId);
    final awLenIn = mux(awForce, awL[2], up.awLen);

    final swallowW = (wOwnAny & wOwnCut).named('w_swallow');
    final wDrive = (wOwnAny & wOwnOrph & wOwnAw & ~wForce).named('w_drive');
    final passW =
        (fabricOk &
                ~wOrphAny &
                ~swallowW &
                (wOwnAny | wFreeAny) &
                allowed(wWaiting | wOwnAny))
            .named('pass_w');
    final wDataL = Logic(name: 'wdata_l', width: up.dataWidth);
    final wStrbL = Logic(name: 'wstrb_l', width: up.dataWidth ~/ 8);
    final wLastL = Logic(name: 'wlast_l');
    final wDriveLast = wBeat.eq(pick(wOwn, wLen));
    dn.wData <=
        mux(
          wForce,
          wDataL,
          mux(wDrive, Const(0, width: up.dataWidth), up.wData),
        );
    dn.wStrb <=
        mux(
          wForce,
          wStrbL,
          mux(wDrive, Const(0, width: up.dataWidth ~/ 8), up.wStrb),
        );
    dn.wLast <= mux(wForce, wLastL, mux(wDrive, wDriveLast, up.wLast));
    dn.wValid <= fabricOk & (wForce | wDrive | (up.wValid & passW));
    up.wReady <= (passW & dn.wReady) | swallowW;
    seq.add(
      If(
        ~wForce,
        then: [wDataL < dn.wData, wStrbL < dn.wStrb, wLastL < dn.wLast],
      ),
    );
    final wDownFire = dn.wValid & dn.wReady;
    final wFire = (wDownFire | (swallowW & up.wValid)).named('w_fire');
    final wLastIn = mux(swallowW, up.wLast, dn.wLast);

    final awCreate = awFire & ~awOwnAny;
    final wCreate = wFire & ~wOwnAny;
    final wAlloc = awCreate | wCreate;

    final bCutAny = any(effCutW).named('b_cut_any');
    final bCutCand = [
      for (var i = 0; i < n; i++) effCutW[i] & wAw[i] & wDone[i],
    ];
    final bCutReady = any(bCutCand);
    final bCutSel = oldest(bCutCand, wOlder);
    final bPend = Logic(name: 'b_pend');
    final useHeldB = (bPend & (fabricReset | bCutAny)).named('b_use_held');
    final bIdL = Logic(name: 'bid_l', width: up.idWidth);
    final bRespL = Logic(name: 'bresp_l', width: Axi4Interface.respWidth);
    final bIdIn = mux(useHeldB, bIdL, dn.bId);
    final bSel = oldest([
      for (var i = 0; i < n; i++) wLive[i] & wAw[i] & wId[i].eq(bIdIn),
    ], wOlder);
    final bSelOrph = any([for (var i = 0; i < n; i++) bSel[i] & wOrph[i]]);
    final fromDownB = (fabricOk & ~bCutAny & ~useHeldB).named('b_from_down');
    final downB = (fromDownB & dn.bValid & ~bSelOrph).named('b_pass');
    up.bValid <= useHeldB | (bCutReady & ~useHeldB) | downB;
    up.bId <= mux(useHeldB, bIdL, mux(bCutAny, pick(bCutSel, wId), dn.bId));
    up.bResp <= mux(useHeldB, bRespL, mux(bCutAny, slvErr, dn.bResp));
    dn.bReady <= fromDownB & (bSelOrph | up.bReady);
    final bCutBeat = ~useHeldB & bCutReady & up.bReady;
    final bGo =
        (fromDownB & dn.bValid & dn.bReady) | (useHeldB & up.bReady) | bCutBeat;
    final bApply = [
      for (var i = 0; i < n; i++) bGo & mux(bCutBeat, bCutSel[i], bSel[i]),
    ];
    seq.add(If(~useHeldB, then: [bIdL < dn.bId, bRespL < dn.bResp]));
    flop(bPend, (useHeldB | downB) & ~up.bReady);

    flop(awWaiting, dn.awValid & ~dn.awReady);
    flop(wWaiting, dn.wValid & ~dn.wReady);
    flop(
      awForce,
      fabricOk &
          ((awForce & ~dn.awReady) | (timeoutNow & dn.awValid & ~dn.awReady)),
    );
    flop(
      wForce,
      fabricOk &
          ((wForce & ~dn.wReady) | (timeoutNow & dn.wValid & ~dn.wReady)),
    );
    // The beat count of the open W burst restarts when the guard drops the
    // write that owns it.
    final wOwnDropped = (fabricReset & wOwnOrph) | (timeoutNow & wOwnCut);
    flop(
      wBeat,
      mux(
        wFire,
        mux(wLastIn, Const(0, width: wBeat.width), wBeat + 1),
        mux(wOwnDropped, Const(0, width: wBeat.width), wBeat),
      ),
    );
    final wLiveVec = wLive.rconcat();
    final wAllocVec = [for (final f in wFree) f & wAlloc].rconcat();
    for (var i = 0; i < n; i++) {
      final alloc = wAlloc & wFree[i];
      final free =
          bApply[i] | (fabricReset & wOrph[i]) | (timeoutNow & wCut[i]);
      final live = alloc | (wLive[i] & ~free);
      final awJoin = awFire & awOwn[i];
      flop(wLive[i], live);
      flop(wCut[i], live & ~alloc & (wCut[i] | fabricReset));
      flop(
        wOrph[i],
        live & mux(alloc, awForce | wForce | timeoutNow, wOrph[i] | timeoutNow),
      );
      flop(wAw[i], live & mux(alloc, awCreate, wAw[i] | awJoin));
      flop(
        wDone[i],
        live &
            mux(
              alloc,
              wCreate & wLastIn,
              wDone[i] | (wFire & wOwn[i] & wLastIn),
            ),
      );
      seq.add(
        If.block([
          Iff(alloc | awJoin, [wId[i] < awIdIn, wLen[i] < awLenIn]),
        ]),
      );
      seq.add(
        If(
          alloc,
          then: [wOlder[i] < wLiveVec],
          orElse: [wOlder[i] < (wOlder[i] & ~wAllocVec)],
        ),
      );
    }

    drained <= ~any(rLive) & ~any(wLive) & ~arWaiting & ~awWaiting & ~wWaiting;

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
