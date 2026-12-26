import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_host_bridge_bench.dart';
import '../../util/pcie_host_bridge_cases.dart';

void main() {
  tearDown(() async => Simulator.reset());

  for (final config in [
    const BridgeConfig(kind: HarborFabricKind.tilelink),
    const BridgeConfig(width: 128, dataWidth: 128),
    const BridgeConfig(dataWidth: 32),
  ]) {
    defineConfigTests(config);
  }
}
