import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../bus/port/memory_harness.dart';
import 'sdio_adma_bench.dart';

const _blkCount = 0x58;

/// Compares the SD clock fall with its form that also reads the data
/// stall terms, on every clock. Counts the clocks each stall holds.
class _FallCheck {
  int cycles = 0;
  int falls = 0;
  int dmaStall = 0;
  int wrStall = 0;
  final List<String> diffs = [];

  _FallCheck(HarborSdioController sdio, Logic clk) {
    Logic sig(String n) => sdio.signals.firstWhere((s) => s.name == n);
    final enable = sig('ctrl_enable');
    final divZero = sig('div_zero');
    final sdClk = sig('sd_clk_reg');
    final stall = sig('dat_stall');
    final dma = sig('dat_dma_stall');
    final wr = sig('dat_wr_stall');
    final fall = sig('sd_fall');
    clk.negedge.listen((_) {
      final all = [enable, divZero, sdClk, stall, dma, wr, fall];
      if (!all.every((l) => l.value.isValid)) return;
      bool hi(Logic l) => l.value.toBool();
      cycles++;
      final old = hi(enable) && hi(divZero) && !hi(stall) && hi(sdClk);
      if (old != hi(fall) && diffs.length < 8) {
        diffs.add('clock $cycles: old $old, new ${hi(fall)}');
      }
      if (hi(fall)) falls++;
      if (hi(dma)) dmaStall++;
      if (hi(wr)) wrStall++;
    });
  }
}

/// Sets how often each memory channel idles, 0 to 1.
void _memStall(WaistMemory m, double v) {
  m.req.stall = v;
  m.wdata.stall = v;
  m.rdata.idle = v;
  m.wresp.idle = v;
}

/// Runs [rounds] random DMA card reads and writes, a read first and a write
/// second, and checks the fall on every clock. Block sizes, block counts and the SD clock divider are random. A
/// read runs against a memory that idles [readStall] of the time, so the RX
/// FIFO fills and the read stall holds the SD clock.
Future<void> checkFall(
  int seed, {
  double readStall = 0.99,
  bool sampleFall = false,
  int rounds = 4,
}) async {
  final rng = Random(seed);
  final b = AdmaBench(HarborFabricKind.wishbone, 32, sampleFall: sampleFall);
  await b.start();
  Simulator.setMaxSimTime(400000000);
  final check = _FallCheck(b.sdio, b.clk);
  if (sampleFall) await b.wr(admaCtrl, 0x01 | (1 << 4) | (1 << 8));
  for (var r = 0; r < rounds; r++) {
    final blkBytes = 4 * (8 + rng.nextInt(57));
    final blocks = 1 + rng.nextInt(3);
    final buf = 0x1000 + r * 0x300;
    final per = blkBytes ~/ 4;
    final words = [for (var i = 0; i < blocks * per; i++) rng.nextInt(1 << 32)];
    await b.wr(admaClkDiv, rng.nextInt(3));
    await b.wr(admaBlkSize, blkBytes);
    await b.wr(_blkCount, blocks);
    await b.wr(admaAdmaAddr, buf);
    final multi = blocks > 1 ? 1 : 0;
    // Keep one round of each direction.
    final read = r == 0 || (r != 1 && rng.nextBool());
    if (read) {
      _memStall(b.mem, readStall);
      await b.wr(
        admaCmd,
        (17 + multi) | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10),
      );
      await b.cardReadBlocks([
        for (var k = 0; k < blocks; k++) words.sublist(k * per, (k + 1) * per),
      ]);
      for (var i = 0; i < words.length; i++) {
        expect(b.read32(buf + 4 * i), words[i], reason: 'round $r word $i');
      }
    } else {
      _memStall(b.mem, 0.3);
      for (var i = 0; i < words.length; i++) {
        b.write32(buf + 4 * i, words[i]);
      }
      await b.wr(admaCmd, (24 + multi) | (1 << 6) | (1 << 8) | (1 << 10));
      final got = await b.cardWriteBlocks(blocks, blkBytes);
      for (var k = 0; k < blocks; k++) {
        final want = admaFourBitBlock(words.sublist(k * per, (k + 1) * per));
        expect(got[k].sublist(0, want.length), want, reason: 'round $r');
      }
    }
    final st = await b.rd(admaIntStatus);
    expect(st & (admaDataDone | 0xF8), admaDataDone, reason: 'round $r');
    await b.wr(admaIntStatus, 0xFFF);
  }
  await Simulator.endSimulation();
  expect(check.diffs, isEmpty);
  expect(check.cycles, greaterThan(10000));
  expect(check.falls, greaterThan(1000));
  expect(check.wrStall, greaterThan(0), reason: 'no write stall');
  expect(check.dmaStall, greaterThan(0), reason: 'no read stall');
}

void main() {
  tearDown(() async => Simulator.reset());

  test(
    'the SD clock fall matches its stall form',
    () => checkFall(1),
    timeout: const Timeout(Duration(minutes: 30)),
  );

  test(
    'the SD clock fall matches its stall form, sample on fall',
    () => checkFall(4, sampleFall: true),
    timeout: const Timeout(Duration(minutes: 30)),
  );
}
