import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../axi4/axi4_interface.dart';
import '../axi4/axi4_lite_interface.dart';
import '../port/fabric_kind.dart';
import '../tilelink/tilelink_interface.dart';
import '../wishbone/wishbone_interface.dart';
import 'axi4_lite_master_guard.dart';
import 'axi4_master_guard.dart';
import 'tilelink_master_guard.dart';
import 'wishbone_master_guard.dart';

/// Settings of a per-master guard.
class HarborMasterGuardConfig {
  const HarborMasterGuardConfig({this.drainTimeout = 1024, this.minHold = 16});

  /// Clocks to wait for in-flight accesses before the guard gives up on them.
  final int drainTimeout;

  /// Smallest number of clocks that `master_reset` stays high. Values under
  /// 16 are for tests, addMaster uses 16.
  final int minHold;

  /// Returns error messages (empty means valid).
  List<String> validate() => [
    if (drainTimeout < 1) 'drainTimeout must be >= 1',
    if (minHold < 1) 'minHold must be >= 1',
  ];
}

/// A guard between a bus master and the fabric. It lets the master live
/// through a fabric reset, and it resets the master alone on request.
///
/// All ports are in the fabric clock domain:
///   clk, reset            guard state reset
///   fabric_reset          the fabric system reset, as the fabric sees it
///   reset_request         a synced per-master reset request (0 when unused)
///   master_reset (out)    1 while the guard holds the master in reset
///   reset_done (out)      1-clock pulse when a request finishes
///   drain_timed_out (out) sticky, cleared by fabric_reset
///   up                    the master side, the same type as the master port
///   down                  the fabric side, given to HarborFabricMaster
abstract class HarborMasterGuard extends BridgeModule {
  HarborMasterGuard(super.definitionName, {required super.name});

  /// The fabric side of the guard.
  PairInterface get down;

  Logic get masterReset => output('master_reset');
  Logic get resetDone => output('reset_done');
  Logic get drainTimedOut => output('drain_timed_out');
}

/// Builds the guard for a master [port] on a fabric of [kind]. An AXI4 or
/// AXI4-Lite guard tracks [outstanding] reads and writes, a TileLink guard
/// [outstanding] messages.
HarborMasterGuard harborMasterGuard(
  HarborFabricKind kind,
  Interface port, {
  required HarborMasterGuardConfig config,
  required String name,
  int outstanding = 4,
}) => switch (kind) {
  HarborFabricKind.wishbone => HarborWishboneMasterGuard(
    port as WishboneInterface,
    config: config,
    name: name,
  ),
  HarborFabricKind.axi4 when port is Axi4LiteInterface =>
    HarborAxi4LiteMasterGuard(
      port,
      config: config,
      outstanding: outstanding,
      name: name,
    ),
  HarborFabricKind.axi4 => HarborAxi4MasterGuard(
    port as Axi4Interface,
    config: config,
    outstanding: outstanding,
    name: name,
  ),
  HarborFabricKind.tilelink => HarborTileLinkMasterGuard(
    port as TileLinkInterface,
    config: config,
    outstanding: outstanding,
    name: name,
  ),
};
