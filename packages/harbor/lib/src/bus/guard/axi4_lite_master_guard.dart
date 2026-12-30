import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../../arith/fpu_config.dart' show harborStableDefinitionName;
import '../axi4/axi4_from_lite.dart';
import '../axi4/axi4_lite_interface.dart';
import 'axi4_master_guard.dart';
import 'master_guard.dart';

/// The [HarborMasterGuard] for an AXI4-Lite master.
///
/// An AXI4-Lite access is an AXI4 access with ID 0 and one beat, so this
/// guard puts a [HarborAxi4MasterGuard] between two AXI4-Lite faces. With one
/// ID the responses go back in order.
class HarborAxi4LiteMasterGuard extends HarborMasterGuard {
  static String _definitionName(
    Axi4LiteInterface p,
    HarborMasterGuardConfig g,
    int outstanding,
  ) => harborStableDefinitionName('HarborAxi4LiteMasterGuard', [
    'A${p.addressWidth}',
    'D${p.dataWidth}',
    'O$outstanding',
    'T${g.drainTimeout}',
    'H${g.minHold}',
  ]);

  @override
  final Axi4LiteInterface down;

  /// Reads and writes in flight that the guard can track, each.
  final int outstanding;

  HarborAxi4LiteMasterGuard(
    Axi4LiteInterface port, {
    HarborMasterGuardConfig config = const HarborMasterGuardConfig(),
    this.outstanding = 4,
    String name = 'master_guard',
  }) : down = port.clone(),
       super(_definitionName(port, config, outstanding), name: name) {
    const controls = ['clk', 'reset', 'fabric_reset', 'reset_request'];
    for (final c in controls) {
      createPort(c, PortDirection.input);
    }

    final up =
        addInterface(
              port.clone(),
              name: 'up',
              role: PairRole.consumer,
            ).internalInterface
            as Axi4LiteInterface;
    final dn =
        addInterface(
              port.clone(),
              name: 'down',
              role: PairRole.provider,
            ).internalInterface
            as Axi4LiteInterface;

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

    final core = addSubModule(
      HarborAxi4MasterGuard(
        harborAxi4FromLiteMaster(up),
        config: config,
        outstanding: outstanding,
        name: 'core',
      ),
    );
    for (final c in controls) {
      core.input(c).srcConnection! <= input(c);
    }

    // The fabric side drops the fixed AXI4 fields. A Lite slave has one ID
    // and one beat for each response.
    final full = core.down;
    for (final e in dn.getPorts([PairDirection.fromProvider]).entries) {
      e.value <= full.port(e.key);
    }
    for (final e in dn.getPorts([PairDirection.fromConsumer]).entries) {
      full.port(e.key) <= e.value;
    }
    full.bId <= Const(0, width: full.idWidth);
    full.rId <= Const(0, width: full.idWidth);
    full.rLast <= Const(1);

    addOutput('master_reset') <= core.masterReset;
    addOutput('reset_done') <= core.resetDone;
    addOutput('drain_timed_out') <= core.drainTimedOut;
  }
}
