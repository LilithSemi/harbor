import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

/// Sites written again from the Digilent Nexys Video master XDC. The DDR3
/// sites are from LiteX.
const _expected = <String, String>{
  'clk': 'R4 LVCMOS33',
  'reset_n': 'G4 LVCMOS15',
  'uart_tx': 'AA19 LVCMOS33',
  'uart_rx': 'V18 LVCMOS33',
  'led[0]': 'T14 LVCMOS25',
  'led[7]': 'Y13 LVCMOS25',
  'btn_c': 'B22 LVCMOS12',
  'btn_u': 'F15 LVCMOS12',
  'sw[0]': 'E22 LVCMOS12',
  'sw[7]': 'M17 LVCMOS12',
  'spi_cs_n': 'T19 LVCMOS33',
  'spi_io[0]': 'P22 LVCMOS33',
  'spi_io[1]': 'R22 LVCMOS33',
  'spi_io[2]': 'P21 LVCMOS33',
  'spi_io[3]': 'R21 LVCMOS33',
  'sd_clk': 'W19 LVCMOS33',
  'sd_cmd': 'W20 LVCMOS33',
  'sd_dat0': 'V19 LVCMOS33',
  'sd_dat1': 'T21 LVCMOS33',
  'sd_dat2': 'T20 LVCMOS33',
  'sd_dat3': 'U18 LVCMOS33',
  'sd_cd': 'T18 LVCMOS33',
  'sd_reset': 'V20 LVCMOS33',
  'oled_dc': 'W22 LVCMOS33',
  'eth0_rgmii_rxc': 'V13 LVCMOS25',
  'eth0_rgmii_txc': 'AA14 LVCMOS25',
  'eth0_rgmii_txd[3]': 'Y11 LVCMOS25',
  'eth0_rst_n': 'U7 LVCMOS33',
  'gpdi_dp[0]': 'W1 LVCMOS33',
  'gpdi_dn[2]': 'AB2 LVCMOS33',
  'gpdi_dp[3]': 'T1 LVCMOS33',
  'hdmi_rx_clk_p': 'V4 TMDS_33',
  'hdmi_rx_txen': 'R3 LVCMOS33',
  'fan_pwm': 'U15 LVCMOS25',
  'i2c_scl': 'W5 LVCMOS33',
  'fmc_la_p[2]': 'M18 LVCMOS12',
  'fmc_la_n[33]': 'F14 LVCMOS12',
  'fmc_clk0_m2c_p': 'J19 LVCMOS12',
  'fmc_la17_cc_n': 'B18 LVCMOS12',
  'xa_p[0]': 'J14 LVCMOS12',
  'xa_n[0]': 'H14 LVCMOS12',
  'xa_p[1]': 'H13 LVCMOS12',
  'xa_n[1]': 'G13 LVCMOS12',
  'xa_p[2]': 'G15 LVCMOS12',
  'xa_n[2]': 'G16 LVCMOS12',
  'xa_p[3]': 'J15 LVCMOS12',
  'xa_n[3]': 'H15 LVCMOS12',
  'ps2_clk': 'W17 LVCMOS33 PULLTYPE=PULLUP',
  'ps2_data': 'N13 LVCMOS33 PULLTYPE=PULLUP',
  'dp_tx_aux_a_n': 'AB10 TMDS_33',
  'dp_tx_aux_b_n': 'AA11 TMDS_33',
  'dp_tx_aux_a_p': 'AA9 TMDS_33',
  'dp_tx_aux_b_p': 'AA10 TMDS_33',
  'gpdi_dn[0]': 'Y1 LVCMOS33',
  'gpdi_dp[1]': 'AA1 LVCMOS33',
  'gpdi_dn[1]': 'AB1 LVCMOS33',
  'gpdi_dp[2]': 'AB3 LVCMOS33',
  'gpdi_dn[3]': 'U1 LVCMOS33',
  'gtp_refclk_p': 'F6 MGT',
  'sdram_ck': 'P5 DIFF_SSTL15',
  'sdram_ck_n': 'P4 DIFF_SSTL15',
  'sdram_cke': 'J6 SSTL15',
  'sdram_odt': 'K4 SSTL15',
  'sdram_reset_n': 'G1 LVCMOS15',
  'sdram_addr[0]': 'M2 SSTL15',
  'sdram_addr[14]': 'P6 SSTL15',
  'sdram_ba[2]': 'L4 SSTL15',
  'sdram_dm[1]': 'F1 SSTL15',
  'sdram_dq[0]': 'G2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
  'sdram_dq[15]': 'B1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
  'sdram_dqs[0]': 'K2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
  'sdram_dqs_n[1]': 'D1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
};

void main() {
  final board = HarborBoard.get('nexys-video');

  test('preset part, clock and speed grade', () {
    expect(board.name, 'nexys-video');
    expect(board.vendor, HarborFpgaVendor.openXc7);
    expect(board.device, 'xc7a200t');
    expect(board.package, 'sbg484');
    expect(board.speedGrade, '1');
    expect(board.oscillatorHz, 100000000);
    expect(board.clockPortName, 'clk');
    expect(board.clockNPortName, isNull);
    final t = board.fpgaTarget();
    expect(t.name, 'artix7-xc7a200t');
    final mk = t.generateMakefile('Top');
    expect(mk, contains('FAMILY = artix7'));
    expect(mk, contains('PART ?= \$(DEVICE)\$(PACKAGE)-1'));
  });

  test('key sites', () {
    for (final e in _expected.entries) {
      expect(board.pins[e.key], e.value, reason: e.key);
    }
  });

  test('every pin on the VADJ banks is LVCMOS12', () {
    final vadj = board.pins.entries.where((e) {
      final k = e.key;
      return k.startsWith('xa_') ||
          k.startsWith('btn_') ||
          k.startsWith('sw[') ||
          (k.startsWith('fmc_') && !e.value.endsWith(' MGT'));
    }).toList();
    expect(vadj, hasLength(93));
    for (final e in vadj) {
      expect(e.value.split(' ').last, 'LVCMOS12', reason: e.key);
    }
  });

  test('sd_reset has no pull-up', () {
    final xdc = board.fpgaTarget(pins: ['sd_reset']).generateConstraints();
    expect(
      xdc.split('\n').singleWhere((l) => l.endsWith('[get_ports sd_reset]')),
      isNot(contains('PULLTYPE')),
    );
    expect(board.pins['sd_reset'], isNot(contains('PULL')));
  });

  test('pad counts', () {
    int count(String prefix) =>
        board.pins.keys.where((k) => k.startsWith(prefix)).length;
    expect(count('sdram_dq['), 16);
    expect(count('sdram_dqs['), 2);
    expect(count('sdram_dqs_n['), 2);
    expect(count('sdram_dm['), 2);
    expect(count('sdram_addr['), 15);
    expect(count('sdram_ba['), 3);
    expect(board.pins.containsKey('sdram_cs_n'), isFalse);
    expect(count('led['), 8);
    expect(count('sw['), 8);
    expect(count('btn_'), 5);
    expect(count('eth0_rgmii_txd['), 4);
    expect(count('eth0_rgmii_rxd['), 4);
    expect(count('gpdi_dp['), 4);
    expect(count('gpdi_dn['), 4);
    expect(count('ja['), 8);
    expect(count('jb['), 8);
    expect(count('jc['), 8);
    expect(count('fmc_la_p['), 30);
    expect(count('fmc_la_n['), 30);
  });

  test('every ball is used once', () {
    final byBall = <String, List<String>>{};
    for (final e in board.pins.entries) {
      byBall.putIfAbsent(e.value.split(' ').first, () => []).add(e.key);
    }
    expect(byBall.values.where((v) => v.length > 1), isEmpty);
  });

  test('the CPU reset button is active low', () {
    expect(board.pins.containsKey('reset_n'), isTrue);
    expect(board.pins.containsKey('reset'), isFalse);
  });

  test('clock capability', () {
    expect(board.siteIsClockCapable(board.pins['clk']!), isTrue);
    expect(board.siteIsClockCapable(board.pins['eth0_rgmii_rxc']!), isTrue);
    expect(board.siteIsClockCapable(board.pins['uart_tx']!), isFalse);
  });

  test('MGT pads have a package pin and no IOSTANDARD', () {
    final mgt = board.pins.keys
        .where((k) => board.pins[k]!.endsWith(' MGT'))
        .toList();
    expect(mgt, hasLength(8));
    final xdc = board.fpgaTarget(pins: mgt).generateConstraints();
    for (final port in mgt) {
      final line = xdc
          .split('\n')
          .singleWhere((l) => l.endsWith('[get_ports $port]'));
      expect(line, contains('PACKAGE_PIN'));
      expect(line, isNot(contains('IOSTANDARD')));
    }
  });

  test('generated XDC', () {
    final xdc = board.fpgaTarget().generateConstraints();
    expect(
      xdc,
      contains(
        'set_property -dict {PACKAGE_PIN R4 IOSTANDARD LVCMOS33} '
        '[get_ports clk]',
      ),
    );
    expect(
      xdc,
      contains(
        'set_property -dict {PACKAGE_PIN V20 IOSTANDARD LVCMOS33} '
        '[get_ports sd_reset]',
      ),
    );
    expect(
      xdc,
      contains(
        'set_property -dict {PACKAGE_PIN K2 IOSTANDARD SSTL15 '
        'IN_TERM UNTUNED_SPLIT_50} [get_ports sdram_dqs[0]]',
      ),
    );
    expect(xdc, contains('create_clock -period 10.000 [get_ports clk]'));
  });

  test('the SD command and data lines get a pull-up', () {
    final xdc = board
        .fpgaTarget(pins: ['sd_cmd', 'sd_dat0', 'sd_clk'])
        .generateConstraints();
    expect(
      xdc.split('\n').singleWhere((l) => l.endsWith('[get_ports sd_cmd]')),
      contains('PULLTYPE PULLUP'),
    );
    expect(
      xdc.split('\n').singleWhere((l) => l.endsWith('[get_ports sd_clk]')),
      isNot(contains('PULLTYPE')),
    );
  });

  test('8 plain LEDs on led[0] to led[7]', () {
    expect(board.ledChannels, hasLength(1));
    final ch = board.ledChannels.single;
    expect(ch.config.kind, HarborLedKind.pwm);
    expect(ch.config.activeLow, isFalse);
    expect(ch.pins, [for (var i = 0; i < 8; i++) 'led[$i]']);
    expect(ch.pixels, 8);
  });

  test('a speed grade suffix selects the grade', () {
    expect(HarborBoard.get('nexys-video:2').speedGrade, '2');
  });
}
