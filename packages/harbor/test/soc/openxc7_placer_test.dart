import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

void main() {
  test(
    'an openXC7 target uses Himbaechel and the static placer by default',
    () {
      final board = HarborBoard.get('kc705').fpgaTarget();
      const family = HarborFpgaTarget.artix7(
        device: 'xc7a200t',
        package: 'fbg484',
        useOpenXc7: true,
      );
      const generic = HarborFpgaTarget(
        name: 'custom',
        vendor: HarborFpgaVendor.openXc7,
        device: 'xc7s50',
        package: 'csga324',
      );
      for (final t in [board, family, generic]) {
        expect(t.useHimbaechel, isTrue, reason: t.name);
        expect(t.placer, HarborPlacer.static_, reason: t.name);
        final makefile = t.generateMakefile('soc');
        expect(makefile, contains('nextpnr-himbaechel'), reason: t.name);
        expect(makefile, isNot(contains('nextpnr-xilinx')), reason: t.name);
        expect(makefile, contains('PLACER ?= static\n'), reason: t.name);
      }
    },
  );

  test('useHimbaechel false selects the nextpnr-xilinx flow', () {
    const t = HarborFpgaTarget.artix7(
      device: 'xc7a200t',
      package: 'fbg484',
      useOpenXc7: true,
      useHimbaechel: false,
    );
    expect(t.useHimbaechel, isFalse);
    expect(t.placer, HarborPlacer.heap);
    expect(t.generateMakefile('soc'), contains('nextpnr-xilinx'));
  });

  test('a Vivado target does not use Himbaechel', () {
    const t = HarborFpgaTarget.artix7(device: 'xc7a200t', package: 'fbg484');
    expect(t.vendor, HarborFpgaVendor.vivado);
    expect(t.useHimbaechel, isFalse);
  });

  test('the Himbaechel Makefile places with the static placer', () {
    final target = HarborBoard.get('kc705').fpgaTarget(useHimbaechel: true);
    final makefile = target.generateMakefile('soc');
    expect(makefile, contains('PLACER ?= static\n'));
    expect(makefile, contains('--placer \$(PLACER)'));
  });

  test('the nextpnr-xilinx Makefile places with the heap placer', () {
    final target = HarborBoard.get('kc705').fpgaTarget(useHimbaechel: false);
    final makefile = target.generateMakefile('soc');
    expect(makefile, contains('PLACER ?= heap\n'));
    expect(makefile, contains('--placer \$(PLACER)'));
  });

  test('the target sets another default placer', () {
    final target = HarborBoard.get(
      'kc705',
    ).fpgaTarget(useHimbaechel: true, placer: HarborPlacer.heap);
    expect(target.generateMakefile('soc'), contains('PLACER ?= heap\n'));
  });

  test('the static placer without Himbaechel throws', () {
    expect(
      () => HarborBoard.get(
        'kc705',
      ).fpgaTarget(useHimbaechel: false, placer: HarborPlacer.static_),
      throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'placer')),
    );
  });
}
