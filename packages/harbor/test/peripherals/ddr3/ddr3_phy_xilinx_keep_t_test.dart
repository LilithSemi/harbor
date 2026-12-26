import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

/// The `.port(net)` of instance [inst] in [sv].
String? _pin(String sv, String inst, String port) {
  final m = RegExp('\\s$inst\\(([^;]*)\\);').firstMatch(sv);
  if (m == null) return null;
  return RegExp('\\.$port\\(([^)]*)\\)').firstMatch(m.group(1)!)?.group(1);
}

void main() {
  tearDown(Simulator.reset);

  test('each DQ lane and each DQS has its own kept T1 flop', () async {
    final ddr = HarborDdr3(
      board: HarborDdr3Board.artyS7(alignedDqClkDiv: false),
      baseAddress: 0x80000000,
      clockHz: 83333333,
      protocol: HarborFabricKind.axi4,
      busDataWidth: 64,
      idWidth: 4,
    );
    await ddr.build();
    // The flow sets keep on the flop cells of every preserved module.
    expect(harborSynthesisMarks(ddr).preserve, contains('Ddr3KeepFlop_i1'));
    final sv = SynthBuilder(
      ddr,
      SystemVerilogSynthesizer(),
    ).getSynthFileContents().map((f) => f.contents).join('\n');
    final def = RegExp(
      r'module (Ddr3KeepFlop_i1) \([\s\S]*?endmodule',
    ).firstMatch(sv);
    expect(def, isNotNull, reason: 'the kept flop module');
    expect(def!.group(0), contains('(* keep = "true" *) logic q_r;'));
    const lanes = 2;
    final allT1 = {
      for (final m in RegExp(
        r'\s(dqs?_oserdes_\d+)\([^;]*?\.T1\(([^)]*)\)',
      ).allMatches(sv))
        m.group(1)!: m.group(2)!,
    };
    final seen = <String>{};
    for (var l = 0; l < lanes; l++) {
      for (final (flop, sers) in [
        (
          'dq_t_${l}_io',
          [for (var b = 0; b < 8; b++) 'dq_oserdes_${8 * l + b}'],
        ),
        ('dqs_t_${l}_io', ['dqs_oserdes_$l']),
      ]) {
        expect(
          RegExp('Ddr3KeepFlop_i1\\s+$flop\\(').hasMatch(sv),
          isTrue,
          reason: '$flop is a kept flop',
        );
        final q = _pin(sv, flop, 'q');
        expect(q, isNotNull, reason: '$flop output');
        expect(seen.add(q!), isTrue, reason: '$flop has its own net');
        final driven = [
          for (final e in allT1.entries)
            if (e.value == q) e.key,
        ]..sort();
        expect(driven, [...sers]..sort(), reason: '$flop drives only its T1');
      }
    }
  });
}
