import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'test_harness.dart';

const simTimeout = Timeout(Duration(minutes: 3));

Future<PeripheralTestBench> bench({bool supervisor = false}) async {
  final aplic = HarborAplic(
    baseAddress: 0x10000,
    sources: 4,
    harts: 2,
    direct: HarborAplicDirectConfig(supervisor: supervisor),
  );
  for (var i = 0; i < 4; i++) {
    aplic.port('src_irq_$i').getsLogic(Const(0));
  }
  final tb = PeripheralTestBench(aplic);
  await tb.init();
  return tb;
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('APLIC direct mode sim', () {
    test('domaincfg keeps DM at 0', () async {
      final tb = await bench();
      expect(await tb.read(0x0000), 0x80000000);
      await tb.write(0x0000, 0x80000104);
      expect(await tb.read(0x0000), 0x80000100);
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test('sourcecfg[1] is at 0x0004 and target[1] at 0x3004', () async {
      final tb = await bench();
      await tb.write(0x0004, 1);
      expect(await tb.read(0x0004), 1);
      expect(await tb.read(0x0008), 0);
      await tb.write(0x3004, (1 << 18) | 3);
      expect(await tb.read(0x3004), (1 << 18) | 3);
      await Simulator.endSimulation();
    }, timeout: simTimeout);

    test('the claim sequence of an OS driver', () async {
      final tb = await bench(supervisor: true);
      final aplic = tb.peripheral as HarborAplic;
      const s = 0x8000;
      // The order of a driver: the domain, each source, then each IDC.
      await tb.write(s + 0x0000, 0x100);
      for (final i in [1, 3]) {
        await tb.write(s + 4 * i, 1);
        await tb.write(s + 0x3000 + 4 * i, (1 << 18) | 1);
        await tb.write(s + 0x1EDC, i);
      }
      await tb.write(s + 0x4020, 1);
      await tb.write(s + 0x4028, 0);
      expect(aplic.seip!.value.toInt(), 0);

      await tb.write(s + 0x1C00, (1 << 3) | (1 << 1));
      await tb.waitCycles(2);
      expect(aplic.seip!.value.toInt(), 2);
      expect(aplic.meip!.value.toInt(), 0);
      expect(await tb.read(s + 0x403C), (1 << 16) | 1);
      await tb.waitCycles(2);
      expect(await tb.read(s + 0x403C), (3 << 16) | 1);
      await tb.waitCycles(2);
      expect(await tb.read(s + 0x403C), 0);
      expect(aplic.seip!.value.toInt(), 0);
      await Simulator.endSimulation();
    }, timeout: simTimeout);
  });
}
