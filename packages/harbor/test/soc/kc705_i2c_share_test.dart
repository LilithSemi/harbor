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

void main() {
  late Directory dir;
  late HarborSharedI2c i2c;
  late String dts;
  late Map<String, (String, String)> xdc;
  late String rtl;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('harbor_kc705_i2c_');
    final built = _soc();
    i2c = built.i2c;
    await built.soc.generateAll(dir);
    dts = File('${dir.path}/Kc705I2c.dts').readAsStringSync();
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
