import 'dart:async';

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_spd.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'i2c_spd_model.dart';

const _spd = HarborDdrConfig.kc705();

/// 256 bytes with a DDR3 type byte and a correct CRC over bytes 0 to 116.
List<int> _image() {
  final img = List<int>.generate(256, (i) => (i * 7 + 3) & 0xFF);
  img[0] = 0x92;
  img[2] = 0x0B;
  final crc = ddr3SpdCrc16(img.sublist(0, 117));
  img[126] = crc & 0xFF;
  img[127] = crc >> 8;
  return img;
}

/// Bit-banged open-drain master. A 1 on a `low` line pulls the bus low.
class _Master {
  final Logic clk;

  /// Clocks per bus phase.
  final int steps;
  final Logic sclLow = Logic(name: 'm_scl_low');
  final Logic sdaLow = Logic(name: 'm_sda_low');
  final Logic scl = Logic(name: 'scl');
  final Logic sda = Logic(name: 'sda');

  _Master(this.clk, this.steps) {
    scl <= ~sclLow;
  }

  Future<void> _wait() async {
    for (var i = 0; i < steps; i++) {
      await clk.nextPosedge;
    }
  }

  Future<void> _step(Logic line, int low) async {
    line.inject(low);
    await _wait();
  }

  Future<void> start() async {
    await _step(sdaLow, 0);
    await _step(sclLow, 0);
    await _step(sdaLow, 1);
    await _step(sclLow, 1);
  }

  /// One SCL pulse with a one-phase low period.
  Future<void> sclPulseShortLow() async {
    await _step(sclLow, 0);
    await _step(sclLow, 1);
    await _step(sclLow, 0);
  }

  Future<void> stop() async {
    await _step(sdaLow, 1);
    await _step(sclLow, 0);
    await _step(sdaLow, 0);
  }

  /// Sends [v] and returns true on an ACK.
  Future<bool> write(int v) async {
    for (var i = 7; i >= 0; i--) {
      await _step(sdaLow, (v >> i) & 1 == 1 ? 0 : 1);
      await _step(sclLow, 0);
      await _step(sclLow, 1);
    }
    await _step(sdaLow, 0);
    await _step(sclLow, 0);
    final ack = sda.value.toInt() == 0;
    await _step(sclLow, 1);
    return ack;
  }

  Future<int> read({required bool ack}) async {
    await _step(sdaLow, 0);
    var v = 0;
    for (var i = 0; i < 8; i++) {
      if (i > 0) await _wait();
      await _step(sclLow, 0);
      v = (v << 1) | sda.value.toInt();
      await _step(sclLow, 1);
    }
    await _step(sdaLow, ack ? 1 : 0);
    await _step(sclLow, 0);
    await _step(sclLow, 1);
    await _step(sdaLow, 0);
    return v;
  }

  /// Writes the mux control byte. Returns the address ACK.
  Future<bool> setMux(int control) async {
    await start();
    final ack = await write(_spd.spd!.muxAddr! << 1);
    if (ack) await write(control);
    await stop();
    return ack;
  }

  Future<int?> readMux() async {
    await start();
    if (!await write(_spd.spd!.muxAddr! << 1 | 1)) {
      await stop();
      return null;
    }
    final v = await read(ack: false);
    await stop();
    return v;
  }

  /// Random read of [n] bytes from [offset], or null on an address NACK.
  Future<List<int>?> readSpd(int offset, int n) async {
    final addr = _spd.spd!.i2cAddr;
    await start();
    if (!await write(addr << 1)) {
      await stop();
      return null;
    }
    await write(offset);
    await start();
    await write(addr << 1 | 1);
    final out = <int>[];
    for (var i = 0; i < n; i++) {
      out.add(await read(ack: i < n - 1));
    }
    await stop();
    return out;
  }
}

/// One clock is 10 time units. With the default 100 ns per unit a clock is
/// 1 us.
class _Bench {
  final clk = SimpleClockGenerator(10).clk;
  final muxResetN = Logic(name: 'mux_reset_n');
  late final _Master m;
  late final I2cSpdModel model;

  _Bench(
    I2cSpdMode mode, {
    I2cSpeed speed = I2cSpeed.fast,
    int steps = 1,
    int nsPerUnit = 100,
  }) {
    m = _Master(clk, steps);
    model = I2cSpdModel(
      scl: m.scl,
      sda: m.sda,
      muxResetN: muxResetN,
      image: _image(),
      muxAddr: _spd.spd!.muxAddr!,
      spdAddr: _spd.spd!.i2cAddr,
      muxChannel: _spd.spd!.muxChannel!,
      mode: mode,
      speed: speed,
      nsPerUnit: nsPerUnit,
    );
    m.sda <= ~(m.sdaLow | model.sdaLow);
    m.sclLow.put(0);
    m.sdaLow.put(0);
    muxResetN.put(1);
  }

  Future<void> run(Future<void> Function() body) async {
    Simulator.setMaxSimTime(20000000);
    final sim = Simulator.run();
    unawaited(() async {
      await clk.nextPosedge;
      await body();
      await Simulator.endSimulation();
    }());
    await sim;
  }
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  int channelBit() => 1 << _spd.spd!.muxChannel!;

  test('reads the whole SPD image through the mux', () async {
    final b = _Bench(I2cSpdMode.good);
    List<int>? got;
    await b.run(() async {
      expect(await b.m.setMux(channelBit()), isTrue);
      got = await b.m.readSpd(0, 256);
    });
    expect(got, _image());
    final info = Ddr3SpdInfo.decode(got!);
    expect(info.crcOk, isTrue);
    expect(info.isDdr3, isTrue);
  });

  test('random read from an offset and mux read back', () async {
    final b = _Bench(I2cSpdMode.good);
    List<int>? got;
    int? mux;
    await b.run(() async {
      await b.m.setMux(channelBit());
      mux = await b.m.readMux();
      got = await b.m.readSpd(0xFE, 4);
    });
    expect(mux, channelBit());
    final img = _image();
    expect(got, [img[0xFE], img[0xFF], img[0], img[1]]);
  });

  test('no ACK while the mux channel is closed', () async {
    final b = _Bench(I2cSpdMode.good);
    List<int>? closed;
    List<int>? other;
    await b.run(() async {
      closed = await b.m.readSpd(0, 1);
      await b.m.setMux(channelBit() == 1 ? 2 : 1);
      other = await b.m.readSpd(0, 1);
    });
    expect(closed, isNull);
    expect(other, isNull);
  });

  test('absent module does not ACK', () async {
    final b = _Bench(I2cSpdMode.absent);
    bool? muxAck;
    List<int>? got;
    await b.run(() async {
      muxAck = await b.m.setMux(channelBit());
      got = await b.m.readSpd(0, 1);
    });
    expect(muxAck, isTrue);
    expect(got, isNull);
  });

  test('bad CRC image fails the check', () async {
    final b = _Bench(I2cSpdMode.badCrc);
    List<int>? got;
    await b.run(() async {
      await b.m.setMux(channelBit());
      got = await b.m.readSpd(0, 128);
    });
    final info = Ddr3SpdInfo.decode(got!);
    expect(info.isDdr3, isTrue);
    expect(info.crcOk, isFalse);
  });

  test('standard mode master at 5 us per phase reads the image', () async {
    final b = _Bench(I2cSpdMode.good, speed: I2cSpeed.standard, steps: 5);
    List<int>? got;
    await b.run(() async {
      await b.m.setMux(channelBit());
      got = await b.m.readSpd(0, 4);
    });
    expect(got, _image().sublist(0, 4));
  });

  Matcher timing(String rule) =>
      throwsA(isA<I2cTimingViolation>().having((v) => v.rule, 'rule', rule));

  test('a 1 us master is too fast for standard mode', () async {
    final b = _Bench(I2cSpdMode.good, speed: I2cSpeed.standard);
    await expectLater(b.run(() => b.m.setMux(channelBit())), timing('tHD;STA'));
  });

  test('a 0.5 us master is too fast for fast mode', () async {
    final b = _Bench(I2cSpdMode.good, nsPerUnit: 50);
    await expectLater(b.run(() => b.m.setMux(channelBit())), timing('tHD;STA'));
  });

  test('tLOW in fast mode', () async {
    // 0.7 us phases: every high and setup time holds, the 1.4 us low
    // period passes, a 0.7 us low period fails.
    final b = _Bench(I2cSpdMode.good, nsPerUnit: 70);
    await b.run(() => b.m.setMux(channelBit()));
    await Simulator.reset();
    final f = _Bench(I2cSpdMode.good, nsPerUnit: 70);
    await expectLater(
      f.run(() async {
        await f.m.start();
        await f.m.sclPulseShortLow();
      }),
      timing('tLOW'),
    );
  });

  test('X on SDA from the master fails', () async {
    final b = _Bench(I2cSpdMode.good);
    await expectLater(
      b.run(() async {
        await b.m.start();
        b.m.sdaLow.inject(LogicValue.x);
        await b.clk.nextPosedge;
      }),
      timing('X on SDA'),
    );
  });

  test('mux reset closes the channel and hides the mux', () async {
    final b = _Bench(I2cSpdMode.good);
    List<int>? open;
    bool? ackInReset;
    int? muxAfter;
    List<int>? after;
    await b.run(() async {
      await b.m.setMux(channelBit());
      open = await b.m.readSpd(0, 1);
      b.muxResetN.inject(0);
      await b.clk.nextPosedge;
      ackInReset = await b.m.setMux(channelBit());
      b.muxResetN.inject(1);
      await b.clk.nextPosedge;
      muxAfter = await b.m.readMux();
      after = await b.m.readSpd(0, 1);
    });
    expect(open, [_image()[0]]);
    expect(ackInReset, isFalse);
    expect(muxAfter, 0);
    expect(after, isNull);
  });
}
