import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

HarborClockConfig _root(String name, int hz, int sourceHz) =>
    HarborClockConfig.fixed(
      name: name,
      frequency: hz,
      sourceFrequency: sourceHz,
    );

class _GroupHarness extends BridgeModule {
  late final List<HarborClockDomain> domains;

  _GroupHarness(HarborDeviceTarget? target, List<HarborClockConfig> configs)
    : super('GroupHarness') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final gen = HarborClockGenerator(
      parent: this,
      inputClk: input('clk'),
      inputReset: input('reset'),
      target: target,
    );
    final resolved = HarborClockConfig.resolveRelated(configs);
    final root = resolved.configs.first;
    domains = gen.createGroup([
      (config: root, mul: 1, div: 1),
      for (final c in resolved.configs.skip(1))
        (
          config: c,
          mul: resolved.ratios[c.name]!.mul,
          div: resolved.ratios[c.name]!.div,
        ),
    ]);
    for (final d in domains) {
      final tick = addOutput('${d.name}_tick');
      Sequential(d.clk, reset: d.reset, [tick < ~tick]);
    }
  }
}

/// The times of the rising edges of each clock of a [HarborSimClockGroup]
/// before [window] ps.
Future<Map<String, List<int>>> _riseTimes(
  Map<String, int> halves,
  int window,
) async {
  final group = HarborSimClockGroup(halves);
  final rises = {for (final n in halves.keys) n: <int>[]};
  for (final e in group.clocks.entries) {
    e.value.posedge.listen((_) {
      if (Simulator.time < window) rises[e.key]!.add(Simulator.time);
    });
  }
  Simulator.setMaxSimTime(window);
  await Simulator.run();
  return rises;
}

void main() {
  tearDown(() async => Simulator.reset());

  group('resolveRelated', () {
    test('a chain resolves to its root with the exact rate', () {
      final r = HarborClockConfig.resolveRelated([
        _root('sys', 100000000, 100000000),
        HarborClockConfig.related('half', relatedTo: 'sys', mul: 1, div: 2),
        HarborClockConfig.related('odd', relatedTo: 'half', mul: 3, div: 1),
      ]);
      expect(r.configs.map((c) => c.frequency), [
        100000000,
        50000000,
        150000000,
      ]);
      expect(r.configs[2].sourceFrequency, 100000000);
      expect(r.ratios['half'], (root: 'sys', mul: 1, div: 2));
      expect(r.ratios['odd'], (root: 'sys', mul: 3, div: 2));
      expect(r.ratios.containsKey('sys'), isFalse);
    });

    test('an unknown parent, a cycle and an inexact rate throw', () {
      expect(
        () => HarborClockConfig.resolveRelated([
          HarborClockConfig.related('a', relatedTo: 'nope', mul: 1, div: 2),
        ]),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('nope'),
          ),
        ),
      );
      expect(
        () => HarborClockConfig.resolveRelated([
          HarborClockConfig.related('a', relatedTo: 'b', mul: 1, div: 2),
          HarborClockConfig.related('b', relatedTo: 'a', mul: 1, div: 2),
        ]),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('cycle'),
          ),
        ),
      );
      expect(
        () => HarborClockConfig.resolveRelated([
          _root('sys', 100000000, 100000000),
          HarborClockConfig.related('third', relatedTo: 'sys', mul: 1, div: 3),
        ]),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('not exact'),
          ),
        ),
      );
      expect(
        () => HarborClockConfig.related('z', relatedTo: 'sys', mul: 0, div: 1),
        throwsArgumentError,
      );
      expect(
        () => HarborClockConfig.related(
          'u',
          relatedTo: 'sys',
          mul: 1,
          div: 2,
        ).frequency,
        throwsStateError,
      );
    });
  });

  group('xilinxPllGroupSolve', () {
    test('fits three exact outputs on one VCO', () {
      const rates = [50000000, 25000000, 100000000];
      final s = HarborClockGenerator.xilinxPllGroupSolve(100000000, rates);
      expect(s.vcoHz, 1600000000);
      expect(s.divides, [32, 64, 16]);
      for (var i = 0; i < rates.length; i++) {
        expect(100000000 * s.mult ~/ (s.divclk * s.divides[i]), rates[i]);
      }
    });

    test('too many outputs throws, naming the group and the limit', () {
      expect(
        () => HarborClockGenerator.xilinxPllGroupSolve(
          100000000,
          List.filled(7, 50000000),
          group: 'sys',
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('"sys"'), contains('7 outputs'), contains('6')),
          ),
        ),
      );
    });

    test('no fit throws, naming the limit hit', () {
      Matcher limit(String text) => throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          allOf(contains('"g"'), contains(text)),
        ),
      );
      expect(
        () => HarborClockGenerator.xilinxPllGroupSolve(100000000, [
          100000000,
          99000000,
        ], group: 'g'),
        limit('no VCO in 800-1600 MHz'),
      );
      expect(
        () => HarborClockGenerator.xilinxPllGroupSolve(100000000, [
          400000000,
          6000000,
        ], group: 'g'),
        limit('divide in 1-128'),
      );
      expect(
        () => HarborClockGenerator.xilinxPllGroupSolve(100000000, [
          900000000,
        ], group: 'g'),
        limit('output limit'),
      );
      expect(
        () => HarborClockGenerator.xilinxPllGroupSolve(23000000, [
          100000000,
        ], group: 'g'),
        limit('no DIVCLK_DIVIDE'),
      );
    });
  });

  group('ecp5GroupDividers', () {
    test('fits four exact outputs on one VCO', () {
      const rates = [125000000, 25000000, 50000000, 62500000];
      final s = HarborClockGenerator.ecp5GroupDividers(25000000, rates);
      final vco = rates[0] * s.divs[0];
      expect(25000000 * s.clkfbDiv ~/ s.clkiDiv, rates[0]);
      for (var i = 0; i < rates.length; i++) {
        expect(vco ~/ s.divs[i], rates[i]);
        expect(vco % s.divs[i], 0);
      }
    });

    test('two outputs give the co-secondary solution', () {
      final g = HarborClockGenerator.ecp5GroupDividers(25000000, [
        125000000,
        50000000,
      ]);
      final c = HarborClockGenerator.ecp5CoSecondaryDividers(
        25000000,
        125000000,
        50000000,
      );
      expect(g.clkiDiv, c.clkiDiv);
      expect(g.clkfbDiv, c.clkfbDiv);
      expect(g.divs, [c.clkopDiv, c.clkosDiv]);
    });

    test('too many outputs and no fit throw', () {
      expect(
        () => HarborClockGenerator.ecp5GroupDividers(
          25000000,
          List.filled(5, 25000000),
          group: 'pix',
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('"pix"'), contains('5 outputs')),
          ),
        ),
      );
      expect(
        () => HarborClockGenerator.ecp5GroupDividers(25000000, [
          100000000,
          99000000,
        ], group: 'pix'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('100000000, 99000000'), contains('400-800 MHz')),
          ),
        ),
      );
      expect(
        () => HarborClockGenerator.ecp5GroupDividers(25000000, [
          100000000,
          5000000,
        ], group: 'pix'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('output band'),
          ),
        ),
      );
    });
  });

  group('createGroup', () {
    final configs = [
      _root('sys', 50000000, 100000000),
      HarborClockConfig.related('slow', relatedTo: 'sys', mul: 1, div: 2),
      HarborClockConfig.related('fast', relatedTo: 'sys', mul: 2, div: 1),
    ];

    test('Xilinx builds one PLLE2_ADV with a BUFG per output', () async {
      final h = _GroupHarness(
        const HarborFpgaTarget.artix7(device: 'xc7a35t', package: 'csg324'),
        configs,
      );
      await h.build();
      final sv = h.dumpSystemVerilog();
      expect(RegExp(r'PLLE2_ADV\s*#').allMatches(sv), hasLength(1));
      expect(sv, isNot(contains('MMCME2_ADV')));
      expect(RegExp(r'BUFG\s+\w+\(').allMatches(sv), hasLength(3));
      expect(sv, contains('.CLKOUT0_DIVIDE(32)'));
      expect(sv, contains('.CLKOUT1_DIVIDE(64)'));
      expect(sv, contains('.CLKOUT2_DIVIDE(16)'));
      expect(sv, isNot(contains('CLKOUT3_DIVIDE')));
    });

    test('ECP5 builds one EHXPLLL with CLKOS to CLKOS3', () async {
      final h = _GroupHarness(
        const HarborFpgaTarget.ecp5(device: 'lfe5u-85f', package: 'CABGA381'),
        [
          _root('sys', 125000000, 25000000),
          HarborClockConfig.related('a', relatedTo: 'sys', mul: 1, div: 5),
          HarborClockConfig.related('b', relatedTo: 'sys', mul: 2, div: 5),
          HarborClockConfig.related('c', relatedTo: 'sys', mul: 1, div: 2),
        ],
      );
      await h.build();
      final sv = h.dumpSystemVerilog();
      expect(RegExp(r'EHXPLLL\s*#').allMatches(sv), hasLength(1));
      expect(sv, contains('.CLKOP_DIV(4)'));
      expect(sv, contains('.CLKOS_DIV(20)'));
      expect(sv, contains('.CLKOS2_DIV(10)'));
      expect(sv, contains('.CLKOS3_DIV(8)'));
    });

    test('iCE40 refuses a group of more than one rate', () {
      expect(
        () => _GroupHarness(
          const HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
          [
            _root('sys', 48000000, 12000000),
            HarborClockConfig.related('half', relatedTo: 'sys', mul: 1, div: 2),
          ],
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('"sys"'), contains('more than one rate')),
          ),
        ),
      );
    });

    test('iCE40 shares one PLL for a group of one rate', () async {
      final h = _GroupHarness(
        const HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
        [
          _root('sys', 48000000, 12000000),
          HarborClockConfig.related('same', relatedTo: 'sys', mul: 1, div: 1),
        ],
      );
      await h.build();
      expect(identical(h.domains[0].clk, h.domains[1].clk), isTrue);
      expect(
        RegExp(r'SB_PLL40_CORE\s*#').allMatches(h.dumpSystemVerilog()),
        hasLength(1),
      );
    });
  });

  group('sim clocks of a group', () {
    test('half periods keep the exact ratio', () {
      final h = harborRelatedHalfPeriodsPs(100000000, {
        'clk': (mul: 1, div: 1),
        'slow': (mul: 1, div: 2),
        'odd': (mul: 3, div: 2),
      });
      expect(h['slow'], 2 * h['clk']!);
      expect(3 * h['odd']!, 2 * h['clk']!);
      expect((h['clk']! - 5000).abs(), lessThanOrEqualTo(3));
    });

    test('one schedule drives the group at the exact ratio', () async {
      final halves = harborRelatedHalfPeriodsPs(100000000, {
        'clk': (mul: 1, div: 1),
        'slow': (mul: 1, div: 2),
        'odd': (mul: 3, div: 2),
      });
      // 600 root periods: a whole number of periods of each clock.
      final rises = await _riseTimes(halves, 600 * 2 * halves['clk']!);
      expect(rises['clk'], hasLength(600));
      expect(rises['slow'], hasLength(300));
      expect(rises['odd'], hasLength(900));
    });

    for (final (name, mul, div) in [('2:1', 2, 1), ('3:2', 3, 2)]) {
      test('a $name pair rises together at each common edge', () async {
        final halves = harborRelatedHalfPeriodsPs(50000000, {
          'root': (mul: 1, div: 1),
          'other': (mul: mul, div: div),
        });
        // The pair has a common rising edge every `div` root periods.
        final common = div * 2 * halves['root']!;
        final rises = await _riseTimes(halves, 20 * common);
        final both = rises['root']!.toSet().intersection(
          rises['other']!.toSet(),
        );
        expect(both.toList()..sort(), [
          for (var i = 0; i < 20; i++) i * common,
        ]);
        expect(rises['root']!.first, 0);
        expect(rises['other']!.first, 0);
      });
    }
  });
}
