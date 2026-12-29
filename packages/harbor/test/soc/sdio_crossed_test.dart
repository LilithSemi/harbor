// The SDIO controller on its own clock domain, so its register port and its
// ADMA port cross from the fabric clock, on every fabric kind.

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../peripherals/sdio_adma_bench.dart';

const _blkCount = 0x58;
const _data = 0x48;
const _pioRead = 17 | (1 << 6) | (1 << 8) | (1 << 9);
const _pioWrite = 24 | (1 << 6) | (1 << 8);

Future<AdmaBench> _bench(HarborFabricKind kind) async {
  final b = AdmaBench(
    kind,
    32,
    onFabric: true,
    crossed: true,
    dmaOutstanding: 1,
  );
  await b.start();
  return b;
}

void main() {
  tearDown(() async => Simulator.reset());

  test('a crossed ADMA read raises and clears the interrupt flop', () async {
    final b = await _bench(HarborFabricKind.wishbone);
    final words = [for (var i = 0; i < 8; i++) 0x05060708 * (i + 1)];
    await b.wr(admaIntEnable, admaDataDone);
    expect(b.irq.value.toInt(), 0);
    await b.wr(admaBlkSize, 32);
    await b.wr(admaAdmaAddr, AdmaBench.fabricSram);
    await b.wr(admaCmd, admaCmdRead);
    // With cycles 0 the card model stops when the interrupt is high.
    await b.cardReadBlocks([words], cycles: 0);
    expect(b.irq.value.toInt(), 1);
    expect(await b.rd(admaIntStatus) & admaDataDone, admaDataDone);
    await b.wr(admaIntStatus, admaDataDone);
    var polls = 0;
    while (b.irq.value.toInt() == 1) {
      if (++polls > 100) fail('the interrupt stays high after the clear');
      await b.clk.nextPosedge;
    }
    expect(await b.bus.read(AdmaBench.fabricSram), words[0]);
    await Simulator.endSimulation();
  });

  for (final kind in HarborFabricKind.values) {
    test('${kind.name}: a crossed PIO read pops each word once', () async {
      final b = await _bench(kind);
      final words = [for (var i = 0; i < 8; i++) 0x11000000 + i * 0x10203];
      await b.wr(admaBlkSize, 32);
      await b.wr(admaCmd, _pioRead);
      await b.cardReadBlocks([words]);
      for (var i = 0; i < words.length; i++) {
        expect(await b.rd(_data), words[i], reason: 'word $i');
      }
      expect((await b.rd(admaStatus) >> 9) & 1, 0, reason: 'words left');

      // A write-1-to-clear clears the bit, and reads leave it clear.
      expect(await b.rd(admaIntStatus) & admaDataDone, admaDataDone);
      await b.wr(admaIntStatus, admaDataDone);
      expect(await b.rd(admaIntStatus) & admaDataDone, 0);
      expect(await b.rd(admaIntStatus) & admaDataDone, 0);
      await Simulator.endSimulation();
    });

    test('${kind.name}: a crossed PIO write sends each word once', () async {
      final b = await _bench(kind);
      final words = [for (var i = 0; i < 8; i++) 0x22000000 + i * 0x30201];
      await b.wr(admaBlkSize, 32);
      await b.wr(_data, words[0]);
      await b.wr(admaCmd, _pioWrite);
      final card = b.cardWriteBlocks(1, 32);
      for (var i = 1; i < words.length; i++) {
        var polls = 0;
        while ((await b.rd(admaStatus) >> 9) & 1 == 1) {
          if (++polls > 2000) fail('DATA stays full before word $i');
        }
        await b.wr(_data, words[i]);
      }
      final got = await card;
      final want = admaFourBitBlock(words);
      expect(got[0].sublist(0, want.length), want);
      await Simulator.endSimulation();
    });

    test('${kind.name}: crossed register accesses run once each', () async {
      final b = await _bench(kind);
      await b.wr(admaBlkSize, 0x1F4);
      await b.wr(_blkCount, 3);
      await b.wr(_blkCount, 5);
      expect(await b.rd(admaBlkSize), 0x1F4);
      expect(await b.rd(_blkCount), 5);
      expect(await b.rd(_blkCount), 5);
      await Simulator.endSimulation();
    });

    test('${kind.name}: a crossed ADMA card read lands in the SRAM', () async {
      final b = await _bench(kind);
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
