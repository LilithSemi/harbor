import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

const _target = HarborFpgaTarget.cyclone4e(
  frequency: 38400000,
  pinMap: {'clk': 'A11 "1.8 V"'},
);

class _JtagCpu extends BridgeModule implements HarborJtagDebug {
  @override
  int get jtagInnerIrWidth => 5;

  @override
  int? get jtagDmIdcode => null;

  _JtagCpu() : super('Cyclone4JtagCpu', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final i = addInterface(
      Axi4LiteInterface(addressWidth: 32, dataWidth: 32),
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final e in i.getPorts([PairDirection.fromProvider]).entries) {
      final w = e.value.width;
      e.value <= addInput('p_${e.key}', Logic(width: w), width: w);
    }
    for (final e in i.getPorts([PairDirection.fromConsumer]).entries) {
      addOutput('p_${e.key}', width: e.value.width) <= e.value;
    }
  }
}

HarborClockConfig _root(int hz, {int tolerancePpm = 0}) =>
    HarborClockConfig.fixed(
      name: 'sys',
      frequency: hz,
      sourceFrequency: 38400000,
      tolerancePpm: tolerancePpm,
    );

HarborSoC _soc(List<HarborClockConfig> clocks, {List<String>? uartOn}) {
  final soc = HarborSoC(
    name: 'Cyclone4ClockSoc',
    compatible: 'test,cyclone4',
    fabricKind: HarborFabricKind.axi4,
    target: _target,
    clocks: clocks,
  );
  for (final (i, name) in (uartOn ?? ['sys']).indexed) {
    soc.addPeripheral(
      HarborUart(baseAddress: 0x10000000 + 0x1000 * i),
      clockDomainName: name,
    );
  }
  return soc;
}

Future<String> _generate(HarborSoC soc) async {
  final dir = Directory.systemTemp.createTempSync('harbor_cyclone4_clock_');
  try {
    await soc.generateAll(dir, docs: false);
    return File('${dir.path}/rtl/${soc.name}.sv').readAsStringSync();
  } finally {
    dir.deleteSync(recursive: true);
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  test('a root with a related domain makes one PLL with two outputs', () async {
    final soc = _soc(
      [
        _root(76800000),
        HarborClockConfig.related('periph', relatedTo: 'sys', mul: 1, div: 2),
      ],
      uartOn: ['sys', 'periph'],
    );
    final sv = await _generate(soc);
    expect(RegExp(r'cycloneive_pll\s*#').allMatches(sv), hasLength(1));
    expect(RegExp(r'cycloneive_clkctrl\s*#').allMatches(sv), hasLength(2));
    expect(sv, contains('.clk1_multiply_by(1)'));
    expect(sv, isNot(contains('clk2_multiply_by')));
  });

  test('a group of five outputs is refused', () {
    expect(
      () => _soc([
        _root(76800000),
        for (final (i, d) in [2, 4, 8, 16].indexed)
          HarborClockConfig.related('r$i', relatedTo: 'sys', mul: 1, div: d),
      ]),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          allOf(contains('5 outputs'), contains('C1')),
        ),
      ),
    );
  });

  test('the achieved rate reaches the device tree and the related rate', () {
    final soc = _soc(
      [
        _root(50000000, tolerancePpm: 1144),
        HarborClockConfig.related('fast', relatedTo: 'sys', mul: 2, div: 1),
      ],
      uartOn: ['sys', 'fast'],
    );
    final real = soc.realHzOf('sys');
    expect(real, closeTo(50057142.857, 0.001));
    expect(soc.realHzOf('fast'), real * 2);
    final dts = soc.generateDts();
    expect(
      RegExp(
        r'ns16550a@10000000 \{[^}]*clock-frequency = <(\d+)>;',
      ).firstMatch(dts)!.group(1),
      '${real.round()}',
    );
  });

  test('a JTAG debug master generates the OpenOCD config', () async {
    final soc = _soc([_root(76800000)]);
    soc.addMaster(_JtagCpu());
    final dir = Directory.systemTemp.createTempSync('harbor_cyclone4_jtag_');
    try {
      await soc.generateAll(dir, docs: false);
      final cfg = File('${dir.path}/openocd.cfg').readAsStringSync();
      expect(cfg, contains('adapter driver usb_blaster'));
      expect(cfg, contains('riscv set_bscan_tunnel_ir 0x00e'));
      expect(cfg, contains('riscv use_bscan_tunnel 5 0'));
      expect(File('${dir.path}/rtl/${soc.name}.sv').existsSync(), isTrue);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });
}
