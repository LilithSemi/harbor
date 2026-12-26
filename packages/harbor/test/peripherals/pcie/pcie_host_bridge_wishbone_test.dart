import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_host_bridge_bench.dart';
import '../../util/pcie_host_bridge_cases.dart';

void main() {
  tearDown(() async => Simulator.reset());

  defineConfigTests(const BridgeConfig(kind: HarborFabricKind.wishbone));
  defineSplitTests(HarborFabricKind.wishbone);

  test('an MSI forward goes out on a Wishbone master', () async {
    final b = await BridgeBench.create(
      const BridgeConfig(kind: HarborFabricKind.wishbone),
    );
    await b.start();
    expect(await b.readReg(HarborPcieHostBridge.registerCaps) >> 21 & 1, 1);
    await b.writeReg(HarborPcieHostBridge.registerMsiAddrLow, 0x24000010);
    await b.writeReg(HarborPcieHostBridge.registerMsiAddrHigh, 0);
    await b.writeReg(HarborPcieHostBridge.registerMsiData, 0x1234);
    await b.cycles(20);
    final w = b.forward!.writes.single;
    expect(
      (w.address, w.data, w.sel, w.write),
      (0x24000010, 0x1234, 0xf, true),
    );
    expect(b.host.violations, isEmpty);
    await b.finish();
  });

  test('host status stays low while the mailbox ring size is 0', () async {
    final b = await BridgeBench.create(
      const BridgeConfig(kind: HarborFabricKind.wishbone),
    );
    await b.start();
    await b.mboxSetup(size: 0);
    await b.cycles(10);
    expect(b.top.output('mbox_enable').value.toInt(), 0);
    expect(await b.status!.read(HarborPcieHostBridge.statusHost), 0);
    await b.mboxSetup(size: 8);
    await b.cycles(10);
    expect(b.top.output('mbox_enable').value.toInt(), 1);
    expect(await b.status!.read(HarborPcieHostBridge.statusHost), 1);
    await b.finish();
  });
}
