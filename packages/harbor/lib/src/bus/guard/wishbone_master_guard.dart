import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../../arith/fpu_config.dart' show harborStableDefinitionName;
import '../wishbone/wishbone_interface.dart';
import 'master_guard.dart';

/// The [HarborMasterGuard] for a classic Wishbone master.
///
/// A classic master has one access in flight at most, so the in-flight count
/// is one flop. The gate is combinational and adds no cycles.
///
/// When fabric_reset rises, the guard ends the access in flight in the same
/// cycle with ERR, or with ACK and [wishbonePoison] data when the config has
/// no ERR. If a drain times out, the guard keeps the request on `down` from
/// latched values until the slave ends it, and does not send that end to `up`.
class HarborWishboneMasterGuard extends HarborMasterGuard {
  static String _definitionName(WishboneConfig c, HarborMasterGuardConfig g) =>
      harborStableDefinitionName('HarborWishboneMasterGuard', [
        ...c.definitionNameParts(),
        'T${g.drainTimeout}',
        'H${g.minHold}',
      ]);

  @override
  final WishboneInterface down;

  HarborWishboneMasterGuard(
    WishboneInterface port, {
    HarborMasterGuardConfig config = const HarborMasterGuardConfig(),
    String name = 'master_guard',
  }) : down = WishboneInterface(port.config),
       super(_definitionName(port.config, config), name: name) {
    final errors = config.validate();
    if (errors.isNotEmpty) {
      throw ArgumentError('Invalid HarborMasterGuardConfig: $errors');
    }
    final cfg = port.config;

    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('fabric_reset', PortDirection.input);
    createPort('reset_request', PortDirection.input);
    final clk = input('clk');
    final reset = input('reset');
    final fabricReset = input('fabric_reset');
    final resetRequest = input('reset_request');

    final up =
        addInterface(
              WishboneInterface(cfg),
              name: 'up',
              role: PairRole.consumer,
            ).internalInterface
            as WishboneInterface;
    final dn =
        addInterface(
              WishboneInterface(cfg),
              name: 'down',
              role: PairRole.provider,
            ).internalInterface
            as WishboneInterface;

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

    // An access was on `down` last cycle and did not end.
    final waiting = Logic(name: 'waiting');
    final orphan = Logic(name: 'orphan');
    final timedOut = Logic(name: 'drain_timed_out_r');

    final allow = (~fabricReset & (inRun | inRelease | (inDrain & waiting)))
        .named('allow');
    final pass = (allow & ~orphan).named('pass');

    // The request is latched every cycle so an orphan keeps its values.
    final latches = <(Logic, Logic)>[];
    for (final e in up.getPorts([PairDirection.fromProvider]).entries) {
      final d = dn.port(e.key);
      if (e.key == 'CYC' || e.key == 'STB') {
        d <= mux(orphan & ~fabricReset, Const(1), allow & e.value);
        continue;
      }
      final r = Logic(name: '${e.key.toLowerCase()}_l', width: d.width);
      latches.add((r, e.value));
      d <= mux(orphan, r, e.value);
    }

    final dErr = dn.err ?? Const(0);
    final dRty = dn.rty ?? Const(0);
    final dTerm = (dn.ack | dErr | dRty).named('down_term');
    final dReq = (dn.cyc & dn.stb).named('down_req');

    final cut = (fabricReset & up.cyc & up.stb & waiting & ~orphan).named(
      'cut',
    );
    if (up.err != null) {
      up.ack <= dn.ack & pass;
      up.err! <= (dn.err! & pass) | cut;
      up.datMiso <= dn.datMiso;
    } else {
      up.ack <= (dn.ack & pass) | cut;
      up.datMiso <= mux(cut, wishbonePoison(cfg.dataWidth), dn.datMiso);
    }
    if (up.rty != null) up.rty! <= dn.rty! & pass;
    if (up.tgdMiso != null) up.tgdMiso! <= dn.tgdMiso!;

    addOutput('master_reset') <= inHold;
    addOutput('reset_done') <= inRelease;
    addOutput('drain_timed_out') <= timedOut;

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
        Iff(reset, [
          state < run,
          timer < 0,
          waiting < 0,
          orphan < 0,
          timedOut < 0,
        ]),
        ElseIf(fabricReset, [
          waiting < 0,
          orphan < 0,
          timedOut < 0,
          Case(state, holdItems(), defaultItem: [state < run, timer < 0]),
        ]),
        Else([
          waiting < (dReq & ~dTerm),
          If(~orphan, then: [for (final (r, u) in latches) r < u]),
          If(orphan & dTerm, then: [orphan < 0]),
          Case(state, [
            CaseItem(Const(run, width: 2), [
              If(resetRequest, then: [state < drain, timer < 0]),
            ]),
            CaseItem(Const(drain, width: 2), [
              If.block([
                Iff(~waiting | dTerm, [state < hold, timer < 0]),
                ElseIf(timerIs(config.drainTimeout - 1), [
                  state < hold,
                  timer < 0,
                  timedOut < 1,
                  orphan < 1,
                ]),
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
