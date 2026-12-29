import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

final _xdcLine = RegExp(
  r'^set_property -dict \{PACKAGE_PIN (\S+) IOSTANDARD (\S+)(.*)\} '
  r'\[get_ports (\S+)\]$',
);

({HarborSoC soc, HarborSharedI2c i2c, HarborSharedI2c pmbus}) _soc() {
  final board = HarborBoard.get('kc705');
  final target = board.fpgaTarget(useHimbaechel: true);
  final soc = HarborSoC(
    name: 'Kc705I2c',
    compatible: 'test,kc705-i2c',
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
  soc.addPeripheral(
    HarborSram(
      baseAddress: 0x80000000,
      size: 0x10000,
      busAddressWidth: 32,
      dataWidth: 32,
      protocol: HarborFabricKind.axi4,
      target: target,
    ),
  );
  final display = soc.addFabricScanoutDisplay(
    memory: BusAddressRange(0x80000000, 0x10000),
    timing: const HarborDisplayTiming.svga800x600(),
    baseAddress: 0x10008000,
    output: HarborDisplayInterface.adv7511,
    adv7511StatusPin: null,
    sharedI2c: true,
  );
  final i2c = soc.addKc705I2c(baseAddress: 0x10009000, display: display);
  final pmbus = soc.addKc705Pmbus(baseAddress: 0x1000a000);
  return (soc: soc, i2c: i2c, pmbus: pmbus);
}

/// The ASL of the device [name] in [asl], from `Device` to its closing brace.
String _aslDevice(String asl, String name) {
  final start = asl.indexOf('Device ($name)');
  expect(start, isNot(-1), reason: name);
  var depth = 0;
  for (var i = asl.indexOf('{', start); i < asl.length; i++) {
    if (asl[i] == '{') depth++;
    if (asl[i] == '}' && --depth == 0) return asl.substring(start, i + 1);
  }
  fail('$name has no closing brace');
}

String _i2cBus(int address, String source) =>
    'I2cSerialBusV2 (0x${address.toRadixString(16).toUpperCase().padLeft(4, '0')}, '
    'ControllerInitiated, 0x000186A0, AddressingMode7Bit, "\\\\_SB.$source", '
    '0x00, ResourceConsumer, , Exclusive, )';

void main() {
  late Directory dir;
  late HarborSharedI2c i2c;
  late String dts;
  late Map<String, (String, String)> xdc;
  late String rtl;
  late String asl;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('harbor_kc705_i2c_');
    final built = _soc();
    i2c = built.i2c;
    await built.soc.generateAll(dir, docs: false);
    dts = File('${dir.path}/Kc705I2c.dts').readAsStringSync();
    asl = File('${dir.path}/Kc705I2c.asl').readAsStringSync();
    xdc = {
      for (final line in File('${dir.path}/Kc705I2c.xdc').readAsLinesSync())
        if (_xdcLine.firstMatch(line) case final m?)
          m.group(4)!: (m.group(1)!, m.group(2)!),
    };
    rtl = Directory('${dir.path}/rtl')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.sv'))
        .map((f) => f.readAsStringSync())
        .join('\n');
  });

  tearDownAll(() async {
    dir.deleteSync(recursive: true);
    await Simulator.reset();
  });

  test('the masters are the initializer, one open master and the '
      'controller', () {
    expect(i2c.displayMaster, 0);
    expect(i2c.spareMasters, [1]);
    expect(i2c.controllerMaster, 2);
    expect(i2c.arbiter.masterCount, 3);
    expect(i2c.arbiter.busFreeCycles, 235);
  });

  test('an open master that nothing joins never requests', () {
    for (final port in ['request', 'scl_oe', 'sda_oe']) {
      final src = i2c.arbiter.input('m1_$port').srcConnection!.srcConnection;
      expect(src, isA<Const>(), reason: port);
      expect(src!.value.toInt(), 0, reason: port);
    }
  });

  test(
    'with no status pin the display has a ready output and takes no LED',
    () {
      expect(rtl, contains(RegExp(r'output\s+(logic\s+)?adv7511_ready\b')));
      expect(xdc.keys.where((k) => k.startsWith('led')), isEmpty);
    },
  );

  test('the arbiter owns the I2C, mux reset and PMBus pads', () {
    expect(xdc['i2c_scl'], ('K21', 'LVCMOS25'));
    expect(xdc['i2c_sda'], ('L21', 'LVCMOS25'));
    expect(xdc['i2c_mux_reset_n'], ('P23', 'LVCMOS25'));
    expect(xdc['pmbus_clk'], ('AG17', 'LVCMOS15'));
    expect(xdc['pmbus_data'], ('Y14', 'LVCMOS15'));
    expect(rtl, contains('HarborI2cArbiter_3_235'));
    expect(rtl, contains('HarborI2cArbiter_1_235'));
    expect(rtl, contains('HarborAdv7511Initializer_50000000_100000_'));
    expect(rtl, isNot(contains('adv_mux_reset_n')));
  });

  test('the device tree has the PCA9548 and the UG810 channel map', () {
    String node(String name) {
      final start = dts.indexOf(name);
      expect(start, isNot(-1), reason: name);
      return dts.substring(start);
    }

    final mux = node('i2c-mux@74 {');
    expect(mux, contains('compatible = "nxp,pca9548";'));
    expect(mux, contains('i2c-mux-idle-disconnect;'));
    for (var ch = 0; ch < 8; ch++) {
      expect(mux, contains('i2c@$ch {'));
    }
    expect(node('kc705_i2c_si570: i2c@0 {'), contains('clock-generator@5d {'));
    expect(dts, contains('compatible = "silabs,si570";'));
    expect(dts, contains('factory-fout = <156250000>;'));
    expect(node('kc705_i2c_eeprom: i2c@3 {'), contains('eeprom@54 {'));
    expect(dts, contains('compatible = "st,24c08", "atmel,24c08";'));
    expect(node('kc705_i2c_ddr3: i2c@6 {'), contains('eeprom@50 {'));
    expect(dts, contains('compatible = "atmel,spd";'));
    expect(node('kc705_i2c_si5324: i2c@7 {'), contains('clock-generator@68 {'));
    expect(RegExp('ti,ucd9248').allMatches(dts).length, 3);
    expect(dts, contains('power-controller@34 {'));
    expect(dts, contains('harbor,i2c'));
  });

  test('ACPI has the PCA9548, its channels and the devices', () {
    final controllers = [
      for (final m in RegExp(r'Device \((D[0-9A-F]{3})\)').allMatches(asl))
        if (_aslDevice(asl, m.group(1)!).contains('"harbor,i2c"')) m.group(1)!,
    ];
    expect(controllers, hasLength(2));
    final ctrl = controllers.firstWhere(
      (d) => _aslDevice(asl, d).contains('Device (I074)'),
    );
    final pmbus = controllers.firstWhere((d) => d != ctrl);

    final mux = _aslDevice(_aslDevice(asl, ctrl), 'I074');
    expect(mux, contains('Name (_HID, "PRP0001")'));
    expect(mux, contains(_i2cBus(0x74, ctrl)));
    expect(mux, contains('Package () { "compatible", "nxp,pca9548" }'));
    expect(mux, contains('Package () { "i2c-mux-idle-disconnect", One }'));
    expect(mux, isNot(contains('"reg"')));
    expect(mux, isNot(contains('"#address-cells"')));

    final channels = {
      for (var ch = 0; ch < 8; ch++) ch: _aslDevice(mux, 'CH0$ch'),
    };
    for (final MapEntry(key: ch, value: block) in channels.entries) {
      expect(block, contains('Name (_ADR, 0x$ch)'), reason: 'CH0$ch');
      final own = block.substring(1).split('Device (').first;
      expect(own, isNot(contains('_HID')), reason: 'CH0$ch');
    }

    void client(int ch, int address, String compatible) {
      final dev = _aslDevice(
        channels[ch]!,
        'I${address.toRadixString(16).toUpperCase().padLeft(3, '0')}',
      );
      expect(dev, contains('Name (_HID, "PRP0001")'));
      expect(dev, contains(_i2cBus(address, '$ctrl.I074.CH0$ch')));
      expect(dev, contains(compatible));
    }

    client(0, 0x5d, '"silabs,si570"');
    client(3, 0x54, 'Package () { "st,24c08", "atmel,24c08" }');
    client(6, 0x50, '"atmel,spd"');
    client(6, 0x18, '"jedec,jc-42.4-temp"');
    client(7, 0x68, '"silabs,si5324"');
    final si570 = _aslDevice(channels[0]!, 'I05D');
    expect(si570, contains('Package () { "factory-fout", 0x9502F90 }'));
    expect(si570, contains('Package () { "clock-output-names", "si570" }'));
    expect(si570, isNot(contains('#clock-cells')));
    for (final ch in [1, 2, 4, 5]) {
      expect(channels[ch], isNot(contains('I2cSerialBusV2')), reason: '$ch');
    }

    final pm = _aslDevice(asl, pmbus);
    for (final a in [0x34, 0x35, 0x36]) {
      final dev = _aslDevice(pm, 'I0${a.toRadixString(16)}');
      expect(dev, contains(_i2cBus(a, pmbus)));
      expect(dev, contains('"ti,ucd9248"'));
    }
  });

  test('a hardware master joins the open master', () {
    final built = _soc();
    final request = Logic(name: 'spd_request');
    final lines = built.i2c.connectMaster(
      1,
      request: request,
      sclOe: Const(0),
      sdaOe: Const(0),
    );
    expect(lines.grant, built.i2c.arbiter.grantOf(1));
    expect(
      built.i2c.arbiter.input('m1_request').srcConnection!.srcConnection,
      request,
    );
    expect(
      () => built.i2c.connectMaster(
        2,
        request: request,
        sclOe: Const(0),
        sdaOe: Const(0),
      ),
      throwsArgumentError,
    );
  });
}
