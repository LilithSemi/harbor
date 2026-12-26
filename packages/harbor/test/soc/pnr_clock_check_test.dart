import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

void main() {
  for (final himbaechel in [false, true]) {
    group('PnR clock constraint check, himbaechel=$himbaechel', () {
      final mk = HarborFpgaTarget.artix7(
        device: 'xc7a200t',
        package: 'fbg484',
        useOpenXc7: true,
        useHimbaechel: himbaechel,
        pinMap: const {'clk': 'A1'},
      ).generateMakefile('Top');

      test('nextpnr writes a log and the recipe reads it', () {
        expect(mk, contains(r'-l $(TOP)_pnr.log'));
        expect(mk, contains('matched nothing, so the'));
        expect(mk, contains('constraint was NOT applied'));
        expect(mk, contains('\n.DELETE_ON_ERROR:\n'));
        final lines = mk.split('\n');
        final nextpnr = lines.indexWhere(
          (l) => l.startsWith('\t') && l.contains('nextpnr-'),
        );
        final check = lines.indexWhere((l) => l.contains('matched nothing'));
        expect(check, nextpnr + 1);
      });

      test('the recipe greps for the warning and fails when it matches', () {
        final recipe = mk
            .split('\n')
            .firstWhere((l) => l.contains('matched nothing'));
        expect(recipe, contains(r'$(TOP)_pnr.log'));
        expect(recipe, contains('grep'));
        expect(recipe, contains('! grep -E'));
      });
    });
  }

  test('the pll clock script checks every net with require_net', () {
    final script = HarborFpgaTarget.artix7(
      device: 'xc7a200t',
      package: 'fbg484',
      useOpenXc7: true,
    ).generatePllClockConstraintPy({'primary': 100, 'alias': 100});
    final def = script.substring(0, script.indexOf('for net, mhz in'));
    expect(def, contains('def require_net(net):'));
    expect(def, contains('ctx.getNetByAlias(net) is not None'));
    expect(def, contains('except Exception:'));
    expect(def, contains('found = False'));
    expect(def, contains('raise Exception('));
    expect(script, contains('    require_net(net)'));
  });
}
