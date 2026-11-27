// The SDIO controller on its own clock domain, so its register port and its
// ADMA port cross from the fabric clock, on every fabric kind.

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../peripherals/sdio_adma_bench.dart';

const _blkCount = 0x58;

void main() {
  tearDown(() async => Simulator.reset());

  for (final kind in HarborFabricKind.values) {
    test('${kind.name}: crossed register accesses run once each', () async {
      final b = AdmaBench(
        kind,
        32,
        onFabric: true,
        crossed: true,
        dmaOutstanding: 1,
      );
      await b.start();
      await b.wr(admaBlkSize, 0x1F4);
      await b.wr(_blkCount, 3);
      await b.wr(_blkCount, 5);
      expect(await b.rd(admaBlkSize), 0x1F4);
      expect(await b.rd(_blkCount), 5);
      expect(await b.rd(_blkCount), 5);
      await Simulator.endSimulation();
    });

    test('${kind.name}: a crossed ADMA card read lands in the SRAM', () async {
      final b = AdmaBench(
        kind,
        32,
        onFabric: true,
        crossed: true,
        dmaOutstanding: 1,
      );
      await b.start();
      final words = [for (var i = 0; i < 8; i++) 0x01020304 * (i + 1)];
      await b.wr(admaBlkSize, 32);
      await b.wr(admaAdmaAddr, AdmaBench.fabricSram);
      await b.wr(admaCmd, admaCmdRead);
      await b.cardReadBlocks([words]);
      expect(
        await b.rd(admaIntStatus) & (admaDataDone | admaAdmaErr),
        admaDataDone,
      );
      for (var i = 0; i < words.length; i++) {
        expect(
          await b.bus.read(AdmaBench.fabricSram + 4 * i),
          words[i],
          reason: 'word $i',
        );
      }
      await Simulator.endSimulation();
    });
  }
}
