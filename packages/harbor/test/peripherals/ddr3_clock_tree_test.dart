import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

/// Wrapper so the MMCM + 4 BUFG DDR3 clock tree shows up in generateSynth().
class _ClockTreeWrap extends BridgeModule {
  late final XilinxDdr3Clocks clocks;

  _ClockTreeWrap({
    required Logic source,
    required int sourceHz,
    int ddrCkHz = 333333333,
    double dqsPhaseDeg = 180.0,
    int ddrGearRatio = 1,
    bool alignedDqClkDiv = false,
  }) : super('ClockTreeWrap') {
    source = addInput('source', source);
    clocks = buildXilinxDdr3ClockTree(
      this,
      source: source,
      sourceHz: sourceHz,
      ddrCkHz: ddrCkHz,
      dqsPhaseDeg: dqsPhaseDeg,
      ddrGearRatio: ddrGearRatio,
      alignedDqClkDiv: alignedDqClkDiv,
    );
    final div = clocks.ddrClkDiv90;
    if (div != null) addOutput('ddr_clkdiv90') <= div;
    // Pull the clocks + LOCKED up to ports so nothing is pruned.
    addOutput('ddr_ck') <= clocks.ddrCk;
    addOutput('controller') <= clocks.controller;
    addOutput('controller_clk') <= clocks.controllerClk;
    addOutput('idelay_ref') <= clocks.idelayRef;
    addOutput('ddr_ck90') <= clocks.ddrCk90;
    addOutput('ddr_ck_dqs') <= clocks.ddrCkDqs;
    addOutput('locked') <= clocks.locked;
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  group('DDR3 clock-tree VCO solver', () {
    test('a 12 MHz source has no legal PLLE2 (PFD below 19 MHz)', () {
      expect(solveDdr3ClockTree(12000000, 333333333, 200000000), isNull);
    });

    test(
      '100 MHz Arty S7 clock (R2) reaches DDR3-667 with exact 200 MHz ref',
      () {
        final sol = solveDdr3ClockTree(100000000, 333333333, 200000000);
        expect(sol, isNotNull);
        expect(sol!.vco, inInclusiveRange(800e6, 1200e6));
        final ref = sol.vco / sol.refDivide!;
        // 100 MHz in -> VCO 1000 (mult 10) -> /5 = 200 MHz exact.
        expect(ref, inInclusiveRange(190e6, 210e6));
        final ck = sol.vco / sol.ckDivide;
        expect((ck - 333333333).abs() / 333333333, lessThan(0.02));
      },
    );

    test('a sub-10 MHz source has no in-band solution (VCO floor)', () {
      // 5 MHz is below the 19 MHz PFD minimum at every DIVCLK_DIVIDE.
      expect(solveDdr3ClockTree(5000000, 333333333, 200000000), isNull);
    });
  });

  test('DDR3 clock tree elaborates and emits MMCM + 4 dedicated BUFGs', () async {
    final wrap = _ClockTreeWrap(
      source: Logic(name: 'clk100'),
      sourceHz: 100000000,
    );
    await wrap.build();
    final sv = wrap.dumpSystemVerilog();

    // One PLLE2, openXC7 form that locks (INTERNAL compensation, feedback
    // wired directly with no BUFG).
    expect(sv, contains('PLLE2_ADV'));
    expect(sv, contains('.COMPENSATION("INTERNAL")'));
    // All four CLKOUTs configured, CLKOUT3 carries the 90-degree write phase.
    expect(sv, contains('.CLKOUT1_DIVIDE('));
    expect(sv, contains('.CLKOUT2_DIVIDE('));
    expect(sv, contains('.CLKOUT3_DIVIDE('));
    expect(sv, contains('.CLKOUT3_PHASE(90.0)'));
    // CLKOUT4 = the DQS launch clock at the default 180-degree oracle phase
    // (the inverted CK DQS launch, sub-CK DQS-vs-CK).
    expect(sv, contains('.CLKOUT4_DIVIDE('));
    expect(sv, contains('.CLKOUT4_PHASE(180.0)'));
    // A dedicated BUFG per output (5). INTERNAL compensation wires the feedback
    // directly so there is no feedback BUFG.
    final bufgCount =
        'BUFG '.allMatches(sv).length +
        RegExp(r'\bBUFG\b\s+\w+_bufg').allMatches(sv).length;
    expect(
      bufgCount,
      greaterThanOrEqualTo(5),
      reason: '5 output BUFGs (CK/ctrl/idelayref/ck90/ckdqs)',
    );
    // The realised frequencies are the DDR3-667 arrangement.
    expect(wrap.clocks.ddrCkMhz, closeTo(333.3, 5));
    expect(wrap.clocks.controllerMhz, closeTo(83.3, 5));
    expect(wrap.clocks.idelayRefMhz, inInclusiveRange(190, 210));
  });

  test('DQS launch phase (CLKOUT4) is build-sweepable', () async {
    final wrap = _ClockTreeWrap(
      source: Logic(name: 'clk100'),
      sourceHz: 100000000,
      dqsPhaseDeg: 135.0,
    );
    await wrap.build();
    final sv = wrap.dumpSystemVerilog();
    expect(sv, contains('.CLKOUT4_PHASE(135.0)'));
  });

  group('DDR gearRatio 2 (CK/8 controller on CLKOUT5)', () {
    test(
      'gearRatio 1 emits NO CLKOUT5, controllerClk == controller (CK/4)',
      () async {
        final wrap = _ClockTreeWrap(
          source: Logic(name: 'clk100'),
          sourceHz: 100000000,
        );
        await wrap.build();
        final sv = wrap.dumpSystemVerilog();
        // No spare CLKOUT5 is configured -> byte-identical to the pre-gearbox tree.
        expect(sv, isNot(contains('.CLKOUT5_DIVIDE(')));
        // The sequencer clock IS CK/4 at gearRatio 1.
        expect(wrap.clocks.controllerClkMhz, wrap.clocks.controllerMhz);
      },
    );

    test(
      'gearRatio 2 emits CK/8 on CLKOUT5, valid integer divides in band',
      () async {
        final wrap = _ClockTreeWrap(
          source: Logic(name: 'clk100'),
          sourceHz: 100000000,
          ddrGearRatio: 2,
        );
        await wrap.build();
        final sv = wrap.dumpSystemVerilog();
        final c = wrap.clocks;
        // ignore: avoid_print
        print(
          'gearRatio 2 PLL: VCO=${c.vcoMhz} CK=${c.ddrCkMhz} '
          'CK/4=${c.controllerMhz} CK/8(controllerClk)=${c.controllerClkMhz}',
        );

        // CLKOUT5 is now the CK/8 controller clock (integer 2x the CK/4 divide).
        expect(sv, contains('.CLKOUT5_DIVIDE('));
        // CK/8 = exactly half the CK/4 rate (same VCO, integer 2:1).
        expect(c.controllerClkMhz, closeTo(c.controllerMhz / 2, 0.01));
        // The DDR CK + SERDES CK/4 are unchanged by the gearing.
        expect(c.ddrCkMhz, closeTo(333.3, 5));
        expect(c.controllerMhz, closeTo(83.3, 5));
        // VCO in band and both ctrl divides integer (2:1 phase-locked).
        expect(c.vcoMhz, inInclusiveRange(600, 1200));
        final ctrlDiv = c.vcoMhz / c.controllerMhz;
        final gearDiv = c.vcoMhz / c.controllerClkMhz;
        expect(ctrlDiv, closeTo(ctrlDiv.round().toDouble(), 0.01));
        expect(gearDiv, closeTo(gearDiv.round().toDouble(), 0.01));
        expect(gearDiv.round(), 2 * ctrlDiv.round());
      },
    );

    test('gearRatio 2 with a core clock on CLKOUT5 is rejected (conflict)', () {
      expect(
        () => buildXilinxDdr3ClockTree(
          _ClockTreeWrap(source: Logic(), sourceHz: 100000000),
          source: Logic(name: 's'),
          sourceHz: 100000000,
          coreClkHz: 50000000,
          ddrGearRatio: 2,
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('aligned DQ CLKDIV (CLKOUT5)', () {
    test('CLKOUT5 is the controller divide at 112.5 degrees', () async {
      final wrap = _ClockTreeWrap(
        source: Logic(name: 'clk100'),
        sourceHz: 100000000,
        alignedDqClkDiv: true,
      );
      await wrap.build();
      final sv = wrap.dumpSystemVerilog();
      final c = wrap.clocks;
      final ctrlDiv = (c.vcoMhz / c.controllerMhz).round();
      expect(sv, contains('.CLKOUT5_DIVIDE($ctrlDiv)'));
      expect(sv, contains('.CLKOUT5_PHASE(112.5)'));
      expect(sv, contains('ddr3clk_clkdiv90_bufg'));
      expect(c.ddrClkDiv90, isNotNull);
    });

    test('a default tree has no aligned CLKDIV', () {
      final wrap = _ClockTreeWrap(
        source: Logic(name: 'clk100'),
        sourceHz: 100000000,
      );
      expect(wrap.clocks.ddrClkDiv90, isNull);
    });

    test('CLKOUT5 taken by a core clock or the CK/8 clock throws', () {
      for (final (core, gear) in [(50000000, 1), (null, 2)]) {
        expect(
          () => buildXilinxDdr3ClockTree(
            _ClockTreeWrap(source: Logic(), sourceHz: 100000000),
            source: Logic(name: 's'),
            sourceHz: 100000000,
            coreClkHz: core,
            ddrGearRatio: gear,
            alignedDqClkDiv: true,
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('alignedDqClkDiv uses CLKOUT5'),
            ),
          ),
        );
      }
    });
  });

  // PLLE2 limits from DS182 (Kintex-7, speed grade -2): VCO 800-1866 MHz,
  // PFD 19-450 MHz. The ranges for M, D and O are from UG472.
  group('PLLE2 settings are legal and match the reported rates', () {
    int param(String sv, String name) {
      final m = RegExp('\\.$name\\((\\d+)\\)').firstMatch(sv);
      expect(m, isNotNull, reason: '$name is not in the SV');
      return int.parse(m!.group(1)!);
    }

    for (final sourceHz in [200000000, 100000000]) {
      for (final ckHz in [
        300000000,
        303030303,
        320000000,
        333333333,
        350000000,
        400000000,
      ]) {
        test('source $sourceHz Hz, CK $ckHz Hz', () async {
          final source = Logic(name: 'osc');
          late final _ClockTreeWrap wrap;
          try {
            wrap = _ClockTreeWrap(
              source: source,
              sourceHz: sourceHz,
              ddrCkHz: ckHz,
            );
          } on StateError catch (e) {
            // Only a source that is not the 200 MHz reference can refuse.
            expect(sourceHz, isNot(200000000), reason: '$e');
            expect(e.message, contains('IDELAYCTRL'));
            return;
          }
          await wrap.build();
          final sv = wrap.dumpSystemVerilog();
          final c = wrap.clocks;

          final mult = param(sv, 'CLKFBOUT_MULT');
          final divclk = param(sv, 'DIVCLK_DIVIDE');
          final o0 = param(sv, 'CLKOUT0_DIVIDE');
          final o1 = param(sv, 'CLKOUT1_DIVIDE');
          expect(mult, inInclusiveRange(2, 64));
          expect(divclk, inInclusiveRange(1, 56));
          expect(o0, inInclusiveRange(1, 128));
          expect(o1, inInclusiveRange(1, 128));
          final pfd = sourceHz / divclk;
          final vco = pfd * mult;
          expect(pfd, inInclusiveRange(19e6, 450e6));
          expect(vco, inInclusiveRange(800e6, 1866e6));

          expect(c.vcoMhz, closeTo(vco / 1e6, 1e-9));
          expect(c.ddrCkMhz, closeTo(vco / o0 / 1e6, 1e-9));
          expect(c.controllerMhz, closeTo(vco / o1 / 1e6, 1e-9));
          expect(o1, 4 * o0);
          expect(param(sv, 'CLKOUT3_DIVIDE'), o0);
          expect(param(sv, 'CLKOUT4_DIVIDE'), o0);
          // The CK is exact or above the request, never below it.
          expect(vco / o0, greaterThan(ckHz - 1));

          // The IDELAYCTRL reference is an exact 200 MHz from the VCO, or the
          // oscillator itself.
          if (sv.contains('.CLKOUT2_DIVIDE(')) {
            expect(vco / param(sv, 'CLKOUT2_DIVIDE'), 200e6);
          } else {
            expect(sourceHz, 200000000);
            expect(identical(c.idelayRef, wrap.input('source')), isTrue);
          }
          expect(c.idelayRefMhz, 200.0);
        });
      }
    }

    test('303.03 MHz from 200 MHz is not rounded to 300 MHz', () async {
      final wrap = _ClockTreeWrap(
        source: Logic(name: 'osc'),
        sourceHz: 200000000,
        ddrCkHz: 303030303,
      );
      await wrap.build();
      expect(wrap.clocks.ddrCkMhz, greaterThanOrEqualTo(303.03));
      expect(wrap.clocks.vcoMhz, greaterThanOrEqualTo(800));
    });

    test('a CK with no legal PLLE2 setting throws at elaboration', () {
      expect(
        () => _ClockTreeWrap(source: Logic(), sourceHz: 12000000),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('PLLE2'),
          ),
        ),
      );
    });

    test('a reference that is not exact and not the oscillator throws', () {
      // From 100 MHz no VCO is a multiple of 200 MHz and gives a CK in
      // 303.03-306.06 MHz.
      expect(
        () => _ClockTreeWrap(
          source: Logic(),
          sourceHz: 100000000,
          ddrCkHz: 303030303,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('IDELAYCTRL'),
          ),
        ),
      );
    });
  });
}
