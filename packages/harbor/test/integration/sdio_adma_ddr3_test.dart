import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../peripherals/sdio_adma_bench.dart';

AdmaBench _bench(HarborFabricKind kind, int width) => AdmaBench(
  kind,
  width,
  dmaOutstanding: kind == HarborFabricKind.wishbone ? 1 : 4,
  ddr: HarborDdr3(
    config: const HarborDdrConfig.artyS7(),
    baseAddress: 0,
    clockHz: 100000000,
    ckPeriodPs: 2500,
    protocol: kind,
    busAddressWidth: 32,
    busDataWidth: width,
    fastSim: true,
    outstanding: kind == HarborFabricKind.wishbone ? 1 : 4,
  ),
);

void main() {
  tearDown(() async => Simulator.reset());

  for (final (kind, width) in [
    (HarborFabricKind.wishbone, 32),
    (HarborFabricKind.axi4, 64),
  ]) {
    final tag = '${kind.name}, $width-bit';

    test('a multi block card read lands in the DDR3 ($tag)', () async {
      final b = _bench(kind, width);
      await b.start();
      Simulator.setMaxSimTime(400000000);
      const n = 3;
      final blocks = [
        for (var k = 0; k < n; k++)
          [for (var i = 0; i < 128; i++) (k << 20) + 0x10000 + i * 0x101],
      ];
      await b.wr(admaBlkSize, 512);
      await b.wr(0x58, n);
      await b.wr(admaAdmaAddr, 0x10000);
      await b.wr(admaCmd, 18 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));
      await b.cardReadBlocks(blocks, extra: 2);
      // The device takes the last bursts a little after the responses.
      await b.clk.nextPosedge;
      for (var i = 0; i < 4000; i++) {
        await b.clk.nextPosedge;
      }
      var bad = 0;
      for (var k = 0; k < n; k++) {
        for (var i = 0; i < 128; i++) {
          if (b.read32(0x10000 + k * 512 + i * 4) != blocks[k][i]) bad++;
        }
      }
      final st = await b.rd(admaIntStatus);
      b.checkShapes();
      await Simulator.endSimulation();
      expect(bad, 0);
      expect(st & (admaDataDone | 0xF8), admaDataDone);
    });

    test('a card write reads its blocks back from the DDR3 ($tag)', () async {
      final b = _bench(kind, width);
      await b.start();
      Simulator.setMaxSimTime(400000000);
      const blocks = 2;
      final words = [for (var i = 0; i < blocks * 2; i++) 0x01020304 * (i + 1)];
      for (var i = 0; i < words.length; i++) {
        b.write32(0x2000 + 4 * i, words[i]);
      }
      await b.wr(admaBlkSize, 8);
      await b.wr(0x58, blocks);
      await b.wr(admaAdmaAddr, 0x2000);
      await b.wr(admaCmd, 25 | (1 << 6) | (1 << 8) | (1 << 10));
      final got = await b.cardWriteBlocks(blocks, 8);
      final st = await b.rd(admaIntStatus);
      await Simulator.endSimulation();
      expect(got, hasLength(blocks));
      for (var k = 0; k < blocks; k++) {
        final want = admaFourBitBlock(words.sublist(2 * k, 2 * k + 2));
        expect(got[k].sublist(0, want.length), want, reason: 'block $k');
      }
      expect(st & (admaDataDone | admaWriteErr), admaDataDone);
    });
  }
}
