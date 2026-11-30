import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'sdio_adma_bench.dart';

const _blkCount = 0x58;

void main() {
  tearDown(() async => Simulator.reset());

  // The tightest spacing the register logic allows: the master drops STB
  // in the ACK clock of the BLK_COUNT write and sends CMD on the next clock.
  test('a CMD one clock after the BLK_COUNT ACK uses the new count', () async {
    final b = AdmaBench(HarborFabricKind.wishbone, 32);
    await b.start();
    Simulator.setMaxSimTime(400000000);
    await b.wr(admaBlkSize, 64);
    await b.wr(_blkCount, 1);
    await b.wr(admaAdmaAddr, 0x2000);

    Logic drv(String p) => b.top.input('bus_$p').srcConnection!;
    Logic sig(String n) => b.sdio.signals.firstWhere((s) => s.name == n);
    final ack = b.top.output('bus_ACK');
    const cmd18 = 18 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10) | 0x3000;

    // Inputs change just after a rising edge and are checked at the
    // falling edge.
    await b.clk.nextPosedge;
    drv('ADR').inject(_blkCount);
    drv('DAT_MOSI').inject(3);
    drv('SEL').inject(0xF);
    drv('WE').inject(1);
    drv('CYC').inject(1);
    drv('STB').inject(1);
    await b.clk.nextPosedge;
    await b.clk.nextNegedge;
    expect(ack.value.toInt(), 1, reason: 'BLK_COUNT not taken in one clock');
    drv('STB').inject(0);
    await b.clk.nextPosedge;
    drv('ADR').inject(admaCmd);
    drv('DAT_MOSI').inject(cmd18);
    drv('STB').inject(1);
    await b.clk.nextNegedge;
    expect(ack.value.toInt(), 0);
    await b.clk.nextPosedge;
    await b.clk.nextNegedge;
    expect(ack.value.toInt(), 1, reason: 'CMD not taken in one clock');
    drv('STB').inject(0);
    drv('CYC').inject(0);
    drv('WE').inject(0);
    expect(sig('adma_bytes').value.toInt(), 3 * 64);

    final blocks = [
      for (var k = 0; k < 3; k++)
        [for (var i = 0; i < 16; i++) 0x5A000000 + (k << 8) + i],
    ];
    await b.cardReadBlocks(blocks, extra: 1);
    for (var k = 0; k < 3; k++) {
      for (var i = 0; i < 16; i++) {
        expect(b.read32(0x2000 + 64 * k + 4 * i), blocks[k][i]);
      }
    }
    final st = await b.rd(admaIntStatus);
    expect(st & (admaDataDone | 0xF8), admaDataDone);
    await Simulator.endSimulation();
  });

  // Only the low two bits of the length decide the alignment.
  for (final (size, count) in [(6, 1), (2, 3), (10, 1), (3, 3)]) {
    test(
      'a length of $count blocks of $size bytes is an align error',
      () async {
        final b = AdmaBench(HarborFabricKind.wishbone, 32);
        await b.start();
        Simulator.setMaxSimTime(400000000);
        await b.wr(admaBlkSize, size);
        await b.wr(_blkCount, count);
        await b.wr(admaAdmaAddr, 0x2000);
        await b.wr(admaCmd, admaCmdRead);
        await b.cardReadBlocks([
          [1, 2, 3, 4],
        ], cycles: 4000);
        expect(
          await b.rd(admaIntStatus) & (admaDataDone | admaAdmaErr),
          admaAdmaErr,
        );
        expect(await b.rd(admaAdmaErrStatus), 3);
        expect(b.probe.writes, isEmpty);
        await Simulator.endSimulation();
      },
    );
  }
}
