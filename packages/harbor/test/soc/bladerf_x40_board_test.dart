import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

void main() {
  final board = HarborBoard.get('bladerf-x40');

  test('preset part, clock and speed grade', () {
    expect(board.name, 'bladerf-x40');
    expect(board.vendor, HarborFpgaVendor.cyclone4);
    expect(board.device, 'ep4ce40');
    expect(board.package, 'f23');
    expect(board.speedGrade, '8');
    expect(board.oscillatorHz, 38400000);
    expect(board.pins['clk'], 'A11 "1.8 V"');
    expect(board.fpgaTarget().cyclone4Part, 'EP4CE40F23C8');
  });

  test('every pin is 1.8 V and every ball is used once', () {
    expect(board.pins, hasLength(139));
    final balls = <String, String>{};
    for (final e in board.pins.entries) {
      expect(e.value, matches(RegExp(r'^[A-Z]+\d+ "1.8 V"$')), reason: e.key);
      expect(balls.containsKey(e.value), isFalse, reason: e.key);
      balls[e.value] = e.key;
    }
  });

  test('bus widths', () {
    int count(String prefix) =>
        board.pins.keys.where((k) => k.startsWith(prefix)).length;
    expect(count('fx3_gpif['), 32);
    expect(count('fx3_ctl['), 13);
    expect(count('lms_rx_data['), 12);
    expect(count('lms_tx_data['), 12);
    expect(count('exp_gpio['), 31);
    expect(board.pins['fx3_gpif[31]'], 'AA1 "1.8 V"');
    expect(board.pins['fx3_gpif[0]'], 'B6 "1.8 V"');
    expect(board.pins['fx3_ctl[12]'], 'M1 "1.8 V"');
    expect(board.pins['lms_rx_data[0]'], 'J21 "1.8 V"');
    expect(board.pins['lms_tx_data[0]'], 'M21 "1.8 V"');
    expect(board.pins['exp_gpio[2]'], 'D13 "1.8 V"');
    expect(board.pins['exp_gpio[32]'], 'A18 "1.8 V"');
    expect(board.pins['lms_rx_v[1]'], 'AB20 "1.8 V"');
    expect(board.pins['lms_tx_v[2]'], 'AA20 "1.8 V"');
  });

  test('the other clocks and the radio control pins', () {
    expect(board.pins['c4_tx_clock'], 'G22 "1.8 V"');
    expect(board.pins['lms_pll_out'], 'T21 "1.8 V"');
    expect(board.pins['lms_rx_clock_out'], 'T22 "1.8 V"');
    expect(board.pins['fx3_pclk'], 'G1 "1.8 V"');
    expect(board.pins['exp_clock_in'], 'A12 "1.8 V"');
    expect(board.pins['ref_sma_clock'], 'AB12 "1.8 V"');
    expect(board.pins['ref_vctcxo_tune'], 'AB11 "1.8 V"');
    expect(board.pins['si_scl'], 'A6 "1.8 V"');
    expect(board.pins['si_sda'], 'A7 "1.8 V"');
    expect(board.pins['dac_csx'], 'B10 "1.8 V"');
    expect(board.pins['lms_reset'], 'AA13 "1.8 V"');
    expect(board.pins['lms_rx_iq_select'], 'H22 "1.8 V"');
    expect(board.pins['exp_present'], 'C13 "1.8 V"');
  });

  test('the console pins follow the FX3 UART wiring', () {
    expect(board.pins['uart_tx'], 'AA5 "1.8 V"');
    expect(board.pins['uart_rx'], 'AA3 "1.8 V"');
    expect(board.pins['uart_cts'], 'AA4 "1.8 V"');
  });

  test('the LEDs are active low and led[0] to led[2] are Nuand 1 to 3', () {
    expect(board.pins['led[0]'], 'AA7 "1.8 V"');
    expect(board.pins['led[1]'], 'AB7 "1.8 V"');
    expect(board.pins['led[2]'], 'AB10 "1.8 V"');
    final ch = board.ledChannels.single;
    expect(ch.config.kind, HarborLedKind.pwm);
    expect(ch.config.activeLow, isTrue);
    expect(ch.pins, ['led[0]', 'led[1]', 'led[2]']);
    expect(ch.pixels, 3);
  });

  test('a pin subset gives this XDC', () {
    final xdc = board
        .fpgaTarget(
          pins: ['clk', 'led[0]', 'led[2]', 'uart_tx', 'uart_rx', 'fx3_ctl[0]'],
        )
        .generateConstraints();
    expect(
      xdc,
      '# Auto-generated XDC for cyclone4-ep4ce40\n'
      'set_property PACKAGE_PIN A11 [get_ports clk]\n'
      'set_property IOSTANDARD "1.8 V" [get_ports clk]\n'
      'set_property PACKAGE_PIN AA7 [get_ports led[0]]\n'
      'set_property IOSTANDARD "1.8 V" [get_ports led[0]]\n'
      'set_property PACKAGE_PIN AB10 [get_ports led[2]]\n'
      'set_property IOSTANDARD "1.8 V" [get_ports led[2]]\n'
      'set_property PACKAGE_PIN AA5 [get_ports uart_tx]\n'
      'set_property IOSTANDARD "1.8 V" [get_ports uart_tx]\n'
      'set_property PACKAGE_PIN AA3 [get_ports uart_rx]\n'
      'set_property IOSTANDARD "1.8 V" [get_ports uart_rx]\n'
      'set_property PACKAGE_PIN F1 [get_ports fx3_ctl[0]]\n'
      'set_property IOSTANDARD "1.8 V" [get_ports fx3_ctl[0]]\n'
      'create_clock -period 26.042 [get_ports clk]\n',
    );
  });

  test('the full catalog gives two lines per pin and one clock', () {
    final xdc = board.fpgaTarget().generateConstraints();
    expect(RegExp('PACKAGE_PIN').allMatches(xdc), hasLength(139));
    expect(RegExp('IOSTANDARD "1.8 V"').allMatches(xdc), hasLength(139));
    expect(RegExp('create_clock').allMatches(xdc), hasLength(1));
  });

  test('a port without a pin is named', () {
    final target = board.fpgaTarget(pins: ['clk', 'led[0]', 'led[1]']);
    expect(target.missingPins({'clk': 1, 'led': 3}), ['led[2]']);
    expect(target.missingPins({'clk': 1, 'led': 2, 'uart_tx': 1}), ['uart_tx']);
    expect(
      () => board.fpgaTarget(pins: ['led[3]']),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.toString(),
          'message',
          contains('led[3]'),
        ),
      ),
    );
  });
}
