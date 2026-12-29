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

HarborUart _uart(int base) => HarborUart(baseAddress: base);

/// Each generated file of [soc], by its path in the output.
Future<Map<String, String>> _generate(
  HarborSoC soc, {
  List<String> uartDomains = const ['sys'],
}) async {
  var base = 0x10000000;
  for (final d in uartDomains) {
    soc.addPeripheral(_uart(base), clockDomainName: d);
    base += 0x1000;
  }
  final dir = Directory.systemTemp.createTempSync('harbor_related_clock_');
  try {
    await soc.generateAll(dir, docs: false);
    return {
      for (final f in dir.listSync(recursive: true).whereType<File>())
        f.path.substring(dir.path.length + 1): f.readAsStringSync(),
    };
  } finally {
    dir.deleteSync(recursive: true);
  }
}

Future<String> _sv(
  HarborSoC soc, {
  List<String> uartDomains = const ['sys'],
}) async =>
    (await _generate(soc, uartDomains: uartDomains))['rtl/${soc.name}.sv']!;

/// Expects a clock constraint on the net `<domain>_clk` of each of [domains]:
/// a create_clock in the XDC, or an entry in a nextpnr clock script.
void _expectTimed(Map<String, String> files, List<String> domains) {
  final xdc = files.entries
      .where((e) => e.key.endsWith('.xdc'))
      .map((e) => e.value)
      .join('\n');
  final py = files.entries
      .where((e) => e.key.startsWith('support/') && e.key.endsWith('.py'))
      .map((e) => e.value)
      .join('\n');
  for (final d in domains) {
    final net = '${d}_clk';
    expect(
      RegExp(
            'create_clock -period [0-9.]+ \\[get_nets $net\\]',
          ).hasMatch(xdc) ||
          RegExp("\\('$net', [0-9.]+\\)").hasMatch(py),
      isTrue,
      reason: 'no clock constraint on $net',
    );
  }
}

HarborSoC _xilinxGroupSoc({bool himbaechel = true}) => HarborSoC(
  name: 'RelTimedSoc',
  compatible: 'test,rel',
  target: HarborBoard.get(
    'arty-s7-50',
  ).fpgaTarget(pins: ['clk'], useHimbaechel: himbaechel),
  clocks: [
    _fixed('sys', 50000000, 100000000),
    HarborClockConfig.related('periph', relatedTo: 'sys', mul: 1, div: 2),
    HarborClockConfig.related('fast', relatedTo: 'sys', mul: 2, div: 1),
  ],
);

const _coreSys = HarborClockConfig(
  name: 'sys',
  rate: HarborFixedClockRate(100000000),
  sourceFrequency: 100000000,
  source: HarborClockSource.ddr3Core,
);

/// The parameter block of the instance [instance] of [cell].
String _params(String sv, String cell, String instance) {
  final m = RegExp(
    '$cell\\s*#\\(([^;]*?)\\)\\s*$instance\\s*\\(',
  ).firstMatch(sv);
  expect(m, isNotNull, reason: 'no $cell $instance');
  return m!.group(1)!;
}

HarborFpgaTarget _arty() => HarborBoard.get(
  'arty-s7-50',
).fpgaTarget(pins: ['clk'], useHimbaechel: true);

void main() {
  tearDown(() async => Simulator.reset());

  group('Xilinx group', () {
    test('three domains build one PLLE2_ADV with three outputs', () async {
      final soc = HarborSoC(
        name: 'RelSoc',
        compatible: 'test,rel',
        target: _arty(),
        clocks: [
          _fixed('sys', 50000000, 100000000),
          HarborClockConfig.related('periph', relatedTo: 'sys', mul: 1, div: 2),
          HarborClockConfig.related('fast', relatedTo: 'sys', mul: 2, div: 1),
        ],
      );
      expect(soc.relatedOf('periph'), (root: 'sys', mul: 1, div: 2));
      expect(soc.relatedOf('fast'), (root: 'sys', mul: 2, div: 1));
      expect(soc.relatedOf('sys'), isNull);
      expect(soc.clockGroups, {
        'sys': ['periph', 'fast'],
      });
      expect(soc.realHzOf('periph'), 25000000);
      expect(soc.realHzOf('fast'), 100000000);
      final sv = await _sv(soc, uartDomains: ['sys', 'periph', 'fast']);
      expect(RegExp(r'PLLE2_ADV\s*#').allMatches(sv), hasLength(1));
      expect(sv, isNot(contains('MMCME2_ADV')));
      final p = _params(sv, 'PLLE2_ADV', 'sys_pll');
      expect(p, contains('.CLKFBOUT_MULT(16)'));
      expect(p, contains('.DIVCLK_DIVIDE(1)'));
      expect(p, contains('.CLKOUT0_DIVIDE(32)'));
      expect(p, contains('.CLKOUT1_DIVIDE(64)'));
      expect(p, contains('.CLKOUT2_DIVIDE(16)'));
      expect(p, isNot(contains('CLKOUT3_DIVIDE')));
      for (final n in ['sys', 'periph', 'fast']) {
        expect(sv, contains('logic ${n}_clk;'));
      }
    });

    test('a root at the input rate also comes from the PLL', () async {
      final soc = HarborSoC(
        name: 'RelPassSoc',
        compatible: 'test,rel',
        target: _arty(),
        clocks: [
          _fixed('sys', 100000000, 100000000),
          HarborClockConfig.related('periph', relatedTo: 'sys', mul: 1, div: 2),
        ],
      );
      final sv = await _sv(soc, uartDomains: ['sys', 'periph']);
      expect(sv, isNot(contains('sysosc_bufg')));
      final p = _params(sv, 'PLLE2_ADV', 'sys_pll');
      expect(p, contains('.CLKOUT0_DIVIDE(16)'));
      expect(p, contains('.CLKOUT1_DIVIDE(32)'));
    });

    test('a related domain hangs off a fabric domain', () async {
      final soc = HarborSoC(
        name: 'RelFabricSoc',
        compatible: 'test,rel',
        target: _arty(),
        fabricClockDomain: 'fabric',
        clocks: [
          _fixed('sys', 50000000, 100000000),
          _fixed('fabric', 80000000, 100000000),
          HarborClockConfig.related(
            'periph',
            relatedTo: 'fabric',
            mul: 1,
            div: 2,
          ),
        ],
      );
      expect(soc.domainFor(null), same(soc.clockDomain('fabric')));
      expect(soc.relatedOf('periph'), (root: 'fabric', mul: 1, div: 2));
      final sv = await _sv(soc, uartDomains: ['sys', 'fabric', 'periph']);
      final p = _params(sv, 'PLLE2_ADV', 'fabric_pll');
      expect(p, contains('.CLKOUT0_DIVIDE(20)'));
      expect(p, contains('.CLKOUT1_DIVIDE(40)'));
      expect(RegExp(r'MMCME2_ADV\s*#').allMatches(sv), hasLength(1));
    });

    test('a related domain hangs off sys as the fabric domain', () async {
      final soc = HarborSoC(
        name: 'RelSysFabricSoc',
        compatible: 'test,rel',
        target: _arty(),
        fabricClockDomain: 'sys',
        clocks: [
          _fixed('sys', 50000000, 100000000),
          HarborClockConfig.related('periph', relatedTo: 'sys', mul: 1, div: 2),
        ],
      );
      expect(soc.domainFor(null), same(soc.clockDomain('sys')));
      final sv = await _sv(soc, uartDomains: ['sys', 'periph']);
      final p = _params(sv, 'PLLE2_ADV', 'sys_pll');
      expect(p, contains('.CLKOUT0_DIVIDE(32)'));
      expect(p, contains('.CLKOUT1_DIVIDE(64)'));
    });

    test('a rate the PLL cannot make exactly throws', () {
      expect(
        () => HarborSoC(
          name: 'RelBadSoc',
          compatible: 'test,rel',
          target: _arty(),
          clocks: [
            _fixed('sys', 100000000, 100000000),
            HarborClockConfig.related(
              'odd',
              relatedTo: 'sys',
              mul: 99,
              div: 100,
            ),
          ],
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('"sys"'), contains('99000000')),
          ),
        ),
      );
    });

    for (final himbaechel in [true, false]) {
      final flow = himbaechel ? 'himbaechel' : 'legacy';
      test('each group net gets a clock constraint ($flow)', () async {
        final files = await _generate(
          _xilinxGroupSoc(himbaechel: himbaechel),
          uartDomains: ['sys', 'periph', 'fast'],
        );
        _expectTimed(files, ['sys', 'periph', 'fast']);
      });
    }

    test('a group root with a coClkosSecondary throws', () {
      expect(
        () => HarborSoC(
          name: 'RelSecSoc',
          compatible: 'test,rel',
          target: _arty(),
          clocks: [
            const HarborClockConfig(
              name: 'sys',
              rate: HarborFixedClockRate(50000000),
              sourceFrequency: 100000000,
              coClkosSecondary: (
                name: 'sec',
                frequency: 25000000,
                tolerancePpm: 0,
              ),
            ),
            HarborClockConfig.related(
              'periph',
              relatedTo: 'sys',
              mul: 1,
              div: 2,
            ),
          ],
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('"sys"'), contains('coClkosSecondary')),
          ),
        ),
      );
    });

    test('a related domain after the constructor is refused', () {
      final soc = HarborSoC(
        name: 'RelLateSoc',
        compatible: 'test,rel',
        target: _arty(),
        clocks: [_fixed('sys', 50000000, 100000000)],
      );
      expect(
        () => soc.addClockDomain(
          HarborClockConfig.related('late', relatedTo: 'sys', mul: 1, div: 2),
        ),
        throwsArgumentError,
      );
    });
  });

  group('Xilinx DDR3 core PLL group', () {
    const tree = XilinxDdr3TreeSpec(
      sourceHz: 100000000,
      ddrCkHz: 400000000,
      coreClkHz: 100000000,
    );

    test('a domain related to sys adds an output to the core PLLE2', () async {
      final soc = HarborSoC(
        name: 'RelCoreSoc',
        compatible: 'test,rel',
        target: _arty(),
        xilinxDdr3Tree: tree,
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
      expect(soc.realHzOf('periph'), 50000000);
      final sv = await _sv(soc, uartDomains: ['sys', 'periph']);
      final p = _params(sv, 'PLLE2_ADV', 'coreclk_pll');
      expect(p, contains('.CLKOUT0_DIVIDE(16)'));
      expect(p, contains('.CLKOUT1_DIVIDE(32)'));
      expect(p, isNot(contains('CLKOUT2_DIVIDE')));
      expect(sv, contains('logic periph_clk;'));
      final out = RegExp(
        r'coreclk_pll\(.*?\.CLKOUT1\((\w+)\)',
      ).firstMatch(sv)!.group(1)!;
      expect(sv, contains('BUFG  periph_bufg(.I($out),.O(periph_clk));'));
    });

    test('a rate that is not exact on the core VCO throws', () {
      expect(
        () => HarborSoC(
          name: 'RelCoreBadSoc',
          compatible: 'test,rel',
          target: _arty(),
          xilinxDdr3Tree: tree,
          clocks: [
            const HarborClockConfig(
              name: 'sys',
              rate: HarborFixedClockRate(100000000),
              sourceFrequency: 100000000,
              source: HarborClockSource.ddr3Core,
            ),
            HarborClockConfig.related('odd', relatedTo: 'sys', mul: 3, div: 1),
          ],
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('"odd"'), contains('core PLL VCO')),
          ),
        ),
      );
    });

    test('a rate above the PLLE2 output limit throws', () {
      // VCO 1600 MHz, so 16 / 1 is a divide of 1 and 1600 MHz.
      expect(
        () => HarborSoC(
          name: 'RelCoreFastSoc',
          compatible: 'test,rel',
          target: _arty(),
          xilinxDdr3Tree: tree,
          clocks: [
            _coreSys,
            HarborClockConfig.related(
              'fast',
              relatedTo: 'sys',
              mul: 16,
              div: 1,
            ),
          ],
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('"fast"'),
              contains('1600000000 Hz'),
              contains('PLLE2 output limit of 800000000 Hz'),
            ),
          ),
        ),
      );
    });

    test('a rate at the PLLE2 output limit builds', () {
      final soc = HarborSoC(
        name: 'RelCoreEdgeSoc',
        compatible: 'test,rel',
        target: _arty(),
        xilinxDdr3Tree: tree,
        clocks: [
          _coreSys,
          HarborClockConfig.related('fast', relatedTo: 'sys', mul: 8, div: 1),
        ],
      );
      expect(soc.realHzOf('fast'), 800000000);
    });

    test('more than five related outputs throw', () {
      expect(
        () => HarborSoC(
          name: 'RelCoreSixSoc',
          compatible: 'test,rel',
          target: _arty(),
          xilinxDdr3Tree: tree,
          clocks: [
            _coreSys,
            for (var i = 0; i < 6; i++)
              HarborClockConfig.related(
                'r$i',
                relatedTo: 'sys',
                mul: 1,
                div: 2,
              ),
          ],
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('6 related outputs'), contains('5 free outputs')),
          ),
        ),
      );
    });

    test('a group rooted at the ddr3Controller domain throws', () {
      expect(
        () => HarborSoC(
          name: 'RelCtrlSoc',
          compatible: 'test,rel',
          target: _arty(),
          xilinxDdr3Tree: tree,
          clocks: [
            _coreSys,
            const HarborClockConfig(
              name: 'ddr',
              rate: HarborFixedClockRate(100000000),
              source: HarborClockSource.ddr3Controller,
            ),
            HarborClockConfig.related('x', relatedTo: 'ddr', mul: 1, div: 2),
          ],
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('"ddr"'), contains('not supported')),
          ),
        ),
      );
    });

    HarborSoC coreTimedSoc({required bool himbaechel}) => HarborSoC(
      name: 'RelCoreTimedSoc',
      compatible: 'test,rel',
      target: HarborBoard.get(
        'arty-s7-50',
      ).fpgaTarget(pins: ['clk'], useHimbaechel: himbaechel),
      xilinxDdr3Tree: tree,
      clocks: [
        _coreSys,
        HarborClockConfig.related('periph', relatedTo: 'sys', mul: 1, div: 2),
      ],
    );

    test('each core group net gets a clock constraint', () async {
      final files = await _generate(
        coreTimedSoc(himbaechel: true),
        uartDomains: ['sys', 'periph'],
      );
      _expectTimed(files, ['periph']);
    });

    // The legacy flow writes the rates of a DDR3 tree only with a DDR3
    // controller, so without one it names the net it cannot time.
    test('the legacy flow names a core group net it cannot time', () {
      expect(
        _generate(
          coreTimedSoc(himbaechel: false),
          uartDomains: ['sys', 'periph'],
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('periph_clk'),
          ),
        ),
      );
    });
  });

  test('ECP5 builds a four-output group on one EHXPLLL', () async {
    final soc = HarborSoC(
      name: 'RelEcp5Soc',
      compatible: 'test,rel',
      target: HarborBoard.get('ulx3s-85f').fpgaTarget(pins: ['clk']),
      clocks: [
        _fixed('sys', 125000000, 25000000),
        HarborClockConfig.related('a', relatedTo: 'sys', mul: 1, div: 5),
        HarborClockConfig.related('b', relatedTo: 'sys', mul: 2, div: 5),
        HarborClockConfig.related('c', relatedTo: 'sys', mul: 1, div: 2),
      ],
    );
    final sv = await _sv(soc, uartDomains: ['sys', 'a', 'b', 'c']);
    expect(RegExp(r'EHXPLLL\s*#').allMatches(sv), hasLength(1));
    final p = _params(sv, 'EHXPLLL', 'sys_pll');
    expect(p, contains('.CLKOP_DIV(4)'));
    expect(p, contains('.CLKOS_DIV(20)'));
    expect(p, contains('.CLKOS2_DIV(10)'));
    expect(p, contains('.CLKOS3_DIV(8)'));
    expect(p, contains('.CLKOS_CPHASE(10)'));
    expect(p, contains('.CLKOS2_CPHASE(5)'));
    expect(p, contains('.CLKOS3_CPHASE(4)'));
  });

  test('iCE40 refuses a group of more than one rate', () {
    expect(
      () => HarborSoC(
        name: 'RelIce40Soc',
        compatible: 'test,rel',
        target: const HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
        clocks: [
          _fixed('sys', 48000000, 12000000),
          HarborClockConfig.related('half', relatedTo: 'sys', mul: 1, div: 2),
        ],
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          allOf(contains('48000000, 24000000'), contains('more than one rate')),
        ),
      ),
    );
  });

  test('sim ports of a group get half periods at the exact ratio', () {
    final soc = HarborSoC(
      name: 'RelSimSoc',
      compatible: 'test,rel',
      target: const HarborSimTarget(frequency: 50000000),
      clocks: [
        _fixed('sys', 50000000, 50000000),
        HarborClockConfig.related('slow', relatedTo: 'sys', mul: 1, div: 2),
        HarborClockConfig.related('odd', relatedTo: 'sys', mul: 3, div: 2),
      ],
    );
    expect(soc.clockDomain('slow')!.simPort, 'slow_clk');
    final h = soc.simClockHalfPeriodsPs;
    expect(h.keys, unorderedEquals(['clk', 'slow_clk', 'odd_clk']));
    expect(h['slow_clk'], 2 * h['clk']!);
    expect(3 * h['odd_clk']!, 2 * h['clk']!);
    final main = const HarborSimTarget(frequency: 50000000).generateMain(
      topCell: 'RelSimSoc',
      clockPorts: {'slow_clk': 25000000, 'odd_clk': 75000000},
      halfPeriodsPs: h,
    );
    expect(main, contains('{"slow_clk", ${h['slow_clk']}, 0, nullptr}'));
    expect(main, contains('{"odd_clk", ${h['odd_clk']}, 0, nullptr}'));
    // The group ports rise together at time 0. The others keep the first
    // edge at one half period.
    final ports = ['clk', 'slow_clk', 'odd_clk'];
    for (var i = 0; i < ports.length; i++) {
      expect(main, contains('clocks[$i].next_ps = 0;'));
    }
    final other = const HarborSimTarget(
      frequency: 50000000,
    ).generateMain(topCell: 'RelSimSoc', clockPorts: {'slow_clk': 25000000});
    expect(other, contains('clocks[1].next_ps = clocks[1].half_ps;'));
    expect(other, isNot(contains('next_ps = 0;')));
  });
}
