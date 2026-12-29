import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

HarborClockConfig _fixed(String name, int hz, int sourceHz) =>
    HarborClockConfig.fixed(
      name: name,
      frequency: hz,
      sourceFrequency: sourceHz,
    );

HarborFpgaTarget _arty() => HarborBoard.get(
  'arty-s7-50',
).fpgaTarget(pins: ['clk'], useHimbaechel: true);

const _cpu = HarborCpu(hartId: 0, isa: 'rv64imac');

// A PLL rate that the Arty PLL does not hit, so the real rate is not this.
const _inexactHz = 31415926;

HarborClockConfig _inexact(String name) => HarborClockConfig.fixed(
  name: name,
  frequency: _inexactHz,
  sourceFrequency: 100000000,
  tolerancePpm: 20000,
);

String _asHex(int hz) => '0x${hz.toRadixString(16).toUpperCase()}';

/// The body of the clock provider node of [name] under `/clocks`.
String _clockNode(String dts, String name) {
  final m = RegExp(
    '\\n        $name: clock-[a-z0-9-]+ \\{\\n([^}]*)\\n        \\};',
  ).firstMatch(dts);
  expect(m, isNotNull, reason: 'no clock node $name');
  return m!.group(1)!;
}

int _cell(String node, String property) =>
    int.parse(RegExp('$property = <([0-9]+)>;').firstMatch(node)!.group(1)!);

/// The rate in Hz that an OS computes for the clock [name] from the DTS.
double _dtHz(String dts, String name) {
  final node = _clockNode(dts, name);
  if (node.contains('"fixed-clock"')) {
    return _cell(node, 'clock-frequency').toDouble();
  }
  expect(node, contains('"fixed-factor-clock"'));
  final parent = RegExp(r'clocks = <&(\w+)>;').firstMatch(node)!.group(1)!;
  return _dtHz(dts, parent) *
      _cell(node, 'clock-mult') /
      _cell(node, 'clock-div');
}

/// The parameters of the instance [instance] of [cell], as numbers.
Map<String, int> _params(String sv, String cell, String instance) {
  final m = RegExp(
    '$cell\\s*#\\(([^;]*?)\\)\\s*$instance\\s*\\(',
  ).firstMatch(sv);
  expect(m, isNotNull, reason: 'no $cell $instance');
  return {
    for (final p in RegExp(r'\.(\w+)\((\d+)\)').allMatches(m!.group(1)!))
      p.group(1)!: int.parse(p.group(2)!),
  };
}

Future<String> _sv(HarborSoC soc) async {
  final dir = Directory.systemTemp.createTempSync('harbor_clock_dt_');
  try {
    await soc.generateAll(dir, docs: false);
    return File('${dir.path}/rtl/${soc.name}.sv').readAsStringSync();
  } finally {
    dir.deleteSync(recursive: true);
  }
}

/// Expects each clock of [rates] in the DTS of [soc] at that rate, and at
/// the [HarborSoC.realHzOf] of its domain.
void _expectRates(String dts, HarborSoC soc, Map<String, double> rates) {
  for (final e in rates.entries) {
    expect(soc.realHzOf(e.key), closeTo(e.value, 1e-3), reason: e.key);
    expect(_dtHz(dts, e.key), closeTo(e.value, 1), reason: e.key);
  }
}

/// The DDR3 controller node at 0x80000000 in [dts].
String _ddrNode(String dts) =>
    RegExp(r'sdram-controller@80000000 \{[^}]*').firstMatch(dts)!.group(0)!;

/// An Arty SoC on the DDR3 core clock with a DDR3 on the fabric domain and
/// `ddr_clk` on the controller clock of the tree. [ddrDomain] adds the
/// domain `ddr` on that clock.
HarborSoC _artyDdr3({bool ddrDomain = false, int? clockHz}) {
  final target = HarborBoard.get(
    'arty-s7-50',
  ).fpgaTarget(useHimbaechel: true, ddrDllOn: true);
  final soc = HarborSoC(
    name: 'DtArtyDdr3',
    compatible: 'test,dt',
    target: target,
    clocks: [
      const HarborClockConfig(
        name: 'sys',
        rate: HarborFixedClockRate(50000000),
        sourceFrequency: 100000000,
        source: HarborClockSource.ddr3Core,
      ),
      if (ddrDomain)
        const HarborClockConfig(
          name: 'ddr',
          rate: HarborFixedClockRate(83333333),
          sourceFrequency: 100000000,
          source: HarborClockSource.ddr3Controller,
        ),
    ],
    xilinxDdr3Tree: const XilinxDdr3TreeSpec(
      sourceHz: 100000000,
      ddrCkHz: 333333333,
      coreClkHz: 50000000,
      alignedDqClkDiv: true,
    ),
  );
  final tree = soc.xilinxDdr3Clocks!;
  final ddr = soc.addPeripheral(
    HarborDdr3(
      config: const HarborDdrConfig.artyS7(),
      baseAddress: 0x80000000,
      clockHz: clockHz ?? (tree.controllerClkMhz * 1e6).round(),
      busAddressWidth: 32,
      busDataWidth: 32,
      target: target,
      ddrCkMhz: tree.ddrCkMhz,
    ),
  );
  ddr.input('ddr_clk').srcConnection! <= tree.controllerClk;
  return soc;
}

void main() {
  tearDown(() async => Simulator.reset());

  group('clock providers', () {
    test('a Xilinx group gives the PLLE2 output rates', () async {
      final soc = HarborSoC(
        name: 'DtXilinxSoc',
        compatible: 'test,dt',
        target: _arty(),
        clocks: [
          _fixed('sys', 50000000, 100000000),
          HarborClockConfig.related('periph', relatedTo: 'sys', mul: 1, div: 2),
          HarborClockConfig.related('fast', relatedTo: 'sys', mul: 2, div: 1),
        ],
      );
      for (final (i, d) in ['sys', 'periph', 'fast'].indexed) {
        soc.addPeripheral(
          HarborUart(baseAddress: 0x10000000 + 0x1000 * i),
          clockDomainName: d,
        );
      }
      final dts = soc.generateDts();
      final p = _params(await _sv(soc), 'PLLE2_ADV', 'sys_pll');
      final vco = 100e6 * p['CLKFBOUT_MULT']! / p['DIVCLK_DIVIDE']!;
      _expectRates(dts, soc, {
        'sys': vco / p['CLKOUT0_DIVIDE']!,
        'periph': vco / p['CLKOUT1_DIVIDE']!,
        'fast': vco / p['CLKOUT2_DIVIDE']!,
      });
      final periph = _clockNode(dts, 'periph');
      expect(periph, contains('clocks = <&sys>;'));
      expect(periph, contains('clock-mult = <1>;'));
      expect(periph, contains('clock-div = <2>;'));
      expect(periph, contains('clock-output-names = "periph";'));
      final fast = _clockNode(dts, 'fast');
      expect(fast, contains('clock-mult = <2>;'));
      expect(fast, contains('clock-div = <1>;'));
      expect(_clockNode(dts, 'sys'), contains('#clock-cells = <0>;'));
    });

    test('a group on the DDR3 core PLL gives the core PLL rates', () async {
      final soc = HarborSoC(
        name: 'DtCoreSoc',
        compatible: 'test,dt',
        target: _arty(),
        xilinxDdr3Tree: const XilinxDdr3TreeSpec(
          sourceHz: 100000000,
          ddrCkHz: 400000000,
          coreClkHz: 100000000,
        ),
        clocks: [
          const HarborClockConfig(
            name: 'sys',
            rate: HarborFixedClockRate(100000000),
            sourceFrequency: 100000000,
            source: HarborClockSource.ddr3Core,
          ),
          HarborClockConfig.related('periph', relatedTo: 'sys', mul: 1, div: 2),
        ],
      );
      soc.addPeripheral(HarborUart(baseAddress: 0x10000000));
      soc.addPeripheral(
        HarborUart(baseAddress: 0x10001000),
        clockDomainName: 'periph',
      );
      final dts = soc.generateDts();
      final p = _params(await _sv(soc), 'PLLE2_ADV', 'coreclk_pll');
      final vco = 100e6 * p['CLKFBOUT_MULT']! / p['DIVCLK_DIVIDE']!;
      _expectRates(dts, soc, {
        'sys': vco / p['CLKOUT0_DIVIDE']!,
        'periph': vco / p['CLKOUT1_DIVIDE']!,
      });
      expect(_clockNode(dts, 'sys'), contains('"fixed-clock"'));
    });

    test('an ECP5 group gives the EHXPLLL output rates', () async {
      final soc = HarborSoC(
        name: 'DtEcp5Soc',
        compatible: 'test,dt',
        target: HarborBoard.get('ulx3s-85f').fpgaTarget(pins: ['clk']),
        clocks: [
          _fixed('sys', 125000000, 25000000),
          HarborClockConfig.related('a', relatedTo: 'sys', mul: 1, div: 5),
          HarborClockConfig.related('b', relatedTo: 'sys', mul: 2, div: 5),
          HarborClockConfig.related('c', relatedTo: 'sys', mul: 1, div: 2),
        ],
      );
      soc.addPeripheral(HarborUart(baseAddress: 0x10000000));
      final dts = soc.generateDts();
      final p = _params(await _sv(soc), 'EHXPLLL', 'sys_pll');
      // CLKOP is the feedback, so the VCO is CLKOP times CLKOP_DIV.
      final vco = 25e6 / p['CLKI_DIV']! * p['CLKFB_DIV']! * p['CLKOP_DIV']!;
      _expectRates(dts, soc, {
        'sys': vco / p['CLKOP_DIV']!,
        'a': vco / p['CLKOS_DIV']!,
        'b': vco / p['CLKOS2_DIV']!,
        'c': vco / p['CLKOS3_DIV']!,
      });
      final b = _clockNode(dts, 'b');
      expect(b, contains('clock-mult = <2>;'));
      expect(b, contains('clock-div = <5>;'));
    });

    test('a related chain points at its direct parent', () {
      final soc = HarborSoC(
        name: 'DtChainSoc',
        compatible: 'test,dt',
        target: _arty(),
        clocks: [
          _fixed('sys', 100000000, 100000000),
          HarborClockConfig.related('half', relatedTo: 'sys', mul: 1, div: 2),
          HarborClockConfig.related(
            'quarter',
            relatedTo: 'half',
            mul: 1,
            div: 2,
          ),
        ],
      );
      final dts = soc.generateDts();
      expect(_clockNode(dts, 'quarter'), contains('clocks = <&half>;'));
      _expectRates(dts, soc, {'quarter': 25e6});
    });
  });

  group('net domains', () {
    test('a gated net from a domain is a 1:1 factor of that domain', () {
      final soc = HarborSoC(
        name: 'DtGateSoc',
        compatible: 'test,dt',
        target: const HarborSimTarget(frequency: 50000000),
        clocks: [_fixed('core_src', 50000000, 50000000)],
      );
      final src = soc.clockDomain('core_src')!;
      final gate = HarborTargetClockBuffer(
        src.clk,
        target: soc.target,
        enable: Logic(name: 'core_enable'),
      );
      soc.addClockDomainFromNet(
        _fixed('core', 50000000, 50000000),
        gate.clockBufferOutput,
      );
      soc.addPeripheral(
        HarborUart(baseAddress: 0x10000000),
        clockDomainName: 'core_src',
      );
      final dts = soc.generateDts();
      final core = _clockNode(dts, 'core');
      expect(core, contains('"fixed-factor-clock"'));
      expect(core, contains('clocks = <&core_src>;'));
      expect(core, contains('clock-mult = <1>;'));
      expect(core, contains('clock-div = <1>;'));
      expect(soc.realHzOf('core'), soc.realHzOf('core_src'));
    });

    test('a BUFGCE on the PLL output takes the real PLL rate', () {
      final soc = HarborSoC(
        name: 'DtBufgceSoc',
        compatible: 'test,dt',
        target: _arty(),
        clocks: [_inexact('core_src')],
      );
      final src = soc.clockDomain('core_src')!;
      final g = soc.addSubModule(XilinxBufgce(name: 'core_gate'));
      g.input('I').srcConnection! <= src.bufferInput!;
      g.input('CE').srcConnection! <= Const(1);
      soc.addClockDomainFromNet(
        _fixed('core', _inexactHz, 100000000),
        g.output('O'),
      );
      final uart = soc.addPeripheral(
        HarborUart(baseAddress: 0x10000000),
        clockDomainName: 'core',
      );
      final dts = soc.generateDts();
      expect(_clockNode(dts, 'core'), contains('clocks = <&core_src>;'));
      final real = soc.realHzOf('core_src').round();
      expect(real, isNot(_inexactHz));
      expect(soc.realHzOf('core'), soc.realHzOf('core_src'));
      expect(uart.clockFrequency, real);
    });

    test('a net with no known source is a fixed clock at its rate', () {
      final soc = HarborSoC(
        name: 'DtNetSoc',
        compatible: 'test,dt',
        target: const HarborSimTarget(frequency: 50000000),
        clocks: [_fixed('sys', 50000000, 50000000)],
      );
      soc.addClockDomainFromNet(
        _fixed('ext', 33000000, 33000000),
        soc.addInput('ext_clk', Logic()),
      );
      final ext = _clockNode(soc.generateDts(), 'ext');
      expect(ext, contains('"fixed-clock"'));
      expect(ext, contains('clock-frequency = <33000000>;'));
    });

    test('a net from a domain of another rate is a fixed clock', () {
      final soc = HarborSoC(
        name: 'DtRateSoc',
        compatible: 'test,dt',
        target: const HarborSimTarget(frequency: 50000000),
        clocks: [_fixed('sys', 50000000, 50000000)],
      );
      soc.addClockDomainFromNet(
        _fixed('slow', 25000000, 50000000),
        soc.clockDomain('sys')!.clk.named('slow_net'),
      );
      final slow = _clockNode(soc.generateDts(), 'slow');
      expect(slow, contains('"fixed-clock"'));
      expect(slow, contains('clock-frequency = <25000000>;'));
    });

    test('a phase aligned domain is a 1:1 factor of its root', () {
      final soc = HarborSoC(
        name: 'DtAlignedSoc',
        compatible: 'test,dt',
        target: const HarborSimTarget(frequency: 60000000),
        clocks: [_fixed('source', 60000000, 60000000)],
      );
      final source = soc.clockDomain('source')!;
      soc.addClockDomainFromNet(
        _fixed('bus', 60000000, 60000000),
        source.clk.named('bus_copy'),
        phaseAlignedWith: 'source',
      );
      final bus = _clockNode(soc.generateDts(), 'bus');
      expect(bus, contains('"fixed-factor-clock"'));
      expect(bus, contains('clocks = <&source>;'));
    });

    test('two domains on one net take the first one as the source', () {
      final soc = HarborSoC(
        name: 'DtTwoNetSoc',
        compatible: 'test,dt',
        target: const HarborSimTarget(frequency: 50000000),
        clocks: [_fixed('sys', 50000000, 50000000)],
      );
      final n = soc.addInput('ext_clk', Logic());
      soc.addClockDomainFromNet(_fixed('a', 31415926, 31415926), n);
      soc.addClockDomainFromNet(_fixed('b', 31415926, 31415926), n);
      expect(soc.realHzOf('a'), 31415926);
      expect(soc.realHzOf('b'), 31415926);
      final uart = soc.addPeripheral(
        HarborUart(baseAddress: 0x10000000),
        clockDomainName: 'b',
      );
      expect(uart.clockFrequency, 31415926);
      final dts = soc.generateDts();
      final a = _clockNode(dts, 'a');
      expect(a, contains('"fixed-clock"'));
      expect(a, contains('clock-frequency = <31415926>;'));
      expect(_clockNode(dts, 'b'), contains('clocks = <&a>;'));
    });

    test('a net domain on the clock of another net domain', () {
      final soc = HarborSoC(
        name: 'DtNetChainSoc',
        compatible: 'test,dt',
        target: const HarborSimTarget(frequency: 50000000),
        clocks: [_fixed('sys', 50000000, 50000000)],
      );
      soc.addClockDomainFromNet(
        _fixed('a', 31415926, 31415926),
        soc.addInput('ext_clk', Logic()),
      );
      soc.addClockDomainFromNet(
        _fixed('b', 31415926, 31415926),
        soc.clockDomain('a')!.clk.named('b_net'),
      );
      expect(soc.realHzOf('b'), 31415926);
      soc.addPeripheral(
        HarborUart(baseAddress: 0x10000000),
        clockDomainName: 'b',
      );
      final dts = soc.generateDts();
      expect(_clockNode(dts, 'a'), contains('"fixed-clock"'));
      expect(_clockNode(dts, 'b'), contains('clocks = <&a>;'));
    });
  });

  group('inexact PLL', () {
    test('DT, ACPI and the board zon take the real rate', () {
      final soc = HarborSoC(
        name: 'DtInexactSoc',
        compatible: 'test,dt',
        target: _arty(),
        cpus: const [_cpu],
        clocks: [_inexact('sys')],
      );
      soc.addPeripheral(HarborClint(baseAddress: 0x02000000));
      soc.addPeripheral(
        HarborUart(baseAddress: 0x10000000),
        clockDomainName: 'sys',
      );
      final real = soc.realHzOf('sys').round();
      expect(real, isNot(_inexactHz));

      final dts = soc.generateDts();
      expect(_cell(_clockNode(dts, 'sys'), 'clock-frequency'), real);
      expect(
        RegExp(
          r'ns16550a@10000000 \{[^}]*clock-frequency = <(\d+)>;',
        ).firstMatch(dts)!.group(1),
        '$real',
      );
      final hart = RegExp(r'cpu@0 \{[^}]*').firstMatch(dts)!.group(0)!;
      expect(hart, contains('clock-frequency = <$real>;'));
      expect(hart, contains('timebase-frequency = <$real>;'));
      expect(
        dts,
        contains(
          '        #size-cells = <0>;\n'
          '        timebase-frequency = <$real>;',
        ),
      );

      final asl = soc.generateAcpi();
      for (final device in ['C000', 'D000']) {
        expect(
          asl,
          matches(
            RegExp(
              'Device \\($device\\)[^]*?Package \\(\\) '
              '\\{ "clock-frequency", ${_asHex(real)} \\}',
            ),
          ),
          reason: device,
        );
      }
      expect(soc.generateBoardZon(), contains('.clock_hz = $real'));
    });

    test('a caller rate at the nominal rate throws', () {
      for (final cpu in const [
        HarborCpu(hartId: 0, isa: 'rv64imac', clockFrequency: _inexactHz),
        HarborCpu(hartId: 0, isa: 'rv64imac', timebaseFrequency: _inexactHz),
      ]) {
        final soc = HarborSoC(
          name: 'DtInexactCallerSoc',
          compatible: 'test,dt',
          target: _arty(),
          cpus: [cpu],
          clocks: [_inexact('sys')],
        );
        soc.addPeripheral(HarborClint(baseAddress: 0x02000000));
        expect(soc.generateDts, throwsArgumentError);
        Simulator.reset();
      }
    });
  });

  group('consumers', () {
    HarborSoC soc({List<HarborCpu> cpus = const [_cpu]}) => HarborSoC(
      name: 'DtUseSoc',
      compatible: 'test,dt',
      target: _arty(),
      cpus: cpus,
      clocks: [
        _fixed('sys', 50000000, 100000000),
        HarborClockConfig.related('periph', relatedTo: 'sys', mul: 1, div: 2),
      ],
    );

    test('a UART and a hart point at their domain clocks', () {
      final s = soc(
        cpus: const [
          HarborCpu(hartId: 0, isa: 'rv64imac'),
          HarborCpu(hartId: 1, isa: 'rv64imac', clockDomain: 'periph'),
        ],
      );
      s.addPeripheral(
        HarborUart(baseAddress: 0x10000000),
        clockDomainName: 'periph',
      );
      final dts = s.generateDts();
      expect(
        dts,
        matches(
          RegExp(
            r'ns16550a@10000000 \{[^}]*clocks = <&periph>;'
            r'[^}]*clock-frequency = <25000000>;',
          ),
        ),
      );
      final hart0 = RegExp(r'cpu@0 \{[^}]*').firstMatch(dts)!.group(0)!;
      expect(hart0, contains('clocks = <&sys>;'));
      expect(hart0, contains('clock-frequency = <50000000>;'));
      final hart1 = RegExp(r'cpu@1 \{[^}]*').firstMatch(dts)!.group(0)!;
      expect(hart1, contains('clocks = <&periph>;'));
      expect(hart1, contains('clock-frequency = <25000000>;'));
    });

    test('a caller clockFrequency at the domain rate is kept', () {
      final s = soc(
        cpus: const [
          HarborCpu(hartId: 0, isa: 'rv64imac', clockFrequency: 50000000),
        ],
      );
      expect(s.generateDts(), contains('clock-frequency = <50000000>;'));
      expect(s.generateBoardZon(), contains('.clock_hz = 50000000'));
    });

    test('a caller clockFrequency that is not the domain rate throws', () {
      final s = soc(
        cpus: const [
          HarborCpu(hartId: 0, isa: 'rv64imac', clockFrequency: 48000000),
        ],
      );
      final error = throwsA(
        isA<ArgumentError>()
            .having((e) => e.name, 'name', 'HarborCpu.clockFrequency')
            .having(
              (e) => e.message,
              'message',
              allOf(contains('48000000'), contains('50000000')),
            ),
      );
      expect(s.generateDts, error);
      expect(s.generateAcpi, error);
      expect(s.generateBoardZon, error);
    });

    test('a hart domain on a SoC with no clock domains throws', () {
      final s = HarborSoC(
        name: 'DtNoDomainSoc',
        compatible: 'test,dt',
        target: const HarborSimTarget(frequency: 50000000),
        cpus: const [HarborCpu(hartId: 0, isa: 'rv64imac', clockDomain: 'x')],
      );
      expect(
        s.generateDts,
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('no clock domains'),
          ),
        ),
      );
    });

    test('a hart on an unknown domain throws', () {
      final s = soc(
        cpus: const [HarborCpu(hartId: 0, isa: 'rv64imac', clockDomain: 'x')],
      );
      expect(s.generateDts, throwsArgumentError);
    });

    test('timebase-frequency is the rate of the CLINT domain', () {
      final s = soc();
      s.addPeripheral(HarborClint(baseAddress: 0x02000000));
      expect(s.generateDts(), contains('timebase-frequency = <50000000>;'));
    });

    test('a CLINT on another domain sets the timebase to that rate', () {
      final s = soc();
      s.addPeripheral(
        HarborClint(baseAddress: 0x02000000, crossFabricClock: true),
        clockDomainName: 'periph',
      );
      expect(s.generateDts(), contains('timebase-frequency = <25000000>;'));
    });

    test('a caller timebase at the CLINT rate is kept', () {
      final s = soc(
        cpus: const [
          HarborCpu(hartId: 0, isa: 'rv64imac', timebaseFrequency: 50000000),
        ],
      );
      s.addPeripheral(HarborClint(baseAddress: 0x02000000));
      expect(s.generateDts(), contains('timebase-frequency = <50000000>;'));
    });

    test('a caller timebase that is not the CLINT rate throws', () {
      final s = soc(
        cpus: const [
          HarborCpu(hartId: 0, isa: 'rv64imac', timebaseFrequency: 10000000),
        ],
      );
      s.addPeripheral(HarborClint(baseAddress: 0x02000000));
      final error = throwsA(
        isA<ArgumentError>()
            .having((e) => e.name, 'name', 'HarborCpu.timebaseFrequency')
            .having(
              (e) => e.message,
              'message',
              allOf(contains('10000000'), contains('50000000')),
            ),
      );
      expect(s.generateDts, error);
      expect(s.generateAcpi, error);
      expect(s.generateBoardZon, error);
    });

    test('ACPI _DSD clock-frequency is the real domain rate', () {
      final s = soc(
        cpus: const [
          HarborCpu(hartId: 0, isa: 'rv64imac', clockDomain: 'periph'),
        ],
      );
      s.addPeripheral(
        HarborUart(baseAddress: 0x10000000),
        clockDomainName: 'periph',
      );
      final asl = s.generateAcpi();
      final hz = s.realHzOf('periph').round();
      final hex = _asHex(hz);
      expect(
        asl,
        matches(
          RegExp(
            'Device \\(C000\\)[^]*?Package \\(\\) '
            '\\{ "clock-frequency", $hex \\}',
          ),
        ),
      );
      expect(
        asl,
        matches(
          RegExp(
            'Device \\(D000\\)[^]*?Package \\(\\) '
            '\\{ "clock-frequency", $hex \\}',
          ),
        ),
      );
    });
  });

  group('DDR3 controller clock', () {
    test('a tree net with no domain is a fixed clock at its real rate', () {
      final soc = _artyDdr3();
      final real = (soc.xilinxDdr3Clocks!.controllerClkMhz * 1e6).round();
      expect(real, 83333333);
      final dts = soc.generateDts();
      final node = _clockNode(dts, 'ddr_clk');
      expect(node, contains('"fixed-clock"'));
      expect(_cell(node, 'clock-frequency'), real);
      final ddr = _ddrNode(dts);
      expect(ddr, contains('clocks = <&ddr_clk>;'));
      expect(ddr, contains('clock-frequency = <$real>;'));
      _expectRates(dts, soc, {'sys': soc.realHzOf('sys')});
      expect(
        soc.generateAcpi(),
        contains('{ "clock-frequency", ${_asHex(real)} }'),
      );
    });

    test('a ddr3Controller domain on the tree net is the DDR3 clock', () {
      final soc = _artyDdr3(ddrDomain: true);
      final real = soc.realHzOf('ddr').round();
      expect(real, 83333333);
      final dts = soc.generateDts();
      expect(_cell(_clockNode(dts, 'ddr'), 'clock-frequency'), real);
      expect(dts, isNot(contains('ddr_clk: ')));
      final ddr = _ddrNode(dts);
      expect(ddr, contains('clocks = <&ddr>;'));
      expect(ddr, contains('clock-frequency = <$real>;'));
    });

    for (final sameClock in [true, false]) {
      test('a bus on the controller clock is one clock, '
          'sameClock=$sameClock', () {
        final target = HarborBoard.get('kc705').fpgaTarget(useHimbaechel: true);
        final soc = HarborSoC(
          name: 'DtKc705Ddr3',
          compatible: 'test,dt',
          target: target,
          fabricKind: HarborFabricKind.axi4,
          fabricClockDomain: 'bus',
          clocks: const [
            HarborClockConfig(
              name: 'core',
              rate: HarborFixedClockRate(50000000),
              sourceFrequency: 200000000,
              source: HarborClockSource.ddr3Core,
              isPrimary: true,
            ),
            HarborClockConfig(
              name: 'bus',
              rate: HarborFixedClockRate(83333333),
              sourceFrequency: 200000000,
              source: HarborClockSource.ddr3Controller,
            ),
          ],
          xilinxDdr3Tree: const XilinxDdr3TreeSpec.kc705(coreClkHz: 50000000),
        );
        final tree = soc.xilinxDdr3Clocks!;
        final shape = soc.memoryBusShape();
        final ddr = soc.addPeripheral(
          HarborDdr3(
            board: HarborDdr3Board.kc705(),
            baseAddress: 0x80000000,
            clockHz: (tree.controllerClkMhz * 1e6).round(),
            busAddressWidth: 32,
            busDataWidth: 32,
            protocol: HarborFabricKind.axi4,
            idWidth: shape.idWidth,
            exclusive: shape.exclusive,
            sameClock: sameClock,
            target: target,
            ddrCkMhz: tree.ddrCkMhz,
            useSpd: false,
          ),
          clockDomainName: 'bus',
        );
        if (!sameClock) {
          ddr.input('ddr_clk').srcConnection! <= tree.controllerClk;
        }
        final real = soc.realHzOf('bus').round();
        final dts = soc.generateDts();
        expect(_cell(_clockNode(dts, 'bus'), 'clock-frequency'), real);
        expect(dts, isNot(contains('ddr_clk: ')));
        final node = _ddrNode(dts);
        expect(node, contains('clocks = <&bus>;'));
        expect(node, contains('clock-frequency = <$real>;'));
      });
    }

    test('an ECP5 tree net is a fixed clock at its real rate', () {
      final target = HarborBoard.get('ulx3s-85f').fpgaTarget(pins: ['clk']);
      final soc = HarborSoC(
        name: 'DtEcp5Ddr3',
        compatible: 'test,dt',
        target: target,
        clocks: [_fixed('sys', 50000000, 25000000)],
      );
      final tree = buildEcp5Ddr3ClockTree(
        soc,
        source: soc.input('clk'),
        sourceHz: 25000000,
        ddrCkHz: 400000000,
      );
      final ddr = soc.addPeripheral(
        HarborDdr3(
          board: HarborDdr3Board.orangeCrab(),
          baseAddress: 0x80000000,
          clockHz: (tree.controllerClkMhz * 1e6).round(),
          busAddressWidth: 32,
          busDataWidth: 32,
          target: target,
        ),
      );
      ddr.input('ddr_clk').srcConnection! <= tree.controllerClk;
      final real = (tree.controllerClkMhz * 1e6).round();
      final dts = soc.generateDts();
      expect(_cell(_clockNode(dts, 'ddr_clk'), 'clock-frequency'), real);
      final node = _ddrNode(dts);
      expect(node, contains('clocks = <&ddr_clk>;'));
      expect(node, contains('clock-frequency = <$real>;'));
    });

    test('a clockHz that is not the real rate throws', () {
      for (final generate in <void Function(HarborSoC)>[
        (soc) => soc.generateDts(),
        (soc) => soc.generateAcpi(),
        (soc) => soc.buildFabric(),
      ]) {
        final soc = _artyDdr3(clockHz: 83000000);
        expect(
          () => generate(soc),
          throwsA(
            isA<ArgumentError>()
                .having((e) => e.name, 'name', 'HarborDdr3.clockHz')
                .having((e) => e.invalidValue, 'value', 83000000)
                .having(
                  (e) => e.message,
                  'message',
                  allOf(contains('83333333'), contains('Pass the real rate')),
                ),
          ),
        );
        Simulator.reset();
      }
    });

    test('a clockHz at the real rate passes the SoC build', () {
      final soc = _artyDdr3(clockHz: 83333333);
      soc.buildFabric();
      expect(
        _ddrNode(soc.generateDts()),
        contains('clock-frequency = <83333333>;'),
      );
    });

    test('a ddr_clk from an unknown source gives no clock', () {
      final soc = HarborSoC(
        name: 'DtUnknownDdr3',
        compatible: 'test,dt',
        target: _arty(),
        clocks: [_fixed('sys', 50000000, 100000000)],
      );
      final ddr = soc.addPeripheral(
        HarborDdr3(
          board: HarborDdr3Board.artyS7(),
          baseAddress: 0x80000000,
          clockHz: 83000000,
          fastSim: true,
        ),
      );
      ddr.input('ddr_clk').srcConnection! <= soc.addInput('ext', Logic());
      final node = _ddrNode(soc.generateDts());
      expect(node, isNot(contains('clocks = ')));
      expect(node, contains('clock-frequency = <83000000>;'));
    });
  });

  group('generator', () {
    test('writes fixed and factor clocks', () {
      final dts = const HarborDeviceTreeGenerator(
        model: 'm',
        compatible: 'c',
        cpus: [HarborCpu(hartId: 0, isa: 'rv64imac', clockDomain: 'sys')],
        clocks: [
          HarborDeviceTreeClock.fixed('sys', hz: 100000000),
          HarborDeviceTreeClock.factor('2x', parent: 'sys', mult: 2),
        ],
      ).generate();
      expect(
        dts,
        contains(
          '    clocks {\n'
          '\n'
          '        sys: clock-sys {\n'
          '            compatible = "fixed-clock";\n'
          '            #clock-cells = <0>;\n'
          '            clock-frequency = <100000000>;\n'
          '            clock-output-names = "sys";\n'
          '        };\n'
          '\n'
          '        _2x: clock-2x {\n'
          '            compatible = "fixed-factor-clock";\n'
          '            #clock-cells = <0>;\n'
          '            clocks = <&sys>;\n'
          '            clock-mult = <2>;\n'
          '            clock-div = <1>;\n'
          '            clock-output-names = "2x";\n'
          '        };\n'
          '    };\n',
        ),
      );
    });

    test('a factor of 0 throws', () {
      expect(
        const HarborDeviceTreeGenerator(
          model: 'm',
          compatible: 'c',
          clocks: [
            HarborDeviceTreeClock.fixed('sys', hz: 1),
            HarborDeviceTreeClock.factor('half', parent: 'sys', div: 0),
          ],
        ).generate,
        throwsArgumentError,
      );
    });

    test('a clock label that another node has names the domain', () {
      final soc = HarborSoC(
        name: 'DtLabelSoc',
        compatible: 'test,dt',
        target: const HarborSimTarget(frequency: 50000000),
        cpus: const [_cpu],
        clocks: [_fixed('cpu0_intc', 50000000, 50000000)],
      );
      soc.addPeripheral(HarborClint(baseAddress: 0x02000000));
      soc.addPeripheral(HarborPlic(baseAddress: 0x0c000000));
      expect(
        soc.generateDts,
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('clock domain "cpu0_intc"'),
          ),
        ),
      );
    });

    test('two clocks with one node name throw', () {
      expect(
        const HarborDeviceTreeGenerator(
          model: 'm',
          compatible: 'c',
          clocks: [
            HarborDeviceTreeClock.fixed('Sys', hz: 1),
            HarborDeviceTreeClock.fixed('sys', hz: 1),
          ],
        ).generate,
        throwsArgumentError,
      );
    });

    test('a clock name that no clock has throws', () {
      expect(
        const HarborDeviceTreeGenerator(
          model: 'm',
          compatible: 'c',
          cpus: [HarborCpu(hartId: 0, isa: 'rv64imac', clockDomain: 'x')],
          clocks: [HarborDeviceTreeClock.fixed('sys', hz: 1)],
        ).generate,
        throwsArgumentError,
      );
    });
  });
}
