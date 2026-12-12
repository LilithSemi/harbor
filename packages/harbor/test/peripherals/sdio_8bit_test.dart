import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'sdio_adma_bench.dart';

const _ctrl8Bit = 0x01 | (2 << 4);

/// The 8-bit DAT groups of one block of [words]: start, data bytes (byte 0
/// first), then the per-lane CRC16.
List<int> _eightBitBlock(List<int> words) {
  final data = [
    for (final w in words)
      for (var b = 0; b < 4; b++) (w >> (8 * b)) & 0xFF,
  ];
  final laneCrc = [
    for (var l = 0; l < 8; l++) admaCrc16([for (final g in data) (g >> l) & 1]),
  ];
  final crc = [
    for (var t = 0; t < 16; t++)
      [for (var l = 0; l < 8; l++) laneCrc[l][t] << l].reduce((a, b) => a | b),
  ];
  return [0, ...data, ...crc];
}

Future<AdmaBench> _start(List<int> words) async {
  final b = AdmaBench(HarborFabricKind.wishbone, 64, busWidth: 8);
  await b.start();
  Simulator.setMaxSimTime(40000000);
  await b.wr(admaCtrl, _ctrl8Bit);
  await b.wr(admaBlkSize, words.length * 4);
  await b.wr(admaAdmaAddr, 0x2000);
  return b;
}

void main() {
  tearDown(() async => Simulator.reset());

  test('8-bit ADMA read of one block', () async {
    final words = [for (var i = 0; i < 16; i++) 0x01020304 * (i + 1)];
    final b = await _start(words);
    await b.wr(admaCmd, admaCmdRead);

    final stream = [..._eightBitBlock(words), 0xFF, 0xFF, 0xFF];
    final resp = admaResp48();
    var sawDrive = false, idx = 0;
    var prevHigh = b.top.output('sd_clk').value.toInt() == 1;
    var done = false;
    for (var i = 0; i < 400000 && !done; i++) {
      await b.clk.nextPosedge;
      final sending = b.cmdProbe.sending(
        b.top.output('sd_cmd_oe'),
        b.top.output('sd_cmd_out'),
      );
      if (sending) sawDrive = true;
      final high = b.top.output('sd_clk').value.toInt() == 1;
      if (high && !prevHigh && sawDrive && !sending) {
        if (idx < resp.length) {
          b.cmdIn.inject(resp[idx]);
        } else if (idx - resp.length < stream.length) {
          b.datIn.inject(stream[idx - resp.length]);
        } else {
          b.datIn.inject(0xFF);
        }
        idx++;
      }
      prevHigh = high;
      done = b.irq.value.toInt() == 1;
    }
    expect(done, isTrue, reason: 'the card read never finished');
    await b.clk.nextNegedge;

    for (var i = 0; i < words.length; i++) {
      expect(b.read32(0x2000 + 4 * i), words[i], reason: 'word $i');
    }
    final st = await b.rd(admaIntStatus);
    await Simulator.endSimulation();
    expect(st & (admaDataDone | admaAdmaErr), admaDataDone);
  });

  test('8-bit ADMA write of one block', () async {
    final words = [for (var i = 0; i < 16; i++) 0x11223344 + 0x01010101 * i];
    final b = await _start(words);
    for (var i = 0; i < words.length; i++) {
      b.write32(0x2000 + 4 * i, words[i]);
    }
    await b.wr(admaCmd, admaCmdWrite);

    final want = _eightBitBlock(words);
    final resp = admaResp48();
    // Start, accepted status, end, then a busy of two clocks.
    const status = [0, 0, 1, 0, 1];
    final taken = <int>[];
    var sawDrive = false, respIdx = 0, si = 0, wait = 0;
    var prevHigh = b.top.output('sd_clk').value.toInt() == 1;
    var blockDone = false, done = false;
    for (var i = 0; i < 400000 && !done; i++) {
      await b.clk.nextPosedge;
      final sending = b.cmdProbe.sending(
        b.top.output('sd_cmd_oe'),
        b.top.output('sd_cmd_out'),
      );
      if (sending) sawDrive = true;
      final driving = (b.top.output('sd_dat_oe').value.toInt() & 1) == 1;
      final high = b.top.output('sd_clk').value.toInt() == 1;
      final rise = high && !prevHigh;
      prevHigh = high;
      if (rise && driving && !blockDone) {
        taken.add(b.top.output('sd_dat_out').value.toInt() & 0xFF);
      }
      if (!blockDone && taken.length > want.length && !driving) {
        blockDone = true;
        wait = 2;
      }
      if (rise && !blockDone && !driving) {
        if (sawDrive && !sending && respIdx < resp.length) {
          b.cmdIn.inject(resp[respIdx++]);
        }
      } else if (rise && blockDone) {
        if (wait > 0) {
          wait--;
        } else if (si < status.length) {
          b.datIn.inject(0xFE | status[si++]);
        } else if (si < status.length + 2) {
          b.datIn.inject(0xFE);
          si++;
        } else {
          b.datIn.inject(0xFF);
        }
      }
      done = b.irq.value.toInt() == 1 && blockDone;
    }
    expect(done, isTrue, reason: 'the card write never finished');
    await b.clk.nextNegedge;
    final st = await b.rd(admaIntStatus);
    await Simulator.endSimulation();
    expect(taken.sublist(0, want.length), want);
    expect(taken[want.length], 0xFF, reason: 'DAT end bit must be driven');
    expect(st & (admaDataDone | admaWriteErr), admaDataDone);
  });
}
