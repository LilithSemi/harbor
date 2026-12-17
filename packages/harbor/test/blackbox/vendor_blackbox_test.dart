import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  group('ECP5', () {
    test('Ecp5Ehxplll creates', () {
      final pll = Ecp5Ehxplll(
        clkiDiv: 1,
        clkfbDiv: 4,
        clkopDiv: 12,
        clk: Logic(),
        clkfb: Logic(),
      );
      expect(pll, isNotNull);
      expect(pll.definitionName, equals('EHXPLLL'));
    });

    test('Ecp5Dcca creates', () {
      final dcca = Ecp5Dcca();
      expect(dcca, isNotNull);
      expect(dcca.definitionName, equals('DCCA'));
    });

    test('Ecp5Bb creates', () {
      final bb = Ecp5Bb(i: Logic(), t: Logic(), b: LogicNet());
      expect(bb, isNotNull);
      expect(bb.definitionName, equals('BB'));
    });

    test('Ecp5Dtr has one-bit DTROUT7 to DTROUT0 outputs', () {
      final dtr = Ecp5Dtr();
      expect(dtr.definitionName, equals('DTR'));
      expect(dtr.inputs.keys, equals(['STARTPULSE']));
      expect(
        dtr.outputs.keys,
        equals([for (var i = 7; i >= 0; i--) 'DTROUT$i']),
      );
      for (final o in dtr.outputs.values) {
        expect(o.width, equals(1));
      }
    });
  });

  group('Xilinx', () {
    test('XilinxMmcme2Adv creates', () {
      final mmcm = XilinxMmcme2Adv(
        clkfboutMult: 10.0,
        clkout0Divide: 5.0,
        divclkDivide: 1.0,
        clkinPeriod: 10.0,
      );
      expect(mmcm, isNotNull);
      expect(mmcm.definitionName, equals('MMCME2_ADV'));
    });

    test('XilinxBufg creates', () {
      final bufg = XilinxBufg();
      expect(bufg, isNotNull);
      expect(bufg.definitionName, equals('BUFG'));
    });

    test('XilinxXadc creates (has DO output width=16, DRDY output)', () {
      final xadc = XilinxXadc();
      expect(xadc, isNotNull);
      expect(xadc.output('DO').width, equals(16));
      expect(xadc.output('DRDY').width, equals(1));
      expect(xadc.instantiationParameters, {
        'INIT_40': "16'h0000",
        'INIT_41': "16'h0000",
        'INIT_42': "16'h0000",
        'INIT_48': "16'h0000",
        'INIT_4A': "16'h0000",
      });
    });

    test('XilinxXadc.clockDivider keeps ADCCLK at or under 26 MHz', () {
      expect(XilinxXadc.clockDivider(8000000), equals(2));
      expect(XilinxXadc.clockDivider(52000000), equals(2));
      expect(XilinxXadc.clockDivider(52000001), equals(3));
      expect(XilinxXadc.clockDivider(250000000), equals(10));
      for (var hz = 8000000; hz <= 250000000; hz += 999983) {
        final cd = XilinxXadc.clockDivider(hz);
        expect(hz / cd, lessThanOrEqualTo(26000000));
        if (cd > 2) expect(hz / (cd - 1), greaterThan(26000000));
      }
      expect(() => XilinxXadc.clockDivider(0), throwsArgumentError);
      expect(() => XilinxXadc.clockDivider(7999999), throwsArgumentError);
      expect(() => XilinxXadc.clockDivider(250000001), throwsArgumentError);
    });

    test('XilinxDsp48e1 creates', () {
      final dsp = XilinxDsp48e1();
      expect(dsp, isNotNull);
      expect(dsp.definitionName, equals('DSP48E1'));
    });
  });

  group('iCE40', () {
    test('Ice40SbPll40Core creates', () {
      final pll = Ice40SbPll40Core(divr: 0, divf: 47, divq: 4, filterRange: 1);
      expect(pll, isNotNull);
      expect(pll.definitionName, equals('SB_PLL40_CORE'));
    });

    test('Ice40SbGb creates', () {
      final gb = Ice40SbGb();
      expect(gb, isNotNull);
      expect(gb.definitionName, equals('SB_GB'));
    });

    test('Ice40SbIo creates', () {
      final io = Ice40SbIo(pinType: '010000');
      expect(io, isNotNull);
      expect(io.definitionName, equals('SB_IO'));
    });

    test('Ice40SbRam40_4k creates', () {
      final ram = Ice40SbRam40_4k();
      expect(ram, isNotNull);
      expect(ram.definitionName, equals('SB_RAM40_4K'));
    });

    test('Ice40SbSpram256ka creates', () {
      final spram = Ice40SbSpram256ka();
      expect(spram, isNotNull);
      expect(spram.definitionName, equals('SB_SPRAM256KA'));
    });
  });
}
