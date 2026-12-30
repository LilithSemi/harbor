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

  test('a target with no known cells is refused', () {
    for (final target in [
      HarborDeviceTarget.parse('ice40:up5k:sg48'),
      HarborDeviceTarget.parse('ecp5:LFE5U-85F:CABGA381'),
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
