import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _devices = ['i2c:0x10000000'];
const _spiPins = ['spi0_cs', 'spi0_mosi', 'spi0_miso', 'spi0_sck'];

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
  _clashTests();

  test('the asic pad plan places the i2c and spi pads', () async {
    final soc = await _build(_asic(null), [..._devices, 'spi:0x10002000']);
    final ports = HarborPadPort.fromModule(soc, clocks: {'clk'});
    final kinds = {for (final p in ports) p.name: p.kind};
    expect(kinds['i2c0_scl'], HarborPadKind.bidir);
    expect(kinds['i2c0_sda'], HarborPadKind.bidir);
    expect(kinds['spi0_miso'], HarborPadKind.input);
    for (final p in ['spi0_cs', 'spi0_mosi', 'spi0_sck']) {
      expect(kinds[p], HarborPadKind.output, reason: p);
    }
    final scl = ports.firstWhere((p) => p.name == 'i2c0_scl');
    expect(scl.outputEnable, 'i2c0_scl_oe');
    expect(scl.inputName, 'i2c0_scl_in');

    final plan = HarborPadPlan.build(ports: ports, library: _gf180.padLibrary);
    final placed = {
      for (final p in plan.all)
        if (p.port != null) p.port!.name,
    };
    expect(placed, containsAll(['i2c0_scl', 'i2c0_sda', ..._spiPins]));
  });

  test('an fpga board gets inout i2c pads and the spi iface pins', () async {
    final board = HarborBoard.get('arty-s7-50');
    final target = board.fpgaTarget(
      pins: const [],
      frequency: 12000000,
      extraPins: {
        'i2c0_scl': 'P17 LVCMOS33',
        'i2c0_sda': 'P18 LVCMOS33',
        for (final MapEntry(key: role, value: site)
            in board.interfaces['pmod@ja']!.entries)
          'spi0_$role': site,
      },
    );
    final soc = await _build(target, [
      ..._devices,
      'spi:0x10002000:iface=pmod@ja',
    ], board: board);
    expect(soc.inOuts.keys, containsAll(['i2c0_scl', 'i2c0_sda']));
    expect(soc.inputs.keys, contains('spi0_miso'));
    expect(soc.outputs.keys, containsAll(['spi0_cs', 'spi0_mosi', 'spi0_sck']));
    expect(soc.inputs.keys, isNot(contains('i2c0_scl_in')));
    expect(
      target.missingPins({
        for (final n in ['i2c0_scl', 'i2c0_sda', ..._spiPins]) n: 1,
      }),
      isEmpty,
    );
  });

  test('the orangecrab feather i2c and spi reach their balls', () async {
    final board = HarborBoard.get('orangecrab-25f');
    final target = board.fpgaTarget(
      pins: const ['clk', 'uart_tx', 'uart_rx', 'i2c_scl', 'i2c_sda'],
      extraPins: {
        for (final MapEntry(key: role, value: site)
            in board.interfaces['feather']!.entries)
          'spi1_$role': site,
      },
    );
    final soc = await _build(target, [
      'i2c=i2c:0x10005000',
      'spi1=spi:0x10002000:iface=feather',
    ], board: board);
    final ports = {...soc.inputs.keys, ...soc.outputs.keys, ...soc.inOuts.keys};
    final lpf = target.generateConstraints(knownPorts: ports);
    for (final (port, site) in [
      ('i2c_sda', 'C10'),
      ('i2c_scl', 'C9'),
      ('spi1_miso', 'N15'),
      ('spi1_sck', 'R17'),
      ('spi1_mosi', 'N16'),
      ('spi1_cs', 'B8'),
    ]) {
      expect(lpf, contains('LOCATE COMP "$port" SITE "$site";'), reason: port);
    }
    expect(lpf, contains('IOBUF PORT "i2c_sda" IO_TYPE=LVCMOS33 PULLMODE=UP;'));
    expect(lpf, contains('IOBUF PORT "spi1_sck" IO_TYPE=LVCMOS33;'));
    expect(soc.inOuts.keys, containsAll(['i2c_scl', 'i2c_sda']));
  });
}

HarborSoC _kc705Soc(HarborFpgaTarget target) => HarborSoC(
  name: 'ClashSoc',
  compatible: 'test,clash',
  target: target,
  fabricKind: HarborFabricKind.axi4,
  clocks: [
    HarborClockConfig.fixed(
      name: 'sys',
      frequency: 50000000,
      sourceFrequency: 200000000,
    ),
  ],
);

void _clashTests() {
  final board = HarborBoard.get('kc705');
  final target = board.fpgaTarget(
    pins: const [],
    frequency: 50000000,
    ddrDllOn: true,
  );
  final ctx = HarborDeviceContext.fromValues(
    board: board,
    target: target,
    fabricHz: 50000000,
    fabric: HarborFabricKind.axi4,
    busAddressWidth: 32,
    busDataWidth: 32,
  );
  final set = HarborDeviceSet.standard();

  List<HarborDeviceSpec> specs(List<String> texts) {
    final issues = <HarborDeviceIssue>[];
    final out = set.parseAll(texts, ctx, issues);
    expect(issues, isEmpty);
    return out;
  }

  Matcher clash(String text) => throwsA(
    isA<StateError>().having((e) => e.message, 'message', contains(text)),
  );

  test('an i2c named i2c clashes with the dram SPD pads', () {
    final soc = _kc705Soc(target);
    expect(
      () => set.apply(
        soc,
        specs(['dram:0x80000000:1G', 'i2c=i2c:0x10000000']),
        ctx,
      ),
      clash('i2c: the pad i2c_scl is also on dram0'),
    );
    expect(soc.inOuts, isEmpty);
    expect(soc.peripherals, isEmpty);
  });

  test('an i2c named i2c clashes with the kc705 shared i2c pads', () {
    final soc = _kc705Soc(target);
    soc.addKc705I2c(baseAddress: 0x10009000);
    expect(
      () => set.apply(soc, specs(['i2c=i2c:0x10000000']), ctx),
      clash('i2c: the pad i2c_sda is also on a port of the SoC'),
    );
  });

  test('the dram gives its SPD pads as extra ports', () {
    final s = specs(['dram:0x80000000:1G']).single;
    final dram = set.devices.firstWhere((d) => d.type == 'dram');
    expect(dram.build(s, ctx).extraPorts, ['i2c_scl', 'i2c_sda']);
  });

  test('another name has no clash with the kc705 shared i2c pads', () {
    final soc = _kc705Soc(target);
    soc.addKc705I2c(baseAddress: 0x10009000);
    set.apply(soc, specs(['i2c1=i2c:0x10000000']), ctx);
    expect(soc.inOuts.keys, containsAll(['i2c_scl', 'i2c1_scl']));
  });
}
