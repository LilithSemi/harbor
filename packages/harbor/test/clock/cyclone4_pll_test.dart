import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

const _target = HarborFpgaTarget.cyclone4e();

class _Harness extends BridgeModule {
  late final List<HarborClockDomain> domains;

  _Harness(List<HarborClockConfig> configs, {bool namePllClock = false})
    : super('Cyclone4PllHarness') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final gen = HarborClockGenerator(
      parent: this,
      inputClk: input('clk'),
      inputReset: input('reset'),
      target: _target,
    );
    final resolved = HarborClockConfig.resolveRelated(configs);
    domains = gen.createGroup([
      (config: resolved.configs.first, mul: 1, div: 1),
      for (final c in resolved.configs.skip(1))
        (
          config: c,
          mul: resolved.ratios[c.name]!.mul,
          div: resolved.ratios[c.name]!.div,
        ),
    ], namePllClock: namePllClock);
    for (final d in domains) {
      final tick = addOutput('${d.name}_tick');
      Sequential(d.clk, reset: d.reset, [tick < ~tick]);
    }
  }
}

HarborClockConfig _clock(String name, int hz, {int tolerancePpm = 0}) =>
    HarborClockConfig.fixed(
      name: name,
      frequency: hz,
      sourceFrequency: 38400000,
      tolerancePpm: tolerancePpm,
    );

Matcher _refusal(Object part) => throwsA(
  isA<ArgumentError>().having(
    (e) => e.message,
    'message',
    part is Matcher ? part : contains(part),
  ),
);

void main() {
  tearDown(Simulator.reset);

  group('cyclone4PllSolve', () {
    test('38.4 MHz to 76.8 MHz is exact with a counter of 5', () {
      final s = HarborClockGenerator.cyclone4PllSolve(38400000, [76800000]);
      expect((s.m, s.n, s.k), (10, 1, 2));
      expect(s.ratios.single, (mul: 2, div: 1));
      expect(s.counters, [5]);
      expect(s.achievedHz, [76800000.0]);
    });

    test('38.4 MHz to 96 MHz and 48 MHz are exact', () {
      final s = HarborClockGenerator.cyclone4PllSolve(38400000, [
        96000000,
        48000000,
      ]);
      expect(s.ratios, [(mul: 5, div: 2), (mul: 5, div: 4)]);
      expect(s.achievedHz, [96000000.0, 48000000.0]);
    });

    test('five outputs of one group share a setting', () {
      final s = HarborClockGenerator.cyclone4PllSolve(38400000, [
        76800000,
        38400000,
        19200000,
        9600000,
        153600000,
      ]);
      expect((s.m, s.n, s.k), (12, 1, 2));
      expect(s.counters, [6, 12, 24, 48, 3]);
    });

    test('a related output keeps the exact ratio of the achieved root', () {
      final s = HarborClockGenerator.cyclone4PllSolve(
        38400000,
        [50000000, 100000000],
        tolerancesPpm: [1144, 0],
        relations: [null, (mul: 2, div: 1)],
      );
      expect(s.achievedHz[1], s.achievedHz[0] * 2);
      expect(s.achievedHz[0], closeTo(50057142.857, 0.001));
    });

    test('the reset holds 1024 output clocks after the lock', () {
      expect(HarborClockGenerator.cyclone4LockHoldCycles, 1024);
    });

    test('50, 75 and 100 MHz need a tolerance from 38.4 MHz', () {
      final cases = <(int, int, int, int)>[
        // rate, tolerance ppm, mul, div
        (50000000, 2000, 73, 56),
        (100000000, 1144, 73, 28),
        (75000000, 95, 166, 85),
      ];
      for (final (hz, ppm, mul, div) in cases) {
        final s = HarborClockGenerator.cyclone4PllSolve(
          38400000,
          [hz],
          tolerancesPpm: [ppm],
        );
        expect(s.ratios.single, (mul: mul, div: div), reason: '$hz Hz');
        expect((s.achievedHz.single - hz).abs() / hz * 1e6, lessThan(ppm));
      }
    });
  });

  group('refusals', () {
    test('50 MHz from 38.4 MHz is not exact', () {
      expect(
        () => HarborClockGenerator.cyclone4PllSolve(38400000, [
          50000000,
        ], group: 'sys'),
        _refusal(
          allOf(
            contains('"sys"'),
            contains('within its tolerance (0 ppm)'),
            contains('1142.9 ppm'),
          ),
        ),
      );
    });

    test('a tolerance below the best error still refuses', () {
      expect(
        () => HarborClockGenerator.cyclone4PllSolve(
          38400000,
          [50000000],
          tolerancesPpm: [1000],
        ),
        _refusal('1142.9 ppm'),
      );
    });

    test('six outputs', () {
      expect(
        () => HarborClockGenerator.cyclone4PllSolve(38400000, [
          9600000,
          19200000,
          38400000,
          76800000,
          96000000,
          153600000,
        ]),
        _refusal('6 outputs, but one cycloneive_pll has 5'),
      );
    });

    test('a shared reference clock leaves four outputs', () {
      final rates = [9600000, 19200000, 38400000, 76800000];
      expect(
        HarborClockGenerator.cyclone4PllSolve(
          38400000,
          rates,
          referenceShared: true,
        ).counters,
        hasLength(4),
      );
      expect(
        () => HarborClockGenerator.cyclone4PllSolve(
          38400000,
          [...rates, 153600000],
          referenceShared: true,
          group: 'sys',
        ),
        _refusal(
          allOf(contains('"sys"'), contains('5 outputs'), contains('C1')),
        ),
      );
    });

    test('a second PLL is refused', () {
      final top = BridgeModule('Cyclone4TwoPlls')
        ..createPort('clk', PortDirection.input)
        ..createPort('reset', PortDirection.input);
      final gen = HarborClockGenerator(
        parent: top,
        inputClk: top.input('clk'),
        inputReset: top.input('reset'),
        target: _target,
      );
      gen.createDomain(_clock('a', 76800000));
      expect(
        () => gen.createDomain(_clock('b', 19200000)),
        _refusal(allOf(contains('"b"'), contains('second cycloneive_pll'))),
      );
    });

    test('an input below the PFD band', () {
      expect(
        () => HarborClockGenerator.cyclone4PllSolve(3000000, [48000000]),
        _refusal('PFD in 5-325 MHz'),
      );
    });

    test('an input that cannot reach the VCO band', () {
      expect(
        () => HarborClockGenerator.cyclone4PllSolve(5000000, [48000000]),
        _refusal('VCO in 600-1300 MHz'),
      );
    });

    test('the domain builder refuses with the group name', () {
      expect(() => _Harness([_clock('sys', 50000000)]), _refusal('"sys"'));
    });
  });

  group('emitted text', () {
    test('one output makes one cycloneive_pll and one cycloneive_clkctrl', () {
      final h = _Harness([_clock('sys', 50000000, tolerancePpm: 1144)]);
      return h.build().then((_) {
        final sv = h.dumpSystemVerilog();
        expect(RegExp(r'cycloneive_pll\s*#').allMatches(sv), hasLength(1));
        expect(RegExp(r'cycloneive_clkctrl\s*#').allMatches(sv), hasLength(1));
        expect(sv, contains('.inclk0_input_frequency(26042)'));
        expect(sv, contains('.compensate_clock("clock0")'));
        expect(sv, contains('.clk0_multiply_by(73)'));
        expect(sv, contains('.clk0_divide_by(56)'));
        expect(sv, isNot(contains('clk1_multiply_by')));
        expect(sv, contains('.clock_type("global clock")'));
        expect(sv, contains('.ena_register_mode("none")'));
        expect(sv, isNot(contains('BUFG')));
      });
    });

    test('a group fills clk[n] in member order', () async {
      final h = _Harness([
        _clock('sys', 76800000),
        HarborClockConfig.related('half', relatedTo: 'sys', mul: 1, div: 2),
        HarborClockConfig.related('quad', relatedTo: 'sys', mul: 2, div: 1),
      ]);
      await h.build();
      final sv = h.dumpSystemVerilog();
      expect(RegExp(r'cycloneive_pll\s*#').allMatches(sv), hasLength(1));
      expect(RegExp(r'cycloneive_clkctrl\s*#').allMatches(sv), hasLength(3));
      expect(sv, contains('.clk0_multiply_by(2)'));
      expect(sv, contains('.clk0_divide_by(1)'));
      expect(sv, contains('.clk1_multiply_by(1)'));
      expect(sv, contains('.clk1_divide_by(1)'));
      expect(sv, contains('.clk2_multiply_by(4)'));
      expect(sv, contains('.clk2_divide_by(1)'));
      expect(sv, isNot(contains('clk3_multiply_by')));
    });

    test('the lock output reaches the domain', () async {
      final h = _Harness([_clock('sys', 76800000)]);
      await h.build();
      expect(h.domains.single.locked, isNotNull);
      expect(h.dumpSystemVerilog(), contains('.locked('));
    });

    test('the reset waits on the synchronized lock and a hold count', () async {
      final h = _Harness([_clock('sys', 76800000)]);
      await h.build();
      final sv = h.dumpSystemVerilog();
      expect(sv, contains('_pllLockSync'));
      expect(sv, contains('_pllLockCnt'));
      expect(RegExp(r'_pllLockOk').hasMatch(sv), isTrue);
      expect(
        sv,
        matches(
          RegExp(
            r'always_ff @\(posedge outclk\) begin\s+sys_pllLockSync <= '
            r'\(\{\s*\(sys_pllLockSync\[0\]\),[^\n]*\n\s*locked',
          ),
        ),
      );
      expect(sv, contains('assign sys_pllLockHold = ~sys_pllLockOk;'));
      expect(
        sv,
        contains('assign _reset_or_sys_pllLockHold = reset | sys_pllLockHold;'),
      );
      expect(
        sv,
        contains('posedge outclk or posedge _reset_or_sys_pllLockHold'),
      );
    });

    test('the achieved rate reaches the domain', () async {
      final h = _Harness([_clock('sys', 50000000, tolerancePpm: 1144)]);
      await h.build();
      expect(
        h.domains.single.achievedFrequencyHz,
        closeTo(50057142.857, 0.001),
      );
    });

    test('a 50 MHz root with a 2x related clock is an exact 2:1', () async {
      final h = _Harness([
        _clock('sys', 50000000, tolerancePpm: 1144),
        HarborClockConfig.related('fast', relatedTo: 'sys', mul: 2, div: 1),
      ]);
      await h.build();
      final root = h.domains[0].achievedFrequencyHz!;
      expect(h.domains[1].achievedFrequencyHz, root * 2);
    });

    test('a named PLL clock reports the achieved rate', () async {
      final h = _Harness([
        _clock('sys', 50000000, tolerancePpm: 1144),
      ], namePllClock: true);
      await h.build();
      final pll = h.domains.single.pllClock!;
      expect(pll.net, 'sys_clk');
      expect(pll.hz, closeTo(50057142.857, 0.001));
    });
  });

  test('the secondary clock shares the PLL', () async {
    final top = BridgeModule('Cyclone4Secondary')
      ..createPort('clk', PortDirection.input)
      ..createPort('reset', PortDirection.input);
    final gen = HarborClockGenerator(
      parent: top,
      inputClk: top.input('clk'),
      inputReset: top.input('reset'),
      target: _target,
    );
    final pair = gen.createDomainWithSecondary(
      _clock('fast', 76800000),
      secondaryFrequency: 38400000,
      secondaryName: 'slow',
    );
    for (final d in [pair.primary, pair.secondary]) {
      final tick = top.addOutput('${d.name}_tick');
      Sequential(d.clk, reset: d.reset, [tick < ~tick]);
    }
    await top.build();
    expect(
      RegExp(r'cycloneive_pll\s*#').allMatches(top.dumpSystemVerilog()),
      hasLength(1),
    );
  });
}
