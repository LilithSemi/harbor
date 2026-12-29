import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/mem_target.dart';
import '../util/reg_bus.dart';
import '../util/sd_cmd_probe.dart';

// Register byte offsets: each register in its own 8-byte slot (the byte-addressed
// fabric decodes byte-offset >> 3).
const _ctrl = 0x00;
const _status = 0x08;
const _clkDiv = 0x10;
const _cmd = 0x18;
const _cmdArg = 0x20;
const _resp0 = 0x28;
const _data = 0x48;
const _blkSize = 0x50;
const _blkCount = 0x58;
const _intStatus = 0x60;
const _intEnable = 0x68;
const _admaAddr = 0x70;
const _diag = 0x90;

/// Reference SD CRC7 (x^7 + x^3 + 1) over an MSB-first bit list, mirroring the
/// hardware. Returns 7 bits, MSB-first.
List<int> _crc7(List<int> bits) {
  var c = List<int>.filled(7, 0);
  for (final b in bits) {
    final inv = b ^ c[6];
    c = [inv, c[0], c[1], c[2] ^ inv, c[3], c[4], c[5]];
  }
  return [c[6], c[5], c[4], c[3], c[2], c[1], c[0]];
}

/// Reference SD data CRC16 (CCITT) over an MSB-first bit list. Returns 16 bits,
/// MSB-first.
List<int> _crc16(List<int> bits) {
  var c = List<int>.filled(16, 0);
  for (final b in bits) {
    final inv = b ^ c[15];
    c = [
      for (var i = 0; i < 16; i++)
        if (i == 0)
          inv
        else if (i == 5)
          c[4] ^ inv
        else if (i == 12)
          c[11] ^ inv
        else
          c[i - 1],
    ];
  }
  return [for (var i = 15; i >= 0; i--) c[i]];
}

List<int> _bitsMsb(int value, int width) => [
  for (var i = width - 1; i >= 0; i--) (value >> i) & 1,
];

/// A 48-bit short response frame carrying [payload] (CRC is don't-care here:
/// the controller does not verify the command-response CRC).
List<int> _resp48(int payload) => [
  0,
  0,
  ..._bitsMsb(0, 6),
  ..._bitsMsb(payload, 32),
  ..._bitsMsb(0, 7),
  1,
];

/// The 4 bytes of a 32-bit word in transmit order (byte 0, the low lane,
/// first), each MSB-first: the SD data-line bit order.
List<int> _wordBitsMsb(int word) => [
  for (var byte = 0; byte < 4; byte++)
    ..._bitsMsb((word >> (byte * 8)) & 0xFF, 8),
];

/// The 4-bit-wide DAT line groups for one 32-bit word: a start group (0), then
/// 8 data nibbles (byte 0 first, high nibble first, DAT3 = bit 7), then 16
/// per-lane CRC16 groups. Each value is the 4-bit vector on DAT[3:0].
List<int> _fourBitStream(int word) => _fourBitWords([word]);

/// One 4-bit block of [words]: start, data, per-lane CRC16, end.
List<int> _fourBitWords(List<int> words) {
  final bytes = [
    for (final word in words)
      for (var i = 0; i < 4; i++) (word >> (i * 8)) & 0xFF,
  ];
  final data = <int>[];
  for (final b in bytes) {
    data.add((b >> 4) & 0xF);
    data.add(b & 0xF);
  }
  final laneCrc = [
    for (var l = 0; l < 4; l++) _crc16([for (final g in data) (g >> l) & 1]),
  ];
  final crc = [
    for (var t = 0; t < 16; t++)
      [for (var l = 0; l < 4; l++) laneCrc[l][t] << l].reduce((a, b) => a | b),
  ];
  return [0, ...data, ...crc];
}

/// Ties every input of the ADMA master interface low, for a test that does
/// not use the ADMA.
void _tieDma(HarborSdioController sdio) {
  for (final e in sdio.inputs.entries) {
    if (e.key.startsWith('dma_')) {
      e.value.srcConnection! <= Const(0, width: e.value.width);
    }
  }
}

void main() {
  group('HarborSdioConfig', () {
    test('SD preset', () {
      const config = HarborSdioConfig.sd();
      expect(config.maxBusWidth, equals(HarborSdioBusWidth.four));
      expect(config.maxSpeed, equals(HarborSdioSpeed.highSpeed));
      expect(config.supportsIo, isFalse);
      expect(config.maxIoFunctions, equals(0));
    });

    test('WiFi preset', () {
      const config = HarborSdioConfig.wifi();
      expect(config.supportsIo, isTrue);
      expect(config.maxIoFunctions, equals(2));
    });

    test('UHS preset', () {
      const config = HarborSdioConfig.uhs();
      expect(config.maxSpeed, equals(HarborSdioSpeed.sdr104));
      expect(config.supports1v8, isTrue);
      expect(config.maxIoFunctions, equals(7));
    });

    test('eMMC preset', () {
      const config = HarborSdioConfig.emmc();
      expect(config.maxBusWidth, equals(HarborSdioBusWidth.eight));
      expect(config.supportsEmmc, isTrue);
      expect(config.maxIoFunctions, equals(0));
    });

    test('toPrettyString', () {
      const config = HarborSdioConfig.wifi();
      final pretty = config.toPrettyString();
      expect(pretty, contains('4-bit'));
      expect(pretty, contains('SDIO I/O'));
    });
  });

  group('HarborSdioController', () {
    test('rxFifoDepth must be a power of two, at least 2', () {
      for (final depth in [0, 1, 12]) {
        expect(
          () => HarborSdioController(baseAddress: 0, rxFifoDepth: depth),
          throwsA(
            isA<ArgumentError>().having((e) => e.name, 'name', 'rxFifoDepth'),
          ),
        );
      }
    });

    test('creates with SD config', () {
      final sdio = HarborSdioController(baseAddress: 0x60000000);
      expect(sdio.bus, isNotNull);
      expect(sdio.interrupt.width, equals(1));
    });

    test('DT compatible for SD vs eMMC', () {
      final sd = HarborSdioController(baseAddress: 0x60000000);
      expect(sd.dtNode.compatible.first, equals('harbor,sdhci'));

      final emmc = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig.emmc(),
      );
      expect(emmc.dtNode.compatible.first, equals('harbor,sdhci-emmc'));
    });

    test('the busy timeout is one second at the maximum SD clock', () {
      final sd = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig.sd(),
      );
      expect(sd.writeBusyTimeout, equals(50000000));
      expect(
        sd.dtNode.properties['harbor,busy-timeout-clocks'],
        equals(50000000),
      );
      final custom = HarborSdioController(
        baseAddress: 0x60000000,
        writeBusyTimeout: 1000,
      );
      expect(
        custom.dtNode.properties['harbor,busy-timeout-clocks'],
        equals(1000),
      );
    });

    test('bus width in DT', () {
      final sd = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig(maxBusWidth: HarborSdioBusWidth.eight),
      );
      expect(sd.dtNode.properties['bus-width'], equals(8));
    });

    test('two different parameter sets get different definition names', () {
      final a = HarborSdioController(baseAddress: 0x60000000);
      final b = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig.emmc(),
      );
      expect(a.definitionName, isNot(equals(b.definitionName)));
    });

    test('active-low card detect has a distinct definition name', () {
      final activeHigh = HarborSdioController(baseAddress: 0x60000000);
      final activeLow = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig(cardDetectActiveLow: true),
      );
      expect(
        activeHigh.definitionName,
        isNot(equals(activeLow.definitionName)),
      );
    });
  });

  group('HarborSdioController CMD engine', () {
    late HarborSdioController sdio;
    late Logic clk, reset, stb, we, adr, mosi;
    late Logic cmdIn, cmdOut, cmdOe, sdClk, irq;
    late Logic datIn, datOut, datOe;
    late Logic cardDetectLine;
    late MasterTop top;
    var cmdProbe = SdCmdProbe();
    late BeatMemory memory;

    // 32-bit word [i] of the ADMA memory.
    int mem(int i) => memory.readBytes(4 * i, 4);

    // The frames these tests send carry no valid CRC7 or index, so the
    // command skips those checks.
    Future<void> busWrite(int addr, int data) async {
      adr.inject(addr);
      mosi.inject(addr == _cmd ? data | 0x3000 : data);
      we.inject(1);
      stb.inject(1);
      await clk.nextPosedge;
      while (top.output('bus_ACK').value.toInt() != 1) {
        await clk.nextPosedge;
      }
      stb.inject(0);
      we.inject(0);
      await clk.nextPosedge;
    }

    // A read that keeps STB asserted for `hold` extra cycles after ACK, the way
    // a master that is slow to react does. ACK is a one-cycle pulse, so the
    // handler must not re-enter and run the access a second time.
    Future<int> busReadHeld(int addr, int hold) async {
      adr.inject(addr);
      we.inject(0);
      stb.inject(1);
      await clk.nextPosedge;
      while (top.output('bus_ACK').value.toInt() != 1) {
        await clk.nextPosedge;
      }
      final v = top.output('bus_DAT_MISO').value.toInt();
      for (var i = 0; i < hold; i++) {
        await clk.nextPosedge;
      }
      stb.inject(0);
      await clk.nextPosedge;
      return v;
    }

    Future<int> busRead(int addr) async {
      adr.inject(addr);
      we.inject(0);
      stb.inject(1);
      await clk.nextPosedge;
      while (top.output('bus_ACK').value.toInt() != 1) {
        await clk.nextPosedge;
      }
      final v = top.output('bus_DAT_MISO').value.toInt();
      stb.inject(0);
      await clk.nextPosedge;
      return v;
    }

    Future<void> setUpDut({
      List<int> dmaMem = const [],
      int ackDelay = 0,
      int fifoDepth = 16,
      int dmaDataWidth = 32,
      HarborSdioConfig? config,
      int cardDetectLevel = 0,
    }) async {
      sdio = HarborSdioController(
        baseAddress: 0x60000000,
        config: config ?? const HarborSdioConfig.sd(),
        rxFifoDepth: fifoDepth,
        dmaDataWidth: dmaDataWidth,
      );
      top = MasterTop(
        sdio,
        iface: 'dma',
        kind: HarborFabricKind.wishbone,
        config: HarborMemoryWaistConfig(
          addressWidth: 32,
          dataWidth: dmaDataWidth,
          outstanding: 4,
        ),
      );
      clk = SimpleClockGenerator(10).clk;
      reset = Logic(name: 'reset');
      stb = Logic(name: 'stb');
      we = Logic(name: 'we');
      adr = Logic(name: 'adr', width: 12);
      mosi = Logic(name: 'mosi', width: 32);
      cmdIn = Logic(name: 'cmd_in');
      datIn = Logic(name: 'dat_in', width: 4);
      cardDetectLine = Logic(name: 'card_detect');

      top.input('clk').srcConnection! <= clk;
      top.input('reset').srcConnection! <= reset;
      top.input('bus_CYC').srcConnection! <= stb;
      top.input('bus_STB').srcConnection! <= stb;
      top.input('bus_WE').srcConnection! <= we;
      top.input('bus_ADR').srcConnection! <= adr;
      top.input('bus_DAT_MOSI').srcConnection! <= mosi;
      top.input('bus_SEL').srcConnection! <=
          Const(0xF, width: top.input('bus_SEL').width);
      top.input('sd_cmd_in').srcConnection! <= cmdIn;
      top.input('sd_cd').srcConnection! <= cardDetectLine;
      top.input('sd_dat_in').srcConnection! <= datIn;

      // [ackDelay] holds every beat off for that many cycles, the way a real
      // DDR controller does.
      memory = BeatMemory(top, clk, latency: ackDelay);

      await top.build();
      for (var i = 0; i < dmaMem.length; i++) {
        memory.writeBytes(4 * i, dmaMem[i], 4);
      }

      cmdOut = top.output('sd_cmd_out');
      cmdOe = top.output('sd_cmd_oe');
      sdClk = top.output('sd_clk');
      irq = top.output('interrupt');
      datOut = top.output('sd_dat_out');
      datOe = top.output('sd_dat_oe');

      reset.inject(1);
      stb.inject(0);
      we.inject(0);
      adr.inject(0);
      mosi.inject(0);
      cmdIn.inject(1); // CMD line idles high
      datIn.inject(0);
      cardDetectLine.inject(cardDetectLevel);
      memory.start();
      Simulator.setMaxSimTime(2000000);
      unawaited(Simulator.run());
      await clk.nextPosedge;
      await clk.nextPosedge;
      reset.inject(0);
      await clk.nextPosedge;

      // Enable, fastest clock (toggle every cycle), unmask cmd-done + timeout.
      await busWrite(_clkDiv, 0);
      await busWrite(_intEnable, 0x11);
      await busWrite(_ctrl, 0x1);
    }

    tearDown(() async {
      await Simulator.reset();
    });

    test(
      'card-detect STATUS bit preserves normal active-high default',
      () async {
        await setUpDut();
        expect(await busRead(_status) & 1, equals(0));
        cardDetectLine.inject(1);
        expect(await busRead(_status) & 1, equals(1));
        await Simulator.endSimulation();
      },
    );

    test(
      'active-low card-detect maps inserted-low to STATUS present',
      () async {
        await setUpDut(
          config: const HarborSdioConfig(cardDetectActiveLow: true),
          cardDetectLevel: 0,
        );
        expect(await busRead(_status) & 1, equals(1));
        cardDetectLine.inject(1);
        expect(await busRead(_status) & 1, equals(0));
        await Simulator.endSimulation();
      },
    );

    test('a build with a fixed sample edge ignores CTRL[8] writes', () async {
      await setUpDut(
        config: const HarborSdioConfig(
          maxSpeed: HarborSdioSpeed.defaultSpeed,
          sampleReadOnFall: true,
        ),
      );
      expect((await busRead(_ctrl)) & 0x100, equals(0x100));
      await busWrite(_ctrl, 0x1);
      expect((await busRead(_ctrl)) & 0x100, equals(0x100));
      await Simulator.endSimulation();
    });

    test('a default build lets CTRL[8] be written', () async {
      await setUpDut();
      await busWrite(_ctrl, 0x101);
      expect((await busRead(_ctrl)) & 0x100, equals(0x100));
      await busWrite(_ctrl, 0x1);
      expect((await busRead(_ctrl)) & 0x100, equals(0));
      await Simulator.endSimulation();
    });

    test('serializes a command frame with a correct CRC7', () async {
      await setUpDut();

      const index = 17; // READ_SINGLE_BLOCK
      const arg = 0xDEADBEEF;
      await busWrite(_cmdArg, arg);
      await busWrite(_cmd, index); // resp type 0 (none)

      // Sample the CMD line at each SD rising edge: the host drives a bit on the
      // falling edge, the card samples it on the next rising edge.
      final captured = <int>[];
      var prevClk = sdClk.value.toInt();
      for (var i = 0; i < 300; i++) {
        await clk.nextPosedge;
        final c = sdClk.value.toInt();
        if (prevClk == 0 && c == 1) captured.add(cmdOut.value.toInt());
        prevClk = c;
      }

      // Expected 48-bit frame: start, tx, index, arg, CRC7, end.
      final content = [0, 1, ..._bitsMsb(index, 6), ..._bitsMsb(arg, 32)];
      final expected = [...content, ..._crc7(content), 1];

      // Drop the idle ones held before the start bit, take the 48-bit frame.
      final start = captured.indexOf(0);
      expect(start, greaterThanOrEqualTo(0));
      expect(captured.length, greaterThanOrEqualTo(start + 48));
      expect(captured.sublist(start, start + 48), equals(expected));

      expect(await busRead(_intStatus) & 0x01, equals(0x01)); // cmd-done
      await Simulator.endSimulation();
    });

    test('captures a short response into RESP0', () async {
      await setUpDut();

      const payload = 0x12345678;
      // 48-bit response: start(0), tx(0), index echo(6), payload(32), crc7(7),
      // end(1). RESP0 should be the 32-bit payload.
      final frame = [
        0,
        0,
        ..._bitsMsb(17, 6),
        ..._bitsMsb(payload, 32),
        ..._bitsMsb(0, 7),
        1,
      ];

      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 17 | (1 << 6)); // resp type 1 (short)

      // After the host releases the line, present one response bit per SD
      // period: inject on the falling-edge posedge (sd_clk just went low) so it
      // is stable for the card-sample rising edge that follows.
      var sawDrive = false;
      var k = 0;
      for (var i = 0; i < 1200; i++) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        if (sawDrive &&
            !sending &&
            sdClk.value.toInt() == 0 &&
            k < frame.length) {
          cmdIn.inject(frame[k]);
          k++;
        }
        if (irq.value.toInt() == 1) break;
      }

      expect(k, equals(frame.length)); // all response bits consumed
      expect(await busRead(_intStatus) & 0x01, equals(0x01)); // cmd-done
      expect(await busRead(_resp0), equals(payload));
      await Simulator.endSimulation();
    });

    // Sends [frame] on CMD after the host releases the line, one bit per SD
    // period, and waits for the interrupt.
    Future<void> respond(List<int> frame) async {
      var sawDrive = false;
      var k = 0;
      for (var i = 0; i < 3000; i++) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        if (sawDrive &&
            !sending &&
            sdClk.value.toInt() == 0 &&
            k < frame.length) {
          cmdIn.inject(frame[k]);
          k++;
        }
        if (irq.value.toInt() == 1) break;
      }
      expect(k, equals(frame.length));
      await busWrite(_intStatus, 0x1FF);
    }

    // Sends a command with no response and writes [clear] to INT_STATUS in
    // the cycle that sets cmd-done. Returns INT_STATUS after it.
    Future<int> clearAsCmdDoneSets(int clear) async {
      await setUpDut();
      Logic sig(String n) => sdio.signals.firstWhere((x) => x.name == n);
      await busWrite(_cmd, 0);
      var hit = false;
      for (var i = 0; i < 400 && !hit; i++) {
        await clk.nextPosedge;
        // cmd-done sets at the next edge: the end bit held its SD clock.
        if (sig('cmd_state').value.toInt() == 4 &&
            sig('sd_fall').value.toInt() == 1) {
          adr.inject(_intStatus);
          mosi.inject(clear);
          we.inject(1);
          stb.inject(1);
          hit = true;
        }
      }
      expect(hit, isTrue);
      await clk.nextPosedge;
      expect(sig('cmd_state').value.toInt(), 0);
      stb.inject(0);
      we.inject(0);
      await clk.nextPosedge;
      return busRead(_intStatus);
    }

    test('cmd-done set wins over its own clear in the same cycle', () async {
      expect(await clearAsCmdDoneSets(0x01) & 0x01, 0x01);
      await Simulator.endSimulation();
    });

    test('cmd-done set survives a clear of another bit in its cycle', () async {
      expect(await clearAsCmdDoneSets(0x10) & 0x01, 0x01);
      await Simulator.endSimulation();
    });

    // A PIO read of [words] through a 4-word FIFO that the CPU leaves full.
    // With [popOnPush], the CPU reads DATA in the cycle of the next push.
    // Returns the words the CPU reads and INT_STATUS.
    Future<(List<int>, int)> pioFullRead(
      List<int> words, {
      required bool popOnPush,
    }) async {
      await setUpDut(fifoDepth: 4);
      Logic sig(String n) => sdio.signals.firstWhere((x) => x.name == n);
      await busWrite(_blkSize, words.length * 4);
      await busWrite(_ctrl, 0x01 | (1 << 4));
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
      final stream = [..._resp48(0), ..._fourBitWords(words), 0xF];
      var cardDone = false;
      unawaited(() async {
        var sawDrive = false;
        var idx = 0;
        while (idx < stream.length) {
          await clk.nextPosedge;
          final sending = cmdProbe.sending(cmdOe, cmdOut);
          if (sending) sawDrive = true;
          if (sawDrive && !sending && sdClk.value.toInt() == 0) {
            if (idx < 48) {
              cmdIn.inject(stream[idx]);
            } else {
              datIn.inject(stream[idx]);
            }
            idx++;
          }
        }
        cardDone = true;
      }());
      while (sig('rx_fifo_count').value.toInt() < 4) {
        await clk.nextPosedge;
      }
      final got = <int>[];
      if (popOnPush) {
        while (sig('rx_push').value.toInt() != 1) {
          await clk.nextPosedge;
        }
        // DATA read in the push cycle.
        adr.inject(_data);
        we.inject(0);
        stb.inject(1);
        await clk.nextPosedge;
        got.add(top.output('bus_DAT_MISO').value.toInt());
        stb.inject(0);
        await clk.nextPosedge;
      } else {
        while (sig('rx_push').value.toInt() != 1) {
          await clk.nextPosedge;
        }
        await clk.nextPosedge;
      }
      while (!cardDone || sig('rx_fifo_count').value.toInt() > 0) {
        if (sig('rx_fifo_count').value.toInt() > 0) {
          got.add(await busRead(_data));
        } else {
          await clk.nextPosedge;
        }
      }
      return (got, await busRead(_intStatus));
    }

    final pioWords = [for (var i = 0; i < 8; i++) 0x5A000000 + i * 0x10101];

    test('a PIO pop in the push cycle of a full FIFO keeps the word', () async {
      final (got, st) = await pioFullRead(pioWords, popOnPush: true);
      expect(got, pioWords);
      expect(st & 0x40, 0);
      await Simulator.endSimulation();
    });

    test('a PIO push into a full FIFO with no pop flags an overrun', () async {
      final (got, st) = await pioFullRead(pioWords, popOnPush: false);
      expect(got, [...pioWords.take(4), ...pioWords.skip(5)]);
      expect(st & 0x40, 0x40);
      await Simulator.endSimulation();
    });

    test('a DMA command that times out leaves no ADMA work for PIO', () async {
      await setUpDut();
      Logic sig(String n) => sdio.signals.firstWhere((x) => x.name == n);
      await busWrite(_blkSize, 4);
      await busWrite(_admaAddr, 0x40);
      // A direct DMA read. The card never answers.
      cmdIn.inject(1);
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));
      for (var i = 0; i < 6000; i++) {
        await clk.nextPosedge;
        if (irq.value.toInt() == 1) break;
      }
      expect(await busRead(_intStatus) & 0x10, 0x10);
      await busWrite(_intStatus, 0x1FF);
      expect(sig('adma_state').value.toInt(), 0);

      // A PIO read of one word. No DMA request may go out.
      var dmaReqs = 0;
      final sub = clk.posedge.listen((_) {
        if (sig('dma_req_valid').value.toInt() == 1) dmaReqs++;
      });
      const word = 0x600DF00D;
      await busWrite(_ctrl, 0x01 | (1 << 4));
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
      final stream = [..._resp48(0), ..._fourBitStream(word), 0xF];
      var sawDrive = false;
      var idx = 0;
      for (var i = 0; i < 6000 && idx < stream.length; i++) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        if (sawDrive && !sending && sdClk.value.toInt() == 0) {
          if (idx < 48) {
            cmdIn.inject(stream[idx]);
          } else {
            datIn.inject(stream[idx]);
          }
          idx++;
        }
      }
      for (var i = 0; i < 50; i++) {
        await clk.nextPosedge;
      }
      await sub.cancel();
      expect(dmaReqs, 0);
      expect(await busRead(_data), word);
      await Simulator.endSimulation();
    });

    // Sends a short response and then [stream] on DAT, in the background.
    // The future ends when the last group is out.
    Future<void> card(List<int> stream, {int gap = 0}) async {
      final all = [..._resp48(0), for (var i = 0; i < gap; i++) 0xF, ...stream];
      var sawDrive = false;
      var idx = 0;
      while (idx < all.length) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        if (sawDrive && !sending && sdClk.value.toInt() == 0) {
          if (idx < 48) {
            cmdIn.inject(all[idx]);
          } else {
            datIn.inject(all[idx]);
          }
          idx++;
        }
      }
    }

    Future<void> cycles(int n) async {
      for (var i = 0; i < n; i++) {
        await clk.nextPosedge;
      }
    }

    test(
      'a DAT reset in a PIO read empties the ring for the next read',
      () async {
        await setUpDut(fifoDepth: 8);
        Logic sig(String n) => sdio.signals.firstWhere((x) => x.name == n);
        final first = [for (var i = 0; i < 8; i++) 0x11000000 + i];
        await busWrite(_blkSize, 32);
        await busWrite(_ctrl, 0x01 | (1 << 4));
        await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
        final c1 = card([..._fourBitWords(first), 0xF]);
        while (sig('rx_fifo_count').value.toInt() < 5) {
          await clk.nextPosedge;
        }
        for (var i = 0; i < 3; i++) {
          expect(await busRead(_data), first[i]);
        }
        expect(sig('rx_fifo_rd').value.toInt(), isNot(0));
        // DAT reset in the middle of the block.
        await busWrite(_ctrl, 0x01 | (1 << 4) | (1 << 9));
        expect(sig('rx_fifo_count').value.toInt(), 0);
        expect(await busRead(_status) & (1 << 9), 0);
        await c1;
        datIn.inject(0xF);
        await cycles(40);

        final second = [0x22220000, 0x22221111];
        await busWrite(_blkSize, 8);
        await busWrite(_intEnable, 0x02);
        await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
        await card([..._fourBitWords(second), 0xF]);
        for (var i = 0; i < 200 && irq.value.toInt() == 0; i++) {
          await clk.nextPosedge;
        }
        expect(await busRead(_intStatus) & 0x0A, 0x02);
        expect([await busRead(_data), await busRead(_data)], second);
        expect(await busRead(_status) & (1 << 9), 0);
        await Simulator.endSimulation();
      },
    );

    test('DATA_TIMEOUT 0 waits for the start bit with no timeout, and '
        'STATUS[15:12] shows the DAT state', () async {
      await setUpDut();
      const word = 0xABCD1234;
      await busWrite(0x78, 0);
      await busWrite(_blkSize, 4);
      await busWrite(_intEnable, 0x102);
      await busWrite(_ctrl, 0x01 | (1 << 4));
      datIn.inject(0xF);
      expect((await busRead(_status) >> 12) & 0xF, 0);
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
      // The card waits 3000 SD clocks before its start bit.
      final c = card([..._fourBitStream(word), 0xF], gap: 3000);
      await cycles(3000);
      expect(irq.value.toInt(), 0);
      expect((await busRead(_status) >> 12) & 0xF, 1); // block start hunt
      await c;
      for (var i = 0; i < 200 && irq.value.toInt() == 0; i++) {
        await clk.nextPosedge;
      }
      expect(await busRead(_intStatus) & 0x10A, 0x02);
      expect((await busRead(_status) >> 12) & 0xF, 0);
      expect(await busRead(_data), word);
      await Simulator.endSimulation();
    });

    test('RESP0-3 follow the type of the last response', () async {
      await setUpDut();
      const words = [0x11112223, 0x33334444, 0x55556666, 0x77778888];
      // R2: start, tx, 111111, CID/CSD bits [127:0], end.
      final r2 = [
        0,
        0,
        ..._bitsMsb(0x3F, 6),
        for (var i = 3; i >= 0; i--) ..._bitsMsb(words[i], 32),
        1,
      ];
      Future<List<int>> resps() async => [
        for (var i = 0; i < 4; i++) await busRead(_resp0 + 8 * i),
      ];

      await busWrite(_cmd, 2 | (2 << 6));
      await respond(r2);
      expect(await resps(), equals(words));
      await busWrite(_cmd, 13 | (1 << 6));
      await respond(_resp48(0x0BADCAFE));
      expect(await resps(), equals([0x0BADCAFE, 0, 0, 0]));
      await busWrite(_cmd, 2 | (2 << 6));
      await respond(r2);
      expect(await resps(), equals(words));
      // A command with no response keeps the last one.
      await busWrite(_cmd, 0);
      for (var i = 0; i < 400; i++) {
        await clk.nextPosedge;
      }
      expect(await resps(), equals(words));
      await Simulator.endSimulation();
    });

    test('a card read times out after DATA_TIMEOUT SD clocks', () async {
      // SD clocks from the response end bit to the timeout, per DATA_TIMEOUT.
      final clocks = <int>[];
      for (final timeout in [1, 2, 7, 20]) {
        await setUpDut();
        await busWrite(_intEnable, 0x100);
        await busWrite(0x78, timeout);
        await busWrite(_blkSize, 16);
        datIn.inject(0xF);
        await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
        var sawDrive = false;
        var k = 0;
        var rises = -1;
        var prev = sdClk.value.toInt();
        final frame = _resp48(0);
        for (var i = 0; i < 4000; i++) {
          await clk.nextPosedge;
          final sending = cmdProbe.sending(cmdOe, cmdOut);
          if (sending) sawDrive = true;
          final now = sdClk.value.toInt();
          if (sawDrive && !sending && now == 0 && k < frame.length) {
            cmdIn.inject(frame[k]);
            k++;
            if (k == frame.length) rises = 0;
          }
          if (rises >= 0 && prev == 0 && now == 1) rises++;
          prev = now;
          if (irq.value.toInt() == 1) break;
        }
        expect(await busRead(_intStatus) & 0x100, equals(0x100));
        clocks.add(rises);
        await Simulator.endSimulation();
        await Simulator.reset();
      }
      // One SD clock more per step of DATA_TIMEOUT.
      expect([for (final c in clocks) c - clocks[0]], equals([0, 1, 6, 19]));
    });

    test('reports a timeout when the card never responds', () async {
      await setUpDut();

      await busWrite(_cmdArg, 0);
      cmdIn.inject(1); // line stays idle high: no start bit ever
      await busWrite(_cmd, 55 | (1 << 6)); // resp type 1 (short)

      var done = false;
      for (var i = 0; i < 6000; i++) {
        await clk.nextPosedge;
        if (irq.value.toInt() == 1) {
          done = true;
          break;
        }
      }
      expect(done, isTrue);
      expect(await busRead(_intStatus) & 0x10, equals(0x10)); // timeout bit
      await Simulator.endSimulation();
    });

    test('discards a preloaded PIO word after response timeout', () async {
      await setUpDut();
      const staleWord = 0xdeadbeef;
      const freshWord = 0x12345678;
      await busWrite(_blkSize, 4);
      await busWrite(_intEnable, 0x11); // command done / response timeout
      // PIO software can preload DATA before it issues a write command.
      await busWrite(_data, staleWord);
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 24 | (1 << 6) | (1 << 8)); // CMD24, then no response
      cmdIn.inject(1);

      var timedOut = false;
      for (var cycle = 0; cycle < 1000; cycle++) {
        await clk.nextPosedge;
        if (irq.value.toInt() == 1) {
          timedOut = true;
          break;
        }
      }
      expect(timedOut, isTrue);
      expect(await busRead(_intStatus) & 0x10, equals(0x10));
      await busWrite(_intStatus, 0x10);

      // A successful read leaves the abandoned PIO word in the write holding
      // register unless timeout cleanup explicitly invalidates it.
      await busWrite(_intEnable, 0x12); // data-done + command timeout
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
      final readResponse = _resp48(0);
      const readWord = 0xa5a5f00f;
      final readStream = [
        0,
        ..._wordBitsMsb(readWord),
        ..._crc16(_wordBitsMsb(readWord)),
      ];
      final readTotal = readResponse.length + readStream.length;
      var sawReadCommand = false;
      var readIndex = 0;
      var previousLow = sdClk.value.toInt() == 0;
      for (var cycle = 0; cycle < 6000; cycle++) {
        await clk.nextPosedge;
        final commandDriving = cmdProbe.sending(cmdOe, cmdOut);
        if (commandDriving) sawReadCommand = true;
        final low = sdClk.value.toInt() == 0;
        if (sawReadCommand &&
            !commandDriving &&
            low &&
            !previousLow &&
            readIndex < readTotal) {
          if (readIndex < readResponse.length) {
            cmdIn.inject(readResponse[readIndex]);
          } else {
            datIn.inject(readStream[readIndex - readResponse.length]);
          }
          readIndex++;
        }
        previousLow = low;
        if (irq.value.toInt() == 1) break;
      }
      expect(await busRead(_intStatus) & 0x02, equals(0x02));
      expect(await busRead(_data), equals(readWord));
      await busWrite(_intStatus, 0xff);

      // Start the next PIO write without supplying its new word yet. There
      // must be no DAT activity until fresh DATA arrives, even though the old
      // word was valid before the timed-out command.
      await busWrite(_cmdArg, 1);
      await busWrite(_cmd, 24 | (1 << 6) | (1 << 8));
      datIn.inject(1);
      final response = _resp48(0);
      var sawWriteCommand = false;
      var responseIndex = 0;
      var responseEndSeen = false;
      var waitAfterResponse = 0;
      var staleStarted = false;
      previousLow = sdClk.value.toInt() == 0;
      for (var cycle = 0; cycle < 1000 && waitAfterResponse < 8; cycle++) {
        await clk.nextPosedge;
        final commandDriving = cmdProbe.sending(cmdOe, cmdOut);
        if (commandDriving) sawWriteCommand = true;
        final low = sdClk.value.toInt() == 0;
        final fall = previousLow == false && low;
        final rise = previousLow && !low;
        if (sawWriteCommand &&
            !commandDriving &&
            fall &&
            responseIndex < response.length) {
          cmdIn.inject(response[responseIndex++]);
        }
        if (rise && responseIndex == response.length) {
          responseEndSeen = true;
          waitAfterResponse++;
        }
        if (responseEndSeen && (datOe.value.toInt() & 1) == 1)
          staleStarted = true;
        previousLow = low;
      }
      expect(responseIndex, equals(response.length));
      expect(
        staleStarted,
        isFalse,
        reason: 'old DATA word started the new write',
      );

      // Supply the new PIO word, then verify the actual emitted start, payload
      // and CRC all correspond to this transfer.
      await busWrite(_data, freshWord);
      final dataBits = _wordBitsMsb(freshWord);
      // The controller drives the end bit after the CRC. Compare the start,
      // payload, and CRC only.
      final expectedWrite = [0, ...dataBits, ..._crc16(dataBits)];
      const status = [0, 0, 1, 0, 1, 0, 1];
      var statusIndex = 0;
      var sawData = false;
      final captured = <int>[];
      var previousClk = sdClk.value.toInt();
      for (var cycle = 0; cycle < 4000; cycle++) {
        await clk.nextPosedge;
        final dataDriving = (datOe.value.toInt() & 1) == 1;
        if (dataDriving) sawData = true;
        final currentClk = sdClk.value.toInt();
        if (previousClk == 0 && currentClk == 1 && dataDriving) {
          captured.add(datOut.value.toInt() & 1);
        }
        if (sawData &&
            !dataDriving &&
            currentClk == 0 &&
            statusIndex < status.length) {
          datIn.inject(status[statusIndex++]);
        }
        previousClk = currentClk;
        if (irq.value.toInt() == 1) break;
      }
      expect(captured.take(expectedWrite.length), equals(expectedWrite));
      expect(await busRead(_intStatus) & 0x20, equals(0));
      await Simulator.endSimulation();
    });

    test('reads a block into the data register with a good CRC16', () async {
      await setUpDut();

      const word = 0xA5A5F00F;
      await busWrite(_blkSize, 4); // 4-byte block = one word
      await busWrite(_intEnable, 0x12); // irq on data-done / timeout only
      await busWrite(_cmdArg, 0);
      // index 17, short response, data present, read direction.
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));

      // Drive the command response, then the data block on DAT0. Both feed one
      // bit per SD period on the falling-edge posedge ahead of each sample.
      final resp = _resp48(0);
      final dataBits = _wordBitsMsb(word);
      final datStream = [0, ...dataBits, ..._crc16(dataBits)]; // start+data+crc
      final total = resp.length + datStream.length;

      var sawDrive = false;
      var prevSdLow = sdClk.value.toInt() == 0;
      var idx = 0;
      for (var i = 0; i < 6000; i++) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        final sdLow = sdClk.value.toInt() == 0;
        if (sawDrive && !sending && sdLow && !prevSdLow && idx < total) {
          if (idx < resp.length) {
            cmdIn.inject(resp[idx]);
          } else {
            datIn.inject(datStream[idx - resp.length]);
          }
          idx++;
        }
        prevSdLow = sdLow;
        if (irq.value.toInt() == 1) break; // data-done
      }

      final status = await busRead(_intStatus);
      expect(status & 0x02, equals(0x02)); // data-done
      expect(status & 0x08, equals(0)); // no CRC error
      expect(await busRead(_data), equals(word));
      await Simulator.endSimulation();
    });

    test('reset during RX discards uninitialized FIFO payload', () async {
      await setUpDut();

      await busWrite(_blkSize, 8); // two words; stop after the first arrives
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));

      final resp = _resp48(0);
      const word = 0x5aa5c33c;
      final groups = _fourBitStream(word).take(9).toList();
      final total = resp.length + groups.length;
      var sawDrive = false;
      var prevSdLow = sdClk.value.toInt() == 0;
      var idx = 0;
      for (var i = 0; i < 6000 && idx < total; i++) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        final sdLow = sdClk.value.toInt() == 0;
        if (sawDrive && !sending && sdLow && !prevSdLow && idx < total) {
          if (idx < resp.length) {
            cmdIn.inject(resp[idx]);
          } else {
            datIn.inject(groups[idx - resp.length]);
          }
          idx++;
        }
        prevSdLow = sdLow;
      }
      expect(idx, equals(total), reason: 'first RX word was not delivered');
      await clk.nextPosedge; // let the FIFO push settle

      reset.inject(1);
      await clk.nextPosedge;
      reset.inject(0);
      await clk.nextPosedge;
      await busWrite(_clkDiv, 0);
      await busWrite(_intEnable, 0x11);
      await busWrite(_ctrl, 1);

      // A fresh read command resets the valid count. Its empty DATA read must
      // retain the reset-era value while FIFO payload flops remain unreset.
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
      expect(await busRead(_data), equals(0));
      await Simulator.endSimulation();
    });

    test(
      'a corrupted block CRC16 raises the data-CRC-error interrupt',
      () async {
        await setUpDut();

        const word = 0xA5A5F00F;
        await busWrite(_blkSize, 4);
        await busWrite(
          _intEnable,
          0x1a,
        ); // irq on data-done / crc-err / timeout
        await busWrite(_cmdArg, 0);
        await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));

        final resp = _resp48(0);
        final dataBits = _wordBitsMsb(word);
        final crcBits = _crc16(dataBits);
        crcBits[crcBits.length - 1] ^= 1; // flip the last CRC bit
        final datStream = [0, ...dataBits, ...crcBits];
        final total = resp.length + datStream.length;

        var sawDrive = false;
        var prevSdLow = sdClk.value.toInt() == 0;
        var idx = 0;
        for (var i = 0; i < 6000; i++) {
          await clk.nextPosedge;
          final sending = cmdProbe.sending(cmdOe, cmdOut);
          if (sending) sawDrive = true;
          final sdLow = sdClk.value.toInt() == 0;
          if (sawDrive && !sending && sdLow && !prevSdLow && idx < total) {
            if (idx < resp.length) {
              cmdIn.inject(resp[idx]);
            } else {
              datIn.inject(datStream[idx - resp.length]);
            }
            idx++;
          }
          prevSdLow = sdLow;
          if (irq.value.toInt() == 1) break;
        }

        final status = await busRead(_intStatus);
        // The single (final) block completes AND the bad CRC must be flagged.
        // Regression: two racing intStatus writes used to drop the CRC-error bit
        // whenever data-done landed in the same cycle.
        expect(status & 0x02, equals(0x02)); // data-done still reported
        expect(status & 0x08, equals(0x08)); // CRC error flagged
        await Simulator.endSimulation();
      },
    );

    test('writes a block out of DAT0 with a correct CRC16', () async {
      await setUpDut();

      const word = 0x11223344;
      await busWrite(_blkSize, 4);
      await busWrite(_intEnable, 0x12);
      await busWrite(_data, word); // fill the holding register
      await busWrite(_cmdArg, 0);
      // index 24, short response, data present, write direction (bit 9 = 0).
      await busWrite(_cmd, 24 | (1 << 6) | (1 << 8));
      datIn.inject(1); // DAT0 idles high until the card drives the status token

      final resp = _resp48(0);
      final dataBits = _wordBitsMsb(word);
      // start + 32 data + 16 CRC. The end bit follows and is not compared.
      final expected = [0, ...dataBits, ..._crc16(dataBits)];
      // Card CRC status token (010 = accepted) and its end bit, then busy-low
      // then busy-high.
      const statusBusy = [0, 0, 1, 0, 1, 0, 1];

      var sawCmd = false, sawDat = false, ri = 0, si = 0;
      var sdRiseCount = 0;
      var responseEndRise = -1;
      var writeStartRise = -1;
      final captured = <int>[];
      var prevClk = sdClk.value.toInt();
      for (var i = 0; i < 8000; i++) {
        await clk.nextPosedge;
        final cmdSending = cmdProbe.sending(cmdOe, cmdOut);
        if (cmdSending) sawCmd = true;
        final datDriving = (datOe.value.toInt() & 1) == 1;
        if (datDriving) sawDat = true;
        if (sawCmd &&
            !cmdSending &&
            !sawDat &&
            sdClk.value.toInt() == 0 &&
            ri < resp.length) {
          cmdIn.inject(resp[ri]);
          ri++;
        }
        final c = sdClk.value.toInt();
        if (prevClk == 0 && c == 1) {
          sdRiseCount++;
          if (ri == resp.length && responseEndRise < 0) {
            responseEndRise = sdRiseCount;
          }
          if (datDriving) {
            if (writeStartRise < 0) writeStartRise = sdRiseCount;
            captured.add(datOut.value.toInt() & 1);
          }
        }
        prevClk = c;
        if (sawDat &&
            !datDriving &&
            sdClk.value.toInt() == 0 &&
            si < statusBusy.length) {
          datIn.inject(statusBusy[si]);
          si++;
        }
        if (irq.value.toInt() == 1) break; // data-done (after busy)
      }

      expect(captured.length, greaterThanOrEqualTo(expected.length));
      expect(captured.sublist(0, expected.length), equals(expected));
      expect(responseEndRise, greaterThan(0));
      expect(writeStartRise, greaterThan(responseEndRise));
      expect(writeStartRise - responseEndRise, greaterThanOrEqualTo(2));
      expect(si, equals(statusBusy.length)); // token + busy consumed
      final status = await busRead(_intStatus);
      expect(status & 0x02, equals(0x02)); // data-done
      expect(status & 0x20, equals(0)); // no write error (status accepted)
      await Simulator.endSimulation();
    });

    test('every DAT line is released outside a write, DAT3 included', () async {
      await setUpDut();
      await busWrite(_intEnable, 0x11);
      for (var i = 0; i < 20; i++) {
        await clk.nextPosedge;
        expect(datOe.value.toInt(), equals(0));
      }
      final diag = await busRead(_diag);
      expect((diag >> 16) & 0xF, equals(0));
      expect(diag & 0x2, equals(0), reason: 'CMD is released at rest');
      expect(top.output('sd_diag').value.toInt() & 0xF0000, equals(0));
      // CMD0 leaves the DAT lines released through the whole command.
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 0);
      for (var i = 0; i < 600; i++) {
        await clk.nextPosedge;
        expect(datOe.value.toInt(), equals(0));
      }
      await Simulator.endSimulation();
    });

    test('the DAT lines stay released in reset and once enabled', () async {
      await setUpDut();
      reset.inject(1);
      await clk.nextPosedge;
      await clk.nextPosedge;
      expect(datOe.value.toInt(), equals(0));
      reset.inject(0);
      await clk.nextPosedge;
      expect(datOe.value.toInt(), equals(0));
      await busWrite(_ctrl, 0x1);
      expect(datOe.value.toInt(), equals(0));
      await busWrite(_ctrl, 0x0);
      expect(datOe.value.toInt(), equals(0));
      await Simulator.endSimulation();
    });

    Future<void> startWrite1Bit() async {
      await busWrite(_blkSize, 4);
      await busWrite(_intEnable, 0x32);
      await busWrite(_data, 0x11223344);
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 24 | (1 << 6) | (1 << 8));
      datIn.inject(1);
      final resp = _resp48(0);
      var sawCmd = false, ri = 0;
      for (var i = 0; i < 4000; i++) {
        await clk.nextPosedge;
        final cmdSending = cmdProbe.sending(cmdOe, cmdOut);
        if (cmdSending) sawCmd = true;
        if (sawCmd &&
            !cmdSending &&
            sdClk.value.toInt() == 0 &&
            ri < resp.length) {
          cmdIn.inject(resp[ri]);
          ri++;
        }
        if ((datOe.value.toInt() & 1) == 1) return;
      }
      fail('the write never drove DAT0');
    }

    test(
      'a 1-bit write drives DAT0 only and keeps DAT1 to DAT3 released',
      () async {
        await setUpDut();
        await startWrite1Bit();
        var driven = 0;
        for (var i = 0; i < 400; i++) {
          await clk.nextPosedge;
          final oe = datOe.value.toInt();
          expect(oe & 0xE, equals(0), reason: 'DAT1 to DAT3 stay released');
          if (oe & 1 == 1) driven++;
        }
        expect(driven, greaterThan(40));
        await Simulator.endSimulation();
      },
    );

    test('clearing enable in a write releases the DAT pads', () async {
      await setUpDut();
      await startWrite1Bit();
      await busWrite(_ctrl, 0x0);
      for (var i = 0; i < 20; i++) {
        await clk.nextPosedge;
        expect(datOe.value.toInt() & 0x7, equals(0));
        expect(cmdOe.value.toInt(), equals(0), reason: 'CMD at rest');
      }
      final status = await busRead(_intStatus);
      expect(status & 0x22, equals(0x22)); // write error and data-done
      expect((await busRead(_status)) & 0x100, equals(0)); // not busy
      await Simulator.endSimulation();
    });

    test('a DAT reset in a write releases the DAT pads', () async {
      await setUpDut();
      await startWrite1Bit();
      await busWrite(_ctrl, 0x201);
      for (var i = 0; i < 20; i++) {
        await clk.nextPosedge;
        expect(datOe.value.toInt(), equals(0));
        expect(cmdOe.value.toInt(), equals(0), reason: 'CMD at rest');
      }
      await Simulator.endSimulation();
    });

    test(
      'a rejected CRC-status token raises the write-error interrupt',
      () async {
        await setUpDut();

        const word = 0x11223344;
        await busWrite(_blkSize, 4);
        // irq on data-done only. A rejected block has no busy, so data-done
        // comes right after the token.
        await busWrite(_intEnable, 0x02);
        await busWrite(_data, word);
        await busWrite(_cmdArg, 0);
        await busWrite(_cmd, 24 | (1 << 6) | (1 << 8)); // write

        datIn.inject(1);
        final resp = _resp48(0);
        // Card CRC-status token 101 (not 010 = accepted), then DAT0 high.
        const statusBusy = [0, 1, 0, 1];

        var sawCmd = false, sawDat = false, ri = 0, si = 0;
        for (var i = 0; i < 8000; i++) {
          await clk.nextPosedge;
          final cmdSending = cmdProbe.sending(cmdOe, cmdOut);
          if (cmdSending) sawCmd = true;
          final datDriving = (datOe.value.toInt() & 1) == 1;
          if (datDriving) sawDat = true;
          if (sawCmd &&
              !cmdSending &&
              !sawDat &&
              sdClk.value.toInt() == 0 &&
              ri < resp.length) {
            cmdIn.inject(resp[ri]);
            ri++;
          }
          if (sawDat &&
              !datDriving &&
              sdClk.value.toInt() == 0 &&
              si < statusBusy.length) {
            datIn.inject(statusBusy[si]);
            si++;
          }
          if (irq.value.toInt() == 1) break;
        }

        expect(si, equals(statusBusy.length));
        final status = await busRead(_intStatus);
        expect(status & 0x20, equals(0x20)); // write error flagged
        for (var i = 0; i < 100; i++) {
          await clk.nextPosedge;
          expect(cmdOe.value.toInt(), equals(0), reason: 'CMD at rest');
        }
        await Simulator.endSimulation();
      },
    );

    test('reads a 4-bit-wide block with per-lane CRC16', () async {
      await setUpDut();

      const word = 0xC3A5F00F;
      await busWrite(_blkSize, 4);
      await busWrite(_intEnable, 0x12);
      await busWrite(_ctrl, 0x01 | (1 << 4)); // enable + 4-bit width
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));

      final resp = _resp48(0);
      final stream = _fourBitStream(word);
      final total = resp.length + stream.length;

      var sawDrive = false;
      var idx = 0;
      for (var i = 0; i < 6000; i++) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        if (sawDrive && !sending && sdClk.value.toInt() == 0 && idx < total) {
          if (idx < resp.length) {
            cmdIn.inject(resp[idx]);
          } else {
            datIn.inject(stream[idx - resp.length]);
          }
          idx++;
        }
        if (irq.value.toInt() == 1) break;
      }

      final status = await busRead(_intStatus);
      expect(status & 0x02, equals(0x02)); // data-done
      expect(status & 0x08, equals(0)); // no CRC error on any lane
      expect(await busRead(_data), equals(word));
      await Simulator.endSimulation();
    });

    // Runs a 4-bit card read of [blocks] through the pads: the response, then
    // each block followed by its end bit. [risingData] puts a data group on
    // the DAT lines at the SD rising edge, for a host that samples on the
    // falling edge. Returns once the interrupt rises, or with [stopOnIrq]
    // false once every group is sent.
    Future<void> runFourBitRead({
      required List<List<int>> blocks,
      bool risingData = false,
      bool stopOnIrq = true,
    }) async {
      final resp = _resp48(0);
      final datStream = [
        for (final b in blocks) ...[...b, 0xF],
      ];
      final total = resp.length + datStream.length;
      var sawDrive = false;
      var prevSdLow = sdClk.value.toInt() == 0;
      var idx = 0;
      for (var i = 0; i < 20000; i++) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        final sdLow = sdClk.value.toInt() == 0;
        final fell = sdLow && !prevSdLow;
        final rose = !sdLow && prevSdLow;
        prevSdLow = sdLow;
        if (sawDrive && !sending && idx < total) {
          if (idx < resp.length) {
            if (fell) cmdIn.inject(resp[idx++]);
          } else if (risingData ? rose : fell) {
            datIn.inject(datStream[idx - resp.length]);
            idx++;
          }
        }
        if (idx == total && fell) datIn.inject(0xF);
        if (stopOnIrq && irq.value.toInt() == 1) break;
        if (!stopOnIrq && idx == total && fell) break;
      }
      if (stopOnIrq) {
        expect(irq.value.toInt(), equals(1), reason: 'the read must finish');
      }
      // Keep the clock running while the last group lands.
      for (var i = 0; i < 20; i++) {
        await clk.nextPosedge;
      }
    }

    for (final risingData in [false, true]) {
      final edge = risingData ? 'falling edge sample' : 'rising edge sample';
      for (final lane in risingData ? [2] : [0, 1, 2, 3]) {
        test('a CMD17 CRC bit flipped on DAT$lane raises the data-CRC-error '
            'interrupt ($edge)', () async {
          await setUpDut();
          const word = 0xC3A5F00F;
          await busWrite(_blkSize, 4);
          await busWrite(_intEnable, 0x1a);
          await busWrite(_ctrl, 0x01 | (1 << 4) | (risingData ? (1 << 8) : 0));
          await busWrite(_cmdArg, 0);
          final block = _fourBitWords([word]);
          block[9 + 3] ^= 1 << lane;
          await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
          await runFourBitRead(blocks: [block], risingData: risingData);
          final status = await busRead(_intStatus);
          expect(status & 0x08, equals(0x08));
          expect(status & 0x02, equals(0x02));
          await Simulator.endSimulation();
        });
      }
    }

    test(
      'a CMD17 data bit flipped raises the data-CRC-error interrupt',
      () async {
        await setUpDut();
        const word = 0xC3A5F00F;
        await busWrite(_blkSize, 4);
        await busWrite(_intEnable, 0x1a);
        await busWrite(_ctrl, 0x01 | (1 << 4));
        await busWrite(_cmdArg, 0);
        final block = _fourBitWords([word]);
        block[1 + 4] ^= 1 << 2;
        await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
        await runFourBitRead(blocks: [block]);
        final status = await busRead(_intStatus);
        expect(status & 0x08, equals(0x08));
        await Simulator.endSimulation();
      },
    );

    test('a CMD17 block with a good CRC16 on every lane leaves the error bit '
        'clear', () async {
      await setUpDut();
      await busWrite(_blkSize, 4);
      await busWrite(_intEnable, 0x1a);
      await busWrite(_ctrl, 0x01 | (1 << 4));
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
      await runFourBitRead(
        blocks: [
          _fourBitWords([0xC3A5F00F]),
        ],
      );
      final status = await busRead(_intStatus);
      expect(status & 0x0A, equals(0x02));
      await Simulator.endSimulation();
    });

    for (final risingData in [false, true]) {
      test('CMD18 with a bad first block and a good second block latches the '
          'error and clears it (${risingData ? 'falling' : 'rising'} edge '
          'sample)', () async {
        await setUpDut();
        const w1 = 0x11223344;
        const w2 = 0x55667788;
        await busWrite(_blkSize, 4);
        await busWrite(_blkCount, 2);
        await busWrite(_intEnable, 0x02);
        await busWrite(_ctrl, 0x01 | (1 << 4) | (risingData ? (1 << 8) : 0));
        await busWrite(_cmdArg, 0);
        final bad = _fourBitWords([w1]);
        bad[9 + 7] ^= 1 << 1;
        await busWrite(_cmd, 18 | (1 << 6) | (1 << 8) | (1 << 9));
        await runFourBitRead(
          blocks: [
            bad,
            _fourBitWords([w2]),
          ],
          risingData: risingData,
        );
        var status = await busRead(_intStatus);
        expect(status & 0x08, equals(0x08), reason: 'bad block 1 latches');
        expect(status & 0x02, equals(0x02), reason: 'block 2 completes');
        expect(await busRead(_data), equals(w1));
        expect(await busRead(_data), equals(w2));
        await busWrite(_intStatus, 0x08);
        status = await busRead(_intStatus);
        expect(status & 0x08, equals(0), reason: 'the clear takes the bit');
        await Simulator.endSimulation();
      });
    }

    for (final risingData in [false, true]) {
      test(
        'CMD18 data-CRC-error cleared during block 2 stays clear after a '
        'good block 2 (${risingData ? 'falling' : 'rising'} edge sample)',
        () async {
          await setUpDut();
          await busWrite(_blkSize, 4);
          await busWrite(_blkCount, 2);
          await busWrite(_intEnable, 0x08);
          await busWrite(_ctrl, 0x01 | (1 << 4) | (risingData ? (1 << 8) : 0));
          await busWrite(_cmdArg, 0);
          final bad = _fourBitWords([0x11223344]);
          bad[9 + 7] ^= 1 << 1;
          await busWrite(_cmd, 18 | (1 << 6) | (1 << 8) | (1 << 9));
          final card = runFourBitRead(
            blocks: [
              bad,
              _fourBitWords([0x55667788]),
            ],
            risingData: risingData,
            stopOnIrq: false,
          );
          for (var i = 0; i < 20000 && irq.value.toInt() == 0; i++) {
            await clk.nextPosedge;
          }
          expect(irq.value.toInt(), equals(1), reason: 'block 1 raises INT[3]');
          await busWrite(_intStatus, 0x08);
          await card;
          final status = await busRead(_intStatus);
          expect(
            status & 0x08,
            equals(0),
            reason: 'a good block 2 stays clean',
          );
          expect(status & 0x02, equals(0x02), reason: 'data-done');
          await Simulator.endSimulation();
        },
      );
    }

    test('CMD18 with a good first block and a bad second block flags only '
        'the second', () async {
      await setUpDut();
      await busWrite(_blkSize, 4);
      await busWrite(_blkCount, 2);
      await busWrite(_intEnable, 0x02);
      await busWrite(_ctrl, 0x01 | (1 << 4));
      await busWrite(_cmdArg, 0);
      final bad = _fourBitWords([0x55667788]);
      bad[9 + 2] ^= 1 << 3;
      await busWrite(_cmd, 18 | (1 << 6) | (1 << 8) | (1 << 9));
      await runFourBitRead(
        blocks: [
          _fourBitWords([0x11223344]),
          bad,
        ],
      );
      final status = await busRead(_intStatus);
      expect(status & 0x0A, equals(0x0A));
      await Simulator.endSimulation();
    });

    test('writes a 4-bit-wide block with a correct per-lane CRC16', () async {
      await setUpDut();

      const word = 0x0FF0A55A;
      await busWrite(_blkSize, 4);
      await busWrite(_intEnable, 0x12);
      await busWrite(_ctrl, 0x01 | (1 << 4)); // enable + 4-bit width
      await busWrite(_data, word);
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 24 | (1 << 6) | (1 << 8)); // write
      datIn.inject(1); // DAT0 idles high until the status token

      final resp = _resp48(0);
      final expected = _fourBitStream(word); // start + data + CRC, end excluded
      const statusBusy = [
        0,
        0,
        1,
        0,
        1,
        0,
        1,
      ]; // status token on DAT0, then busy

      var sawCmd = false, sawDat = false, ri = 0, si = 0;
      final captured = <int>[];
      var prevClk = sdClk.value.toInt();
      for (var i = 0; i < 8000; i++) {
        await clk.nextPosedge;
        final cmdSending = cmdProbe.sending(cmdOe, cmdOut);
        if (cmdSending) sawCmd = true;
        final datDriving = (datOe.value.toInt() & 1) == 1;
        if (datDriving) sawDat = true;
        if (sawCmd &&
            !cmdSending &&
            !sawDat &&
            sdClk.value.toInt() == 0 &&
            ri < resp.length) {
          cmdIn.inject(resp[ri]);
          ri++;
        }
        final c = sdClk.value.toInt();
        if (prevClk == 0 && c == 1 && datDriving) {
          captured.add(datOut.value.toInt() & 0xF);
        }
        prevClk = c;
        if (sawDat &&
            !datDriving &&
            sdClk.value.toInt() == 0 &&
            si < statusBusy.length) {
          datIn.inject(statusBusy[si]);
          si++;
        }
        if (irq.value.toInt() == 1) break;
      }

      expect(captured.length, greaterThanOrEqualTo(expected.length));
      expect(captured.sublist(0, expected.length), equals(expected));
      expect(si, equals(statusBusy.length));
      expect(await busRead(_intStatus) & 0x02, equals(0x02)); // data-done
      await Simulator.endSimulation();
    });

    test('reads a block into memory via ADMA DMA', () async {
      const word = 0xCAFEF00D;
      // Direct single-buffer DMA: ADMA_ADDR is the buffer physical address
      // (byte 0x20 = word 8), length comes from BLK_SIZE*BLK_COUNT. No
      // descriptor is fetched from memory.
      await setUpDut();
      await busWrite(_blkSize, 4);
      await busWrite(_intEnable, 0x12);
      await busWrite(_admaAddr, 0x20); // buffer address
      await busWrite(_cmdArg, 0);
      // short resp, data present, read direction, DMA.
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));

      final resp = _resp48(0);
      final dataBits = _wordBitsMsb(word);
      final datStream = [0, ...dataBits, ..._crc16(dataBits)];
      final total = resp.length + datStream.length;

      var sawDrive = false, idx = 0;
      var prevSdLow = sdClk.value.toInt() == 0;
      for (var i = 0; i < 6000; i++) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        final sdLow = sdClk.value.toInt() == 0;
        if (sawDrive && !sending && sdLow && !prevSdLow && idx < total) {
          if (idx < resp.length) {
            cmdIn.inject(resp[idx]);
          } else {
            datIn.inject(datStream[idx - resp.length]);
          }
          idx++;
        }
        prevSdLow = sdLow;
        if (irq.value.toInt() == 1) break;
      }

      final status = await busRead(_intStatus);
      expect(status & 0x02, equals(0x02)); // data-done
      expect(status & 0x08, equals(0)); // no CRC error
      // The engine stored the received word to the descriptor's buffer.
      expect(mem(8), equals(word));
      await Simulator.endSimulation();
    });

    test('writes a block from memory via ADMA DMA', () async {
      const word = 0x12345678;
      // Data word preloaded at word 8 (byte 0x20), descriptor points at it.
      await setUpDut(dmaMem: [0x20, 0x80000004, 0, 0, 0, 0, 0, 0, word]);
      await busWrite(_blkSize, 4);
      await busWrite(_intEnable, 0x12);
      await busWrite(_admaAddr, 0x20);
      await busWrite(_cmdArg, 0);
      // short resp, data present, write direction, DMA.
      await busWrite(_cmd, 24 | (1 << 6) | (1 << 8) | (1 << 10));
      datIn.inject(1); // DAT0 idles high for the status token

      final resp = _resp48(0);
      final dataBits = _wordBitsMsb(word);
      final expected = [0, ...dataBits, ..._crc16(dataBits)];
      const statusBusy = [0, 0, 1, 0, 1, 0, 1];

      var sawCmd = false, sawDat = false, ri = 0, si = 0;
      final captured = <int>[];
      var prevClk = sdClk.value.toInt();
      for (var i = 0; i < 8000; i++) {
        await clk.nextPosedge;
        final cmdSending = cmdProbe.sending(cmdOe, cmdOut);
        if (cmdSending) sawCmd = true;
        final datDriving = (datOe.value.toInt() & 1) == 1;
        if (datDriving) sawDat = true;
        if (sawCmd &&
            !cmdSending &&
            !sawDat &&
            sdClk.value.toInt() == 0 &&
            ri < resp.length) {
          cmdIn.inject(resp[ri]);
          ri++;
        }
        final c = sdClk.value.toInt();
        if (prevClk == 0 && c == 1 && datDriving) {
          captured.add(datOut.value.toInt() & 1);
        }
        prevClk = c;
        if (sawDat &&
            !datDriving &&
            sdClk.value.toInt() == 0 &&
            si < statusBusy.length) {
          datIn.inject(statusBusy[si]);
          si++;
        }
        if (irq.value.toInt() == 1) break;
      }

      // The serialized stream came straight from memory via ADMA.
      expect(captured.length, greaterThanOrEqualTo(expected.length));
      expect(captured.sublist(0, expected.length), equals(expected));
      expect(await busRead(_intStatus) & 0x02, equals(0x02)); // data-done
      await Simulator.endSimulation();
    });

    // Drives one CMD17 + ADMA read of `words` words and returns how many system
    // clocks the SD data phase took, so two ack latencies can be compared. It
    // returns after data-done.
    Future<int> timedAdmaRead(List<int> words) async {
      final resp = _resp48(0);
      // One block: a single start bit, every word's bits, then one CRC16 over
      // all of them.
      final dataBits = [for (final w in words) ..._wordBitsMsb(w)];
      final datStream = [0, ...dataBits, ..._crc16(dataBits)];
      final total = resp.length + datStream.length;

      var sawDrive = false, idx = 0, datStart = -1, datEnd = -1, cycles = 0;
      for (var i = 0; i < 40000; i++) {
        await clk.nextPosedge;
        cycles++;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        if (sawDrive && !sending && sdClk.value.toInt() == 0 && idx < total) {
          if (idx < resp.length) {
            cmdIn.inject(resp[idx]);
          } else {
            if (datStart < 0) datStart = cycles;
            datIn.inject(datStream[idx - resp.length]);
          }
          idx++;
          if (idx == total) datEnd = cycles;
        }
        if (irq.value.toInt() == 1) break;
      }
      return datEnd - datStart;
    }

    // Regression, found on an Arty S7 at 20 MHz: the receive engine used a
    // single holding register, so the SD clock stalled for the WHOLE memory
    // round-trip of every word. Card reads ran at a few KB/s. The elastic RX
    // FIFO must decouple the two, so a slow memory costs no SD bus time until
    // the FIFO fills.
    test('a slow memory does not stall the SD receive clock', () async {
      const words = [0x11111111, 0x22222222, 0x33333333, 0x44444444];

      // Descriptor: [addr=0x20, len=16 | end]; buffer is word 8 (byte 0x20).
      await setUpDut(dmaMem: [0x20, 0x80000010]);
      await busWrite(_blkSize, 16);
      await busWrite(_intEnable, 0x12);
      await busWrite(_admaAddr, 0x20);
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));
      final fastCycles = await timedAdmaRead(words);
      expect(await busRead(_intStatus) & 0x02, equals(0x02));
      for (var i = 0; i < words.length; i++) {
        expect(mem(8 + i), equals(words[i]));
      }
      await Simulator.endSimulation();
      await Simulator.reset();

      // The same transfer, but every memory beat takes 20 cycles to ack.
      await setUpDut(dmaMem: [0x20, 0x80000010], ackDelay: 20);
      await busWrite(_blkSize, 16);
      await busWrite(_intEnable, 0x12);
      await busWrite(_admaAddr, 0x20);
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));
      final slowCycles = await timedAdmaRead(words);
      expect(await busRead(_intStatus) & 0x02, equals(0x02));
      expect(await busRead(_intStatus) & 0x08, equals(0)); // no CRC error
      for (var i = 0; i < words.length; i++) {
        expect(mem(8 + i), equals(words[i]));
      }

      // The data phase must cost the same SD bus time either way. Allow a
      // couple of cycles of slack for the final drain; the pre-FIFO design
      // took hundreds of cycles longer (one full ack latency per word).
      expect(
        slowCycles,
        lessThanOrEqualTo(fastCycles + 8),
        reason: 'the SD clock stalled waiting on memory',
      );
      await Simulator.endSimulation();
    });

    // A card read must reach memory as burst requests, and data-done must come
    // only after the last write response, so the data is in memory when the
    // driver sees it.
    test(
      'the ADMA sends burst writes and ends after the last response',
      () async {
        const words = [
          0x11111111,
          0x22222222,
          0x33333333,
          0x44444444,
          0x55555555,
          0x66666666,
          0x77777777,
          0x88888888,
        ];

        await setUpDut(ackDelay: 20);
        await busWrite(_blkSize, 32);
        await busWrite(_intEnable, 0x12);
        await busWrite(_admaAddr, 0x20);
        await busWrite(_cmdArg, 0);
        await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));

        final w = sdio.dmaPort.waist;
        bool hi(Logic l) => l.value.isValid && l.value.toBool();
        final lens = <int>[];
        var cycle = 0, lastResp = -1, doneAt = -1;
        final sub = clk.negedge.listen((_) {
          cycle++;
          if (hi(w.reqValid) && hi(w.reqReady) && hi(w.reqWrite)) {
            lens.add(w.reqLen.value.toInt());
          }
          if (hi(w.wrespValid) && hi(w.wrespReady)) lastResp = cycle;
        });

        final resp = _resp48(0);
        final dataBits = [for (final w in words) ..._wordBitsMsb(w)];
        final datStream = [0, ...dataBits, ..._crc16(dataBits)];
        final total = resp.length + datStream.length;

        var sawDrive = false, idx = 0;
        var prevSdLow = sdClk.value.toInt() == 0;
        for (var i = 0; i < 200000; i++) {
          await clk.nextPosedge;
          final sending = cmdProbe.sending(cmdOe, cmdOut);
          if (sending) sawDrive = true;
          final sdLow = sdClk.value.toInt() == 0;
          if (sawDrive && !sending && sdLow && !prevSdLow && idx < total) {
            if (idx < resp.length) {
              cmdIn.inject(resp[idx]);
            } else {
              datIn.inject(datStream[idx - resp.length]);
            }
            idx++;
          }
          prevSdLow = sdLow;
          if (irq.value.toInt() == 1) {
            doneAt = cycle;
            break;
          }
        }
        await sub.cancel();

        expect(await busRead(_intStatus) & 0x02, equals(0x02)); // data-done
        for (var i = 0; i < words.length; i++) {
          expect(mem(8 + i), equals(words[i]));
        }
        expect(
          lens.fold<int>(0, (a, l) => a + l + 1),
          words.length,
          reason: 'every word goes out once',
        );
        expect(
          lens.length,
          lessThan(words.length),
          reason: 'requests carry bursts, not one word each',
        );
        expect(lens.where((l) => l > 0), isNotEmpty);
        expect(lastResp, greaterThan(0));
        expect(
          doneAt,
          greaterThan(lastResp),
          reason: 'data-done came before the last write response',
        );
        await Simulator.endSimulation();
      },
    );

    // Byte stability under backpressure. A memory far slower than the SD fill
    // rate keeps the RX FIFO pressed against full for the whole block, which is
    // exactly the regime where an unguarded push wraps the write pointer over
    // unread entries and the transfer returns a mix of old and new words. Every
    // word must come back exactly once, in order, with no overrun reported.
    for (final depth in [2, 4, 8, 32]) {
      test('an ADMA read is byte-stable when a $depth-word FIFO is pressed '
          'full', () async {
        // 11 distinct words through the FIFO, memory acking far slower than
        // the SD side fills, so the FIFO sits at its limit for most of the block.
        final words = [for (var i = 0; i < 11; i++) 0x1000_0000 + i * 0x11111];

        // Descriptor at word 0/1; the buffer is word 5 (byte 0x14), so 11 words
        // land in 5..15 without running off the 16-word model.
        await setUpDut(
          dmaMem: [0x14, 0x80000000 | (11 * 4)],
          ackDelay: 150,
          fifoDepth: depth,
        );
        await busWrite(_blkSize, words.length * 4);
        await busWrite(_intEnable, 0x12);
        await busWrite(_admaAddr, 0x14);
        await busWrite(_cmdArg, 0);
        await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));

        final resp = _resp48(0);
        final dataBits = [for (final w in words) ..._wordBitsMsb(w)];
        final datStream = [0, ...dataBits, ..._crc16(dataBits)];
        final total = resp.length + datStream.length;

        var sawDrive = false, idx = 0;
        var prevSdLow = sdClk.value.toInt() == 0;
        for (var i = 0; i < 200000; i++) {
          await clk.nextPosedge;
          final sending = cmdProbe.sending(cmdOe, cmdOut);
          if (sending) sawDrive = true;
          final sdLow = sdClk.value.toInt() == 0;
          if (sawDrive && !sending && sdLow && !prevSdLow && idx < total) {
            if (idx < resp.length) {
              cmdIn.inject(resp[idx]);
            } else {
              datIn.inject(datStream[idx - resp.length]);
            }
            idx++;
          }
          prevSdLow = sdLow;
          if (irq.value.toInt() == 1) break;
        }

        final status = await busRead(_intStatus);
        expect(status & 0x02, equals(0x02)); // data-done
        expect(status & 0x08, equals(0)); // no CRC error
        expect(status & 0x40, equals(0), reason: 'RX FIFO overran');
        // Every word landed exactly once and in order. A wrapped write pointer
        // shows up here as a repeated or skipped word, not as a CRC error.
        for (var i = 0; i < words.length; i++) {
          expect(
            mem(5 + i),
            equals(words[i]),
            reason: 'word $i came back wrong',
          );
        }
        await Simulator.endSimulation();
      });
    }

    /// Runs one ADMA card-read of [words] and returns how many memory beats and
    /// full-width beats reached the memory.
    Future<({int beats, int packed})> countedAdmaRead(List<int> words) async {
      final first = memory.log.length;

      final resp = _resp48(0);
      final dataBits = [for (final w in words) ..._wordBitsMsb(w)];
      final datStream = [0, ...dataBits, ..._crc16(dataBits)];
      final total = resp.length + datStream.length;

      var sawDrive = false, idx = 0;
      var prevSdLow = sdClk.value.toInt() == 0;
      for (var i = 0; i < 200000; i++) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        final sdLow = sdClk.value.toInt() == 0;
        if (sawDrive && !sending && sdLow && !prevSdLow && idx < total) {
          if (idx < resp.length) {
            cmdIn.inject(resp[idx]);
          } else {
            datIn.inject(datStream[idx - resp.length]);
          }
          idx++;
        }
        prevSdLow = sdLow;
        if (irq.value.toInt() == 1) break;
      }
      // A Wishbone slave pads a burst to its block with beats that have no
      // byte selected, so count only the beats that write.
      final writes = memory.log
          .skip(first)
          .where((e) => e.$1 && e.$4 != 0)
          .toList();
      return (
        beats: writes.length,
        packed: writes.where((e) => e.$4 == 0xFF).length,
      );
    }

    // The ADMA drove one 32-bit half of every 64-bit beat and masked the other
    // with byte-enables, so a 64-bit fabric cost two round trips per 8 bytes.
    // Consecutive words must share a beat instead.
    // The 64-bit tests keep bit 63 of each beat clear: BeatMemory reads write
    // data through BigInt.toInt, which clamps a value at or above 2^63.
    test('a 64-bit ADMA read packs two words into one beat', () async {
      const words = [0x11112222, 0x33334444, 0x55556666, 0x77778888];

      // Descriptor: [addr=0x20, len=16 | end]; buffer is word 8 (byte 0x20),
      // which is 8-byte aligned so every beat can pack.
      await setUpDut(
        dmaMem: [0x20, 0x80000010],
        ackDelay: 20,
        dmaDataWidth: 64,
      );
      await busWrite(_blkSize, words.length * 4);
      await busWrite(_intEnable, 0x12);
      await busWrite(_admaAddr, 0x20);
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));

      final r = await countedAdmaRead(words);

      expect(await busRead(_intStatus) & 0x02, equals(0x02)); // data-done
      expect(await busRead(_intStatus) & 0x08, equals(0)); // no CRC error
      expect(await busRead(_intStatus) & 0x40, equals(0)); // no overrun
      for (var i = 0; i < words.length; i++) {
        expect(
          mem(8 + i),
          equals(words[i]),
          reason: 'word $i must survive the packed beat',
        );
      }
      expect(
        r.beats,
        words.length ~/ 2,
        reason: 'four words must cost two beats, not four',
      );
      expect(r.packed, r.beats, reason: 'every beat must be full width');
      await Simulator.endSimulation();
    });

    // Packing may not refuse an awkward descriptor. An 8-byte misaligned start
    // takes a half beat to get aligned, and an odd trailing word takes another,
    // so a 4-word transfer at byte 0x24 is half + packed + half.
    test(
      'a 64-bit ADMA read falls back for an unaligned start and an odd tail',
      () async {
        const words = [0x2AAA0001, 0x3BBB0002, 0x4CCC0003, 0x5DDD0004];

        // Buffer at byte 0x24 = word 9, which is NOT 8-byte aligned.
        await setUpDut(
          dmaMem: [0x24, 0x80000010],
          ackDelay: 20,
          dmaDataWidth: 64,
        );
        await busWrite(_blkSize, words.length * 4);
        await busWrite(_intEnable, 0x12);
        await busWrite(_admaAddr, 0x24);
        await busWrite(_cmdArg, 0);
        await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));

        final r = await countedAdmaRead(words);

        expect(await busRead(_intStatus) & 0x02, equals(0x02));
        expect(await busRead(_intStatus) & 0x08, equals(0));
        for (var i = 0; i < words.length; i++) {
          expect(
            mem(9 + i),
            equals(words[i]),
            reason: 'word $i must land at the unaligned target',
          );
        }
        expect(
          mem(8),
          equals(0),
          reason: 'the word before the buffer must not be touched',
        );
        expect(
          mem(13),
          equals(0),
          reason: 'the word after the buffer must not be touched',
        );
        expect(r.beats, 3, reason: 'half beat, packed beat, half beat');
        expect(r.packed, 1, reason: 'only the aligned middle pair may pack');
        await Simulator.endSimulation();
      },
    );

    // Back-to-back blocks through a packed 64-bit port: the second read must be
    // byte-stable too, so nothing survives in the pack registers or the FIFO
    // pointers across the re-arm.
    test('back-to-back 64-bit ADMA reads stay byte-stable', () async {
      const first = [0x1A2B3C4D, 0x5E6F7081, 0x12A3B4C5, 0x56E7F809];
      const second = [0x0F1E2D3C, 0x4B5A6978, 0x0796A5B4, 0x43D2E1F0];

      await setUpDut(
        dmaMem: [0x20, 0x80000010],
        ackDelay: 20,
        dmaDataWidth: 64,
      );
      const blocks = [first, second];
      for (var n = 0; n < blocks.length; n++) {
        final words = blocks[n];
        await busWrite(_blkSize, words.length * 4);
        await busWrite(_intEnable, 0x12);
        await busWrite(_admaAddr, 0x20);
        await busWrite(_cmdArg, 0);
        await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));

        final r = await countedAdmaRead(words);
        final status = await busRead(_intStatus);
        expect(status & 0x02, equals(0x02), reason: 'block $n did not finish');
        expect(
          status & 0x08,
          equals(0),
          reason: 'block $n reported a CRC error',
        );
        expect(status & 0x40, equals(0), reason: 'block $n overran the FIFO');
        expect(r.packed, 2, reason: 'block $n must still pack');
        for (var i = 0; i < words.length; i++) {
          expect(
            mem(8 + i),
            equals(words[i]),
            reason: 'block $n word $i came back wrong',
          );
        }
        await busWrite(_intStatus, status); // clear for the next block
      }
      await Simulator.endSimulation();
    });

    // A master that holds STB across the one-cycle ACK must not have its access
    // run twice. On a DATA read that pops the RX FIFO a second time and skips a
    // word, so the caller silently loses data - the same shape as a boot image
    // that reads back with holes.
    test('a held STB reads one word, not two', () async {
      const words = [0xAAAA1111, 0xBBBB2222, 0xCCCC3333];
      await setUpDut();
      await busWrite(_blkSize, words.length * 4);
      await busWrite(_intEnable, 0x12);
      await busWrite(_cmdArg, 0);
      // PIO read: data present, read direction, NO DMA, so DATA is the drain.
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));

      final resp = _resp48(0);
      final dataBits = [for (final w in words) ..._wordBitsMsb(w)];
      final datStream = [0, ...dataBits, ..._crc16(dataBits)];
      final total = resp.length + datStream.length;

      var sawDrive = false, idx = 0;
      var prevSdLow = sdClk.value.toInt() == 0;
      for (var i = 0; i < 40000; i++) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        final sdLow = sdClk.value.toInt() == 0;
        if (sawDrive && !sending && sdLow && !prevSdLow && idx < total) {
          if (idx < resp.length) {
            cmdIn.inject(resp[idx]);
          } else {
            datIn.inject(datStream[idx - resp.length]);
          }
          idx++;
        }
        prevSdLow = sdLow;
        if (irq.value.toInt() == 1) break;
      }

      // Drain with a master that lingers on STB. Every word must come back in
      // order; a double-pop shows up as the second word going missing.
      for (var i = 0; i < words.length; i++) {
        expect(
          await busReadHeld(_data, 3),
          equals(words[i]),
          reason: 'word $i lost to a re-entered bus access',
        );
      }
      await Simulator.endSimulation();
    });

    // Regression, found on the same board: the first CMD17 + ADMA read
    // completed and the second deadlocked the fabric. A word lost to the old
    // producer/consumer race left the descriptor walker waiting for a word that
    // could never arrive, with its bus request still asserted.
    test('two back-to-back ADMA reads both complete', () async {
      const first = [0xAAAA1111, 0xBBBB2222];
      const second = [0xCCCC3333, 0xDDDD4444];

      // Two descriptors, used one per command: word 0/1 -> buffer at byte 0x20,
      // word 2/3 -> buffer at byte 0x30.
      await setUpDut(dmaMem: [0x20, 0x80000008, 0x30, 0x80000008]);
      await busWrite(_blkSize, 8);
      await busWrite(_intEnable, 0x12);

      await busWrite(_admaAddr, 0x20);
      await busWrite(_cmdArg, 0);
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));
      await timedAdmaRead(first);
      expect(await busRead(_intStatus) & 0x02, equals(0x02));
      expect(mem(8), equals(first[0]));
      expect(mem(9), equals(first[1]));
      await busWrite(_intStatus, 0x3f); // clear before the second command

      // The second read must run to completion, not hang.
      await busWrite(_admaAddr, 0x30); // the second descriptor
      await busWrite(_cmdArg, 1);
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));
      await timedAdmaRead(second);
      expect(
        await busRead(_intStatus) & 0x02,
        equals(0x02),
        reason: 'the second ADMA read never finished',
      );
      expect(await busRead(_intStatus) & 0x08, equals(0)); // no CRC error
      expect(mem(12), equals(second[0]));
      expect(mem(13), equals(second[1]));
      await Simulator.endSimulation();
    });

    test('writes a multi-word block from memory via ADMA DMA', () async {
      // Two words, so the serializer must refill its byte shifter from the
      // NEXT word the ADMA fetches. A single-word block hides that step.
      const w0 = 0x12345678;
      const w1 = 0x9ABCDEF0;
      await setUpDut(dmaMem: [0x20, 0x80000008, 0, 0, 0, 0, 0, 0, w0, w1]);
      await busWrite(_blkSize, 8);
      await busWrite(_intEnable, 0x12);
      await busWrite(_admaAddr, 0x20);
      await busWrite(_cmdArg, 0);
      // short resp, data present, write direction, DMA.
      await busWrite(_cmd, 24 | (1 << 6) | (1 << 8) | (1 << 10));
      datIn.inject(1); // DAT0 idles high for the status token

      final resp = _resp48(0);
      final dataBits = [..._wordBitsMsb(w0), ..._wordBitsMsb(w1)];
      final expected = [0, ...dataBits, ..._crc16(dataBits)];
      const statusBusy = [0, 0, 1, 0, 1, 0, 1];

      var sawCmd = false, sawDat = false, ri = 0, si = 0;
      final captured = <int>[];
      var prevClk = sdClk.value.toInt();
      for (var i = 0; i < 12000; i++) {
        await clk.nextPosedge;
        final cmdSending = cmdProbe.sending(cmdOe, cmdOut);
        if (cmdSending) sawCmd = true;
        final datDriving = (datOe.value.toInt() & 1) == 1;
        if (datDriving) sawDat = true;
        if (sawCmd &&
            !cmdSending &&
            !sawDat &&
            sdClk.value.toInt() == 0 &&
            ri < resp.length) {
          cmdIn.inject(resp[ri]);
          ri++;
        }
        final c = sdClk.value.toInt();
        if (prevClk == 0 && c == 1 && datDriving) {
          captured.add(datOut.value.toInt() & 1);
        }
        prevClk = c;
        if (sawDat &&
            !datDriving &&
            sdClk.value.toInt() == 0 &&
            si < statusBusy.length) {
          datIn.inject(statusBusy[si]);
          si++;
        }
        if (irq.value.toInt() == 1) break;
      }

      expect(captured.length, greaterThanOrEqualTo(expected.length));
      expect(captured.sublist(0, expected.length), equals(expected));
      expect(await busRead(_intStatus) & 0x02, equals(0x02)); // data-done
      expect(await busRead(_intStatus) & 0x20, equals(0)); // no write error
      await Simulator.endSimulation();
    });
  });

  group('HarborSdioController UHS structural layer', () {
    tearDown(() async {
      await Simulator.reset();
    });

    const spartan7 = HarborFpgaTarget.spartan7(
      device: 's50',
      package: 'csga324',
    );
    const ecp5 = HarborFpgaTarget.ecp5(device: '85f', package: 'CABGA381');
    const hs400 = HarborSdioConfig(
      maxBusWidth: HarborSdioBusWidth.eight,
      maxSpeed: HarborSdioSpeed.hs400,
      supportsEmmc: true,
      supports1v8: true,
      maxFrequency: 200000000,
    );

    test('Spartan 7 UHS config conditions inputs with IDELAYE2', () async {
      final sdio = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig.uhs(), // SDR104
        target: spartan7,
      );
      await sdio.build();
      final sv = sdio.dumpSystemVerilog();
      expect(sv, contains('IDELAYE2')); // input-delay tuning tap
      expect(sv, isNot(contains('DELAYG'))); // no Lattice primitive
      expect(sv, isNot(contains('IDDR'))); // SDR104 is not DDR
    });

    test('the Xilinx UHS delay lines need an IDELAYCTRL', () async {
      final own = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig.uhs(),
        target: spartan7,
      );
      expect(own.ownIdelayCtrl, isTrue);
      expect(own.idelayRefMhz, isNull);
      await own.build();
      final ownSv = own.dumpSystemVerilog();
      expect(ownSv, contains('IDELAYCTRL'));
      expect(own.inputs, contains('clk200'));
      await Simulator.reset();

      final shared = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig.uhs(),
        target: spartan7,
        padIdelayCtrl: false,
      );
      expect(shared.ownIdelayCtrl, isFalse);
      expect(shared.idelayRefMhz, 200);
      await shared.build();
      final sv = shared.dumpSystemVerilog();
      expect(sv, isNot(contains('IDELAYCTRL')));
      expect(sv, contains('IODELAY_GROUP = "harbor_iodelay"'));
      expect(shared.inputs, isNot(contains('clk200')));
      expect(shared.outputs, contains(HarborIdelayCtrlUser.rstPort));
    });

    test('ECP5 UHS config conditions inputs with DELAYG', () async {
      final sdio = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig.uhs(),
        target: ecp5,
      );
      await sdio.build();
      final sv = sdio.dumpSystemVerilog();
      expect(sv, contains('DELAYG'));
      expect(sv, isNot(contains('IDELAYE2')));
    });

    test('HS400 (DDR) adds DDR input gearing', () async {
      final sdio = HarborSdioController(
        baseAddress: 0x60000000,
        config: hs400,
        target: spartan7,
      );
      await sdio.build();
      final sv = sdio.dumpSystemVerilog();
      expect(sv, contains('IDELAYE2'));
      expect(sv, contains('IDDR')); // DDR capture gearing
    });

    test('non-UHS config leaves the SDR datapath untouched', () async {
      final sdio = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig.sd(), // high speed, not UHS
        target: spartan7,
      );
      await sdio.build();
      final sv = sdio.dumpSystemVerilog();
      expect(sv, isNot(contains('IDELAYE2')));
      expect(sv, isNot(contains('IDDR')));
    });
  });

  group('HarborSdioController fabric integration', () {
    tearDown(() async {
      await Simulator.reset();
    });

    test('ownPads collapses CMD/DAT to bidirectional pads', () async {
      final sdio = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig.sd(),
        ownPads: true,
      );
      await sdio.build();

      // Bidirectional pads replace the split triplets.
      expect(sdio.tryInput('sd_cmd_in'), isNull);
      expect(sdio.tryOutput('sd_cmd_out'), isNull);
      expect(() => sdio.inOut('sd_cmd'), returnsNormally);
      expect(() => sdio.inOut('sd_dat0'), returnsNormally); // per-lane pads
      expect(() => sdio.inOut('sd_dat3'), returnsNormally);

      // The ADMA master is a Wishbone memory master interface.
      expect(() => sdio.interface('dma'), returnsNormally);

      final sv = sdio.dumpSystemVerilog();
      expect(sv, contains('inout wire sd_cmd')); // bidirectional pad
      expect(sv, contains('inout wire sd_dat0')); // per-lane pads
      expect(sv, contains('inout wire sd_dat3'));
      expect(sv, contains('dma_CYC'));
    });

    test('the default keeps the split ports', () async {
      final sdio = HarborSdioController(baseAddress: 0x60000000);
      await sdio.build();
      expect(() => sdio.output('sd_cmd_out'), returnsNormally);
      expect(() => sdio.input('sd_cmd_in'), returnsNormally);
      expect(sdio.tryInOut('sd_cmd'), isNull);
    });

    test('the ADMA master port follows the fabric kind', () async {
      for (final kind in HarborFabricKind.values) {
        final sdio = HarborSdioController(
          baseAddress: 0x60000000,
          fabricKind: kind,
          dmaDataWidth: 64,
        );
        expect(sdio.dmaPort.kind, kind);
        expect(sdio.dmaPort.waist.config.dataWidth, 64);
        expect(sdio.dmaPort.waist.config.outstanding, 4);
        expect(sdio.definitionName, contains(kind.name));
      }
    });
  });

  // The RX FIFO pop on a DATA read is gated by SEL (see rxPopCpu in
  // HarborSdioController). On a 64-bit bus DATA's own lane is the low 4
  // bytes of its 8-byte slot; the upper 4 bytes are padding. Wishbone only,
  // for the same reason as the CMD engine group above: the gate lives in
  // the register decode, not the SD protocol, so one run is enough.
  group('HarborSdioController DATA read SEL gating (64-bit bus)', () {
    tearDown(() async {
      await Simulator.reset();
    });

    test('a read of the padding lane does not pop the RX FIFO', () async {
      final sdio = HarborSdioController(
        baseAddress: 0x60000000,
        busDataWidth: 64,
      );
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset');
      final stb = Logic(name: 'stb');
      final we = Logic(name: 'we');
      final sel = Logic(name: 'sel', width: 8);
      final adr = Logic(name: 'adr', width: 12);
      final mosi = Logic(name: 'mosi', width: 64);
      final cmdIn = Logic(name: 'cmd_in');
      final datIn = Logic(name: 'dat_in', width: 4);

      sdio.input('clk').srcConnection! <= clk;
      sdio.input('reset').srcConnection! <= reset;
      sdio.input('bus_CYC').srcConnection! <= stb;
      sdio.input('bus_STB').srcConnection! <= stb;
      sdio.input('bus_WE').srcConnection! <= we;
      sdio.input('bus_ADR').srcConnection! <= adr;
      sdio.input('bus_DAT_MOSI').srcConnection! <= mosi;
      sdio.input('bus_SEL').srcConnection! <= sel;
      sdio.input('sd_cmd_in').srcConnection! <= cmdIn;
      sdio.input('sd_cd').srcConnection! <= Const(0);
      sdio.input('sd_dat_in').srcConnection! <= datIn;
      _tieDma(sdio);

      await sdio.build();

      final cmdOe = sdio.output('sd_cmd_oe');
      final cmdOut = sdio.output('sd_cmd_out');
      final cmdProbe = SdCmdProbe();
      final sdClk = sdio.output('sd_clk');
      final irq = sdio.output('interrupt');

      Future<void> busWrite(int addr, int data, {int selMask = 0xff}) async {
        adr.inject(addr);
        mosi.inject(data);
        sel.inject(selMask);
        we.inject(1);
        stb.inject(1);
        await clk.nextPosedge;
        while (sdio.output('bus_ACK').value.toInt() != 1) {
          await clk.nextPosedge;
        }
        stb.inject(0);
        we.inject(0);
        await clk.nextPosedge;
      }

      Future<int> busRead(int addr, {int selMask = 0xff}) async {
        adr.inject(addr);
        sel.inject(selMask);
        we.inject(0);
        stb.inject(1);
        await clk.nextPosedge;
        while (sdio.output('bus_ACK').value.toInt() != 1) {
          await clk.nextPosedge;
        }
        final v = sdio.output('bus_DAT_MISO').value.toInt();
        stb.inject(0);
        await clk.nextPosedge;
        return v;
      }

      reset.inject(1);
      stb.inject(0);
      we.inject(0);
      adr.inject(0);
      mosi.inject(0);
      sel.inject(0xff);
      cmdIn.inject(1);
      datIn.inject(0);
      Simulator.setMaxSimTime(400000);
      unawaited(Simulator.run());
      await clk.nextPosedge;
      await clk.nextPosedge;
      reset.inject(0);
      await clk.nextPosedge;

      const wordA = 0x11111111;
      const wordB = 0x22222222;
      // Enable, fastest clock, unmask data-done + timeout. A new CMD with
      // data present resets the RX FIFO, so both words must land from one
      // CMD17 block read (blkSize 8 = two words), not two separate reads.
      await busWrite(_clkDiv, 0);
      await busWrite(_ctrl, 0x1);
      await busWrite(_blkSize, 8);
      await busWrite(_intEnable, 0x12);
      await busWrite(_cmdArg, 0);
      // index 17, short response, data present, read direction.
      // The canned response has no valid CRC7 or index, so skip both checks.
      await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (3 << 12));

      final resp = _resp48(0);
      final dataBits = [..._wordBitsMsb(wordA), ..._wordBitsMsb(wordB)];
      final datStream = [0, ...dataBits, ..._crc16(dataBits)];
      final total = resp.length + datStream.length;

      var sawDrive = false;
      var prevSdLow = sdClk.value.toInt() == 0;
      var idx = 0;
      for (var i = 0; i < 10000; i++) {
        await clk.nextPosedge;
        final sending = cmdProbe.sending(cmdOe, cmdOut);
        if (sending) sawDrive = true;
        final sdLow = sdClk.value.toInt() == 0;
        if (sawDrive && !sending && sdLow && !prevSdLow && idx < total) {
          if (idx < resp.length) {
            cmdIn.inject(resp[idx]);
          } else {
            datIn.inject(datStream[idx - resp.length]);
          }
          idx++;
        }
        prevSdLow = sdLow;
        if (irq.value.toInt() == 1) break; // data-done
      }

      expect(
        await busRead(_intStatus) & 0x02,
        equals(0x02),
        reason: 'data-done should assert',
      );

      // The padding lane (bytes 4-7 of DATA's 8-byte slot) must not pop
      // the FIFO: both words must still come out, in order, afterward.
      await busRead(_data, selMask: 0xf0);
      expect(await busRead(_data, selMask: 0x0f), equals(wordA));
      expect(await busRead(_data, selMask: 0x0f), equals(wordB));

      await Simulator.endSimulation();
    });
  });

  for (final kind in HarborFabricKind.values) {
    _registerTests(kind);
  }
}

// The CMD-engine group above drives the register bus through raw Wishbone
// wires on purpose: those tests exercise the SD command/data FSM and DMA
// engine over the SD pins, not the register port, and bit-banging an SD
// protocol co-simulation three times (once per fabric kind) would multiply
// an already long run for no new coverage. The register port itself, byte
// selects included, is covered here instead, once per fabric kind.
void _registerTests(HarborFabricKind kind) {
  group('HarborSdioController register access (${kind.name})', () {
    late HarborSdioController sdio;
    late Logic clk, reset;
    late RegBus bus;

    // A direct Wishbone port serves a new access only after STB drops, so
    // give it one idle cycle after each access.
    Future<void> settle() async {
      if (kind == HarborFabricKind.wishbone) await clk.nextPosedge;
    }

    Future<void> wr(int addr, int data, {int? sel}) async {
      await bus.write(addr, data, sel: sel);
      await settle();
    }

    Future<int> rd(int addr) async {
      final v = await bus.read(addr);
      await settle();
      return v;
    }

    Future<void> setUpDut() async {
      sdio = HarborSdioController(baseAddress: 0x60000000, fabricKind: kind);
      clk = SimpleClockGenerator(10).clk;
      reset = Logic(name: 'reset');

      sdio.input('clk').srcConnection! <= clk;
      sdio.input('reset').srcConnection! <= reset;
      sdio.input('sd_cmd_in').srcConnection! <= Const(1);
      sdio.input('sd_cd').srcConnection! <= Const(0);
      sdio.input('sd_dat_in').srcConnection! <=
          Const(0, width: sdio.input('sd_dat_in').width);
      _tieDma(sdio);
      bus = RegBus.attach(sdio, clk);

      await sdio.build();

      reset.inject(1);
      bus.idle();
      Simulator.setMaxSimTime(200000);
      unawaited(Simulator.run());
      await clk.nextPosedge;
      await clk.nextPosedge;
      reset.inject(0);
      await clk.nextPosedge;
    }

    tearDown(() async {
      await Simulator.reset();
    });

    test(
      'CLK_DIV, CMD_ARG, BLK_SIZE, INT_ENABLE, and ADMA_ADDR are read/write',
      () async {
        await setUpDut();

        await wr(_clkDiv, 0x1234);
        expect(await rd(_clkDiv), equals(0x1234));

        await wr(_cmdArg, 0xdeadbeef);
        expect(await rd(_cmdArg), equals(0xdeadbeef));

        await wr(_blkSize, 0x0abc);
        expect(await rd(_blkSize), equals(0x0abc));

        await wr(_intEnable, 0xa5);
        expect(await rd(_intEnable), equals(0xa5));

        await wr(_admaAddr, 0x11223344);
        expect(await rd(_admaAddr), equals(0x11223344));
        await Simulator.endSimulation();
      },
    );

    test('empty card-read DATA returns zero after reset', () async {
      await setUpDut();

      // Start a card-read command without delivering any DAT bits. DATA is
      // invalid while the RX count is zero; keep the reset-era zero value
      // observable even though the FIFO payload flops are not reset.
      await wr(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9));
      expect((await rd(_status) >> 9) & 1, equals(0));
      expect(await rd(_data), equals(0));

      await Simulator.endSimulation();
    });

    test('a write with no byte selected changes nothing', () async {
      await setUpDut();

      await wr(_clkDiv, 0x1234);
      await wr(_cmdArg, 0x55667788);

      await wr(_clkDiv, 0xffff, sel: 0x0);
      await wr(_cmdArg, 0xffffffff, sel: 0x0);
      // A CMD write with no byte selected must not start a command: busy
      // (STATUS bit 8) must never assert.
      await wr(_cmd, 17 | (1 << 6), sel: 0x0);

      expect(await rd(_clkDiv), equals(0x1234));
      expect(await rd(_cmdArg), equals(0x55667788));
      expect((await rd(_status) >> 8) & 1, equals(0));
      await Simulator.endSimulation();
    });
  });
}
