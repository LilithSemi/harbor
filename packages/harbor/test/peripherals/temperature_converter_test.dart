import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

// Reference values, rounded half up in mC.
int _xadc(int code) => (code * 503975 + 2048) ~/ 4096 - 273150;

int _sixteenths(int code) {
  final v = code.toSigned(12) * 125 + 1;
  return (v / 2).floor();
}

void main() {
  Future<void> sweep(
    HarborTemperatureSource source,
    int codes,
    int Function(int) expected,
  ) async {
    final raw = Logic(name: 'raw', width: 12);
    final conv = HarborTemperatureConverter(raw, source: source);
    await conv.build();
    for (var code = 0; code < codes; code++) {
      raw.put(code);
      expect(
        conv.milli.value.toBigInt().toSigned(32).toInt(),
        equals(expected(code)),
        reason: '${source.name} code $code',
      );
    }
  }

  test('XADC: every 12-bit code', () async {
    await sweep(HarborTemperatureSource.xilinxXadc, 4096, _xadc);
  });

  test('ECP5 DTR: every 6-bit code matches FPGA-TN-02210 Table 4.3', () async {
    expect(harborEcp5DtrCelsius, hasLength(64));
    expect(harborEcp5DtrCelsius[0], equals(-58));
    expect(harborEcp5DtrCelsius[25], equals(25));
    expect(harborEcp5DtrCelsius[63], equals(132));
    await sweep(
      HarborTemperatureSource.ecp5Dtr,
      64,
      (c) => harborEcp5DtrCelsius[c] * 1000,
    );
  });

  test('ECP5 DTR: the valid bit and bit 6 do not change the value', () async {
    final raw = Logic(name: 'raw', width: 12);
    final conv = HarborTemperatureConverter(
      raw,
      source: HarborTemperatureSource.ecp5Dtr,
    );
    await conv.build();
    raw.put(0xc0 | 30);
    expect(conv.milli.value.toInt(), equals(40000));
  });

  for (final source in [
    HarborTemperatureSource.external_,
    HarborTemperatureSource.bandgap,
  ]) {
    test('${source.name}: every signed 12-bit code in 1/16 C', () async {
      await sweep(source, 4096, _sixteenths);
    });
  }
}
