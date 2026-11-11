import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_spd.dart';
import 'package:test/test.dart';

/// SPD image for an MT8JTF12864HZ-1G6 (1 GB, x8 devices, one rank). It is
/// built from data sheet values and the JESD21-C Annex K byte layout. It is
/// not a dump from a real module.
final _mt8jtf12864hz = <int>[
  0x92, 0x10, 0x0B, 0x03, 0x02, 0x11, 0x00, 0x01, 0x03, 0x52, 0x01, 0x08, //
  0x0A, 0x00, 0xFC, 0x00,
  0x6E, 0x78, 0x6E, 0x30, 0x6E, 0x11, 0x18, 0x86, 0x70, 0x03, 0x3C, 0x3C, //
  0x00, 0xF0, 0x83, 0x05,
  0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, //
  0x00, 0x00, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, //
  0x0F, 0x11, 0x00, 0x00,
  ...List<int>.filled(53, 0),
  0x80, 0x2C, 0x00, 0x11, 0x20, 0x12, 0x34, 0x56, 0x78, 0x4E, 0xAE, //
  0x4D, 0x54, 0x38, 0x4A, 0x54, 0x46, 0x31, 0x32, 0x38, 0x36, 0x34, 0x48, //
  0x5A, 0x2D, 0x31, 0x47, 0x36, 0x20, 0x00, 0x00, 0x80, 0x2C,
  ...List<int>.filled(106, 0),
];

void main() {
  test('image literal has 256 bytes', () {
    expect(_mt8jtf12864hz.length, 256);
  });

  group('ddr3SpdCrc16', () {
    test('matches the CRC-16 XMODEM check value', () {
      expect(ddr3SpdCrc16('123456789'.codeUnits), 0x31C3);
    });

    test('empty input gives zero', () {
      expect(ddr3SpdCrc16(const []), 0);
    });
  });

  group('Ddr3SpdInfo.decode MT8JTF12864HZ', () {
    final info = Ddr3SpdInfo.decode(_mt8jtf12864hz);

    test('crc is good', () {
      expect(info.crcOk, isTrue);
      expect(info.crcStored, 0xAE4E);
      expect(info.crcComputed, 0xAE4E);
    });

    test('identity', () {
      expect(info.isDdr3, isTrue);
      expect(info.moduleType, Ddr3ModuleType.soDimm);
      expect(info.partNumber, 'MT8JTF12864HZ-1G6');
    });

    test('geometry', () {
      expect(info.density, DdrDensity.gb1);
      expect(info.banks, 8);
      expect(info.rowWidth, 14);
      expect(info.colWidth, 10);
      expect(info.ranks, 1);
      expect(info.deviceWidth, 8);
      expect(info.busWidth, 64);
      expect(info.eccBits, 0);
      expect(info.capacityBytes, 1 << 30);
    });

    test('voltage', () {
      expect(info.supports1v5, isTrue);
      expect(info.supports1v35, isFalse);
    });

    test('timings in ps', () {
      final t = info.timings!;
      expect(t.tCkMin, 1250);
      expect(t.tAaMin, 13750);
      expect(t.tWrMin, 15000);
      expect(t.tRcdMin, 13750);
      expect(t.tRrdMin, 6000);
      expect(t.tRpMin, 13750);
      expect(t.tRasMin, 35000);
      expect(t.tRcMin, 48750);
      expect(t.tRfcMin, 110000);
      expect(t.tWtrMin, 7500);
      expect(t.tRtpMin, 7500);
      expect(t.tFawMin, 30000);
      expect(t.casLatencies, [6, 7, 8, 9, 10, 11]);
    });

    test('timings match the 1600K speed bin from the module table', () {
      final t = info.timings!;
      expect(t.tRcdMin, Ddr3SpeedBin.s1600k.tRcd);
      expect(t.tRcMin, Ddr3SpeedBin.s1600k.tRc);
      expect(t.tRasMin, Ddr3SpeedBin.s1600k.tRas);
    });

    test('toTimings equals the table timings for the same part', () {
      for (final tCk in [1250, 1500, 1875, 2500]) {
        expect(
          info.timings!.toTimings(tCk),
          Ddr3Timings.forPart(
            Ddr3SpeedBin.s1600k,
            DdrDensity.gb1,
            tCk,
            deviceWidth: 8,
          ),
          reason: 'tCK $tCk',
        );
      }
    });

    test('toTimings picks the lowest supported CL', () {
      expect(info.timings!.toTimings(2500).cl, 6);
      expect(info.timings!.toTimings(1250).cl, 11);
    });

    test('toTimings keeps CL inside the legal tCK window', () {
      // CL 5 would meet tAA at 2750 ps but is legal only from 3000 ps.
      final t = info.timings!;
      expect(t.toTimings(2750).cl, 6);
      expect(t.toTimings(1600).cl, 10);
    });

    test('toTimings rejects a clock faster than tCKmin', () {
      expect(() => info.timings!.toTimings(1200), throwsArgumentError);
    });

    test('toTimings fails when no supported CL fits', () {
      final t = Ddr3SpdTimings(
        tCkMin: 1250,
        tAaMin: 13750,
        tWrMin: 15000,
        tRcdMin: 13750,
        tRrdMin: 6000,
        tRpMin: 13750,
        tRasMin: 35000,
        tRcMin: 48750,
        tRfcMin: 110000,
        tWtrMin: 7500,
        tRtpMin: 7500,
        tFawMin: 30000,
        casLatencies: const [6, 7],
      );
      expect(() => t.toTimings(1250), throwsArgumentError);
    });
  });

  group('Ddr3SpdInfo.decode edge cases', () {
    test('a flipped timing byte fails the crc', () {
      final bad = List<int>.of(_mt8jtf12864hz);
      bad[16] ^= 0x01;
      final info = Ddr3SpdInfo.decode(bad);
      expect(info.crcOk, isFalse);
      expect(info.crcStored, 0xAE4E);
      expect(info.crcComputed, isNot(0xAE4E));
    });

    test('a flipped crc byte fails the crc', () {
      final bad = List<int>.of(_mt8jtf12864hz);
      bad[127] ^= 0x80;
      expect(Ddr3SpdInfo.decode(bad).crcOk, isFalse);
    });

    test('a byte outside the covered range does not change the crc', () {
      final ok = List<int>.of(_mt8jtf12864hz);
      ok[120] ^= 0xFF;
      expect(Ddr3SpdInfo.decode(ok).crcOk, isTrue);
    });

    test('byte 0 bit 7 clear covers bytes 0 to 125', () {
      final img = List<int>.of(_mt8jtf12864hz);
      img[0] = 0x12;
      img[126] = 0;
      img[127] = 0;
      final crc = ddr3SpdCrc16(img.sublist(0, 126));
      img[126] = crc & 0xFF;
      img[127] = crc >> 8;
      expect(Ddr3SpdInfo.decode(img).crcOk, isTrue);
    });

    test('all zero image is not ddr3 and has no timings', () {
      final info = Ddr3SpdInfo.decode(List<int>.filled(256, 0));
      expect(info.isDdr3, isFalse);
      expect(info.timings, isNull);
      expect(info.density, isNull);
    });

    test('byte 3 codes 8 and 9 are 72b SO-UDIMM and 72b SO-RDIMM', () {
      final a = List<int>.of(_mt8jtf12864hz)..[3] = 8;
      final b = List<int>.of(_mt8jtf12864hz)..[3] = 9;
      expect(Ddr3SpdInfo.decode(a).moduleType, Ddr3ModuleType.soUdimm72);
      expect(Ddr3SpdInfo.decode(b).moduleType, Ddr3ModuleType.soRdimm72);
    });

    test('image shorter than 128 bytes throws', () {
      expect(
        () => Ddr3SpdInfo.decode(List<int>.filled(127, 0)),
        throwsFormatException,
      );
    });

    test('a 128 byte image decodes', () {
      final info = Ddr3SpdInfo.decode(_mt8jtf12864hz.sublist(0, 128));
      expect(info.crcOk, isTrue);
      expect(info.partNumber, '');
    });

    test('negative fine offset lowers the time', () {
      final img = List<int>.of(_mt8jtf12864hz);
      img[34] = 0xFE; // -2 FTB units of 2.5 ps
      final t = Ddr3SpdInfo.decode(img).timings!;
      expect(t.tCkMin, 1245);
    });
  });
}
