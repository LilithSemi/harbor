import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  Future<String> verilogOf(HarborDeviceTarget target) async {
    final ring = HarborNoiseRing(Logic(), cells: 5, target: target);
    await ring.build();
    return SynthBuilder(
      ring,
      SystemVerilogSynthesizer(),
    ).getSynthFileContents().map((f) => f.contents).join();
  }

  HarborAsicTarget asic(PdkProvider pdk) =>
      HarborAsicTarget(provider: pdk, topCell: 'top');

  test('a ring has one cell of the target for each stage', () async {
    for (final (target, nand, inverter, last) in [
      (
        HarborDeviceTarget.parse('kintex7:xc7k325t:ffg900'),
        "LUT2 #(.INIT(4'h7))",
        "LUT1 #(.INIT(2'h1))",
        '(.I0(node[3]), .O(node[4]))',
      ),
      (
        HarborFpgaTarget.kintex7(
          device: 'xc7k325t',
          package: 'ffg900',
          useOpenXc7: false,
        ),
        "LUT2 #(.INIT(4'h7))",
        "LUT1 #(.INIT(2'h1))",
        '(.I0(node[3]), .O(node[4]))',
      ),
      (
        asic(Gf180mcuProvider(pdkRoot: '')),
        'gf180mcu_fd_sc_mcu7t5v0__nand2_1',
        'gf180mcu_fd_sc_mcu7t5v0__inv_1',
        '(.I(node[3]), .ZN(node[4]))',
      ),
      (
        asic(Sky130Provider(pdkRoot: '')),
        'sky130_fd_sc_hd__nand2_1',
        'sky130_fd_sc_hd__inv_1',
        '(.A(node[3]), .Y(node[4]))',
      ),
    ]) {
      final verilog = await verilogOf(target);
      expect('$nand cell_'.allMatches(verilog), hasLength(1));
      expect('$inverter cell_'.allMatches(verilog), hasLength(4));
      expect(verilog, contains('$nand cell_0 (.'));
      expect(verilog, contains('$inverter cell_4 $last;'));
      expect('(* keep'.allMatches(verilog), hasLength(6));
      if (target is HarborFpgaTarget) {
        expect('DONT_TOUCH = "TRUE"'.allMatches(verilog), hasLength(5));
        expect(verilog, contains('ALLOW_COMBINATORIAL_LOOPS = "TRUE"'));
      }
    }
  });

  test('ecp5 and ice40 rings are LUT4 cells with keep', () async {
    for (final (target, nand, inverter, first, last) in [
      (
        HarborDeviceTarget.parse('ecp5:lfe5u-25f:CSFBGA285'),
        "LUT4 #(.INIT(16'h7777))",
        "LUT4 #(.INIT(16'h5555))",
        ".A(node[4]), .B(enable), .C(1'b0), .D(1'b0), .Z(node[0])",
        ".A(node[3]), .B(1'b0), .C(1'b0), .D(1'b0), .Z(node[4])",
      ),
      (
        HarborDeviceTarget.parse('ice40:up5k:sg48'),
        "SB_LUT4 #(.LUT_INIT(16'h0FFF))",
        "SB_LUT4 #(.LUT_INIT(16'h00FF))",
        ".I3(node[4]), .I2(enable), .I0(1'b0), .I1(1'b0), .O(node[0])",
        ".I3(node[3]), .I0(1'b0), .I1(1'b0), .I2(1'b0), .O(node[4])",
      ),
    ]) {
      final verilog = await verilogOf(target);
      expect('(* keep *) $nand cell_'.allMatches(verilog), hasLength(1));
      expect('(* keep *) $inverter cell_'.allMatches(verilog), hasLength(4));
      expect(verilog, contains('$nand cell_0 ($first);'));
      expect(verilog, contains('$inverter cell_4 ($last);'));
      expect(verilog, contains('(* keep *) logic [4:0] node;'));
      expect(verilog, isNot(contains('DONT_TOUCH')));
      expect(HarborNoiseRing.nextpnrFlags(target), ['--ignore-loops']);
    }
  });

  test('each target has four odd ring lengths', () {
    final xilinx = HarborDeviceTarget.parse('kintex7:xc7k325t:ffg900');
    final ecp5 = HarborDeviceTarget.parse('ecp5:lfe5u-25f:CSFBGA285');
    final ice40 = HarborDeviceTarget.parse('ice40:up5k:sg48');
    final sky = asic(Sky130Provider(pdkRoot: ''));
    expect(HarborNoiseRing.lengths(xilinx), [5, 7, 9, 11]);
    expect(HarborNoiseRing.lengths(ecp5), [5, 7, 9, 11]);
    expect(HarborNoiseRing.lengths(ice40), [3, 5, 7, 9]);
    expect(HarborNoiseRing.lengths(sky), [5, 7, 9, 11]);
    for (final target in [xilinx, sky]) {
      expect(HarborNoiseRing.nextpnrFlags(target), isEmpty);
    }
    expect(() => HarborNoiseRing.lengths(null), throwsArgumentError);
  });

  test('a target with no known cells is refused', () {
    for (final target in [
      const HarborFpgaTarget.cyclone4e(),
      const HarborSimTarget(),
      null,
    ]) {
      expect(HarborNoiseRing.supports(target), isFalse);
      expect(
        () => HarborNoiseRing(Logic(), cells: 5, target: target),
        throwsArgumentError,
      );
    }
  });

  test('a ring needs an odd number of cells', () {
    final target = HarborDeviceTarget.parse('kintex7:xc7k325t:ffg900');
    for (final cells in [1, 4]) {
      expect(
        () => HarborNoiseRing(Logic(), cells: cells, target: target),
        throwsArgumentError,
      );
    }
  });
}
