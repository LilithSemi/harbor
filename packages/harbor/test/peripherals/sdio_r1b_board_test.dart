import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/mem_target.dart';
import 'sdio_adma_bench.dart' show admaFourBitBlock;

const _ctrl = 0x00;
const _status = 0x08;
const _clkDiv = 0x10;
const _cmd = 0x18;
const _cmdArg = 0x20;
const _resp0 = 0x28;
const _blkSize = 0x50;
const _blkCount = 0x58;
const _intStatus = 0x60;
const _intEnable = 0x68;
const _admaAddr = 0x70;

const _r1 = 1 << 6;
const _r2 = 2 << 6;
const _r1b = 3 << 6;
const _noCrc = 1 << 12;
const _noIdx = 1 << 13;

List<int> _crc7(List<int> bits) {
  var c = List<int>.filled(7, 0);
  for (final b in bits) {
    final inv = b ^ c[6];
    c = [inv, c[0], c[1], c[2] ^ inv, c[3], c[4], c[5]];
  }
  return [c[6], c[5], c[4], c[3], c[2], c[1], c[0]];
}

List<int> _bitsMsb(int value, int width) => [
  for (var i = width - 1; i >= 0; i--) (value >> i) & 1,
];

int _blockWord(int block, int i) =>
    (0x5A000000 + (block << 16) + i) & 0xFFFFFFFF;

/// An SD card for the init sequence of the board driver. It samples on the
/// rising SD clock and changes its outputs after that edge. After an R1b
/// response it holds DAT0 low for 200 SD clocks, or for ever when
/// [stuck] is set. A CMD18 streams 4-bit blocks until a CMD12 stops them. A
/// released line reads high.
class _BoardCard {
  _BoardCard({this.stuck = false});

  static const busyClocks = 200;
  final bool stuck;

  int cmdLine = 1;
  int datLine = 0xF;

  var _prevClk = 0;
  final _cmdBits = <int>[];
  var _cmdActive = false;
  List<int>? _resp;
  var _respPos = 0;
  var _gap = 0;
  var _busyNext = false;
  var _busyLeft = 0;
  var _readNext = false;
  var _reading = false;
  var _nac = 0;
  var _block = 0;
  List<int> _stream = const [];
  var _streamPos = 0;
  var _app = false;

  final commands = <int>[];
  var cmdErrors = 0;
  var busyRises = 0;
  bool get busy => _busyLeft > 0;

  List<int> _short(int index, int payload) {
    final head = [0, 0, ..._bitsMsb(index, 6), ..._bitsMsb(payload, 32)];
    return [...head, ..._crc7(head.sublist(1)), 1];
  }

  List<int> _long() {
    final reg = [for (var i = 0; i < 120; i++) (i * 7 + 3) % 5 == 0 ? 1 : 0];
    return [0, 0, 1, 1, 1, 1, 1, 1, ...reg, ..._crc7(reg), 1];
  }

  // R1 card status: [12:9] current state, [8] ready for data.
  int _status(int state) => (state << 9) | 0x100;

  void _answer(int index, int arg) {
    final app = _app;
    _app = false;
    _busyNext = false;
    switch (index) {
      case 0:
        return;
      case 8:
        _resp = _short(8, arg & 0xFFF);
      case 55:
        _resp = _short(55, _status(1) | 0x20);
        _app = true;
      case 41 when app:
        _resp = [0, 0, 1, 1, 1, 1, 1, 1, ..._bitsMsb(0xC0FF8000, 32)];
        _resp = [..._resp!, 1, 1, 1, 1, 1, 1, 1, 1];
      case 6 when app:
        _resp = _short(6, _status(4) | 0x20);
      case 2 || 9:
        _resp = _long();
      case 3:
        _resp = _short(3, (0x1234 << 16) | 0x0500);
      case 7:
        _resp = _short(7, _status(3));
        _busyNext = true;
      case 18:
        _resp = _short(18, _status(4));
        _readNext = true;
      case 12:
        _reading = false;
        _readNext = false;
        _resp = _short(12, _status(5));
        _busyNext = true;
      default:
        _resp = _short(index, _status(4));
    }
    _gap = 2;
    _respPos = 0;
  }

  void step({required int sdClk, required int cmdOe, required int cmdOut}) {
    final rising = _prevClk == 0 && sdClk == 1;
    _prevClk = sdClk;
    if (!rising) return;

    final cmdBit = cmdOe == 1 ? cmdOut : 1;
    if (_cmdActive) {
      _cmdBits.add(cmdBit);
      if (_cmdBits.length == 48) {
        _cmdActive = false;
        final crc = _crc7(_cmdBits.sublist(0, 40));
        final good =
            _cmdBits[47] == 1 &&
            _cmdBits[1] == 1 &&
            [for (var i = 0; i < 7; i++) _cmdBits[40 + i]].join() == crc.join();
        if (good) {
          int field(int from, int to) => [
            for (var i = from; i < to; i++) _cmdBits[i],
          ].fold<int>(0, (a, b) => (a << 1) | b);
          final index = field(2, 8);
          commands.add(index);
          _answer(index, field(8, 40));
        } else {
          cmdErrors++;
        }
      }
    } else if (cmdBit == 0 && cmdOe == 1 && _resp == null) {
      _cmdActive = true;
      _cmdBits
        ..clear()
        ..add(0);
    }

    cmdLine = 1;
    final resp = _resp;
    if (resp != null && !_cmdActive) {
      if (_gap > 0) {
        _gap--;
      } else {
        cmdLine = resp[_respPos++];
        if (_respPos == resp.length) {
          _resp = null;
          if (_busyNext) {
            _busyNext = false;
            _busyLeft = busyClocks;
          }
          if (_readNext) {
            _readNext = false;
            _reading = true;
            _nac = 4;
            _block = 0;
            _stream = const [];
            _streamPos = 0;
          }
        }
      }
    }

    var dat = 0xF;
    if (_busyLeft > 0) {
      dat = 0xE;
      busyRises++;
      if (!stuck) _busyLeft--;
    } else if (_reading) {
      if (_nac > 0) {
        _nac--;
      } else {
        if (_streamPos == _stream.length) {
          _stream = [
            ...admaFourBitBlock([
              for (var i = 0; i < 128; i++) _blockWord(_block, i),
            ]),
            0xF,
            0xF,
            0xF,
          ];
          _streamPos = 0;
          _block++;
        }
        dat = _stream[_streamPos++];
      }
    }
    datLine = dat;
  }
}

void main() {
  group('HarborSdioController R1b on the board sequence', () {
    late HarborSdioController sdio;
    late Logic clk, reset, stb, we, adr, mosi;
    late Logic cmdIn, cmdOut, cmdOe, sdClk, datIn;
    late MasterTop top;
    late BeatMemory memory;

    Future<void> busWrite(int addr, int data) async {
      adr.inject(addr);
      mosi.inject(data);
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

    tearDown(() async {
      await Simulator.reset();
    });

    // The board build: DMA on, rising-edge sample, 5 MHz from 100 MHz.
    Future<_BoardCard> start(_BoardCard card, {int? writeBusyTimeout}) async {
      sdio = HarborSdioController(
        baseAddress: 0x60000000,
        config: const HarborSdioConfig.sd(),
        writeBusyTimeout: writeBusyTimeout,
      );
      top = MasterTop(
        sdio,
        iface: 'dma',
        kind: HarborFabricKind.wishbone,
        config: HarborMemoryWaistConfig(
          addressWidth: 32,
          dataWidth: 32,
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
      top.input('sd_cd').srcConnection! <= Const(0);
      top.input('sd_dat_in').srcConnection! <= datIn;
      memory = BeatMemory(top, clk, latency: 3);
      await top.build();
      cmdOut = top.output('sd_cmd_out');
      cmdOe = top.output('sd_cmd_oe');
      sdClk = top.output('sd_clk');

      reset.inject(1);
      stb.inject(0);
      we.inject(0);
      adr.inject(0);
      mosi.inject(0);
      cmdIn.inject(1);
      datIn.inject(0xF);
      memory.start();
      Simulator.setMaxSimTime(40000000);
      unawaited(Simulator.run());
      await clk.nextPosedge;
      await clk.nextPosedge;
      reset.inject(0);
      await clk.nextPosedge;

      clk.posedge.listen((_) {
        card.step(
          sdClk: sdClk.value.toInt(),
          cmdOe: cmdOe.value.toInt(),
          cmdOut: cmdOut.value.toInt(),
        );
        cmdIn.inject(card.cmdLine);
        datIn.inject(card.datLine);
      });

      await busWrite(_clkDiv, 9);
      await busWrite(_intEnable, 0xF7F);
      await busWrite(_ctrl, 0x1);
      return card;
    }

    // Sends one command and polls STATUS busy the way the driver does.
    // Returns INT_STATUS, and the card busy state when STATUS busy cleared.
    Future<(int, bool)> run(_BoardCard card, int cmd, {int arg = 0}) async {
      await busWrite(_intStatus, 0xFFF);
      await busWrite(_cmdArg, arg);
      await busWrite(_cmd, cmd);
      var cardBusy = false;
      for (var i = 0; i < 40000; i++) {
        if ((await busRead(_status)) & 0x100 == 0) {
          cardBusy = card.busy;
          break;
        }
        if (i == 39999) fail('STATUS busy stays set after CMD${cmd & 0x3F}');
      }
      return (await busRead(_intStatus), cardBusy);
    }

    Future<void> initToCmd3(_BoardCard card) async {
      await run(card, 0);
      expect((await run(card, 8 | _r1, arg: 0x1AA)).$1 & 0xE11, 0x01);
      expect((await run(card, 55 | _r1)).$1 & 0xE11, 0x01);
      expect(
        (await run(card, 41 | _r1 | _noCrc | _noIdx, arg: 0x40FF8000)).$1 &
            0xE11,
        0x01,
      );
      expect((await run(card, 2 | _r2)).$1 & 0xE11, 0x01);
      expect((await run(card, 3 | _r1)).$1 & 0xE11, 0x01);
      expect((await run(card, 9 | _r2, arg: 0x12340000)).$1 & 0xE11, 0x01);
    }

    test('CMD7 R1b waits for the card to release DAT0', () async {
      final card = await start(_BoardCard());
      await initToCmd3(card);
      final (ist, cardBusy) = await run(card, 7 | _r1b, arg: 0x12340000);
      expect(ist & 0xE11, 0x01, reason: 'CMD7 done without a timeout');
      expect(cardBusy, isFalse, reason: 'busy clears after the card releases');
      expect(card.busyRises, 200);
      expect(await busRead(_resp0), 0x700);
      expect(card.commands, [0, 8, 55, 41, 2, 3, 9, 7]);
      expect(card.cmdErrors, 0);
      await Simulator.endSimulation();
    });

    test('CMD12 R1b after a DMA multi-block read waits for busy end', () async {
      final card = await start(_BoardCard());
      await initToCmd3(card);
      expect((await run(card, 7 | _r1b, arg: 0x12340000)).$1 & 0xE11, 0x01);
      expect((await run(card, 55 | _r1, arg: 0x12340000)).$1 & 0xE11, 0x01);
      expect((await run(card, 6 | _r1, arg: 2)).$1 & 0xE11, 0x01);
      await busWrite(_ctrl, 0x11);
      await busWrite(_blkSize, 512);
      await busWrite(_blkCount, 2);
      await busWrite(_admaAddr, 0x1000);
      final rd = await run(card, 18 | _r1 | (1 << 8) | (1 << 9) | (1 << 10));
      // Bit 2 data-request latches on every word, so it is masked out.
      expect(rd.$1 & 0xF7B, 0x03, reason: 'read done without error');
      for (var b = 0; b < 2; b++) {
        for (final i in [0, 1, 127]) {
          expect(
            memory.readBytes(0x1000 + 512 * b + 4 * i, 4),
            _blockWord(b, i),
          );
        }
      }
      final busyBefore = card.busyRises;
      final (ist, cardBusy) = await run(card, 12 | _r1b);
      expect(ist & 0xE11, 0x01, reason: 'CMD12 done without a timeout');
      expect(cardBusy, isFalse);
      expect(card.busyRises - busyBefore, 200);
      expect(card.commands.last, 12);
      expect(card.cmdErrors, 0);
      await Simulator.endSimulation();
    });

    test('CMD7 on a card that never releases DAT0 times out', () async {
      final card = await start(_BoardCard(stuck: true), writeBusyTimeout: 300);
      await initToCmd3(card);
      final (ist, _) = await run(card, 7 | _r1b, arg: 0x12340000);
      expect(ist & 0xE11, 0x11, reason: 'the busy timeout fires');
      expect((await busRead(_status)) & 0x100, 0);
      await Simulator.endSimulation();
    });
  });
}
