import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _devices = ['i2c:0x10000000'];

final _gf180 = Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD');

/// Applies [texts] to a new SoC on [target] and builds it.
Future<HarborSoC> _build(
  HarborDeviceTarget target,
  List<String> texts, {
  HarborBoard? board,
}) async {
  final soc = HarborSoC(
    name: 'PadDevSoc',
    compatible: 'test,pad-dev',
    target: target,
  );
  final ctx = HarborDeviceContext.fromValues(
    board: board,
    target: target,
    fabricHz: 12000000,
    busAddressWidth: 32,
    busDataWidth: 32,
  );
  final set = HarborDeviceSet.standard();
  final issues = <HarborDeviceIssue>[];
  final specs = set.parseAll(texts, ctx, issues);
  expect(issues, isEmpty);
  set.apply(soc, specs, ctx);
  await soc.build();
  return soc;
}

HarborAsicTarget _asic(HarborPadPlan? plan) => HarborAsicTarget(
  provider: _gf180,
  topCell: 'PadDevSoc',
  frequency: 12000000,
  padPlan: plan,
);

void main() {
  tearDown(Simulator.reset);

  test('the asic pad plan places the i2c pads', () async {
    final soc = await _build(_asic(null), _devices);
    final ports = HarborPadPort.fromModule(soc, clocks: {'clk'});
    final kinds = {for (final p in ports) p.name: p.kind};
    expect(kinds['i2c0_scl'], HarborPadKind.bidir);
    expect(kinds['i2c0_sda'], HarborPadKind.bidir);
    final scl = ports.firstWhere((p) => p.name == 'i2c0_scl');
    expect(scl.outputEnable, 'i2c0_scl_oe');
    expect(scl.inputName, 'i2c0_scl_in');

    final plan = HarborPadPlan.build(ports: ports, library: _gf180.padLibrary);
    final placed = {
      for (final p in plan.all)
        if (p.port != null) p.port!.name,
    };
    expect(placed, containsAll(['i2c0_scl', 'i2c0_sda']));
  });

  test('an fpga board gets inout i2c pads', () async {
    final board = HarborBoard.get('arty-s7-50');
    final target = board.fpgaTarget(
      pins: const [],
      frequency: 12000000,
      extraPins: const {'i2c0_scl': 'P17 LVCMOS33', 'i2c0_sda': 'P18 LVCMOS33'},
    );
    final soc = await _build(target, _devices, board: board);
    expect(soc.inOuts.keys, containsAll(['i2c0_scl', 'i2c0_sda']));
    expect(soc.inputs.keys, isNot(contains('i2c0_scl_in')));
    expect(
      target.missingPins({
        for (final n in ['i2c0_scl', 'i2c0_sda']) n: 1,
      }),
      isEmpty,
    );
  });
}
