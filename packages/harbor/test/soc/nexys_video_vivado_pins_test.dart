import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

void main() {
  final board = HarborBoard.get('nexys-video');
  final vivado = HarborBoard.get('nexys-video:toolchain=vivado').fpgaTarget();
  final openXc7 = board.fpgaTarget();

  Map<String, String> xdcPins(String xdc) => {
    for (final m in RegExp(
      r'PACKAGE_PIN (\S+) IOSTANDARD ([^\s}]+)([^}]*)\} \[get_ports \{?(.+?)\}?\]$',
      multiLine: true,
    ).allMatches(xdc))
      m.group(4)!: '${m.group(1)} ${m.group(2)}${m.group(3)}',
  };

  test('openXC7 keeps the catalog pin set', () {
    // The SD lines get a pull-up for the card, the same with or without Vivado.
    expect(openXc7.pinMap.keys.toSet(), board.pins.keys.toSet());
    for (final e in openXc7.pinMap.entries) {
      final catalog = board.pins[e.key]!;
      expect(
        e.value,
        anyOf(catalog, '$catalog PULLTYPE=PULLUP'),
        reason: e.key,
      );
      if (e.value != catalog) {
        expect(e.key, matches(RegExp(r'^sd_(dat\d|cmd)$')));
      }
    }
    expect(board.vivadoPinOverrides, isEmpty);
    final xdc = xdcPins(openXc7.generateConstraints());
    expect(xdc['clk'], startsWith('R4 LVCMOS33'));
    expect(xdc['sdram_ck'], startsWith('P5 DIFF_SSTL15'));
    expect(xdc['sdram_dqs[0]'], contains('SSTL15'));
    expect(xdc.values.where((v) => v.contains('_T_DCI')), isEmpty);
  });

  test('Vivado XDC keeps every catalog site', () {
    final text = vivado.generateConstraints();
    final xdc = xdcPins(text);
    final pins = {
      for (final e in board.pins.entries)
        if (!e.value.endsWith(' MGT')) e.key: e.value,
    };
    expect(xdc.keys.toSet(), pins.keys.toSet());
    for (final e in xdc.entries) {
      expect(
        e.value.split(' ').first,
        pins[e.key]!.split(' ').first,
        reason: '${e.key} keeps its site',
      );
    }
  });

  test('every Vivado standard is legal for a Nexys Video bank', () {
    final xdc = xdcPins(vivado.generateConstraints());
    const legal = {
      'LVCMOS33',
      'LVCMOS25',
      'LVCMOS15',
      'LVCMOS12',
      'TMDS_33',
      'SSTL15',
      'DIFF_SSTL15',
    };
    for (final e in xdc.entries) {
      expect(legal, contains(e.value.split(' ')[1]), reason: e.key);
    }
  });

  test('Vivado DDR3 pins take SSTL15 on the 1.5 V bank', () {
    final xdc = xdcPins(vivado.generateConstraints());
    for (final p in [
      'sdram_ck',
      'sdram_ck_n',
      for (var i = 0; i < 2; i++) ...['sdram_dqs[$i]', 'sdram_dqs_n[$i]'],
    ]) {
      expect(xdc[p]!.split(' ')[1], 'DIFF_SSTL15', reason: p);
    }
    for (final p in xdc.keys.where(
      (k) => k.startsWith('sdram_') && k != 'sdram_reset_n',
    )) {
      expect(xdc[p], contains('SSTL15'), reason: p);
    }
    expect(xdc['sdram_reset_n'], 'G1 LVCMOS15');
    expect(xdc['reset_n'], 'G4 LVCMOS15');
  });

  test('HR banks keep IN_TERM and take no DCI', () {
    final text = vivado.generateConstraints();
    expect(text, isNot(contains('_T_DCI')));
    final xdc = xdcPins(text);
    for (final p in xdc.keys.where(
      (k) => RegExp(r'^sdram_dqs?(_n)?(\[\d+\])?$').hasMatch(k),
    )) {
      expect(xdc[p], contains('IN_TERM UNTUNED_SPLIT_50'), reason: p);
    }
  });

  test('Vivado keeps the 3.3 V, 2.5 V and VADJ standards', () {
    final xdc = xdcPins(vivado.generateConstraints());
    expect(xdc['clk'], startsWith('R4 LVCMOS33'));
    expect(xdc['led[0]'], startsWith('T14 LVCMOS25'));
    expect(xdc['sw[0]'], startsWith('E22 LVCMOS12'));
    expect(xdc['sd_reset'], startsWith('V20 LVCMOS33'));
    expect(xdc['eth0_rgmii_txd[0]'], startsWith('Y12 LVCMOS25'));
  });
}
