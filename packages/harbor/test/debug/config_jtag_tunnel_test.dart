import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

class _Harness extends BridgeModule {
  late final BridgeModule primitive;

  _Harness(HarborFpgaTarget target) : super('ConfigJtagHarness') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('por', PortDirection.input);
    final tunnel = JtagBscanTunnel(
      sampledInner: target.vendor == HarborFpgaVendor.cyclone4,
    );
    tunnel.input('clk').srcConnection! <= input('clk');
    tunnel.input('reset').srcConnection! <= input('reset');
    tunnel.input('inner_tdo').srcConnection! <= Const(0);
    primitive = connectConfigJtag(
      tunnel,
      target,
      tunnelClockHz: 64000000,
      powerOnReset: input('por'),
    );
    for (final name in [
      target.vendor == HarborFpgaVendor.cyclone4 ? 'inner_tck_en' : 'inner_tck',
      'inner_tms',
      'inner_tdi',
    ]) {
      addOutput(name) <= tunnel.output(name);
    }
  }
}

class _SharedHarness extends BridgeModule {
  _SharedHarness(Logic Function(Logic port) por) : super('SharedJtagHarness') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('por', PortDirection.input);
    final tunnel = JtagBscanTunnel(sampledInner: true, sharedFrontEnd: true);
    tunnel.input('clk').srcConnection! <= input('clk');
    tunnel.input('reset').srcConnection! <= input('reset');
    tunnel.input('inner_tdo').srcConnection! <= Const(0);
    connectCycloneJtag(
      const HarborFpgaTarget.cyclone4e(),
      clk: input('clk'),
      tunnelClockHz: 64000000,
      powerOnReset: por(input('por')),
      tunnel: tunnel,
    );
    addOutput('inner_tck_en') <= tunnel.output('inner_tck_en');
  }
}

Future<String> _sv(HarborFpgaTarget target) async {
  final h = _Harness(target);
  await h.build();
  return h.dumpSystemVerilog();
}

void main() {
  tearDown(() async => Simulator.reset());

  test('Cyclone IV taps USER1 through cycloneive_jtag', () async {
    final sv = await _sv(const HarborFpgaTarget.cyclone4e());
    expect(sv, contains('cycloneive_jtag #('));
    expect(sv, contains('.lpm_type("cycloneive_jtag")'));
    expect(sv, contains('module JtagBscanTunnelSampled'));
    for (final port in [
      'tckutap',
      'tdiutap',
      'shiftuser',
      'updateuser',
      'usr1user',
      'tdouser',
    ]) {
      expect(sv, matches(RegExp('\\.$port\\([^)]')), reason: port);
    }
    expect(sv, isNot(matches(RegExp(r'\.(tms|tck|tdi|tdoutap)\([^)]'))));
    expect(sv, isNot(contains('BSCANE2')));
    expect(sv, isNot(contains('JTAGG')));
  });

  test('Cyclone IV reacts only to USER1', () async {
    final sv = await _sv(const HarborFpgaTarget.cyclone4e());
    expect(sv, contains('.jce1(usr1user)'));
    expect(sv, contains('.jtck(tckutap)'));
    expect(sv, contains('.jshift(shiftuser)'));
    expect(sv, contains(".jrstn(1'h1)"));
    expect(sv, matches(RegExp(r"\.por\(por\)")));
    expect(sv, isNot(contains(".por(1'h")));
    expect(sv, contains('.tdouser(jtdo1)'));
    expect(sv, contains('.clkdruser()'));
    expect(sv, contains('.runidleuser()'));
  });

  test('Xilinx keeps BSCANE2 on chain 4', () async {
    final sv = await _sv(
      const HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
        useOpenXc7: true,
      ),
    );
    expect(sv, contains('BSCANE2 #('));
    expect(sv, contains('.JTAG_CHAIN(4)'));
    expect(sv, isNot(contains('cycloneive_jtag')));
  });

  test('ECP5 keeps JTAGG', () async {
    final sv = await _sv(
      const HarborFpgaTarget.ecp5(device: 'lfe5u-25f', package: 'CSFBGA285'),
    );
    expect(sv, contains('JTAGG '));
    expect(sv, isNot(contains('cycloneive_jtag')));
  });

  test('Cyclone IV refuses a tunnel with a gate clock', () {
    expect(
      () => connectConfigJtag(
        JtagBscanTunnel(),
        const HarborFpgaTarget.cyclone4e(),
      ),
      throwsArgumentError,
    );
  });

  test('Cyclone IV refuses a tunnel clock below 48 MHz', () {
    for (final hz in [null, 47999999]) {
      expect(
        () => connectConfigJtag(
          JtagBscanTunnel(sampledInner: true),
          const HarborFpgaTarget.cyclone4e(),
          tunnelClockHz: hz,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('48000000 Hz'),
          ),
        ),
      );
    }
  });

  test('Cyclone IV refuses a constant or missing power-on reset', () {
    for (final por in <Logic?>[null, Const(1), Const(0)]) {
      expect(
        () => connectConfigJtag(
          JtagBscanTunnel(sampledInner: true),
          const HarborFpgaTarget.cyclone4e(),
          tunnelClockHz: 64000000,
          powerOnReset: por,
        ),
        throwsArgumentError,
      );
    }
  });

  test('the shared front end reset is a port and not a constant', () async {
    final h = _SharedHarness((p) => p);
    await h.build();
    final sv = h.dumpSystemVerilog();
    expect(sv, contains('.por(por)'));
    expect(sv, isNot(matches(RegExp(r"\.por\(\d+'h"))));
  });

  test('the shared front end refuses a constant reset', () {
    for (final v in [0, 1]) {
      expect(() => _SharedHarness((_) => Const(v)), throwsArgumentError);
    }
  });

  test('iCE40 has no config JTAG tunnel', () {
    final tunnel = JtagBscanTunnel();
    expect(
      () => connectConfigJtag(
        tunnel,
        const HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
      ),
      throwsUnsupportedError,
    );
  });
}
