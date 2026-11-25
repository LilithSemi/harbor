import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/mem_target.dart';
import '../util/sd_cmd_probe.dart';

const _ctrl = 0x00;
const _clkDiv = 0x10;
const _cmd = 0x18;
const _cmdArg = 0x20;
const _resp0 = 0x28;
const _data = 0x48;
const _blkSize = 0x50;
const _intStatus = 0x60;
const _intEnable = 0x68;

/// One cell instance of the emitted SystemVerilog: its type, its parameter
/// text and the net on each port, with outer parentheses removed.
typedef _Cell = ({String type, String params, Map<String, String> ports});

/// Finds the one-line cell instances in [sv], by instance name.
Map<String, _Cell> _cells(String sv) {
  final cells = <String, _Cell>{};
  final head = RegExp(r'^(\w+)\s+(#\(.*?\)\))?\s*(\w+)\((\..*)\);\s*$');
  for (final line in sv.split('\n')) {
    final m = head.firstMatch(line.trim());
    if (m == null) continue;
    final ports = <String, String>{};
    final body = m.group(4)!;
    var i = 0;
    while (i < body.length) {
      final dot = body.indexOf('.', i);
      if (dot < 0) break;
      final open = body.indexOf('(', dot);
      final name = body.substring(dot + 1, open);
      var depth = 0;
      var j = open;
      for (; j < body.length; j++) {
        if (body[j] == '(') depth++;
        if (body[j] == ')' && --depth == 0) break;
      }
      var net = body.substring(open + 1, j).trim();
      while (net.startsWith('(') && net.endsWith(')')) {
        net = net.substring(1, net.length - 1).trim();
      }
      ports[name] = net;
      i = j + 1;
    }
    cells[m.group(3)!] = (
      type: m.group(1)!,
      params: m.group(2) ?? '',
      ports: ports,
    );
  }
  return cells;
}

/// The port connections in [cells] that use [net].
int _uses(Map<String, _Cell> cells, String net) =>
    cells.values.expand((c) => c.ports.values).where((n) => n == net).length;

const _spartan7 = HarborFpgaTarget.spartan7(device: 's50', package: 'csga324');
const _ecp5 = HarborFpgaTarget.ecp5(device: '85f', package: 'CABGA381');

Future<Map<String, _Cell>> _build(
  HarborFpgaTarget target, {
  int taps = 0,
}) async {
  final sdio = HarborSdioController(
    baseAddress: 0x60000000,
    target: target,
    ownPads: true,
    padInputDelayTaps: taps,
  );
  await sdio.build();
  return _cells(sdio.dumpSystemVerilog());
}

const _pads = ['sd_cmd', 'sd_dat0', 'sd_dat1', 'sd_dat2', 'sd_dat3'];

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('SD pad IO registers', () {
    test('Xilinx pads use ODDR, IDDR and IOBUF', () async {
      final cells = await _build(_spartan7);
      final clk = cells['sd_clk_oddr']!;
      expect(clk.type, 'ODDR');
      expect(clk.ports['Q'], 'sd_clk');
      expect(clk.ports['D1'], clk.ports['D2']);
      for (final n in _pads) {
        final oddr = cells['${n}_oddr']!;
        final iobuf = cells['${n}_iobuf']!;
        final iddr = cells['${n}_iddr']!;
        expect(oddr.type, 'ODDR', reason: n);
        expect(iobuf.type, 'IOBUF', reason: n);
        expect(iddr.type, 'IDDR', reason: n);
        expect(oddr.ports['C'], 'clk', reason: n);
        expect(oddr.ports['D1'], oddr.ports['D2'], reason: n);
        expect(iobuf.ports['I'], oddr.ports['Q'], reason: n);
        expect(_uses(cells, oddr.ports['Q']!), 2, reason: n);
        expect(iobuf.ports['IO'], n, reason: n);
        expect(iddr.ports['C'], 'clk', reason: n);
        expect(iddr.ports['D'], iobuf.ports['O'], reason: n);
        expect(_uses(cells, iobuf.ports['O']!), 2, reason: n);
        // The tristate comes from a fabric FDSE that powers up released.
        final t = cells['${n}_t_fdse']!;
        expect(t.type, 'FDSE', reason: n);
        expect(t.params, contains(".INIT(1'b1)"), reason: n);
        expect(t.ports['C'], 'clk', reason: n);
        expect(iobuf.ports['T'], t.ports['Q'], reason: n);
        expect(_uses(cells, t.ports['Q']!), 2, reason: n);
      }
      expect(cells['sd_cmd_iddr']!.ports['Q1'], 'cmd_in_q');
    });

    test('ECP5 pads use OFS1P3BX, IFS1P3BX and BB', () async {
      final cells = await _build(_ecp5);
      final clk = cells['sd_clk_ofs']!;
      expect(clk.type, 'OFS1P3DX');
      expect(clk.ports['Q'], 'sd_clk');
      for (final n in _pads) {
        final ofs = cells['${n}_ofs']!;
        final tOfs = cells['${n}_t_ofs']!;
        final bb = cells['${n}_bb']!;
        final ifs = cells['${n}_ifs']!;
        expect(ofs.type, 'OFS1P3BX', reason: n);
        expect(tOfs.type, 'OFS1P3BX', reason: n);
        expect(bb.type, 'BB', reason: n);
        expect(ifs.type, 'IFS1P3BX', reason: n);
        for (final reg in [ofs, tOfs, ifs]) {
          expect(reg.ports['SCLK'], 'clk', reason: n);
        }
        expect(bb.ports['I'], ofs.ports['Q'], reason: n);
        expect(bb.ports['T'], tOfs.ports['Q'], reason: n);
        expect(_uses(cells, ofs.ports['Q']!), 2, reason: n);
        expect(_uses(cells, tOfs.ports['Q']!), 2, reason: n);
        expect(bb.ports['B'], n, reason: n);
        expect(ifs.ports['D'], bb.ports['O'], reason: n);
        expect(_uses(cells, bb.ports['O']!), 2, reason: n);
      }
      expect(cells['sd_cmd_ifs']!.ports['Q'], 'cmd_in_q');
    });

    test('Xilinx input delay sits between IOBUF and IDDR', () async {
      final cells = await _build(_spartan7, taps: 12);
      expect(cells.values.where((c) => c.type == 'IDELAYCTRL').length, 1);
      for (final n in _pads) {
        final iobuf = cells['${n}_iobuf']!;
        final idelay = cells['${n}_idelay']!;
        expect(idelay.type, 'IDELAYE2', reason: n);
        expect(idelay.ports['IDATAIN'], iobuf.ports['O'], reason: n);
        expect(cells['${n}_iddr']!.ports['D'], idelay.ports['DATAOUT']);
      }
    });

    test('ECP5 input delay sits between BB and IFS1P3BX', () async {
      final cells = await _build(_ecp5, taps: 40);
      for (final n in _pads) {
        final delay = cells['${n}_delay']!;
        expect(delay.type, 'DELAYG', reason: n);
        expect(delay.ports['A'], cells['${n}_bb']!.ports['O'], reason: n);
        expect(cells['${n}_ifs']!.ports['D'], delay.ports['Z'], reason: n);
      }
    });

    test('no input delay without taps', () async {
      final cells = await _build(_spartan7);
      expect(cells.values.where((c) => c.type == 'IDELAYE2'), isEmpty);
      expect(cells.values.where((c) => c.type == 'IDELAYCTRL'), isEmpty);
    });

    test('input delay taps out of range throw', () {
      for (final (target, taps, pads) in [
        (_spartan7, 32, true),
        (_ecp5, 128, true),
        (_spartan7, 4, false),
      ]) {
        expect(
          () => HarborSdioController(
            baseAddress: 0x60000000,
            target: target,
            ownPads: pads,
            padInputDelayTaps: taps,
          ),
          throwsArgumentError,
        );
      }
    });

    test('iCE40 pads throw', () {
      expect(
        () => HarborSdioController(
          baseAddress: 0x60000000,
          target: const HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
          ownPads: true,
        ),
        throwsUnsupportedError,
      );
    });
  });

  group('SD pin edge timing', () {
    for (final div in [0, 1]) {
      for (final fall in [false, true]) {
        test(
          'CLK_DIV $div, CTRL[8]=${fall ? 1 : 0} reads at the pin '
          '${fall ? 'falling' : 'rising'} edge',
          () => _pinEdgeRead(div: div, sampleFall: fall),
        );
      }
    }
  });
}

/// A 48-bit short response frame that carries [payload].
List<int> _resp48(int payload) => [
  0,
  0,
  for (var i = 5; i >= 0; i--) (17 >> i) & 1,
  for (var i = 31; i >= 0; i--) (payload >> i) & 1,
  ...List.filled(7, 0),
  1,
];

List<int> _crc16(List<int> bits) {
  var c = List<int>.filled(16, 0);
  for (final b in bits) {
    final inv = b ^ c[15];
    c = [
      for (var i = 0; i < 16; i++)
        if (i == 0)
          inv
        else if (i == 5 || i == 12)
          c[i - 1] ^ inv
        else
          c[i - 1],
    ];
  }
  return [for (var i = 15; i >= 0; i--) c[i]];
}

/// One 4-bit block of [words]: start, data, per-lane CRC16, end.
List<int> _fourBitBlock(List<int> words) {
  final data = <int>[];
  for (final w in words) {
    for (var i = 0; i < 4; i++) {
      final b = (w >> (8 * i)) & 0xFF;
      data.addAll([b >> 4, b & 0xF]);
    }
  }
  final crc = [
    for (var l = 0; l < 4; l++) _crc16([for (final g in data) (g >> l) & 1]),
  ];
  return [
    0,
    ...data,
    for (var t = 0; t < 16; t++)
      [for (var l = 0; l < 4; l++) crc[l][t] << l].reduce((a, b) => a | b),
    0xF,
  ];
}

/// A line the card drives. Each value goes on the line [launch] time units
/// after a launch edge of the SD clock pin and stays until [hold] after the
/// next sample edge. Then the line carries the inverse of the next value
/// until that value goes on the line. Only the system clock edge at the pin
/// sample edge reads a value, and a sample one system clock early reads the
/// inverse of every value.
class _CardLine {
  final Logic line;
  final int mask;
  final int launch;
  final int hold;
  final List<int> _bits = [];
  var _sent = 0;
  int? _current;

  _CardLine(this.line, this.mask, this.launch, this.hold);

  bool get done =>
      _bits.isNotEmpty && _sent == _bits.length && _current == null;

  void send(List<int> bits) {
    _bits.addAll(bits);
  }

  void onLaunch() {
    if (_sent == _bits.length) return;
    final v = _bits[_sent++];
    Simulator.registerAction(Simulator.time + launch, () {
      _current = v;
      line.inject(v);
    });
  }

  void onSample() {
    if (_current == null) return;
    Simulator.registerAction(Simulator.time + hold, () {
      if (_sent == _bits.length) {
        line.inject(mask);
        _current = null;
      } else {
        line.inject(~_bits[_sent] & mask);
      }
    });
  }
}

/// Reads one 4-bit block from a card whose data is valid only around the pin
/// edge that CTRL[8] selects. The response is read at the pin rising edge.
Future<void> _pinEdgeRead({required int div, required bool sampleFall}) async {
  const words = [0xC3A5F00F, 0x12345678];
  const payload = 0x00000900;
  final sdio = HarborSdioController(baseAddress: 0x60000000);
  final top = MasterTop(
    sdio,
    iface: 'dma',
    kind: HarborFabricKind.wishbone,
    config: const HarborMemoryWaistConfig(
      addressWidth: 32,
      dataWidth: 32,
      outstanding: 4,
    ),
  );
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final stb = Logic(name: 'stb');
  final we = Logic(name: 'we');
  final adr = Logic(name: 'adr', width: 12);
  final mosi = Logic(name: 'mosi', width: 32);
  final cmdIn = Logic(name: 'cmd_in');
  final datIn = Logic(name: 'dat_in', width: 4);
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
  final memory = BeatMemory(top, clk);
  await top.build();

  final sdClk = top.output('sd_clk');
  final cmdOe = top.output('sd_cmd_oe');
  final cmdOut = top.output('sd_cmd_out');
  final irq = top.output('interrupt');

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

  // Half an SD clock is (div + 1) system clocks of 10. The value is valid
  // from 7 before the sample edge to 3 after it.
  final half = 10 * (div + 1);
  final cmd = _CardLine(cmdIn, 1, half - 7, 3);
  final dat = _CardLine(datIn, 0xF, half - 7, 3);
  sdClk.posedge.listen((_) {
    cmd.onSample();
    if (sampleFall) {
      dat.onLaunch();
    } else {
      dat.onSample();
    }
  });
  sdClk.negedge.listen((_) {
    cmd.onLaunch();
    if (sampleFall) {
      dat.onSample();
    } else {
      dat.onLaunch();
    }
  });

  reset.inject(1);
  stb.inject(0);
  we.inject(0);
  adr.inject(0);
  mosi.inject(0);
  cmdIn.inject(1);
  datIn.inject(0xF);
  memory.start();
  Simulator.setMaxSimTime(2000000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  await clk.nextPosedge;
  reset.inject(0);
  await clk.nextPosedge;

  await busWrite(_clkDiv, div);
  await busWrite(_intEnable, 0x02);
  await busWrite(_ctrl, 0x01 | (1 << 4) | ((sampleFall ? 1 : 0) << 8));
  await busWrite(_blkSize, 4 * words.length);
  await busWrite(_cmdArg, 0);
  await busWrite(_cmd, 17 | (1 << 6) | (1 << 8) | (1 << 9) | (3 << 12));

  final probe = SdCmdProbe();
  var sawDrive = false;
  var respSent = false;
  var datArmed = false;
  var clocksAfterResp = 0;
  var prevClk = 0;
  for (var i = 0; i < 40000 && irq.value.toInt() == 0; i++) {
    await clk.nextPosedge;
    final sending = probe.sending(cmdOe, cmdOut);
    if (sending) sawDrive = true;
    if (sawDrive && !sending && !respSent) {
      respSent = true;
      cmd.send(_resp48(payload));
    }
    final c = sdClk.value.toInt();
    if (cmd.done && prevClk == 0 && c == 1) clocksAfterResp++;
    if (!datArmed && clocksAfterResp == 4) {
      datArmed = true;
      dat.send(_fourBitBlock(words));
    }
    prevClk = c;
  }
  expect(irq.value.toInt(), 1, reason: 'the read must finish');
  final status = await busRead(_intStatus);
  expect(status & 0x02, 0x02, reason: 'data-done');
  expect(status & 0x08, 0, reason: 'no data CRC error');
  expect(await busRead(_resp0), payload);
  for (final w in words) {
    expect(await busRead(_data), w);
  }
  await Simulator.endSimulation();
}
