import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

String _line(String xdc, String port) => xdc
    .split('\n')
    .singleWhere(
      (l) =>
          l.endsWith('[get_ports $port]') || l.endsWith('[get_ports {$port}]'),
    );

void main() {
  group('toolchain board field', () {
    test('a bare kc705 is openXC7 and a vivado field selects Vivado', () {
      expect(HarborBoard.get('kc705').vendor, HarborFpgaVendor.openXc7);
      final b = HarborBoard.get('kc705:toolchain=vivado');
      expect(b.vendor, HarborFpgaVendor.vivado);
      expect(b.speedGrade, '2');
      expect(b.name, 'kc705:toolchain=vivado');
    });

    test('grade and toolchain fields work in either order', () {
      for (final n in [
        'kc705:2:toolchain=vivado',
        'kc705:toolchain=vivado:2',
      ]) {
        final b = HarborBoard.get(n);
        expect(b.vendor, HarborFpgaVendor.vivado);
        expect(b.speedGrade, '2');
        expect(b.name, n);
        expect(b.preset, 'kc705');
      }
      expect(HarborBoard.get('kc705:3').speedGrade, '3');
      expect(HarborBoard.get('kc705:3').vendor, HarborFpgaVendor.openXc7);
    });

    test('toolchain=openxc7 keeps the vendor', () {
      expect(
        HarborBoard.get('kc705:toolchain=openxc7').vendor,
        HarborFpgaVendor.openXc7,
      );
    });

    test('bad fields throw', () {
      for (final n in [
        'kc705:toolchain=quartus',
        'kc705:toolchain=',
        'kc705:toolchain=vivado:toolchain=openxc7',
        'kc705:1:2',
        'kc705:5:toolchain=vivado',
        'kc705:foo=bar',
        'ulx3s-85f:toolchain=vivado',
        'ulx3s-85f:toolchain=openxc7',
        'nope:toolchain=vivado',
        'arty-s7-50:toolchain=vivado',
        'ax7203:toolchain=vivado',
        'nexys-video:toolchain=vivado',
      ]) {
        expect(() => HarborBoard.get(n), throwsArgumentError, reason: n);
      }
    });
  });

  group('kc705 vivado pins', () {
    final xdc = HarborBoard.get(
      'kc705:2:toolchain=vivado',
    ).fpgaTarget().generateConstraints();
    final openXdc = HarborBoard.get('kc705').fpgaTarget().generateConstraints();

    test('DQS pairs are differential with DCI', () {
      for (var i = 0; i < 8; i++) {
        for (final p in ['sdram_dqs[$i]', 'sdram_dqs_n[$i]']) {
          expect(_line(xdc, p), contains('IOSTANDARD DIFF_SSTL15_T_DCI'));
        }
      }
    });

    test('DQ pins use SSTL15_T_DCI and no pin has IN_TERM', () {
      for (var i = 0; i < 64; i++) {
        expect(_line(xdc, 'sdram_dq[$i]'), contains('IOSTANDARD SSTL15_T_DCI'));
      }
      expect(xdc, isNot(contains('IN_TERM')));
    });

    test('address pins keep SSTL15', () {
      expect(_line(xdc, 'sdram_addr[0]'), contains('IOSTANDARD SSTL15}'));
    });

    test('the openXC7 XDC keeps IN_TERM and plain SSTL15', () {
      expect(RegExp('IN_TERM UNTUNED_SPLIT_50').allMatches(openXdc).length, 80);
      expect(_line(openXdc, 'sdram_dqs[0]'), contains('IOSTANDARD SSTL15'));
      expect(openXdc, isNot(contains('_T_DCI')));
    });

    test('a preset with no Vivado pins names itself in the error', () {
      expect(
        () => HarborBoard.get('arty-s7-50:toolchain=vivado'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('arty-s7-50'),
          ),
        ),
      );
      expect(
        HarborBoard.get('arty-s7-50:toolchain=openxc7').vendor,
        HarborFpgaVendor.openXc7,
      );
    });

    test('IN_TERM on an HP site throws whatever the pin is called', () {
      final t = HarborBoard.get('kc705:toolchain=vivado').fpgaTarget(
        pins: ['clk'],
        extraPins: {'ddr_spare': 'AC16 LVCMOS18 IN_TERM=UNTUNED_SPLIT_50'},
      );
      expect(t.generateConstraints, throwsArgumentError);
    });

    test('a target built with no board gets the DCI standards', () {
      final t = HarborFpgaTarget.kintex7(
        device: 'xc7k325t',
        package: 'ffg900',
        pinMap: {
          'clk': 'AD12 DIFF_SSTL15',
          'sdram_dqs[0]': 'AC16 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
          'sdram_dqs_n[0]': 'AC17 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
          'sdram_dq[0]': 'AA15 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
          'ram_spare': 'H29 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
        },
      );
      final xdc = t.generateConstraints();
      expect(
        _line(xdc, 'sdram_dqs[0]'),
        contains('IOSTANDARD DIFF_SSTL15_T_DCI'),
      );
      expect(_line(xdc, 'sdram_dqs_n[0]'), contains('DIFF_SSTL15_T_DCI'));
      expect(_line(xdc, 'sdram_dq[0]'), contains('IOSTANDARD SSTL15_T_DCI'));
      expect(_line(xdc, 'sdram_dq[0]'), isNot(contains('IN_TERM')));
      expect(_line(xdc, 'ram_spare'), contains('IN_TERM'));
      expect(_line(xdc, 'ram_spare'), contains('IOSTANDARD SSTL15 IN_TERM'));
      final open = HarborFpgaTarget.kintex7(
        device: 'xc7k325t',
        package: 'ffg900',
        useOpenXc7: true,
        pinMap: {'sdram_dq[0]': 'AA15 SSTL15 IN_TERM=UNTUNED_SPLIT_50'},
      ).generateConstraints();
      expect(open, contains('IN_TERM UNTUNED_SPLIT_50'));
      expect(open, isNot(contains('_T_DCI')));
    });

    test('IN_TERM with no HP table for the part throws', () {
      final t = HarborFpgaTarget.kintex7(
        device: 'xc7k70t',
        package: 'fbg676',
        pinMap: {'sdram_dq[0]': 'A1 SSTL15 IN_TERM=UNTUNED_SPLIT_50'},
      );
      expect(
        t.generateConstraints,
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('No HP bank table'),
          ),
        ),
      );
    });

    test('the HP site table matches the prjxray package pins', () {
      final csv = _packagePins();
      if (csv == null) {
        markTestSkipped('no prjxray database in this environment');
        return;
      }
      final hp = {
        for (final l in csv.skip(1))
          if (const {'32', '33', '34'}.contains(l.split(',')[1]))
            l.split(',')[0],
      };
      expect(harborXilinxHpSites('xc7k325t', 'ffg900'), hp);
    });
  });
}

/// The lines of the package pin file of xc7k325tffg900 in the prjxray
/// database, or null when the environment has none.
List<String>? _packagePins() {
  const rel = 'kintex7/xc7k325tffg900-2/package_pins.csv';
  final db = Platform.environment['PRJXRAY_DB'];
  if (db != null && File('$db/$rel').existsSync()) {
    return File('$db/$rel').readAsLinesSync();
  }
  final store = Directory('/nix/store');
  if (!store.existsSync()) return null;
  for (final d in store.listSync()) {
    final f = File('${d.path}/$rel');
    if (d.path.endsWith('-source') && f.existsSync()) {
      return f.readAsLinesSync();
    }
  }
  return null;
}
