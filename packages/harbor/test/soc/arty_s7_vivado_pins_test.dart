import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

void main() {
  final board = HarborBoard.get('arty-s7-50');
  final vivado = HarborBoard.get('arty-s7-50:toolchain=vivado').fpgaTarget();
  final openXc7 = board.fpgaTarget();

  Map<String, String> xdcPins(String xdc) => {
    for (final m in RegExp(
      r'PACKAGE_PIN (\S+) IOSTANDARD ([^\s}]+).*\[get_ports \{?(.+?)\}?\]$',
      multiLine: true,
    ).allMatches(xdc))
      m.group(3)!: '${m.group(1)} ${m.group(2)}',
  };

  test('openXC7 keeps the catalog pin set', () {
    expect(openXc7.pinMap, board.pins);
    final xdc = xdcPins(openXc7.generateConstraints());
    expect(xdc['clk'], 'R2 LVCMOS33');
    expect(xdc['sdram_dqs[0]'], 'K1 SSTL135');
    expect(xdc['sdram_dqs_n[1]'], 'N2 SSTL135');
    expect(xdc['sdram_ck'], 'R5 DIFF_SSTL135');
    expect(xdc.values.where((v) => v.contains('_T_DCI')), isEmpty);
  });

  test('Vivado XDC gives every catalog pin an IO standard', () {
    final text = vivado.generateConstraints();
    final xdc = xdcPins(text);
    expect(xdc.keys.toSet(), board.pins.keys.toSet());
    for (final e in xdc.entries) {
      expect(
        e.value.split(' ').first,
        board.pins[e.key]!.split(' ').first,
        reason: '${e.key} keeps its site',
      );
    }
    expect(text, isNot(contains('IN_TERM')));
  });

  test('Vivado clock and DDR3 pins take SSTL135', () {
    final xdc = xdcPins(vivado.generateConstraints());
    expect(xdc['clk'], 'R2 SSTL135');
    for (final p in [
      'sdram_ck',
      'sdram_ck_n',
      for (var i = 0; i < 2; i++) ...['sdram_dqs[$i]', 'sdram_dqs_n[$i]'],
    ]) {
      expect(xdc[p]!.split(' ').last, 'DIFF_SSTL135', reason: p);
    }
    for (final p in xdc.keys.where((k) => k.startsWith('sdram_'))) {
      expect(xdc[p], contains('SSTL135'), reason: p);
    }
  });

  test('Vivado keeps LVCMOS33 on the 3.3 V pins', () {
    final xdc = xdcPins(vivado.generateConstraints());
    for (final p in xdc.keys.where((k) => !k.startsWith('sdram_'))) {
      if (p == 'clk') continue;
      expect(xdc[p]!.split(' ').last, 'LVCMOS33', reason: p);
    }
  });
}
