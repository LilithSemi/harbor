import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

HarborDeviceContext _ctx(
  HarborDeviceTarget target, {
  HarborBoard? board,
  int fabricHz = 50000000,
  Map<String, int> clocks = const {},
}) => HarborDeviceContext.fromValues(
  board: board,
  target: target,
  fabricHz: fabricHz,
  busAddressWidth: 32,
  busDataWidth: 32,
  clocks: clocks,
);

List<HarborDeviceIssue> _issues(String text, HarborDeviceContext ctx) {
  final set = HarborDeviceSet.standard();
  final issues = <HarborDeviceIssue>[];
  final specs = set.parseAll([text], ctx, issues);
  final device = set.devices.firstWhere((d) => d.type == 'ps2');
  for (final s in specs) {
    issues.addAll(device.check(s, ctx));
  }
  return issues;
}

void main() {
  tearDown(Simulator.reset);

  test('a nexys-video SoC has the ps2 pads on the board pins', () async {
    final board = HarborBoard.get('nexys-video');
    final target = board.fpgaTarget(
      pins: const ['ps2_clk', 'ps2_data'],
      frequency: 50000000,
    );
    final soc = HarborSoC(
      name: 'Ps2NexysSoc',
      compatible: 'test,ps2-nexys',
      target: target,
    );
    final ctx = _ctx(target, board: board);
    final set = HarborDeviceSet.standard();
    final issues = <HarborDeviceIssue>[];
    final specs = set.parseAll(['ps2=ps2:0x10030000'], ctx, issues);
    expect(issues, isEmpty);
    expect(set.check(specs, ctx), isEmpty);
    set.apply(soc, specs, ctx);
    await soc.build();
    expect(soc.inOuts.keys, containsAll(['ps2_clk', 'ps2_data']));
    expect(soc.inputs.keys, isNot(contains('ps2_clk_in')));
    for (final p in HarborPs2.countPorts) {
      expect(soc.outputs.keys, contains('ps2_$p'));
      expect(soc.statusPorts, contains('ps2_$p'));
    }
    expect(target.missingPins({'ps2_clk': 1, 'ps2_data': 1}), isEmpty);
    final xdc = target.generateConstraints(
      knownPorts: {...soc.inputs.keys, ...soc.outputs.keys, ...soc.inOuts.keys},
    );
    expect(xdc, contains('W17'));
    expect(xdc, contains('N13'));
    final sv = SynthBuilder(soc, SystemVerilogSynthesizer()).synthesisResults
        .expand((r) => r.toSynthFileContents())
        .map((f) => f.contents)
        .join('\n');
    expect(sv, contains('module HarborOpenDrainPad'));
    expect(sv, contains("assign pad = oe ? 1'b0 : 1'bz;"));
  });

  test('a sim SoC has split ps2 lines', () async {
    const target = HarborSimTarget(frequency: 50000000);
    final soc = HarborSoC(
      name: 'Ps2SimSoc',
      compatible: 'test,ps2-sim',
      target: target,
    );
    final ctx = _ctx(target);
    final set = HarborDeviceSet.standard();
    final issues = <HarborDeviceIssue>[];
    final specs = set.parseAll(['ps2=ps2:0x10030000'], ctx, issues);
    expect(issues, isEmpty);
    set.apply(soc, specs, ctx);
    await soc.build();
    expect(soc.inputs.keys, containsAll(['ps2_clk_in', 'ps2_data_in']));
    expect(
      soc.outputs.keys,
      containsAll(['ps2_clk_oe', 'ps2_clk_out', 'ps2_data_oe']),
    );
  });

  test('check rejects an unknown rate, bad params and a long filter', () {
    const target = HarborSimTarget(frequency: 50000000);
    final ctx = _ctx(target, clocks: const {'slow': 500000});
    expect(_issues('ps2:0x1000', ctx), isEmpty);
    expect(_issues('ps2:0x1000:clock=nope', ctx), isNotEmpty);
    expect(_issues('ps2:0x1000', _ctx(target, fabricHz: 0)), hasLength(1));
    expect(_issues('ps2:0x1000:clock=slow', ctx), hasLength(1));
    expect(_issues('ps2:0x1000:depth=12', ctx), isNotEmpty);
    expect(_issues('ps2:0x1000:depth=512', ctx), isNotEmpty);
    expect(_issues('ps2:0x1000:filter-ns=6000', ctx), isNotEmpty);
    expect(_issues('ps2:0x1000:filter-ns=5000', ctx), isEmpty);
  });
}
