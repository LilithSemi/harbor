import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:test/test.dart';

/// Bytes the geometry addresses: banks * rows * columns * bytes per column.
int _geometryBytes(HarborDdrConfig c) =>
    c.banks * (1 << c.rowWidth) * (1 << c.colWidth) * (c.dataWidth ~/ 8);

/// Bytes the geometry can address, all ranks.
int _capacity(HarborDdrConfig c) => _geometryBytes(c) * c.ranks;

void main() {
  group('HarborDdrConfig board presets match their DRAM part', () {
    test('OrangeCrab is a 1 Gb MT41K64M16 (13 row, 10 col, 8 banks)', () {
      const c = HarborDdrConfig.orangeCrab(speedBin: Ddr3SpeedBin.s1600k);
      expect(c.rowWidth, 13);
      expect(c.colWidth, 10);
      expect(c.banks, 8);
      expect(c.density, DdrDensity.gb1);
      expect(c.density.tRfcNs, 110.0);
      expect(_geometryBytes(c), c.size);
      expect(c.tCkPs, 2500);
      expect(c.spd, isNull);
    });

    test('Arty S7 is a 2 Gb MT41K128M16 (14 row, 10 col, 8 banks)', () {
      const c = HarborDdrConfig.artyS7(speedBin: Ddr3SpeedBin.s1600k);
      expect(c.rowWidth, 14);
      expect(c.colWidth, 10);
      expect(c.density, DdrDensity.gb2);
      expect(_geometryBytes(c), c.size);
      expect(c.tCkPs, 3000);
    });

    test('AX7203 is 4 Gb parts on a 32-bit bus', () {
      const c = HarborDdrConfig.ax7203();
      expect(c.rowWidth, 15);
      expect(c.density, DdrDensity.gb4);
      expect(c.density.tRfcNs, 260.0);
      expect(_geometryBytes(c), c.size);
      expect(c.tCkPs, 2500);
    });
  });

  group('HarborDdrConfig.kc705', () {
    const c = HarborDdrConfig.kc705();

    test('is a 64-bit 400 MHz DDR3 SODIMM', () {
      expect(c.type, HarborDdrType.ddr3);
      expect(c.dataWidth, 64);
      expect(c.frequency, 400000000);
      expect(c.size, 1 << 30);
      expect(c.density, DdrDensity.gb8);
      expect(c.density.tRfcNs, 350.0);
      expect(c.tCkPs, 2500);
    });

    test('geometry is the socket worst case', () {
      expect(c.rowWidth, 16);
      expect(c.colWidth, 11);
      expect(c.ranks, 2);
      expect(c.banks, 8);
      expect(c.size, lessThanOrEqualTo(_capacity(c)));
    });

    test('reads the SPD at 0x50 behind the PCA9548 at 0x74 channel 6', () {
      final spd = c.spd!;
      expect(spd.i2cAddr, 0x50);
      expect(spd.muxAddr, 0x74);
      expect(spd.muxChannel, 6);
    });
  });

  group('HarborDdrConfig validates size against geometry', () {
    test('size above the geometry is rejected', () {
      expect(
        () => HarborDdrConfig(
          type: HarborDdrType.ddr3,
          size: 1 << 30,
          frequency: 400000000,
          rowWidth: 13,
          speedBin: Ddr3SpeedBin.s1600k,
        ),
        throwsA(isA<AssertionError>()),
      );
    });

    test('size equal to the geometry is accepted', () {
      final c = HarborDdrConfig(
        type: HarborDdrType.ddr3,
        size: 8 * (1 << 13) * (1 << 10) * 2,
        frequency: 400000000,
        rowWidth: 13,
        speedBin: Ddr3SpeedBin.s1600k,
      );
      expect(c.size, 128 << 20);
    });
  });

  group('HarborDdrConfig part facts', () {
    test('AX7203 and KC705 carry their 1600K bin and part width', () {
      const ax = HarborDdrConfig.ax7203();
      expect(ax.speedBin, Ddr3SpeedBin.s1600k);
      expect(ax.deviceWidth, 16);
      const kc = HarborDdrConfig.kc705();
      expect(kc.speedBin, Ddr3SpeedBin.s1600k);
      expect(kc.deviceWidth, 8);
      expect(kc.rank1Mirrored, isFalse);
    });

    test('timings follow the bin, width and temperature', () {
      const kc = HarborDdrConfig.kc705();
      expect(
        kc.timings,
        Ddr3Timings.forPart(
          Ddr3SpeedBin.s1600k,
          DdrDensity.gb8,
          2500,
          deviceWidth: 8,
        ),
      );
      final hot = HarborDdrConfig(
        type: HarborDdrType.ddr3,
        size: 128 << 20,
        frequency: 400000000,
        rowWidth: 13,
        speedBin: Ddr3SpeedBin.s1600k,
        extendedTemp: true,
      );
      expect(hot.timings.tRefi, 3900000);
      expect(
        const HarborDdrConfig.artyS7(speedBin: Ddr3SpeedBin.s1600k).timings.cl,
        5,
      );
    });
  });
}
