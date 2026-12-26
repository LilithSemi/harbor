import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:test/test.dart';

/// Bytes the geometry addresses: banks * rows * columns * bytes per column.
int _geometryBytes(HarborDdrConfig c) =>
    c.banks * (1 << c.rowWidth) * (1 << c.colWidth) * (c.dataWidth ~/ 8);

/// Bytes the geometry can address, all ranks.
int _capacity(HarborDdrConfig c) => _geometryBytes(c) * c.ranks;

void main() {
  group('HarborDdrConfig board presets match their DRAM part', () {
    test('OrangeCrab is a 1 Gb MT41K64M16 (13 row, 10 col, 8 banks)', () {
      const c = HarborDdrConfig.orangeCrab();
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
      const c = HarborDdrConfig.artyS7();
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

  group('HarborDdrConfig.nexysVideo', () {
    const c = HarborDdrConfig.nexysVideo();

    test('is one 4 Gb x16 part at 333.33 MHz', () {
      expect(c.type, HarborDdrType.ddr3);
      expect(c.dataWidth, 16);
      expect(c.size, 512 << 20);
      expect(c.rowWidth, 15);
      expect(c.colWidth, 10);
      expect(c.ranks, 1);
      expect(c.density, DdrDensity.gb4);
      expect(c.density.tRfcNs, 260.0);
      expect(c.speedBin, Ddr3SpeedBin.s1600k);
      expect(c.deviceWidth, 16);
      expect(c.tCkPs, 3000);
      expect(c.spd, isNull);
      expect(c.timings.cl, 5);
      expect(c.timings.cwl, 5);
      expect(
        c.timings,
        Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb4, 3000),
      );
    });

    test('the board PHY sits on IDELAYCTRL_X1Y3 with 60 ohm Rtt_Nom', () {
      final b = HarborDdr3Board.nexysVideo();
      expect(b.name, 'nexys-video');
      expect(b.tCkPs, 3000);
      expect(b.xilinx!.bank, Ddr3XilinxBank.hr);
      expect(b.xilinx!.idelayLocs, ['IDELAYCTRL_X1Y3']);
      expect(b.rttNom, Ddr3Rtt.rzq4);
    });

    test('a tCK of 2500 builds the 400 MHz board with CL 6 and CWL 5', () {
      final b = HarborDdr3Board.nexysVideo(tCkPs: 2500);
      expect(b.tCkPs, 2500);
      // The controller takes timings at the CK period of the board.
      final ddr = HarborDdr3(
        board: b,
        baseAddress: 0,
        clockHz: 100000000,
        fastSim: true,
      );
      expect(ddr.ckPeriodPs, 2500);
      final t = Ddr3Timings.forPart(
        ddr.config.speedBin,
        ddr.config.density,
        ddr.ckPeriodPs,
      );
      expect(t.cl, 6);
      expect(t.cwl, 5);
      b.xilinx!.validate();
      final d = Ddr3PhyXilinx.dfiFor(b.config, b.xilinx!);
      expect(d.tphyRdlat, greaterThan(0));
    });

    test('the runtime train variant keeps the PHY and the name', () {
      final b = HarborDdr3Board.nexysVideo(runtimeTrain: true);
      expect(b.name, 'nexys-video-runtime');
      expect(b.xilinx!.idelayLocs, ['IDELAYCTRL_X1Y3']);
      expect(b.rttNom, Ddr3Rtt.rzq4);
      expect(b.config, const HarborDdrConfig.nexysVideo());
    });
  });

  group('HarborDdrConfig.kc705', () {
    const c = HarborDdrConfig.kc705();

    test('is a 64-bit DDR3 SODIMM at 333.33 MHz', () {
      expect(c.type, HarborDdrType.ddr3);
      expect(c.dataWidth, 64);
      expect(c.frequency, 333333333);
      expect(c.size, 1 << 30);
      expect(c.density, DdrDensity.gb8);
      expect(c.density.tRfcNs, 350.0);
      expect(c.tCkPs, 3000);
      final t = c.timings;
      expect(t.cl, 5);
      expect(t.cwl, 5);
    });

    test('the board PHY at tCK 3000 on HP banks', () {
      final b = HarborDdr3Board.kc705();
      final x = b.xilinx!;
      expect(b.tCkPs, 3000);
      expect(x.bank, Ddr3XilinxBank.hp);
      expect(x.tapPs, 78);
      expect(x.halfTaps, 19);
      expect(x.quarterTaps, 10);
      expect(x.fineTaps, 2);
      expect(x.gateTaps, 96);
      // ceil((3500 + 22 x 78) / 1500): 4 of the 8 coarse steps.
      expect(x.gateReach, 4);
      expect(x.lineBeats, 2);
      expect(x.tWloSlots, 3);
      final d = Ddr3PhyXilinx.dfiFor(b.config, x);
      expect(d.tphyRdlat, 40);
      expect(d.rankGap, 17);
      // The aligned CLKDIV adds one cycle to each turnaround gap.
      expect(x.alignedDqClkDiv, isTrue);
      expect(d.rdWrGap, 15);
      expect(d.wrRdGap, 15);
      expect(d.wrdataLead, 1);
      expect(d.delayWidth, 8);
      final na = HarborDdr3Board.kc705(alignedDqClkDiv: false);
      final dn = Ddr3PhyXilinx.dfiFor(na.config, na.xilinx!);
      expect(dn.rdWrGap, 11);
      expect(dn.wrRdGap, 11);
    });

    test('a tCK of 2500 still builds the 400 MHz board', () {
      final b = HarborDdr3Board.kc705(tCkPs: 2500);
      expect(b.xilinx!.gateReach, 5);
      expect(Ddr3PhyXilinx.dfiFor(b.config, b.xilinx!).tphyRdlat, 40);
    });

    test('a round trip past the coarse gate is refused', () {
      const x = Ddr3PhyXilinxConfig(
        bank: Ddr3XilinxBank.hp,
        tCkPs: 3000,
        maxRoundTripPs: 11000,
      );
      expect(x.validate, throwsArgumentError);
    });

    test('a tCK past the fine gate steps names the limit', () {
      const ok = Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hp, tCkPs: 3041);
      expect(ok.maxFineTckPs, 3041);
      ok.validate();
      const slow = Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hp, tCkPs: 3042);
      expect(
        slow.validate,
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('3041 ps or less'),
          ),
        ),
      );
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
          3000,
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
      expect(const HarborDdrConfig.artyS7().timings.cl, 5);
    });
  });
}
