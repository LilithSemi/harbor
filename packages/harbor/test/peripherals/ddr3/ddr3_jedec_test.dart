import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:test/test.dart';

/// Speed bin rows from the JESD79-3 speed bin tables:
/// bin, tCK(avg) min ps, CL, tRCD=tRP ps, tRAS ps, tRC ps.
const _bins = <(Ddr3SpeedBin, int, int, int, int, int)>[
  (Ddr3SpeedBin.s800d, 2500, 5, 12500, 37500, 50000),
  (Ddr3SpeedBin.s800e, 2500, 6, 15000, 37500, 52500),
  (Ddr3SpeedBin.s1066e, 1875, 6, 11250, 37500, 48750),
  (Ddr3SpeedBin.s1066f, 1875, 7, 13125, 37500, 50625),
  (Ddr3SpeedBin.s1066g, 1875, 8, 15000, 37500, 52500),
  (Ddr3SpeedBin.s1333f, 1500, 7, 10500, 36000, 46500),
  (Ddr3SpeedBin.s1333g, 1500, 8, 12000, 36000, 48000),
  (Ddr3SpeedBin.s1333h, 1500, 9, 13500, 36000, 49500),
  (Ddr3SpeedBin.s1333j, 1500, 10, 15000, 36000, 51000),
  (Ddr3SpeedBin.s1600g, 1250, 8, 10000, 35000, 45000),
  (Ddr3SpeedBin.s1600h, 1250, 9, 11250, 35000, 46250),
  (Ddr3SpeedBin.s1600j, 1250, 10, 12500, 35000, 47500),
  (Ddr3SpeedBin.s1600k, 1250, 11, 13750, 35000, 48750),
];

void main() {
  group('speed bins', () {
    test('every bin is listed', () {
      expect(Ddr3SpeedBin.values.length, _bins.length);
    });

    for (final (bin, tCk, cl, tRcd, tRas, tRc) in _bins) {
      test('${bin.label} table row', () {
        expect(bin.tCkMin, tCk);
        expect(bin.cl, cl);
        expect(bin.tAa, tRcd);
        expect(bin.tRcd, tRcd);
        expect(bin.tRp, tRcd);
        expect(bin.tRas, tRas);
        expect(bin.tRc, tRc);
        expect(bin.tRc, bin.tRas + bin.tRp);
      });
    }

    test('data rates', () {
      expect(Ddr3SpeedBin.s800d.dataRate, 800);
      expect(Ddr3SpeedBin.s1066f.dataRate, 1066);
      expect(Ddr3SpeedBin.s1333h.dataRate, 1333);
      expect(Ddr3SpeedBin.s1600k.dataRate, 1600);
    });

    // Micron 204-pin DDR3 module key timing table (tRCD ns, tRC ns).
    test('module speed grades map to bins', () {
      expect(
        (Ddr3SpeedBin.s1600k.tRcd, Ddr3SpeedBin.s1600k.tRc),
        (13750, 48750),
      );
      expect(
        (Ddr3SpeedBin.s1333h.tRcd, Ddr3SpeedBin.s1333h.tRc),
        (13500, 49500),
      );
      expect(
        (Ddr3SpeedBin.s1066f.tRcd, Ddr3SpeedBin.s1066f.tRc),
        (13125, 50625),
      );
      expect((Ddr3SpeedBin.s800d.tRcd, Ddr3SpeedBin.s800d.tRc), (12500, 50000));
      expect((Ddr3SpeedBin.s800e.tRcd, Ddr3SpeedBin.s800e.tRc), (15000, 52500));
    });
  });

  group('density table', () {
    const rows = <(DdrDensity, int, int, int)>[
      (DdrDensity.mb512, 512, 90000, 1),
      (DdrDensity.gb1, 1024, 110000, 2),
      (DdrDensity.gb2, 2048, 160000, 3),
      // JESD79-3F and Micron 4Gb DDR3L Rev Q Table 58: tRFC 4Gb is 260 ns.
      (DdrDensity.gb4, 4096, 260000, 4),
      (DdrDensity.gb8, 8192, 350000, 5),
    ];
    for (final (d, mbits, tRfc, code) in rows) {
      test('${d.name} tRFC $tRfc ps', () {
        expect(d.megabits, mbits);
        expect(d.tRfc, tRfc);
        expect(d.tRfcNs, tRfc / 1000);
        expect(d.spdCode, code);
        expect(DdrDensity.fromSpdCode(code), d);
      });
    }

    test('unknown spd codes give null', () {
      expect(DdrDensity.fromSpdCode(0), isNull);
      expect(DdrDensity.fromSpdCode(6), isNull);
      expect(DdrDensity.fromSpdCode(15), isNull);
    });
  });

  group('forPart', () {
    test('1600K gb2 at 3000 ps (Arty S7 rate)', () {
      final t = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 3000);
      expect((t.tCk, t.cl, t.cwl, t.al), (3000, 5, 5, 0));
      expect(t.tRcd, 13750);
      expect(t.tRp, 13750);
      expect(t.tRas, 35000);
      expect(t.tRc, 48750);
      expect(t.tRrd, 12000);
      expect(t.tFaw, 40000);
      expect(t.tWr, 15000);
      expect(t.tRfc, 160000);
      final c = t.clocks();
      expect(c.tCk, 3000);
      expect((c.cl, c.cwl, c.al), (5, 5, 0));
      expect(c.rl, 5);
      expect(c.wl, 5);
      expect(c.tRcd, 5);
      expect(c.tRp, 5);
      expect(c.tRas, 12);
      expect(c.tRc, 17);
      expect(c.tRrd, 4);
      expect(c.tFaw, 14);
      expect(c.tWr, 5);
      expect(c.tWtr, 4);
      expect(c.tRtp, 4);
      expect(c.tRfc, 54);
      expect(c.tRefi, 2600);
    });

    test('1600K gb1 at 2500 ps (OrangeCrab rate)', () {
      final t = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb1, 2500);
      expect((t.cl, t.cwl), (6, 5));
      expect(t.tRrd, 10000);
      expect(t.tFaw, 40000);
      expect(t.tWtr, 10000);
      expect(t.tRtp, 10000);
      expect(t.tCke, 7500);
      expect(t.tXpr, 120000);
      expect(t.tXs, 120000);
      expect(t.tMod, 30000);
      expect(t.tMrd, 10000);
      expect(t.tDllk, 1280000);
      expect(t.tZqInit, 1280000);
      expect(t.tZqOper, 640000);
      expect(t.tZqCs, 160000);
      expect(t.tRefi, 7800000);
      final c = t.clocks();
      expect(c.tRcd, 6);
      expect(c.tRas, 14);
      expect(c.tRc, 20);
      expect(c.tRrd, 4);
      expect(c.tFaw, 16);
      expect(c.tWr, 6);
      expect(c.tRfc, 44);
      expect(c.tXpr, 48);
      expect(c.tXs, 48);
      expect(c.tMod, 12);
      expect(c.tMrd, 4);
      expect(c.tDllk, 512);
      expect(c.tZqInit, 512);
      expect(c.tZqOper, 256);
      expect(c.tZqCs, 64);
      expect(c.tCke, 3);
      expect(c.tRefi, 3120);
    });

    test('1600K gb4 at 2500 ps (AX7203 rate)', () {
      final t = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb4, 2500);
      expect(t.clocks().tRfc, 104);
      expect(t.tXpr, 270000);
      expect(t.clocks().tXpr, 108);
    });

    test('1600K gb2 x8 at 1250 ps', () {
      final t = Ddr3Timings.forPart(
        Ddr3SpeedBin.s1600k,
        DdrDensity.gb2,
        1250,
        deviceWidth: 8,
      );
      expect((t.cl, t.cwl), (11, 8));
      expect(t.tRrd, 6000);
      expect(t.tFaw, 30000);
      expect(t.tWtr, 7500);
      expect(t.tCke, 5000);
      expect(t.tMod, 15000);
      final c = t.clocks();
      expect(c.tRcd, 11);
      expect(c.tRas, 28);
      expect(c.tRc, 39);
      expect(c.tRrd, 5);
      expect(c.tFaw, 24);
      expect(c.tWr, 12);
      expect(c.tWtr, 6);
      expect(c.tRtp, 6);
      expect(c.tRfc, 128);
      expect(c.tXpr, 136);
      expect(c.tMod, 12);
      expect(c.tCke, 4);
      expect(c.tZqInit, 512);
      expect(c.tZqOper, 256);
      expect(c.tZqCs, 64);
      expect(c.tRefi, 6240);
    });

    test('1333H gb2 at 1500 ps', () {
      final t = Ddr3Timings.forPart(Ddr3SpeedBin.s1333h, DdrDensity.gb2, 1500);
      expect((t.cl, t.cwl), (9, 7));
      expect(t.tRrd, 7500);
      expect(t.tFaw, 45000);
      expect(t.tCke, 5625);
      expect(t.clocks().tWr, 10);
    });

    test('1066F gb1 at 1875 ps', () {
      final t = Ddr3Timings.forPart(
        Ddr3SpeedBin.s1066f,
        DdrDensity.gb1,
        1875,
        deviceWidth: 8,
      );
      expect((t.cl, t.cwl), (7, 6));
      expect(t.tRrd, 7500);
      expect(t.tFaw, 37500);
      expect(t.clocks().tWr, 8);
    });

    test('800E gb1 at 2500 ps', () {
      final t = Ddr3Timings.forPart(Ddr3SpeedBin.s800e, DdrDensity.gb1, 2500);
      expect((t.cl, t.cwl), (6, 5));
      expect(t.tRrd, 10000);
      expect(t.tFaw, 50000);
      expect(t.tCke, 7500);
    });

    test('x4 and x8 share the 1 KB page values', () {
      for (final bin in Ddr3SpeedBin.values) {
        final a = Ddr3Timings.forPart(
          bin,
          DdrDensity.gb2,
          3000,
          deviceWidth: 4,
        );
        final b = Ddr3Timings.forPart(
          bin,
          DdrDensity.gb2,
          3000,
          deviceWidth: 8,
        );
        expect(a, b);
      }
    });

    test('extended temperature halves tREFI', () {
      final t = Ddr3Timings.forPart(
        Ddr3SpeedBin.s1600k,
        DdrDensity.gb2,
        2500,
        extendedTemp: true,
      );
      expect(t.tRefi, 3900000);
    });

    test('clocks at another period', () {
      final t = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 2500);
      expect(t.clocks(5000).tRcd, 3);
    });

    test('every bin at its own tCKmin gives its label CL', () {
      expect(Ddr3SpeedBin.values.length, 13);
      for (final bin in Ddr3SpeedBin.values) {
        final t = Ddr3Timings.forPart(bin, DdrDensity.gb2, bin.tCkMin);
        expect(t.cl, bin.cl, reason: bin.label);
        expect(t.tRc, bin.tRc, reason: bin.label);
      }
    });

    test('800D gets CL5 at 2500 ps and 1333F gets CL7 at 1500 ps', () {
      expect(
        Ddr3Timings.forPart(Ddr3SpeedBin.s800d, DdrDensity.gb1, 2500).cl,
        5,
      );
      expect(
        Ddr3Timings.forPart(Ddr3SpeedBin.s1333f, DdrDensity.gb1, 1500).cl,
        7,
      );
    });

    // Micron 4Gb DDR3L Rev Q Tables 53 to 55: CL 5 needs tCK 3.0 to 3.3 ns,
    // CL 6 needs 2.5 to 3.3 ns, CL 7 and 8 need 1.875 to under 2.5 ns.
    test('off-grid tCK picks a CL inside the legal tCK window', () {
      final k = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 2750);
      expect((k.cl, k.cwl), (6, 5));
      final f = Ddr3Timings.forPart(Ddr3SpeedBin.s1066f, DdrDensity.gb2, 2750);
      expect((f.cl, f.cwl), (6, 5));
      final k16 = Ddr3Timings.forPart(
        Ddr3SpeedBin.s1600k,
        DdrDensity.gb2,
        1600,
      );
      expect((k16.cl, k16.cwl), (10, 7));
    });

    test('CL 5 is legal only from 3000 ps', () {
      expect(
        Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 3000).cl,
        5,
      );
      expect(
        Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 2999).cl,
        6,
      );
    });

    // Micron 4Gb DDR3L Rev Q Tables 53 and 54.
    test('bins with narrow CL sets', () {
      expect(Ddr3SpeedBin.s1066g.supportedCl, [5, 6, 8]);
      expect(Ddr3SpeedBin.s1333j.supportedCl, [5, 6, 8, 10]);
      expect(Ddr3SpeedBin.s1600k.supportedCl, isNull);
    });

    test('lowest legal CL helper', () {
      expect(ddr3LowestLegalCl(2750, 13750), 6);
      expect(ddr3LowestLegalCl(3000, 13750), 5);
      expect(ddr3LowestLegalCl(1250, 13750), 11);
      expect(ddr3LowestLegalCl(1250, 16000), isNull);
      expect(ddr3LowestLegalCl(1000, 13000), 14);
      expect(ddr3LowestLegalCl(3301, 13000), isNull);
      expect(ddr3LowestLegalCl(937, 13000), isNull);
      expect(ddr3LowestLegalCl(1100, 12500, const [12, 13]), 12);
      expect(ddr3LowestLegalCl(1100, 12500), 12);
      expect(ddr3LowestLegalCl(930, 11000), isNull);
      expect(ddr3LowestLegalCl(1000, 11000), 12);
      // The allowed set changes the answer: CL 7 is skipped.
      expect(ddr3LowestLegalCl(2200, 13125), 7);
      expect(ddr3LowestLegalCl(2200, 13125, const [8]), 8);
      expect(ddr3LowestLegalCl(2200, 15000, const [5, 6, 8]), 8);
    });

    test('8 Gb parts use the 2 KB page values at any width', () {
      final x8 = Ddr3Timings.forPart(
        Ddr3SpeedBin.s1600k,
        DdrDensity.gb8,
        1250,
        deviceWidth: 8,
      );
      expect(x8.tRrd, 7500);
      expect(x8.tFaw, 40000);
      final x8small = Ddr3Timings.forPart(
        Ddr3SpeedBin.s1600k,
        DdrDensity.gb4,
        1250,
        deviceWidth: 8,
      );
      expect(x8small.tRrd, 6000);
      expect(x8small.tFaw, 30000);
    });

    test('tWR has no clock minimum', () {
      final t = Ddr3Timings.derive(
        tCk: 3300,
        cl: 5,
        tRcd: 13750,
        tRp: 13750,
        tRas: 35000,
        tRc: 48750,
        tRrd: 6000,
        tFaw: 30000,
        tWr: 12000,
        tWtr: 7500,
        tRtp: 7500,
        tRfc: 160000,
        tCkeMinGrade: 1250,
      );
      expect(t.tWr, 12000);
    });

    test('rejects a clock faster than the bin', () {
      expect(
        () => Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 1249),
        throwsArgumentError,
      );
      expect(
        () => Ddr3Timings.forPart(Ddr3SpeedBin.s800d, DdrDensity.gb2, 2400),
        throwsArgumentError,
      );
    });

    test('rejects a clock slower than 3300 ps', () {
      expect(
        () => Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 3301),
        throwsArgumentError,
      );
    });

    test('power-down, self refresh and leveling times (Table 68)', () {
      final k = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 2500);
      expect(k.tXp, 7500);
      expect(k.tXpdll, 25000);
      expect(k.tCkesr, k.tCke + 2500);
      expect(k.tCksre, 12500);
      expect(k.tCksrx, 12500);
      expect(k.tWlmrd, 40 * 2500);
      expect(k.tWldqsen, 25 * 2500);
      expect(k.tWlo, 7500);
      expect(k.tWloe, 2000);
      expect(k.tAonpd, 8500);
      final c = k.clocks();
      expect((c.tXp, c.tXpdll, c.tCksre, c.tWlmrd, c.tWlo), (3, 10, 5, 40, 3));

      final fast = Ddr3Timings.forPart(
        Ddr3SpeedBin.s1600k,
        DdrDensity.gb2,
        1250,
      );
      expect(fast.tXp, 6000);
      expect(fast.tXpdll, 24000);
      expect(fast.tCksre, 10000);

      final slow = Ddr3Timings.forPart(
        Ddr3SpeedBin.s1066f,
        DdrDensity.gb2,
        1875,
      );
      expect(slow.tXp, 7500);
      expect(slow.tWlo, 9000);
      final mid = Ddr3Timings.forPart(
        Ddr3SpeedBin.s1333h,
        DdrDensity.gb2,
        1500,
      );
      expect(mid.tXp, 6000);
      expect(mid.tWlo, 9000);
    });

    test('copyWith changes one field', () {
      final a = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 2500);
      final b = a.copyWith(tXp: 9999);
      expect(b.tXp, 9999);
      expect(b.copyWith(tXp: a.tXp), a);
    });

    test('equality and hash', () {
      final a = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 2500);
      final b = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 2500);
      final c = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb4, 2500);
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(c));
    });
  });

  group('cwlForTck', () {
    test('JESD79-3 table', () {
      expect(ddr3CwlForTck(3300), 5);
      expect(ddr3CwlForTck(3000), 5);
      expect(ddr3CwlForTck(2500), 5);
      expect(ddr3CwlForTck(2499), 6);
      expect(ddr3CwlForTck(1875), 6);
      expect(ddr3CwlForTck(1874), 7);
      expect(ddr3CwlForTck(1500), 7);
      expect(ddr3CwlForTck(1499), 8);
      expect(ddr3CwlForTck(1250), 8);
      expect(ddr3CwlForTck(1249), 9);
      expect(ddr3CwlForTck(1071), 9);
      expect(ddr3CwlForTck(1070), 10);
      expect(ddr3CwlForTck(938), 10);
    });

    test('below 938 ps throws', () {
      expect(() => ddr3CwlForTck(937), throwsArgumentError);
    });
  });

  group('ddr3WrForMr', () {
    test('rounds up to a legal write recovery', () {
      const expected = {
        4: 5, 5: 5, 6: 6, 7: 7, 8: 8, 9: 10, 10: 10, 11: 12, 12: 12, //
        13: 14, 14: 14, 15: 16, 16: 16,
      };
      expected.forEach((k, v) => expect(ddr3WrForMr(k), v, reason: '$k'));
    });

    test('above 16 throws', () {
      expect(() => ddr3WrForMr(17), throwsArgumentError);
    });
  });

  group('encodeMr0', () {
    test('CL table A6 A5 A4 A2', () {
      const bits = {
        5: 0x0010,
        6: 0x0020,
        7: 0x0030,
        8: 0x0040,
        9: 0x0050,
        10: 0x0060,
        11: 0x0070,
        12: 0x0004,
        13: 0x0014,
        14: 0x0024,
      };
      bits.forEach((cl, v) {
        expect(encodeMr0(cl: cl, wr: 16, dllReset: false), v, reason: 'CL $cl');
      });
    });

    test('WR table A11 A10 A9', () {
      const bits = {
        5: 0x200,
        6: 0x400,
        7: 0x600,
        8: 0x800,
        10: 0xA00,
        12: 0xC00,
        14: 0xE00,
        16: 0x000,
      };
      bits.forEach((wr, v) {
        expect(
          encodeMr0(cl: 5, wr: wr, dllReset: false),
          v | 0x10,
          reason: 'WR $wr',
        );
      });
    });

    test('burst length A1 A0', () {
      expect(
        encodeMr0(cl: 5, wr: 16, dllReset: false, burst: Ddr3Burst.fixedBl8),
        0x10,
      );
      expect(
        encodeMr0(cl: 5, wr: 16, dllReset: false, burst: Ddr3Burst.onTheFly),
        0x11,
      );
      expect(
        encodeMr0(cl: 5, wr: 16, dllReset: false, burst: Ddr3Burst.fixedBc4),
        0x12,
      );
    });

    test('interleaved is A3, dll reset is A8, fast exit is A12', () {
      expect(
        encodeMr0(cl: 5, wr: 16, dllReset: false, interleaved: true),
        0x18,
      );
      expect(encodeMr0(cl: 5, wr: 16), 0x110);
      expect(encodeMr0(cl: 5, wr: 16, dllReset: false, fastExit: true), 0x1010);
    });

    test('typical word CL6 WR6 reset', () {
      expect(encodeMr0(cl: 6, wr: 6), 0x520);
    });

    test('typical word CL11 WR12 fast exit', () {
      expect(
        encodeMr0(cl: 11, wr: 12, fastExit: true),
        0x1000 | 0xC00 | 0x100 | 0x70,
      );
    });

    test('rejects illegal CL and WR', () {
      expect(() => encodeMr0(cl: 4, wr: 6), throwsArgumentError);
      expect(() => encodeMr0(cl: 15, wr: 6), throwsArgumentError);
      expect(() => encodeMr0(cl: 6, wr: 9), throwsArgumentError);
    });

    test('result fits A12 to A0', () {
      for (var cl = 5; cl <= 14; cl++) {
        for (final wr in [5, 6, 7, 8, 10, 12, 14, 16]) {
          expect(encodeMr0(cl: cl, wr: wr, fastExit: true), lessThan(0x2000));
        }
      }
    });
  });

  group('encodeMr1', () {
    test('default is all zero', () {
      expect(encodeMr1(), 0);
    });

    test('dll disable is A0', () {
      expect(encodeMr1(dllEnable: false), 0x1);
    });

    test('drive strength A5 A1', () {
      expect(encodeMr1(drive: Ddr3Drive.rzq6), 0);
      expect(encodeMr1(drive: Ddr3Drive.rzq7), 0x2);
    });

    test('Rtt_Nom A9 A6 A2', () {
      expect(encodeMr1(rttNom: Ddr3Rtt.off), 0);
      expect(encodeMr1(rttNom: Ddr3Rtt.rzq4), 0x004);
      expect(encodeMr1(rttNom: Ddr3Rtt.rzq2), 0x040);
      expect(encodeMr1(rttNom: Ddr3Rtt.rzq6), 0x044);
      expect(encodeMr1(rttNom: Ddr3Rtt.rzq12), 0x200);
      expect(encodeMr1(rttNom: Ddr3Rtt.rzq8), 0x204);
    });

    test('additive latency A4 A3', () {
      expect(encodeMr1(al: Ddr3Al.disabled), 0);
      expect(encodeMr1(al: Ddr3Al.clMinus1), 0x08);
      expect(encodeMr1(al: Ddr3Al.clMinus2), 0x10);
    });

    test('write leveling A7, TDQS A11, Qoff A12', () {
      expect(encodeMr1(writeLeveling: true), 0x080);
      expect(encodeMr1(tdqs: true), 0x800);
      expect(encodeMr1(qoff: true), 0x1000);
    });

    test('typical MIG-style word', () {
      expect(encodeMr1(drive: Ddr3Drive.rzq7, rttNom: Ddr3Rtt.rzq6), 0x046);
    });
  });

  group('encodeMr2', () {
    test('CWL A5 A4 A3', () {
      const bits = {5: 0x00, 6: 0x08, 7: 0x10, 8: 0x18, 9: 0x20, 10: 0x28};
      bits.forEach((cwl, v) => expect(encodeMr2(cwl: cwl), v, reason: '$cwl'));
    });

    test('rejects illegal CWL', () {
      expect(() => encodeMr2(cwl: 4), throwsArgumentError);
      expect(() => encodeMr2(cwl: 11), throwsArgumentError);
    });

    test('PASR A2 to A0, ASR A6, SRT A7', () {
      expect(encodeMr2(cwl: 5, pasr: 5), 0x05);
      expect(encodeMr2(cwl: 5, asr: true), 0x40);
      expect(encodeMr2(cwl: 5, srtExtended: true), 0x80);
      expect(() => encodeMr2(cwl: 5, pasr: 8), throwsArgumentError);
    });

    test('Rtt_WR A10 A9', () {
      expect(encodeMr2(cwl: 5, rttWr: Ddr3RttWr.off), 0);
      expect(encodeMr2(cwl: 5, rttWr: Ddr3RttWr.rzq4), 0x200);
      expect(encodeMr2(cwl: 5, rttWr: Ddr3RttWr.rzq2), 0x400);
    });

    test('typical word CWL8 Rtt_WR RZQ/4', () {
      expect(encodeMr2(cwl: 8, rttWr: Ddr3RttWr.rzq4), 0x218);
    });
  });

  group('encodeMr3', () {
    test('default zero', () {
      expect(encodeMr3(), 0);
    });

    test('MPR enable A2 and location A1 A0', () {
      expect(encodeMr3(mprEnable: true), 0x4);
      for (var l = 0; l < 4; l++) {
        expect(encodeMr3(mprEnable: true, mprLocation: l), 0x4 | l);
      }
      expect(() => encodeMr3(mprLocation: 4), throwsArgumentError);
    });
  });
}
