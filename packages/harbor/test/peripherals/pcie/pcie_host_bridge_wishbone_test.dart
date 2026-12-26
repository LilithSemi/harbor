import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_host_bridge_bench.dart';
import '../../util/pcie_host_bridge_cases.dart';

void main() {
  tearDown(() async => Simulator.reset());

  defineConfigTests(const BridgeConfig(kind: HarborFabricKind.wishbone));
  defineSplitTests(HarborFabricKind.wishbone);
}
