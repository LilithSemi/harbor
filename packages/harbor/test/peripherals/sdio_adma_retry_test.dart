import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'sdio_adma_bench.dart';

const _blkCount = 0x58;
const _cmdTimeout = 0x10;
const _cmdEndErr = 0x400;

int _write(int index) => index | (1 << 6) | (1 << 8) | (1 << 10);

Future<int> _waitInt(AdmaBench b, int mask) async {
  for (var i = 0; i < 400; i++) {
    final st = await b.rd(admaIntStatus);
    if (st & mask != 0) return st;
  }
  fail('no interrupt bit in mask 0x${mask.toRadixString(16)}');
}

/// Sends a DMA card write that fails in its response, then the same write
/// again, and checks that the card takes the blocks from word 0.
Future<void> checkRetry(int blocks, {required bool badEndBit}) async {
  final b = AdmaBench(HarborFabricKind.wishbone, 64);
  await b.start();
  Simulator.setMaxSimTime(40000000);
  final words = [for (var i = 0; i < blocks * 2; i++) 0x11223344 * (i + 1)];
  for (var i = 0; i < words.length; i++) {
    b.write32(0x2000 + 4 * i, words[i]);
  }
  final cmd = _write(blocks > 1 ? 25 : 24);
  await b.wr(admaBlkSize, 8);
  await b.wr(_blkCount, blocks);
  await b.wr(admaAdmaAddr, 0x2000);
  await b.wr(admaCmd, cmd);
  if (badEndBit) {
    final frame = admaResp48()..[47] = 0;
    await b.cardRespond(frame);
    await _waitInt(b, _cmdEndErr);
  } else {
    await _waitInt(b, _cmdTimeout);
  }
  expect((await b.rd(admaStatus) >> 8) & 1, 0, reason: 'still busy');

  await b.wr(admaIntStatus, 0xFFF);
  await b.wr(admaCmd, cmd);
  final got = await b.cardWriteBlocks(blocks, 8);
  final st = await b.rd(admaIntStatus);
  await Simulator.endSimulation();
  expect(got, hasLength(blocks));
  for (var k = 0; k < blocks; k++) {
    final want = admaFourBitBlock(words.sublist(2 * k, 2 * k + 2));
    expect(got[k].sublist(0, want.length), want, reason: 'block $k');
  }
  expect(st & (admaDataDone | admaWriteErr), admaDataDone);
}

void main() {
  tearDown(() async => Simulator.reset());

  test('CMD24 after a response timeout writes the block from word 0', () {
    return checkRetry(1, badEndBit: false);
  });

  test('CMD25 after a response timeout writes the blocks from word 0', () {
    return checkRetry(2, badEndBit: false);
  });

  test('CMD25 after a bad response end bit writes the blocks from word 0', () {
    return checkRetry(2, badEndBit: true);
  });
}
