import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// Sites written again from the Xilinx KC705 board file (part0_pins.xml).
/// The DDR3, HDMI and SI5324 sites are from LiteX.
const _expected = <String, String>{
  'clk': 'AD12 DIFF_SSTL15',
  'clk_n': 'AD11 DIFF_SSTL15',
  'reset': 'AB7 LVCMOS15',
  'uart_tx': 'K24 LVCMOS25',
  'uart_rx': 'M19 LVCMOS25',
  'led[0]': 'AB8 LVCMOS15',
  'led[4]': 'AE26 LVCMOS25',
  'led[7]': 'F16 LVCMOS25',
  'btn_c': 'G12 LVCMOS25',
  'btn_e': 'AG5 LVCMOS15',
  'dip[3]': 'Y28 LVCMOS25',
  'spi_cs_n': 'U19 LVCMOS25',
  'spi_io[0]': 'P24 LVCMOS25',
  'pcie_refclk_p': 'U8 MGT',
  'pcie_perst_n': 'G25 LVCMOS25 PULLTYPE=PULLUP',
  'pcie_rxp[7]': 'AA4 MGT',
  'pcie_txn[7]': 'Y1 MGT',
  'eth0_gmii_gtx_clk': 'K30 LVCMOS25',
  'eth0_gmii_rxd[7]': 'T28 LVCMOS25',
  'eth0_mdio': 'J21 LVCMOS25',
  'i2c_scl': 'K21 LVCMOS25',
  'sfp_txp': 'H2 MGT',
  'sfp_rxp': 'G4 MGT',
  'sfp_rxn': 'G3 MGT',
  'sdram_ck[0]': 'AG10 DIFF_SSTL15',
  'sdram_cs_n[0]': 'AC12 SSTL15',
  'sdram_cke[0]': 'AF10 SSTL15',
  'sdram_odt[0]': 'AD8 SSTL15',
  'sdram_ck_n[0]': 'AH10 DIFF_SSTL15',
  'sdram_ck[1]': 'AE11 DIFF_SSTL15',
  'sdram_ck_n[1]': 'AF11 DIFF_SSTL15',
  'sdram_cke[1]': 'AE10 SSTL15',
  'sdram_cs_n[1]': 'AE8 SSTL15',
  'sdram_odt[1]': 'AC10 SSTL15',
  'sfp_refclk_p': 'G8 MGT',
  'sfp_tx_disable': 'Y20 LVCMOS25',
  'hdmi_clk': 'K18 LVCMOS25',
  'hdmi_d[17]': 'K20 LVCMOS25',
  'sdram_addr[15]': 'AK11 SSTL15',
  'sdram_dq[63]': 'AD4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
  'sdram_reset_n': 'AK3 LVCMOS15',
};

/// Pin groups from the master XDC (UG810 appendix C), written again for the
/// LCD, SD card, BPI flash, clocks, PMBus and FMC connectors.
const _xdcPins = <String, String>{
  'lcd_db4': 'AA13 LVCMOS15',
  'lcd_db5': 'AA10 LVCMOS15',
  'lcd_db6': 'AA11 LVCMOS15',
  'lcd_db7': 'Y10 LVCMOS15',
  'lcd_rs': 'Y11 LVCMOS15',
  'lcd_rw': 'AB13 LVCMOS15',
  'lcd_e': 'AB10 LVCMOS15',
  'sd_clk': 'AB23 LVCMOS25',
  'sd_cmd': 'AB22 LVCMOS25',
  'sd_dat[0]': 'AC20 LVCMOS25',
  'sd_dat[1]': 'AA23 LVCMOS25',
  'sd_dat[2]': 'AA22 LVCMOS25',
  'sd_dat[3]': 'AC21 LVCMOS25',
  'sd_cd': 'AA21 LVCMOS25',
  'sd_wp': 'Y21 LVCMOS25',
  'flash_a[0]': 'W22 LVCMOS25',
  'flash_a[1]': 'W21 LVCMOS25',
  'flash_a[2]': 'V24 LVCMOS25',
  'flash_a[3]': 'U24 LVCMOS25',
  'flash_a[4]': 'V22 LVCMOS25',
  'flash_a[5]': 'V21 LVCMOS25',
  'flash_a[6]': 'U23 LVCMOS25',
  'flash_a[7]': 'W24 LVCMOS25',
  'flash_a[8]': 'W23 LVCMOS25',
  'flash_a[9]': 'V20 LVCMOS25',
  'flash_a[10]': 'V19 LVCMOS25',
  'flash_a[11]': 'W26 LVCMOS25',
  'flash_a[12]': 'V25 LVCMOS25',
  'flash_a[13]': 'V30 LVCMOS25',
  'flash_a[14]': 'V29 LVCMOS25',
  'flash_a[15]': 'V27 LVCMOS25',
  'flash_a[16]': 'P22 LVCMOS25',
  'flash_a[17]': 'P21 LVCMOS25',
  'flash_a[18]': 'N24 LVCMOS25',
  'flash_a[19]': 'N22 LVCMOS25',
  'flash_a[20]': 'N21 LVCMOS25',
  'flash_a[21]': 'N20 LVCMOS25',
  'flash_a[22]': 'N19 LVCMOS25',
  'flash_a[23]': 'N26 LVCMOS25',
  'flash_a[24]': 'M23 LVCMOS25',
  'flash_a[25]': 'M22 LVCMOS25',
  'flash_dq[4]': 'T20 LVCMOS25',
  'flash_dq[5]': 'T21 LVCMOS25',
  'flash_dq[6]': 'T22 LVCMOS25',
  'flash_dq[7]': 'T23 LVCMOS25',
  'flash_dq[8]': 'U20 LVCMOS25',
  'flash_dq[9]': 'P29 LVCMOS25',
  'flash_dq[10]': 'R29 LVCMOS25',
  'flash_dq[11]': 'P27 LVCMOS25',
  'flash_dq[12]': 'P28 LVCMOS25',
  'flash_dq[13]': 'T30 LVCMOS25',
  'flash_dq[14]': 'P26 LVCMOS25',
  'flash_dq[15]': 'R26 LVCMOS25',
  'flash_oe_n': 'M24 LVCMOS25',
  'flash_we_n': 'M25 LVCMOS25',
  'flash_adv_n': 'M30 LVCMOS25',
  'flash_wait': 'U29 LVCMOS25',
  'user_clock_p': 'K28 LVDS_25',
  'user_clock_n': 'K29 LVDS_25',
  'user_sma_clock_p': 'L25 LVDS_25',
  'user_sma_clock_n': 'K25 LVDS_25',
  'user_sma_gpio_p': 'Y23 LVCMOS25',
  'user_sma_gpio_n': 'Y24 LVCMOS25',
  'pmbus_clk': 'AG17 LVCMOS15',
  'pmbus_data': 'Y14 LVCMOS15',
  'pmbus_alert': 'AB14 LVCMOS15',
  'fmc_hpc_clk0_m2c_p': 'D27 LVCMOS25',
  'fmc_hpc_clk0_m2c_n': 'C27 LVCMOS25',
  'fmc_hpc_clk1_m2c_p': 'D17 LVCMOS25',
  'fmc_hpc_clk1_m2c_n': 'D18 LVCMOS25',
  'fmc_hpc_dp0_c2m_p': 'D2 MGT',
  'fmc_hpc_dp0_c2m_n': 'D1 MGT',
  'fmc_hpc_dp0_m2c_p': 'E4 MGT',
  'fmc_hpc_dp0_m2c_n': 'E3 MGT',
  'fmc_hpc_dp1_c2m_p': 'C4 MGT',
  'fmc_hpc_dp1_c2m_n': 'C3 MGT',
  'fmc_hpc_dp1_m2c_p': 'D6 MGT',
  'fmc_hpc_dp1_m2c_n': 'D5 MGT',
  'fmc_hpc_dp2_c2m_p': 'B2 MGT',
  'fmc_hpc_dp2_c2m_n': 'B1 MGT',
  'fmc_hpc_dp2_m2c_p': 'B6 MGT',
  'fmc_hpc_dp2_m2c_n': 'B5 MGT',
  'fmc_hpc_dp3_c2m_p': 'A4 MGT',
  'fmc_hpc_dp3_c2m_n': 'A3 MGT',
  'fmc_hpc_dp3_m2c_p': 'A8 MGT',
  'fmc_hpc_dp3_m2c_n': 'A7 MGT',
  'fmc_hpc_gbtclk0_m2c_p': 'C8 MGT',
  'fmc_hpc_gbtclk0_m2c_n': 'C7 MGT',
  'fmc_hpc_gbtclk1_m2c_p': 'E8 MGT',
  'fmc_hpc_gbtclk1_m2c_n': 'E7 MGT',
  'fmc_hpc_ha00_p': 'D12 LVCMOS25',
  'fmc_hpc_ha00_n': 'D13 LVCMOS25',
  'fmc_hpc_ha01_p': 'H14 LVCMOS25',
  'fmc_hpc_ha01_n': 'G14 LVCMOS25',
  'fmc_hpc_ha02_p': 'D11 LVCMOS25',
  'fmc_hpc_ha02_n': 'C11 LVCMOS25',
  'fmc_hpc_ha03_p': 'C12 LVCMOS25',
  'fmc_hpc_ha03_n': 'B12 LVCMOS25',
  'fmc_hpc_ha04_p': 'F11 LVCMOS25',
  'fmc_hpc_ha04_n': 'E11 LVCMOS25',
  'fmc_hpc_ha05_p': 'F15 LVCMOS25',
  'fmc_hpc_ha05_n': 'E16 LVCMOS25',
  'fmc_hpc_ha06_p': 'D14 LVCMOS25',
  'fmc_hpc_ha06_n': 'C14 LVCMOS25',
  'fmc_hpc_ha07_p': 'B14 LVCMOS25',
  'fmc_hpc_ha07_n': 'A15 LVCMOS25',
  'fmc_hpc_ha08_p': 'E14 LVCMOS25',
  'fmc_hpc_ha08_n': 'E15 LVCMOS25',
  'fmc_hpc_ha09_p': 'F12 LVCMOS25',
  'fmc_hpc_ha09_n': 'E13 LVCMOS25',
  'fmc_hpc_ha10_p': 'A11 LVCMOS25',
  'fmc_hpc_ha10_n': 'A12 LVCMOS25',
  'fmc_hpc_ha11_p': 'B13 LVCMOS25',
  'fmc_hpc_ha11_n': 'A13 LVCMOS25',
  'fmc_hpc_ha12_p': 'C15 LVCMOS25',
  'fmc_hpc_ha12_n': 'B15 LVCMOS25',
  'fmc_hpc_ha13_p': 'L16 LVCMOS25',
  'fmc_hpc_ha13_n': 'K16 LVCMOS25',
  'fmc_hpc_ha14_p': 'J16 LVCMOS25',
  'fmc_hpc_ha14_n': 'H16 LVCMOS25',
  'fmc_hpc_ha15_p': 'H15 LVCMOS25',
  'fmc_hpc_ha15_n': 'G15 LVCMOS25',
  'fmc_hpc_ha16_p': 'L15 LVCMOS25',
  'fmc_hpc_ha16_n': 'K15 LVCMOS25',
  'fmc_hpc_ha17_p': 'G13 LVCMOS25',
  'fmc_hpc_ha17_n': 'F13 LVCMOS25',
  'fmc_hpc_ha18_p': 'K14 LVCMOS25',
  'fmc_hpc_ha18_n': 'J14 LVCMOS25',
  'fmc_hpc_ha19_p': 'H11 LVCMOS25',
  'fmc_hpc_ha19_n': 'H12 LVCMOS25',
  'fmc_hpc_ha20_p': 'K13 LVCMOS25',
  'fmc_hpc_ha20_n': 'J13 LVCMOS25',
  'fmc_hpc_ha21_p': 'J11 LVCMOS25',
  'fmc_hpc_ha21_n': 'J12 LVCMOS25',
  'fmc_hpc_ha22_p': 'L11 LVCMOS25',
  'fmc_hpc_ha22_n': 'K11 LVCMOS25',
  'fmc_hpc_ha23_p': 'L12 LVCMOS25',
  'fmc_hpc_ha23_n': 'L13 LVCMOS25',
  'fmc_hpc_la00_p': 'C25 LVCMOS25',
  'fmc_hpc_la00_n': 'B25 LVCMOS25',
  'fmc_hpc_la01_p': 'D26 LVCMOS25',
  'fmc_hpc_la01_n': 'C26 LVCMOS25',
  'fmc_hpc_la02_p': 'H24 LVCMOS25',
  'fmc_hpc_la02_n': 'H25 LVCMOS25',
  'fmc_hpc_la03_p': 'H26 LVCMOS25',
  'fmc_hpc_la03_n': 'H27 LVCMOS25',
  'fmc_hpc_la04_p': 'G28 LVCMOS25',
  'fmc_hpc_la04_n': 'F28 LVCMOS25',
  'fmc_hpc_la05_p': 'G29 LVCMOS25',
  'fmc_hpc_la05_n': 'F30 LVCMOS25',
  'fmc_hpc_la06_p': 'H30 LVCMOS25',
  'fmc_hpc_la06_n': 'G30 LVCMOS25',
  'fmc_hpc_la07_p': 'E28 LVCMOS25',
  'fmc_hpc_la07_n': 'D28 LVCMOS25',
  'fmc_hpc_la08_p': 'E29 LVCMOS25',
  'fmc_hpc_la08_n': 'E30 LVCMOS25',
  'fmc_hpc_la09_p': 'B30 LVCMOS25',
  'fmc_hpc_la09_n': 'A30 LVCMOS25',
  'fmc_hpc_la10_p': 'D29 LVCMOS25',
  'fmc_hpc_la10_n': 'C30 LVCMOS25',
  'fmc_hpc_la11_p': 'G27 LVCMOS25',
  'fmc_hpc_la11_n': 'F27 LVCMOS25',
  'fmc_hpc_la12_p': 'C29 LVCMOS25',
  'fmc_hpc_la12_n': 'B29 LVCMOS25',
  'fmc_hpc_la13_p': 'A25 LVCMOS25',
  'fmc_hpc_la13_n': 'A26 LVCMOS25',
  'fmc_hpc_la14_p': 'B28 LVCMOS25',
  'fmc_hpc_la14_n': 'A28 LVCMOS25',
  'fmc_hpc_la15_p': 'C24 LVCMOS25',
  'fmc_hpc_la15_n': 'B24 LVCMOS25',
  'fmc_hpc_la16_p': 'B27 LVCMOS25',
  'fmc_hpc_la16_n': 'A27 LVCMOS25',
  'fmc_hpc_la17_p': 'F20 LVCMOS25',
  'fmc_hpc_la17_n': 'E20 LVCMOS25',
  'fmc_hpc_la18_p': 'F21 LVCMOS25',
  'fmc_hpc_la18_n': 'E21 LVCMOS25',
  'fmc_hpc_la19_p': 'G18 LVCMOS25',
  'fmc_hpc_la19_n': 'F18 LVCMOS25',
  'fmc_hpc_la20_p': 'E19 LVCMOS25',
  'fmc_hpc_la20_n': 'D19 LVCMOS25',
  'fmc_hpc_la21_p': 'A20 LVCMOS25',
  'fmc_hpc_la21_n': 'A21 LVCMOS25',
  'fmc_hpc_la22_p': 'C20 LVCMOS25',
  'fmc_hpc_la22_n': 'B20 LVCMOS25',
  'fmc_hpc_la23_p': 'B22 LVCMOS25',
  'fmc_hpc_la23_n': 'A22 LVCMOS25',
  'fmc_hpc_la24_p': 'A16 LVCMOS25',
  'fmc_hpc_la24_n': 'A17 LVCMOS25',
  'fmc_hpc_la25_p': 'G17 LVCMOS25',
  'fmc_hpc_la25_n': 'F17 LVCMOS25',
  'fmc_hpc_la26_p': 'B18 LVCMOS25',
  'fmc_hpc_la26_n': 'A18 LVCMOS25',
  'fmc_hpc_la27_p': 'C19 LVCMOS25',
  'fmc_hpc_la27_n': 'B19 LVCMOS25',
  'fmc_hpc_la28_p': 'D16 LVCMOS25',
  'fmc_hpc_la28_n': 'C16 LVCMOS25',
  'fmc_hpc_la29_p': 'C17 LVCMOS25',
  'fmc_hpc_la29_n': 'B17 LVCMOS25',
  'fmc_hpc_la30_p': 'D22 LVCMOS25',
  'fmc_hpc_la30_n': 'C22 LVCMOS25',
  'fmc_hpc_la31_p': 'G22 LVCMOS25',
  'fmc_hpc_la31_n': 'F22 LVCMOS25',
  'fmc_hpc_la32_p': 'D21 LVCMOS25',
  'fmc_hpc_la32_n': 'C21 LVCMOS25',
  'fmc_hpc_la33_p': 'H21 LVCMOS25',
  'fmc_hpc_la33_n': 'H22 LVCMOS25',
  'fmc_hpc_pg_m2c': 'J29 LVCMOS25',
  'fmc_hpc_prsnt_m2c_b': 'M20 LVCMOS25',
  'fmc_lpc_clk0_m2c_p': 'AF22 LVCMOS25',
  'fmc_lpc_clk0_m2c_n': 'AG23 LVCMOS25',
  'fmc_lpc_clk1_m2c_p': 'AG29 LVCMOS25',
  'fmc_lpc_clk1_m2c_n': 'AH29 LVCMOS25',
  'fmc_lpc_dp0_c2m_p': 'F2 MGT',
  'fmc_lpc_dp0_c2m_n': 'F1 MGT',
  'fmc_lpc_dp0_m2c_p': 'F6 MGT',
  'fmc_lpc_dp0_m2c_n': 'F5 MGT',
  'fmc_lpc_gbtclk0_m2c_p': 'N8 MGT',
  'fmc_lpc_gbtclk0_m2c_n': 'N7 MGT',
  'fmc_lpc_la00_p': 'AD23 LVCMOS25',
  'fmc_lpc_la00_n': 'AE24 LVCMOS25',
  'fmc_lpc_la01_p': 'AE23 LVCMOS25',
  'fmc_lpc_la01_n': 'AF23 LVCMOS25',
  'fmc_lpc_la02_p': 'AF20 LVCMOS25',
  'fmc_lpc_la02_n': 'AF21 LVCMOS25',
  'fmc_lpc_la03_p': 'AG20 LVCMOS25',
  'fmc_lpc_la03_n': 'AH20 LVCMOS25',
  'fmc_lpc_la04_p': 'AH21 LVCMOS25',
  'fmc_lpc_la04_n': 'AJ21 LVCMOS25',
  'fmc_lpc_la05_p': 'AG22 LVCMOS25',
  'fmc_lpc_la05_n': 'AH22 LVCMOS25',
  'fmc_lpc_la06_p': 'AK20 LVCMOS25',
  'fmc_lpc_la06_n': 'AK21 LVCMOS25',
  'fmc_lpc_la07_p': 'AG25 LVCMOS25',
  'fmc_lpc_la07_n': 'AH25 LVCMOS25',
  'fmc_lpc_la08_p': 'AJ22 LVCMOS25',
  'fmc_lpc_la08_n': 'AJ23 LVCMOS25',
  'fmc_lpc_la09_p': 'AK23 LVCMOS25',
  'fmc_lpc_la09_n': 'AK24 LVCMOS25',
  'fmc_lpc_la10_p': 'AJ24 LVCMOS25',
  'fmc_lpc_la10_n': 'AK25 LVCMOS25',
  'fmc_lpc_la11_p': 'AE25 LVCMOS25',
  'fmc_lpc_la11_n': 'AF25 LVCMOS25',
  'fmc_lpc_la12_p': 'AA20 LVCMOS25',
  'fmc_lpc_la12_n': 'AB20 LVCMOS25',
  'fmc_lpc_la13_p': 'AB24 LVCMOS25',
  'fmc_lpc_la13_n': 'AC25 LVCMOS25',
  'fmc_lpc_la14_p': 'AD21 LVCMOS25',
  'fmc_lpc_la14_n': 'AE21 LVCMOS25',
  'fmc_lpc_la15_p': 'AC24 LVCMOS25',
  'fmc_lpc_la15_n': 'AD24 LVCMOS25',
  'fmc_lpc_la16_p': 'AC22 LVCMOS25',
  'fmc_lpc_la16_n': 'AD22 LVCMOS25',
  'fmc_lpc_la17_p': 'AB27 LVCMOS25',
  'fmc_lpc_la17_n': 'AC27 LVCMOS25',
  'fmc_lpc_la18_p': 'AD27 LVCMOS25',
  'fmc_lpc_la18_n': 'AD28 LVCMOS25',
  'fmc_lpc_la19_p': 'AJ26 LVCMOS25',
  'fmc_lpc_la19_n': 'AK26 LVCMOS25',
  'fmc_lpc_la20_p': 'AF26 LVCMOS25',
  'fmc_lpc_la20_n': 'AF27 LVCMOS25',
  'fmc_lpc_la21_p': 'AG27 LVCMOS25',
  'fmc_lpc_la21_n': 'AG28 LVCMOS25',
  'fmc_lpc_la22_p': 'AJ27 LVCMOS25',
  'fmc_lpc_la22_n': 'AK28 LVCMOS25',
  'fmc_lpc_la23_p': 'AH26 LVCMOS25',
  'fmc_lpc_la23_n': 'AH27 LVCMOS25',
  'fmc_lpc_la24_p': 'AG30 LVCMOS25',
  'fmc_lpc_la24_n': 'AH30 LVCMOS25',
  'fmc_lpc_la25_p': 'AC26 LVCMOS25',
  'fmc_lpc_la25_n': 'AD26 LVCMOS25',
  'fmc_lpc_la26_p': 'AK29 LVCMOS25',
  'fmc_lpc_la26_n': 'AK30 LVCMOS25',
  'fmc_lpc_la27_p': 'AJ28 LVCMOS25',
  'fmc_lpc_la27_n': 'AJ29 LVCMOS25',
  'fmc_lpc_la28_p': 'AE30 LVCMOS25',
  'fmc_lpc_la28_n': 'AF30 LVCMOS25',
  'fmc_lpc_la29_p': 'AE28 LVCMOS25',
  'fmc_lpc_la29_n': 'AF28 LVCMOS25',
  'fmc_lpc_la30_p': 'AB29 LVCMOS25',
  'fmc_lpc_la30_n': 'AB30 LVCMOS25',
  'fmc_lpc_la31_p': 'AD29 LVCMOS25',
  'fmc_lpc_la31_n': 'AE29 LVCMOS25',
  'fmc_lpc_la32_p': 'Y30 LVCMOS25',
  'fmc_lpc_la32_n': 'AA30 LVCMOS25',
  'fmc_lpc_la33_p': 'AC29 LVCMOS25',
  'fmc_lpc_la33_n': 'AC30 LVCMOS25',
  'fmc_lpc_prsnt_m2c_b': 'J22 LVCMOS25',
  'fmc_c2m_pg': 'H29 LVCMOS25',
};

void main() {
  final board = HarborBoard.get('kc705');

  test('preset part, clock and speed grade', () {
    expect(board.name, 'kc705');
    expect(board.vendor, HarborFpgaVendor.openXc7);
    expect(board.device, 'xc7k325t');
    expect(board.package, 'ffg900');
    expect(board.speedGrade, '2');
    expect(board.oscillatorHz, 200000000);
    expect(board.clockPortName, 'clk');
    expect(board.clockNPortName, 'clk_n');
    expect(board.progCommand, contains('openFPGALoader -b kc705'));
    final t = board.fpgaTarget();
    expect(t.name, 'kintex7-xc7k325t');
    final mk = t.generateMakefile('Top');
    expect(mk, contains('FAMILY = kintex7'));
    expect(mk, contains('PART ?= \$(DEVICE)\$(PACKAGE)-2'));
  });

  test('key sites', () {
    for (final e in _expected.entries) {
      expect(board.pins[e.key], e.value, reason: e.key);
    }
  });

  test('XDC pin groups', () {
    for (final e in _xdcPins.entries) {
      expect(board.pins[e.key], e.value, reason: e.key);
    }
  });

  test('new groups have the expected pad counts', () {
    int count(String prefix) =>
        board.pins.keys.where((k) => k.startsWith(prefix)).length;
    expect(count('lcd_'), 7);
    expect(count('sd_'), 8);
    expect(count('flash_a['), 26);
    expect(count('flash_dq['), 12);
    expect(count('pmbus_'), 3);
    expect(count('user_'), 6);
    expect(count('fmc_hpc_la'), 68);
    expect(count('fmc_hpc_ha'), 48);
    expect(count('fmc_lpc_la'), 68);
    expect(count('fmc_hpc_clk'), 4);
    expect(count('fmc_lpc_clk'), 4);
    expect(board.pins.keys.where((k) => k.startsWith('fmc_hpc_hb')), isEmpty);
  });

  test('the BPI flash shares balls with the SPI flash', () {
    expect(board.pins['spi_io[0]'], 'P24 LVCMOS25');
    expect(board.pins.containsKey('flash_dq[0]'), isFalse);
    expect(board.pins.containsKey('flash_ce_n'), isFalse);
  });

  test('FMC pins are on VADJ and the others match the bank voltage', () {
    for (final e in board.pins.entries) {
      if (e.key.startsWith('fmc_') && !e.value.endsWith(' MGT')) {
        expect(e.value, endsWith(' LVCMOS25'), reason: e.key);
      }
      if (e.key.startsWith('lcd_') || e.key.startsWith('pmbus_')) {
        expect(e.value, endsWith(' LVCMOS15'), reason: e.key);
      }
    }
  });

  test('pad counts', () {
    int count(String prefix) =>
        board.pins.keys.where((k) => k.startsWith(prefix)).length;
    expect(count('sdram_dq['), 64);
    expect(count('sdram_dqs['), 8);
    expect(count('sdram_dqs_n['), 8);
    expect(count('sdram_dm['), 8);
    expect(count('sdram_addr['), 16);
    expect(count('sdram_ba['), 3);
    expect(count('pcie_rx'), 16);
    expect(count('pcie_tx'), 16);
    expect(count('led['), 8);
    expect(count('dip['), 4);
    expect(count('eth0_gmii_txd['), 8);
    expect(count('eth0_gmii_rxd['), 8);
    expect(count('hdmi_d['), 18);
  });

  test('every ball is used once', () {
    final byBall = <String, List<String>>{};
    for (final e in board.pins.entries) {
      byBall.putIfAbsent(e.value.split(' ').first, () => []).add(e.key);
    }
    expect(byBall.values.where((v) => v.length > 1), isEmpty);
  });

  test('the reset button is active high and matches the SoC port', () {
    expect(board.pins.containsKey('reset'), isTrue);
    expect(board.pins.containsKey('reset_n'), isFalse);
    expect(board.pins.containsKey('rst_n'), isFalse);
  });

  test('clock capability', () {
    expect(board.siteIsClockCapable(board.pins['clk']!), isTrue);
    expect(board.siteIsClockCapable(board.pins['eth0_gmii_rx_clk']!), isTrue);
    expect(board.siteIsClockCapable(board.pins['uart_tx']!), isFalse);
  });

  test('MGT pads have a package pin and no IOSTANDARD', () {
    final mgt = board.pins.keys
        .where((k) => board.pins[k]!.endsWith(' MGT'))
        .toList();
    expect(mgt, hasLength(2 + 32 + 2 + 4 + 2 + 26));
    final xdc = board.fpgaTarget(pins: mgt).generateConstraints();
    for (final port in mgt) {
      final line = xdc
          .split('\n')
          .singleWhere((l) => l.endsWith('[get_ports $port]'));
      expect(line, contains('PACKAGE_PIN'));
      expect(line, isNot(contains('IOSTANDARD')));
      expect(line, isNot(contains('MGT')));
    }
  });

  test('generated XDC', () {
    final xdc = board.fpgaTarget().generateConstraints();
    expect(
      xdc,
      contains(
        'set_property -dict {PACKAGE_PIN AD12 IOSTANDARD DIFF_SSTL15} '
        '[get_ports clk]',
      ),
    );
    expect(
      xdc,
      contains(
        'set_property -dict {PACKAGE_PIN AB7 IOSTANDARD LVCMOS15} '
        '[get_ports reset]',
      ),
    );
    expect(
      xdc,
      contains(
        'set_property -dict {PACKAGE_PIN AD4 IOSTANDARD SSTL15 '
        'IN_TERM UNTUNED_SPLIT_50} [get_ports sdram_dq[63]]',
      ),
    );
    expect(xdc, contains('create_clock -period 5.000 [get_ports clk]'));
    expect(
      xdc,
      contains(
        'set_property -dict {PACKAGE_PIN G25 IOSTANDARD LVCMOS25 '
        'PULLTYPE PULLUP} [get_ports pcie_perst_n]',
      ),
    );
  });

  test(
    'the DDR3 tree gives the DQ CLKDIV on CLKOUT5 and the XDC times it',
    () async {
      final soc = HarborSoC(
        name: 'Kc705DqDiv',
        compatible: 'test,kc705-dq-div',
        target: board.fpgaTarget(useHimbaechel: true),
        fabricKind: HarborFabricKind.axi4,
        fabricClockDomain: 'bus',
        clocks: const [
          HarborClockConfig(
            name: 'core',
            rate: HarborFixedClockRate(50000000),
            sourceFrequency: 200000000,
            source: HarborClockSource.ddr3Core,
            isPrimary: true,
          ),
          HarborClockConfig(
            name: 'bus',
            rate: HarborFixedClockRate(83333333),
            sourceFrequency: 200000000,
            source: HarborClockSource.ddr3Controller,
          ),
        ],
        xilinxDdr3Tree: const XilinxDdr3TreeSpec.kc705(coreClkHz: 50000000),
      );
      final tree = soc.xilinxDdr3Clocks!;
      expect(tree.ddrClkDiv90, isNotNull);
      final ddr = soc.addPeripheral(
        HarborDdr3(
          board: HarborDdr3Board.kc705(),
          baseAddress: 0x80000000,
          clockHz: (tree.controllerClkMhz * 1e6).round(),
          busAddressWidth: 32,
          busDataWidth: 32,
          protocol: HarborFabricKind.axi4,
          idWidth: 4,
          sameClock: true,
          target: soc.target,
          ddrCkMhz: tree.ddrCkMhz,
          useSpd: false,
        ),
        clockDomainName: 'bus',
      );
      ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
      ddr.input('ddr_ck90_fast').srcConnection! <= tree.ddrCk90;
      ddr.input('ddr_idelay_ref').srcConnection! <= tree.idelayRef;
      final dir = Directory.systemTemp.createTempSync('harbor_kc705_dq_div_');
      addTearDown(() async {
        dir.deleteSync(recursive: true);
        await Simulator.reset();
      });
      await soc.generateAll(dir);
      final top = File('${dir.path}/rtl/Kc705DqDiv.sv').readAsStringSync();
      // VCO 1000 MHz: /12 is the 83.33 MHz controller rate.
      expect(top, contains('.CLKFBOUT_MULT(5)'));
      expect(top, contains('.CLKOUT1_DIVIDE(12)'));
      expect(top, contains('.CLKOUT5_DIVIDE(12)'));
      expect(top, contains('.CLKOUT5_PHASE(112.5)'));
      expect(top, contains('ddr3clk_clkdiv90_bufg'));
      expect(top, contains('(* keep = 1 *) logic ddr_clkdiv90;'));
      final xdc = File('${dir.path}/Kc705DqDiv.xdc').readAsStringSync();
      expect(
        xdc,
        contains('create_clock -period 12.000 [get_nets ddr_clkdiv90]'),
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  group('DDR3 dbg_sel', () {
    Future<(HarborSoC, HarborDdr3)> build(
      String name, {
      bool pull = false,
    }) async {
      final soc = HarborSoC(
        name: name,
        compatible: 'test,kc705-dbg-sel',
        target: board.fpgaTarget(useHimbaechel: true),
        fabricKind: HarborFabricKind.axi4,
        fabricClockDomain: 'bus',
        clocks: const [
          HarborClockConfig(
            name: 'core',
            rate: HarborFixedClockRate(50000000),
            sourceFrequency: 200000000,
            source: HarborClockSource.ddr3Core,
            isPrimary: true,
          ),
          HarborClockConfig(
            name: 'bus',
            rate: HarborFixedClockRate(83333333),
            sourceFrequency: 200000000,
            source: HarborClockSource.ddr3Controller,
          ),
        ],
        xilinxDdr3Tree: const XilinxDdr3TreeSpec.kc705(coreClkHz: 50000000),
      );
      final tree = soc.xilinxDdr3Clocks!;
      final ddr = soc.addPeripheral(
        HarborDdr3(
          board: HarborDdr3Board.kc705(),
          baseAddress: 0x80000000,
          clockHz: (tree.controllerClkMhz * 1e6).round(),
          busAddressWidth: 32,
          busDataWidth: 32,
          protocol: HarborFabricKind.axi4,
          idWidth: 4,
          sameClock: true,
          target: soc.target,
          ddrCkMhz: tree.ddrCkMhz,
          useSpd: false,
        ),
        clockDomainName: 'bus',
      );
      ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
      ddr.input('ddr_ck90_fast').srcConnection! <= tree.ddrCk90;
      ddr.input('ddr_idelay_ref').srcConnection! <= tree.idelayRef;
      if (pull) soc.exposePin(ddr, 'dbg_sel');
      return (soc, ddr);
    }

    tearDown(Simulator.reset);

    test('a dbg_sel that nothing drives is 0', () async {
      final (soc, ddr) = await build('Kc705DbgSelTie');
      final dir = Directory.systemTemp.createTempSync('harbor_kc705_dbg_sel_');
      addTearDown(() => dir.deleteSync(recursive: true));
      await soc.generateAll(dir);
      expect(soc.tryInput('${ddr.name}_dbg_sel'), isNull);
      final sel = ddr.input('dbg_sel');
      expect(sel.value.isValid, isTrue);
      expect(sel.value.toInt(), 0);
      expect(sel.srcConnection!.srcConnection, isA<Const>());
      final sv = File('${dir.path}/rtl/Kc705DbgSelTie.sv').readAsStringSync();
      expect(sv, contains(".dbg_sel(8'h0)"));
    });

    test('a dbg_sel pulled up to the SoC is a SoC input', () async {
      final (soc, ddr) = await build('Kc705DbgSelPull', pull: true);
      await soc.build();
      final top = soc.input('${ddr.name}_dbg_sel');
      expect(top.width, ddr.debugSelWidth);
      top.put(0x5a);
      expect(ddr.input('dbg_sel').value.toInt(), 0x5a);
    });
  });

  group('PCIe', () {
    const pcie = [
      'clk',
      'clk_n',
      'pcie_refclk_p',
      'pcie_refclk_n',
      'pcie_perst_n',
      'pcie_rxp[0]',
      'pcie_rxn[0]',
      'pcie_txp[0]',
      'pcie_txn[0]',
    ];
    const fasmLines = [
      'GTX_CHANNEL_3_X219Y254.GTXE2_CHANNEL.GTREFCLK1_USED',
      'GTX_COMMON_X219Y231.GTXE2_COMMON.GTREFCLK0_USED',
      'GTX_COMMON_X219Y231.GTXE2_COMMON.GTREFCLK1_USED',
    ];

    test('lane 0 and the reference clock pins', () {
      expect(board.pins['pcie_rxp[0]'], 'M6 MGT');
      expect(board.pins['pcie_rxn[0]'], 'M5 MGT');
      expect(board.pins['pcie_txp[0]'], 'L4 MGT');
      expect(board.pins['pcie_txn[0]'], 'L3 MGT');
      expect(board.pins['pcie_refclk_p'], 'U8 MGT');
      expect(board.pins['pcie_refclk_n'], 'U7 MGT');
      expect(board.pins['pcie_perst_n'], startsWith('G25 LVCMOS25'));
    });

    test('the board declares the inter-quad reference clock patch', () {
      expect(board.bitstreamPatches, hasLength(1));
      final patch = board.bitstreamPatches.single;
      expect(patch.whenPin, 'pcie_refclk_p');
      expect(patch.fasmLines, fasmLines);
      expect(patch.frames, hasLength(1));
      expect(patch.frames.single.frame, 0x00002C9F);
      expect(patch.frames.single.word, 46);
      expect(patch.frames.single.orMask, 0x00020000);
      expect(patch.frames.single.frameText, '0x00002C9F');
      expect(patch.frames.single.maskText, '0x00020000');
    });

    test('the Makefile appends the FASM lines after nextpnr', () {
      final mk = board.fpgaTarget(pins: pcie).generateMakefile('Top');
      final lines = mk.split('\n');
      final nextpnr = lines.indexWhere((l) => l.contains('nextpnr-himbaechel'));
      final frames = lines.indexWhere((l) => l.contains('fasm2frames'));
      final echoes = [
        for (final f in fasmLines) lines.indexOf("\techo '$f' >> \$(TOP).fasm"),
      ];
      for (final i in echoes) {
        expect(i, greaterThan(nextpnr));
        expect(i, lessThan(frames));
      }
      expect(echoes, [...echoes]..sort());
    });

    test('the Makefile sets the frame bit after fasm2frames', () {
      final mk = board.fpgaTarget(pins: pcie).generateMakefile('Top');
      final lines = mk.split('\n');
      final frames = lines.indexWhere((l) => l.contains('fasm2frames'));
      final perl = lines.indexWhere((l) => l.contains('perl -pi -e'));
      final bit = lines.indexWhere((l) => l.contains('xc7frames2bit'));
      expect(perl, frames + 1);
      expect(perl, lessThan(bit));
      expect(lines[perl], contains('0x00002C9F'));
      expect(lines[perl], contains(r'$$w[46]'));
      expect(lines[perl], contains('0x00020000'));
      expect(lines[perl], endsWith(r'$(TOP).frames'));
    });

    test('the frame recipe patches one frame and one word', () {
      final mk = board.fpgaTarget(pins: pcie).generateMakefile('Top');
      final recipe = mk
          .split('\n')
          .firstWhere((l) => l.contains('perl -pi -e'));
      expect(recipe, contains(r'/^0x00002C9F\s/i'));
      expect(recipe, contains(r'$$w[46] = sprintf("0x%08X", '));
      expect(recipe, contains(r'hex($$w[46]) | 0x00020000'));
      expect(recipe, contains('die "frame 0x00002C9F is not in the frames'));
      expect(recipe, endsWith(r'$(TOP).frames'));
    });

    test('the patch follows the ports of the design', () {
      final target = board.fpgaTarget();
      expect(target.generateMakefile('Top'), contains('GTXE2'));
      expect(
        target.generateMakefile('Top', knownPorts: {'clk', 'uart_tx'}),
        isNot(contains('GTXE2')),
      );
      expect(
        target.generateMakefile('Top', knownPorts: {'pcie_refclk_p'}),
        allOf(contains('GTXE2'), contains('perl')),
      );
    });

    test('a speed grade suffix keeps the patch', () {
      final b = HarborBoard.get('kc705:3');
      expect(b.bitstreamPatches, hasLength(1));
    });

    test('fpgaTarget takes extra constraints and keeps the patch', () {
      final t = board.fpgaTarget(
        pins: pcie,
        extraConstraints: const {'rate': 'create_clock -period 4 [get_nets x]'},
      );
      expect(t.extraConstraints, hasLength(1));
      expect(t.bitstreamPatches, hasLength(1));
      expect(t.generateMakefile('Top'), contains('GTXE2'));
    });

    test('the Xilinx named constructors take bitstream patches', () {
      const patch = HarborBitstreamPatch(whenPin: 'x', fasmLines: ['A.B.C']);
      final targets = [
        HarborFpgaTarget.spartan7(
          device: 'xc7s50',
          package: 'csga324',
          useOpenXc7: true,
          pinMap: const {'x': 'A1'},
          bitstreamPatches: const [patch],
        ),
        HarborFpgaTarget.artix7(
          device: 'xc7a35t',
          package: 'cpg236',
          useOpenXc7: true,
          pinMap: const {'x': 'A1'},
          bitstreamPatches: const [patch],
        ),
        HarborFpgaTarget.kintex7(
          device: 'xc7k325t',
          package: 'ffg900',
          useOpenXc7: true,
          pinMap: const {'x': 'A1'},
          bitstreamPatches: const [patch],
        ),
      ];
      for (final t in targets) {
        expect(t.bitstreamPatches, hasLength(1), reason: t.name);
        expect(t.generateMakefile('Top'), contains("echo 'A.B.C'"));
      }
    });

    test('a KC705 target with the refclk pin and no patch throws', () {
      final rebuilt = HarborFpgaTarget.kintex7(
        device: 'xc7k325t',
        package: 'ffg900',
        useOpenXc7: true,
        pinMap: const {'pcie_refclk_p': 'U8 MGT'},
      );
      expect(() => rebuilt.generateMakefile('Top'), throwsStateError);
      expect(
        () => rebuilt.generateMakefile('Top', knownPorts: {'clk'}),
        returnsNormally,
      );
      expect(
        () => rebuilt.generateMakefile('Top', knownPorts: {'pcie_refclk_p'}),
        throwsStateError,
      );
    });

    test('a failed patch does not leave a file behind', () {
      final mk = board.fpgaTarget(pins: pcie).generateMakefile('Top');
      expect(mk, contains('\n.DELETE_ON_ERROR:\n'));
      // The recipe of the fasm rule has no break from nextpnr to the patch.
      final lines = mk.split('\n');
      final first = lines.indexWhere(
        (l) => l.startsWith('\t') && l.contains('nextpnr-himbaechel'),
      );
      final last = lines.indexWhere((l) => l.contains('GTREFCLK1_USED'));
      expect(lines.indexOf('.DELETE_ON_ERROR:'), lessThan(first));
      for (var i = first; i <= last; i++) {
        expect(lines[i], startsWith('\t'), reason: lines[i]);
      }
      expect(
        board.fpgaTarget(pins: ['clk', 'clk_n']).generateMakefile('Top'),
        contains('\n.DELETE_ON_ERROR:\n'),
      );
    });

    test('FASM lines with shell characters are rejected', () {
      for (final bad in ["A'B", r'A$B', 'A\nB']) {
        final target = HarborFpgaTarget.kintex7(
          device: 'xc7k325t',
          package: 'ffg900',
          useOpenXc7: true,
          pinMap: const {'x': 'A1'},
          bitstreamPatches: [
            HarborBitstreamPatch(whenPin: 'x', fasmLines: [bad]),
          ],
        );
        expect(() => target.generateMakefile('Top'), throwsArgumentError);
      }
    });

    test('there is no patch without the PCIe reference clock', () {
      final mk = board
          .fpgaTarget(pins: ['clk', 'clk_n', 'uart_tx'])
          .generateMakefile('Top');
      expect(mk, isNot(contains('GTXE2')));
      expect(mk, isNot(contains('perl')));
    });

    test('other boards have no patch', () {
      for (final name in HarborBoard.byName.keys.where((n) => n != 'kc705')) {
        final b = HarborBoard.get(name);
        expect(b.bitstreamPatches, isEmpty, reason: name);
        expect(
          b.fpgaTarget(ddrDllOn: true).generateMakefile('Top'),
          isNot(contains('perl')),
        );
      }
    });
  });
}
