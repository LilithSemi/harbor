import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

// The Wishbone port of a HarborSram drives the core directly. Inputs change
// at the falling edge, and outputs are read at the next falling edge.
class _Dut {
  final HarborSram sram;
  final Logic clk;
  final Logic reset;
  final Map<String, Logic> drv;
  _Dut(this.sram, this.clk, this.reset, this.drv);

  static Future<_Dut> start() async {
    final sram = HarborSram(baseAddress: 0, size: 4096);
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset');
    sram.input('clk').srcConnection! <= clk;
    sram.input('reset').srcConnection! <= reset;
    final drv = <String, Logic>{};
    for (final e in sram.inputs.entries) {
      if (!e.key.startsWith('bus_')) continue;
      final l = Logic(name: 'drv_${e.key}', width: e.value.width);
      sram.input(e.key).srcConnection! <= l;
      drv[e.key.substring(4)] = l;
    }
    await sram.build();
    reset.inject(1);
    for (final l in drv.values) {
      l.inject(0);
    }
    Simulator.setMaxSimTime(1000000);
    unawaited(Simulator.run());
    final d = _Dut(sram, clk, reset, drv);
    await d.cycle(3);
    reset.inject(0);
    await d.cycle();
    return d;
  }

  Future<void> cycle([int n = 1]) async {
    for (var i = 0; i < n; i++) {
      await clk.nextNegedge;
    }
  }

  bool high(String port) {
    final v = sram.output('bus_$port').value;
    return v.isValid && v.toInt() == 1;
  }

  int get data => sram.output('bus_DAT_MISO').value.toInt();

  void drive({
    required bool on,
    bool we = false,
    int adr = 0,
    int dat = 0,
    int sel = 0xf,
    int cti = 0,
  }) {
    drv['CYC']!.inject(on ? 1 : 0);
    drv['STB']!.inject(on ? 1 : 0);
    drv['WE']!.inject(we ? 1 : 0);
    drv['ADR']!.inject(adr);
    drv['DAT_MOSI']!.inject(dat);
    drv['SEL']!.inject(sel);
    drv['CTI']!.inject(cti);
  }

  // One classic access. Returns the read data and the cycles to ACK.
  Future<(int, int)> access({
    bool we = false,
    required int adr,
    int dat = 0,
    int sel = 0xf,
  }) async {
    drive(on: true, we: we, adr: adr, dat: dat, sel: sel);
    for (var n = 1; n < 20; n++) {
      await cycle();
      expect(high('ERR'), isFalse);
      if (high('ACK')) {
        final r = we ? 0 : data;
        drive(on: false);
        await cycle();
        return (r, n);
      }
    }
    throw StateError('no ACK at $adr');
  }
}

void main() {
  tearDown(() async {
    await Simulator.endSimulation();
    await Simulator.reset();
  });

  test(
    'SEL writes change only their bytes, and ACK comes 1 cycle after STB',
    () async {
      final d = await _Dut.start();
      expect((await d.access(we: true, adr: 0x10, dat: 0x11223344)).$2, 1);
      await d.access(we: true, adr: 0x10, dat: 0x00aa0000, sel: 0x4);
      await d.access(we: true, adr: 0x10, dat: 0x000000bb, sel: 0x1);
      final (v, n) = await d.access(adr: 0x10);
      expect(v, 0x11aa33bb);
      expect(n, 1);
    },
  );

  test('a CTI 010 burst ending in 111 takes 2 cycles a beat', () async {
    final d = await _Dut.start();
    final words = [0x01020304, 0x05060708, 0x090a0b0c, 0x0d0e0f10];
    for (final we in [true, false]) {
      final got = <int>[];
      final ackAt = <int>[];
      var beat = 0;
      d.drive(on: true, we: we, adr: 0x40, dat: words[0], cti: 2);
      for (var c = 1; c < 40 && beat < words.length; c++) {
        await d.cycle();
        if (!d.high('ACK')) continue;
        ackAt.add(c);
        if (!we) got.add(d.data);
        beat++;
        if (beat == words.length) {
          d.drive(on: false);
        } else {
          d.drive(
            on: true,
            we: we,
            adr: 0x40 + 4 * beat,
            dat: words[beat],
            cti: beat == words.length - 1 ? 7 : 2,
          );
        }
      }
      expect(ackAt, [1, 3, 5, 7]);
      if (!we) expect(got, words);
      await d.cycle();
    }
  });

  test(
    'no ACK while CYC is low, and the next access is not cut short',
    () async {
      final d = await _Dut.start();
      await d.access(we: true, adr: 0x20, dat: 0xcafef00d);
      d.drive(on: true, adr: 0x20);
      await d.cycle();
      // The core answers in this cycle, and then the master leaves. put
      // makes the check below see the change in this cycle.
      expect(d.high('ACK'), isTrue);
      d.drv['CYC']!.put(0);
      d.drv['STB']!.put(0);
      expect(d.high('ACK'), isFalse);
      await d.cycle();
      expect(d.high('ACK'), isFalse);
      final (v, n) = await d.access(adr: 0x20);
      expect(v, 0xcafef00d);
      expect(n, 1);
    },
  );

  test('a strobe in reset gets no ACK and writes nothing', () async {
    final d = await _Dut.start();
    await d.access(we: true, adr: 0x30, dat: 0x12345678);
    d.reset.inject(1);
    d.drive(on: true, we: true, adr: 0x30, dat: 0xdeadbeef);
    for (var i = 0; i < 4; i++) {
      await d.cycle();
      expect(d.high('ACK'), isFalse);
    }
    d.drive(on: false);
    d.reset.inject(0);
    await d.cycle();
    expect((await d.access(adr: 0x30)).$1, 0x12345678);
  });
}
