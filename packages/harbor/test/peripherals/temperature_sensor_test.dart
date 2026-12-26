import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

const _ctrl = 0x00;
const _status = 0x08;
const _tempRaw = 0x10;
const _tempC = 0x18;
const _alarmHi = 0x20;
const _alarmLo = 0x28;
const _intStatus = 0x30;

int _s32(int v) => v.toSigned(32);

/// UG480: T = code * 503.975 / 4096 - 273.15, rounded half up in mC.
int _xadcMilli(int code) => (code * 503975 + 2048) ~/ 4096 - 273150;

Future<String> _sv(HarborTemperatureSensor temp) async {
  temp.input('clk').srcConnection! <= Logic(name: 'clk');
  temp.input('reset').srcConnection! <= Logic(name: 'reset');
  await temp.build();
  return SynthBuilder(temp, SystemVerilogSynthesizer()).synthesisResults
      .expand((r) => r.toSynthFileContents())
      .map((f) => f.contents)
      .join('\n');
}

void main() {
  tearDown(() async => Simulator.reset());

  group('XADC configuration parameters', () {
    // UG480 Tables 3-4 to 3-6 and 4-1: 40h AVG 256, CAVG 0. 41h SEQ 0010
    // (continuous sequence), CAL3..0 on, ALM6..0 off, OT on. 42h CD7..CD0 in
    // bits 15:8. 48h calibration and temperature. 4Ah average temperature.
    Future<Map<String, String>> params(HarborTemperatureSensor temp) async {
      final sv = await _sv(temp);
      return {
        for (final m in RegExp(
          r"\.(INIT_4[0-9A-F])\((16'h[0-9a-f]{4})\)",
        ).allMatches(sv))
          m.group(1)!: m.group(2)!,
      };
    }

    HarborTemperatureSensor xadcSensor([int hz = 0]) => HarborTemperatureSensor(
      baseAddress: 0x13000,
      source: HarborTemperatureSource.xilinxXadc,
      clockFrequency: hz,
    );

    for (final (hz, init42) in [
      (8000000, "16'h0200"),
      (25000000, "16'h0200"),
      (52000000, "16'h0200"),
      (100000000, "16'h0400"),
      (125000000, "16'h0500"),
      (250000000, "16'h0a00"),
    ]) {
      test('DCLK $hz Hz', () async {
        expect(
          await params(xadcSensor(hz)),
          equals({
            'INIT_40': "16'h3000",
            'INIT_41': "16'h2ffe",
            'INIT_42': init42,
            'INIT_48': "16'h0101",
            'INIT_4A': "16'h0100",
          }),
        );
      });
    }

    test('the SoC clock rate sets the divider before the build', () async {
      final temp = xadcSensor()..provideInputClockHz(100000000);
      expect(temp.inputClockHz, equals(100000000));
      expect((await params(temp))['INIT_42'], equals("16'h0400"));
    });

    test('the same rate from the SoC is accepted', () async {
      final temp = xadcSensor(100000000)..provideInputClockHz(100000000);
      expect((await params(temp))['INIT_42'], equals("16'h0400"));
    });

    test('a SoC rate that differs from clockFrequency is an error', () {
      expect(
        () => xadcSensor(100000000).provideInputClockHz(125000000),
        throwsArgumentError,
      );
    });

    test('a build with no clock rate is an error', () async {
      final temp = xadcSensor();
      temp.input('clk').srcConnection! <= Logic(name: 'clk');
      temp.input('reset').srcConnection! <= Logic(name: 'reset');
      await expectLater(temp.build(), throwsStateError);
    });

    test('a DCLK out of the DS181 range is an error', () {
      for (final hz in [7999999, 250000001]) {
        expect(() => xadcSensor(hz), throwsArgumentError);
        expect(() => xadcSensor().provideInputClockHz(hz), throwsArgumentError);
      }
    });
  });

  test('ECP5 DTR instance uses the yosys DTR cell ports', () async {
    final temp = HarborTemperatureSensor(
      baseAddress: 0x13000,
      source: HarborTemperatureSource.ecp5Dtr,
    );
    final sv = await _sv(temp);
    // cells_bb_ecp5.v: DTR(STARTPULSE, DTROUT7, ..., DTROUT0).
    final inst = RegExp(r'DTR\s+dtr_temp\s*\(([^;]*)\);').firstMatch(sv);
    expect(inst, isNotNull, reason: sv);
    final ports = RegExp(
      r'\.(\w+)\(',
    ).allMatches(inst!.group(1)!).map((m) => m.group(1)).toSet();
    expect(
      ports,
      equals({'STARTPULSE', for (var i = 0; i < 8; i++) 'DTROUT$i'}),
    );
  });

  group('HarborTemperatureSensor TEMP_C', () {
    late HarborTemperatureSensor temp;
    late Logic clk, reset, raw, valid;
    late RegBus bus;

    Future<void> setUpDut(HarborTemperatureSource source) async {
      temp = HarborTemperatureSensor(
        baseAddress: 0x13000,
        source: source,
        clockFrequency: 100000000,
      );
      clk = SimpleClockGenerator(10).clk;
      reset = Logic(name: 'reset');
      raw = Logic(name: 'raw', width: 12);
      valid = Logic(name: 'valid');
      temp.input('clk').srcConnection! <= clk;
      temp.input('reset').srcConnection! <= reset;
      if (source == HarborTemperatureSource.external_ ||
          source == HarborTemperatureSource.bandgap) {
        temp.input('temp_raw_in').srcConnection! <= raw;
        temp.input('temp_valid_in').srcConnection! <= valid;
      }
      bus = RegBus.attach(temp, clk);
      await temp.build();

      reset.inject(1);
      raw.inject(0);
      valid.inject(0);
      bus.idle();
      Simulator.setMaxSimTime(1000000);
      unawaited(Simulator.run());
      await clk.nextPosedge;
      await clk.nextPosedge;
    }

    Future<void> release() async {
      reset.inject(0);
      await clk.nextPosedge;
    }

    // Drives one sample on the raw input ports.
    Future<void> sample(int code) async {
      raw.inject(code);
      valid.inject(1);
      await clk.nextPosedge;
      valid.inject(0);
      await clk.nextPosedge;
      await clk.nextPosedge;
    }

    for (final source in [
      HarborTemperatureSource.external_,
      HarborTemperatureSource.bandgap,
    ]) {
      test('${source.name}: 1/16 C codes read as millidegrees', () async {
        await setUpDut(source);
        await release();
        await bus.write(_ctrl, 0x1);
        // Signed 12-bit, 0.0625 C per LSB.
        for (final (code, mc) in [
          (0x000, 0),
          (0x190, 25000), // 25 C
          (0x7ff, 127938), // 127.9375 C
          (0x001, 63), // 62.5 rounds half up
          (0xfff, -62), // -62.5 rounds half up
          (0xe70, -25000), // -25 C
          (0x800, -128000),
        ]) {
          await sample(code);
          expect(await bus.read(_tempRaw), equals(code));
          expect(
            _s32(await bus.read(_tempC)),
            equals(mc),
            reason: 'code 0x${code.toRadixString(16)}',
          );
        }
        await Simulator.endSimulation();
      });
    }

    test(
      'XADC: DRP reads on EOS of channel 0 give UG480 millidegrees',
      () async {
        await setUpDut(HarborTemperatureSource.xilinxXadc);
        final x = temp.xadc!;
        final eoc = x.output('EOC');
        final eos = x.output('EOS');
        final channel = x.output('CHANNEL');
        final xdo = x.output('DO');
        final drdy = x.output('DRDY');
        eoc.inject(0);
        eos.inject(0);
        channel.inject(0);
        xdo.inject(0xffff);
        drdy.inject(0);
        await release();
        await bus.write(_ctrl, 0x1);

        // DRP model (UG480): DEN, DADDR and DO move on the falling edge and
        // the rising edge samples them. DEN while a read waits for DRDY is a
        // protocol error. DO is only valid in the DRDY cycle. Status register
        // 00h only changes when an average is complete, with EOS.
        var status0 = 0;
        var averages = 0;
        var reads = 0;
        var errors = 0;
        var wait = 0;
        var daddr = 0;
        final sub = clk.negedge.listen((_) {
          drdy.inject(0);
          xdo.inject(0xffff);
          eoc.inject(0);
          eos.inject(0);
          if (wait > 0 && --wait == 0) {
            drdy.inject(1);
            xdo.inject(daddr == 0 ? status0 << 4 : 0x0010);
          }
          if (x.input('DEN').value.toBool()) {
            if (wait > 0 || x.input('DWE').value.toBool()) {
              errors++;
            } else {
              reads++;
              daddr = x.input('DADDR').value.toInt();
              wait = 3;
            }
          }
        });

        // One conversion: EOC with CHANNEL, and EOS on the last channel of the
        // sequence once the average is complete. [stray] gives an EOS with
        // no new temperature, which the channel filter must skip.
        Future<void> conversion(
          int ch, {
          int? average,
          bool stray = false,
        }) async {
          await clk.nextNegedge;
          channel.inject(ch);
          eoc.inject(1);
          if (stray) eos.inject(1);
          if (average != null) {
            status0 = average;
            eos.inject(1);
            averages++;
          }
          for (var i = 0; i < 8; i++) {
            await clk.nextPosedge;
          }
        }

        var last = 0;
        for (final c in [1, 2048, 2420, 2621, 0x9b6, 4095, 0]) {
          // Passes without a complete average: calibration, then temperature.
          for (var pass = 0; pass < 2; pass++) {
            await conversion(8, stray: pass == 1);
            await conversion(0);
            expect(await bus.read(_tempRaw), equals(last));
          }
          await conversion(8);
          await conversion(0, average: c);
          last = c;
          expect(await bus.read(_tempRaw), equals(c));
          expect(
            _s32(await bus.read(_tempC)),
            equals(_xadcMilli(c)),
            reason: 'code $c',
          );
        }
        await sub.cancel();
        expect(errors, equals(0));
        expect(reads, equals(averages));
        expect(_xadcMilli(0), equals(-273150));
        expect(_xadcMilli(4095), equals(230702));
        await Simulator.endSimulation();
      },
    );

    // DTR model (FPGA-TN-02210 Figure 4.2): STARTPULSE drops DTROUT7 and
    // the code is not valid. After the conversion the code settles, then
    // DTROUT7 rises.
    void setDtr(int v) {
      for (var i = 0; i < 8; i++) {
        temp.dtr!.output('DTROUT$i').inject((v >> i) & 1);
      }
    }

    Future<void> dtrConversion(int code, {int cycles = 40}) async {
      await temp.dtr!.input('STARTPULSE').nextPosedge;
      setDtr(0x15);
      for (var i = 0; i < cycles; i++) {
        await clk.nextPosedge;
      }
      setDtr(code);
      await clk.nextPosedge;
      setDtr(0x80 | code);
    }

    test('ECP5 DTR: TEMP_RAW waits for DTROUT7 after STARTPULSE', () async {
      await setUpDut(HarborTemperatureSource.ecp5Dtr);
      // A stale valid code from before reset must not latch.
      setDtr(0x80 | 63);
      final conversion = dtrConversion(30);
      await release();
      await bus.write(_ctrl, 0x1);
      // In the conversion: nothing latched yet.
      expect(await bus.read(_status) & 0x1, equals(0));
      expect(await bus.read(_tempRaw), equals(0));
      await conversion;
      for (var i = 0; i < 4; i++) {
        await clk.nextPosedge;
      }
      // Code 30 is 40 C in Table 4.3.
      expect(await bus.read(_status) & 0x1, equals(1));
      expect(await bus.read(_tempRaw), equals(0x80 | 30));
      expect(_s32(await bus.read(_tempC)), equals(40000));
      await Simulator.endSimulation();
    });

    test('HI and LO alarms fire at their thresholds', () async {
      await setUpDut(HarborTemperatureSource.external_);
      await release();
      await bus.write(_ctrl, 0x1);
      await bus.write(_alarmHi, 50000);
      await bus.write(_alarmLo, -10000 & 0xffffffff);

      // 25 C: no alarm. Bit 0 says a sample is in.
      await sample(0x190);
      expect(await bus.read(_intStatus), equals(0x1));
      expect(await bus.read(_status) & 0x2, equals(0));
      await bus.write(_intStatus, 0x7);

      // Exactly 50 C is not above the threshold.
      await sample(50 * 16);
      expect(await bus.read(_intStatus) & 0x6, equals(0));

      // 50.0625 C is above it.
      await sample(50 * 16 + 1);
      expect(await bus.read(_intStatus) & 0x6, equals(0x2));
      expect(await bus.read(_status) & 0x2, equals(0x2));
      await bus.write(_intStatus, 0x7);

      // Back to 25 C: over_temperature clears, and a clear of the
      // alarm bits now holds.
      await sample(0x190);
      expect(await bus.read(_status) & 0x2, equals(0));
      await bus.write(_intStatus, 0x7);
      expect(await bus.read(_intStatus) & 0x6, equals(0));

      // Exactly -10 C is not below LO. -10.0625 C is.
      await sample(-10 * 16 & 0xfff);
      expect(await bus.read(_intStatus) & 0x6, equals(0));
      await sample((-10 * 16 - 1) & 0xfff);
      expect(await bus.read(_intStatus) & 0x6, equals(0x4));
      await Simulator.endSimulation();
    });
  });
}
