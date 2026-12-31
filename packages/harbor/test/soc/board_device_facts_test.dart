import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

void main() {
  test('kc705 sd card detect pin has a pull-up', () {
    expect(
      HarborBoard.get('kc705').pins['sd_cd'],
      'AA21 LVCMOS25 PULLTYPE=PULLUP',
    );
  });

  group('device facts', () {
    // name, flash, sdram, phy, sd card detect, sd card detect broken
    final expected =
        <String, (String?, String?, HarborEthPhy?, HarborSdCardDetect?, bool?)>{
          'ulx3s-85f': ('is25lp128', 'as4c16m16sb6', null, null, null),
          'orangecrab-25f': ('gd25q128', null, null, null, null),
          'arty-s7-50': ('s25fl128s', null, null, null, null),
          'ax7203': (null, null, HarborEthPhy.rgmii, null, null),
          'kc705': (
            'n25q128',
            null,
            HarborEthPhy.gmii,
            HarborSdCardDetect.low,
            true,
          ),
          'nexys-video': ('s25fl256', null, HarborEthPhy.rgmii, null, null),
          'bladerf-x40': (null, null, null, null, null),
        };

    for (final e in expected.entries) {
      test('${e.key} facts', () {
        final b = HarborBoard.get(e.key);
        expect(b.spiFlashPart, e.value.$1);
        expect(b.sdramPart, e.value.$2);
        expect(b.ethernetPhy, e.value.$3);
        expect(b.sdCardDetect, e.value.$4);
        expect(b.sdCardDetectBroken, e.value.$5);
      });
    }

    test('every preset is covered', () {
      expect(expected.keys.toSet(), HarborBoard.byName.keys.toSet());
    });

    test('only the nexys-video has an SD power switch', () {
      final withSwitch = [
        for (final b in HarborBoard.byName.values)
          if (b.sdPowerSwitch != null) b.name,
      ];
      expect(withSwitch, ['nexys-video']);
      final s = HarborBoard.get('nexys-video').sdPowerSwitch!;
      expect(s.pin, 'sd_reset');
      expect(s.activeLow, isTrue);
      expect(HarborBoard.get('nexys-video').pins, contains(s.pin));
    });

    test('facts survive a toolchain field', () {
      final b = HarborBoard.get('kc705:toolchain=vivado');
      expect(b.vendor, HarborFpgaVendor.vivado);
      expect(b.spiFlashPart, 'n25q128');
      expect(b.ethernetPhy, HarborEthPhy.gmii);
      expect(b.sdCardDetect, HarborSdCardDetect.low);
      expect(b.sdCardDetectBroken, isTrue);
      expect(b.sdramPart, isNull);
    });

    test('facts survive a speed grade field', () {
      final b = HarborBoard.get('ulx3s-85f:8');
      expect(b.spiFlashPart, 'is25lp128');
      expect(b.sdramPart, 'as4c16m16sb6');
    });
  });
}
