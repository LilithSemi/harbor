import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  group('defaultOutstanding', () {
    const axi = HarborFabricKind.axi4;
    const wb = HarborFabricKind.wishbone;
    test('small parts get 2', () {
      for (final t in const [
        HarborFpgaTarget.spartan7(device: 'xc7s50', package: 'csga324'),
        HarborFpgaTarget.ecp5(device: 'LFE5U-85F', package: 'CABGA381'),
        HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
      ]) {
        expect(t.defaultOutstanding(axi), 2, reason: t.name);
        expect(t.defaultOutstanding(HarborFabricKind.tilelink), 2);
        expect(t.defaultOutstanding(wb), 1);
      }
    });
    test('big parts get 8', () {
      for (final t in const [
        HarborFpgaTarget.artix7(device: 'xc7a200t', package: 'fbg484'),
        HarborFpgaTarget.kintex7(device: 'xc7k325t', package: 'ffg900'),
        HarborSimTarget(),
      ]) {
        expect(t.defaultOutstanding(axi), 8, reason: t.name);
        expect(t.defaultOutstanding(wb), 1);
      }
    });
    test('an explicit value wins', () {
      final s = HarborSdram(
        config: const HarborSdramConfig.as4c16m16sb6(),
        baseAddress: 0x80000000,
        clockHz: 25000000,
        busClockSync: true,
        protocol: HarborFabricKind.axi4,
        outstanding: 4,
        target: const HarborFpgaTarget.ecp5(
          device: 'LFE5U-85F',
          package: 'CABGA381',
        ),
      );
      expect(s.outstanding, 4);
    });
  });

  group('defaultAxi4Pipeline', () {
    test('small parts get compact, others balanced', () {
      for (final t in const [
        HarborFpgaTarget.spartan7(device: 'xc7s50', package: 'csga324'),
        HarborFpgaTarget.ecp5(device: 'LFE5U-85F', package: 'CABGA381'),
        HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
      ]) {
        expect(t.defaultAxi4Pipeline, HarborFabricPipeline.compact);
      }
      for (final t in const [
        HarborFpgaTarget.kintex7(device: 'xc7k325t', package: 'ffg900'),
        HarborSimTarget(),
      ]) {
        expect(t.defaultAxi4Pipeline, HarborFabricPipeline.balanced);
      }
    });
  });

  group('HarborFpgaTarget.ice40', () {
    late HarborFpgaTarget target;

    setUp(() {
      target = const HarborFpgaTarget.ice40(
        device: 'up5k',
        package: 'sg48',
        frequency: 48000000,
        pinMap: {'clk': '35', 'uart_tx': '1'},
      );
    });

    test('name', () {
      expect(target.name, equals('ice40-up5k'));
    });

    test('vendor', () {
      expect(target.vendor, equals(HarborFpgaVendor.ice40));
    });

    test('constraintExtension is pcf', () {
      expect(target.constraintExtension, equals('pcf'));
    });

    test('hasTemperatureSensor is false', () {
      expect(target.hasTemperatureSensor, isFalse);
    });

    test('hasEfuse is false', () {
      expect(target.hasEfuse, isFalse);
    });
  });

  group('HarborFpgaTarget.ecp5', () {
    late HarborFpgaTarget target;

    setUp(() {
      target = const HarborFpgaTarget.ecp5(
        device: 'lfe5u-45f',
        package: 'CABGA381',
        frequency: 50000000,
        pinMap: {'clk': 'A10'},
      );
    });

    test('name', () {
      expect(target.name, equals('ecp5-lfe5u-45f'));
    });

    test('vendor', () {
      expect(target.vendor, equals(HarborFpgaVendor.ecp5));
    });

    test('constraintExtension is lpf', () {
      expect(target.constraintExtension, equals('lpf'));
    });

    test('hasTemperatureSensor is true', () {
      expect(target.hasTemperatureSensor, isTrue);
    });

    test('hasEfuse is true', () {
      expect(target.hasEfuse, isTrue);
    });

    test('generateYosysTcl marks modules before synthesis', () {
      final lines = target
          .generateYosysTcl(
            'Top',
            blockRamModules: ['Ram', 'Ram'],
            preserveRegisterModules: ['Keep'],
          )
          .split('\n');
      final marks = [
        'select -assert-any Ram/m:*',
        'setattr -set ram_style "block" Ram/m:*',
        'select -assert-any Keep',
        'proc Keep',
        r'select -assert-any Keep/t:$*ff*',
        r'setattr -set keep 1 Keep/t:$*ff*',
      ];
      final at = lines.indexOf('hierarchy -top Top');
      expect(lines.sublist(at + 1, at + 1 + marks.length), equals(marks));
      expect(lines.where((l) => l.startsWith('synth_')).single, isNotNull);
      expect(
        lines.indexWhere((l) => l.startsWith('synth_')),
        greaterThan(at + marks.length),
      );
    });

    test('generateYosysTcl refuses a module name that is not plain', () {
      expect(
        () => target.generateYosysTcl('Top', blockRamModules: ['a b']),
        throwsArgumentError,
      );
      expect(
        () => target.generateYosysTcl('Top', preserveRegisterModules: ['a;b']),
        throwsArgumentError,
      );
    });
  });

  group('HarborFpgaTarget.spartan7', () {
    test('vivado vendor by default', () {
      const target = HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'ftgb196',
      );
      expect(target.vendor, equals(HarborFpgaVendor.vivado));
      expect(target.constraintExtension, equals('xdc'));
    });

    test('openXc7 vendor when flag set', () {
      const target = HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'ftgb196',
        useOpenXc7: true,
      );
      expect(target.vendor, equals(HarborFpgaVendor.openXc7));
      expect(target.constraintExtension, equals('xdc'));
    });

    test(
      'clock constraints bind oscillator and explicit core net separately',
      () {
        const target = HarborFpgaTarget.spartan7(
          device: 'xc7s50',
          package: 'csga324',
          useOpenXc7: true,
        );

        final at25MHz = target.generateClockConstraintPy(
          coreClkMhz: 25,
          coreClockNet: 'core_clk',
          sourceClockNet: 'sysosc_clk',
          sourceClkMhz: 100,
          ddrCtrlMhz: 100,
        );
        expect(at25MHz, contains("('sysosc_clk', 100.00)"));
        expect(at25MHz, contains("('core_clk', 25.00)"));
        expect(at25MHz, contains("('ddr_clk', 100.00)"));
        expect(at25MHz, isNot(contains("('sysosc_clk', 25.00)")));

        final at3333MHz = target.generateClockConstraintPy(
          coreClkMhz: 33.333333,
          coreClockNet: 'core_clk',
          sourceClockNet: 'sysosc_clk',
          sourceClkMhz: 100,
          ddrCtrlMhz: 100,
        );
        expect(at3333MHz, contains("('sysosc_clk', 100.00)"));
        expect(at3333MHz, contains("('core_clk', 33.33)"));
        expect(at3333MHz, isNot(contains("('sysosc_clk', 33.33)")));
      },
    );

    test('default Yosys mapping keeps the standard Xilinx command', () {
      const target = HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
        useOpenXc7: true,
      );
      final result = target.generateYosysTcl('TopCell');
      expect(
        result,
        equals(
          [
            '# Auto-generated Yosys synthesis for spartan7-xc7s50',
            '# Target: xilinx (xc7s50)',
            '',
            'read_verilog -sv rtl/*.sv',
            'hierarchy -top TopCell',
            'synth_xilinx -top TopCell -flatten',
            'write_json TopCell.json',
            'stat',
            '',
          ].join('\n'),
        ),
      );
    });

    test('xilinxLut6Cost emits the staged LUT6 mapping flow in order', () {
      const target = HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
        useOpenXc7: true,
        xilinxLut6Cost: 3,
      );
      final result = target.generateYosysTcl('TopCell');
      final expectedSequence = [
        'synth_xilinx -top TopCell -flatten -run begin:map_luts',
        'select -assert-any =LUT6',
        'setattr -mod -set abc9_lut 3 =LUT6',
        'select -assert-any =LUT6 =A:abc9_lut=3 %i',
        'opt_expr -mux_undef -noclkinv',
        'abc9 -maxlut 6',
        'clean',
        'xilinx_srl -fixed -minlen 3',
        'techmap -map +/xilinx/lut_map.v -map +/xilinx/cells_map.v -D LUT_WIDTH=6',
        'xilinx_dffopt',
        'opt_lut_ins -tech xilinx',
        'synth_xilinx -top TopCell -run finalize:',
        'write_json TopCell.json',
      ];
      var lastIndex = -1;
      for (final command in expectedSequence) {
        final index = result.indexOf(command);
        expect(index, greaterThan(lastIndex), reason: command);
        lastIndex = index;
      }
      expect(result, isNot(contains('synth_xilinx -top TopCell -flatten\n')));
    });

    test('noFsm defaults to the unchanged script', () {
      const plain = HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
        useOpenXc7: true,
      );
      expect(plain.noFsm, isFalse);
      expect(
        plain.generateYosysTcl('TopCell'),
        contains('synth_xilinx -top TopCell -flatten\nwrite_json'),
      );
      expect(
        plain.generateYosysTcl('TopCell'),
        isNot(contains('fsm_encoding')),
      );
    });

    test('noFsm sets fsm_encoding before the plain synth_xilinx line', () {
      const target = HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
        useOpenXc7: true,
        noFsm: true,
      );
      expect(
        target.generateYosysTcl('TopCell'),
        contains(
          'setattr -set fsm_encoding "none" w:*\n'
          'synth_xilinx -top TopCell -flatten\nwrite_json',
        ),
      );
      expect(target.generateYosysTcl('TopCell'), isNot(contains('-nofsm')));
    });

    test('noFsm sets fsm_encoding before the staged begin line', () {
      const target = HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
        useOpenXc7: true,
        xilinxLut6Cost: 3,
        noFsm: true,
      );
      final result = target.generateYosysTcl('TopCell');
      expect(
        result,
        contains(
          'setattr -set fsm_encoding "none" w:*\n'
          'synth_xilinx -top TopCell -flatten -run begin:map_luts',
        ),
      );
      expect(result, contains('synth_xilinx -top TopCell -run finalize:\n'));
      expect('fsm_encoding'.allMatches(result).length, 1);
      expect(result, isNot(contains('-nofsm')));
    });

    test('iCE40 script has no -abc2 and noFsm sets fsm_encoding first', () {
      const plain = HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48');
      const on = HarborFpgaTarget.ice40(
        device: 'up5k',
        package: 'sg48',
        noFsm: true,
      );
      final off = plain.generateYosysTcl('TopCell');
      final result = on.generateYosysTcl('TopCell');
      expect(off, isNot(contains('-abc2')));
      expect(off, isNot(contains('-relut')));
      expect(off, isNot(contains('fsm_encoding')));
      expect(
        result.indexOf('setattr -set fsm_encoding "none" w:*'),
        lessThan(result.indexOf('synth_ice40')),
      );
      expect(result, isNot(contains('-abc2')));
      final parsed = HarborDeviceTarget.parse('ice40:up5k:sg48:nofsm');
      expect((parsed as HarborFpgaTarget).noFsm, isTrue);
    });

    test('iCE40 dff adds -dff to synth_ice40 and only parses on iCE40', () {
      const plain = HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48');
      expect(plain.ice40Dff, isFalse);
      expect(plain.generateYosysTcl('TopCell'), isNot(contains('-dff')));
      final parsed =
          HarborDeviceTarget.parse('ice40:up5k:sg48:nofsm:dff')
              as HarborFpgaTarget;
      expect(parsed.ice40Dff, isTrue);
      expect(parsed.noFsm, isTrue);
      expect(
        parsed.generateYosysTcl('TopCell'),
        contains('synth_ice40 -top TopCell -dff -json TopCell.json'),
      );
      expect(
        () => HarborDeviceTarget.parse('ecp5:85f:CABGA381:dff'),
        throwsArgumentError,
      );
      expect(
        () => HarborDeviceTarget.parse('ice40:up5k:sg48:dff:dff'),
        throwsArgumentError,
      );
      expect(
        () => HarborFpgaTarget(
          name: 't',
          vendor: HarborFpgaVendor.ecp5,
          device: '85f',
          package: 'CABGA381',
          ice40Dff: true,
        ),
        throwsA(isA<AssertionError>()),
      );
    });

    test('noFsm has no effect on the Vivado and Cyclone IV scripts', () {
      for (final vendor in [
        HarborFpgaVendor.vivado,
        HarborFpgaVendor.cyclone4,
      ]) {
        final off = HarborFpgaTarget(
          name: 't',
          vendor: vendor,
          device: 'xc7s50',
          package: 'csga324',
        );
        final on = HarborFpgaTarget(
          name: 't',
          vendor: vendor,
          device: 'xc7s50',
          package: 'csga324',
          noFsm: true,
        );
        expect(on.generateYosysTcl('TopCell'), off.generateYosysTcl('TopCell'));
        expect(on.generateYosysTcl('TopCell'), isNot(contains('fsm_encoding')));
      }
    });

    test('noFsm defaults to the unchanged ECP5 script', () {
      const plain = HarborFpgaTarget.ecp5(
        device: 'lfe5u-85f',
        package: 'CABGA381',
      );
      expect(plain.noFsm, isFalse);
      final result = plain.generateYosysTcl('TopCell');
      expect(result, isNot(contains('fsm_encoding')));
      expect(
        result,
        contains(
          'synth_ecp5 -top TopCell -run begin:check\nhierarchy -check\n',
        ),
      );
    });

    test('noFsm sets fsm_encoding before the synth_ecp5 line', () {
      const staged = HarborFpgaTarget.ecp5(
        device: 'lfe5u-85f',
        package: 'CABGA381',
        noFsm: true,
      );
      final result = staged.generateYosysTcl('TopCell');
      expect(
        result,
        contains(
          'setattr -set fsm_encoding "none" w:*\n'
          'synth_ecp5 -top TopCell -run begin:check\n',
        ),
      );
      expect('fsm_encoding'.allMatches(result).length, 1);
      const full = HarborFpgaTarget.ecp5(
        device: 'lfe5u-85f',
        package: 'CABGA381',
        ecp5Autoname: true,
        noFsm: true,
      );
      expect(
        full.generateYosysTcl('TopCell'),
        contains(
          'setattr -set fsm_encoding "none" w:*\n'
          'synth_ecp5 -top TopCell -json TopCell.json\n',
        ),
      );
    });

    test('xilinxLut6Cost must be positive', () {
      expect(
        () => HarborFpgaTarget.spartan7(
          device: 'xc7s50',
          package: 'csga324',
          xilinxLut6Cost: 0,
        ),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => HarborFpgaTarget.spartan7(
          device: 'xc7s50',
          package: 'csga324',
          xilinxLut6Cost: -1,
        ),
        throwsA(isA<AssertionError>()),
      );
    });
  });

  group('HarborFpgaTarget.artix7', () {
    test('name', () {
      const target = HarborFpgaTarget.artix7(
        device: 'xc7a200t',
        package: 'fbg484',
      );
      expect(target.name, equals('artix7-xc7a200t'));
    });

    test('vivado vendor by default', () {
      const target = HarborFpgaTarget.artix7(
        device: 'xc7a200t',
        package: 'fbg484',
      );
      expect(target.vendor, equals(HarborFpgaVendor.vivado));
      expect(target.constraintExtension, equals('xdc'));
    });

    test('openXc7 vendor when flag set', () {
      const target = HarborFpgaTarget.artix7(
        device: 'xc7a200t',
        package: 'fbg484',
        useOpenXc7: true,
      );
      expect(target.vendor, equals(HarborFpgaVendor.openXc7));
      expect(target.constraintExtension, equals('xdc'));
    });

    test('jtagIrLength is 6, same as every 7-series part', () {
      const target = HarborFpgaTarget.artix7(
        device: 'xc7a200t',
        package: 'fbg484',
      );
      expect(target.jtagIrLength, equals(6));
    });

    test('generateYosysTcl targets xilinx synth, not spartan7-specific', () {
      const target = HarborFpgaTarget.artix7(
        device: 'xc7a200t',
        package: 'fbg484',
      );
      final result = target.generateYosysTcl('TopCell');
      expect(result, contains('synth_xilinx'));
    });

    test('openXc7 Makefile uses the artix7 prjxray family', () {
      const target = HarborFpgaTarget.artix7(
        device: 'xc7a200t',
        package: 'fbg484',
        useOpenXc7: true,
      );
      final mk = target.generateMakefile('TopCell');
      expect(mk, contains('FAMILY = artix7'));
      expect(mk, isNot(contains('FAMILY = spartan7')));
      expect(mk, contains('nextpnr-himbaechel'));
    });
  });

  group('HarborFpgaTarget.kintex7', () {
    test('name', () {
      const target = HarborFpgaTarget.kintex7(
        device: 'xc7k325t',
        package: 'ffg676',
      );
      expect(target.name, equals('kintex7-xc7k325t'));
    });

    test('vivado vendor by default', () {
      const target = HarborFpgaTarget.kintex7(
        device: 'xc7k325t',
        package: 'ffg676',
      );
      expect(target.vendor, equals(HarborFpgaVendor.vivado));
      expect(target.constraintExtension, equals('xdc'));
    });

    test('openXc7 vendor when flag set', () {
      const target = HarborFpgaTarget.kintex7(
        device: 'xc7k325t',
        package: 'ffg676',
        useOpenXc7: true,
      );
      expect(target.vendor, equals(HarborFpgaVendor.openXc7));
      expect(target.constraintExtension, equals('xdc'));
    });

    test('jtagIrLength is 6, same as every 7-series part', () {
      const target = HarborFpgaTarget.kintex7(
        device: 'xc7k325t',
        package: 'ffg676',
      );
      expect(target.jtagIrLength, equals(6));
    });

    test('generateYosysTcl targets xilinx synth, not spartan7-specific', () {
      const target = HarborFpgaTarget.kintex7(
        device: 'xc7k325t',
        package: 'ffg676',
      );
      final result = target.generateYosysTcl('TopCell');
      expect(result, contains('synth_xilinx'));
    });

    test('openXc7 Makefile uses the kintex7 prjxray family', () {
      const target = HarborFpgaTarget.kintex7(
        device: 'xc7k325t',
        package: 'ffg676',
        useOpenXc7: true,
      );
      final mk = target.generateMakefile('TopCell');
      expect(mk, contains('FAMILY = kintex7'));
      expect(mk, isNot(contains('FAMILY = spartan7')));
      expect(mk, contains('nextpnr-himbaechel'));
    });
  });

  group('HarborFpgaTarget prjxray family fallback (plain constructor)', () {
    // The plain constructor (used by HarborBoard.fpgaTarget, among others)
    // has no family-specific constructor to set the family from, so the
    // family must come from the device part prefix instead of silently
    // going empty.
    test('infers spartan7 from an xc7s device', () {
      const target = HarborFpgaTarget(
        name: 'custom',
        vendor: HarborFpgaVendor.openXc7,
        device: 'xc7s50',
        package: 'csga324',
      );
      expect(target.generateMakefile('TopCell'), contains('FAMILY = spartan7'));
    });

    test('infers artix7 from an xc7a device', () {
      const target = HarborFpgaTarget(
        name: 'custom',
        vendor: HarborFpgaVendor.openXc7,
        device: 'xc7a200t',
        package: 'fbg484',
      );
      expect(target.generateMakefile('TopCell'), contains('FAMILY = artix7'));
    });

    test('infers kintex7 from an xc7k device', () {
      const target = HarborFpgaTarget(
        name: 'custom',
        vendor: HarborFpgaVendor.openXc7,
        device: 'xc7k325t',
        package: 'ffg676',
      );
      expect(target.generateMakefile('TopCell'), contains('FAMILY = kintex7'));
    });

    test('throws for an unrecognised Xilinx device prefix', () {
      const target = HarborFpgaTarget(
        name: 'custom',
        vendor: HarborFpgaVendor.openXc7,
        device: 'xc7v2000t',
        package: 'flg1925',
      );
      expect(() => target.generateMakefile('TopCell'), throwsStateError);
    });
  });

  group('HarborFpgaTarget generation', () {
    test('no generated Makefile or clock script allows a timing failure', () {
      const targets = [
        HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
        HarborFpgaTarget.ecp5(device: '85k', package: 'CABGA381'),
        HarborFpgaTarget.spartan7(
          device: 'xc7s50',
          package: 'csga324',
          useOpenXc7: true,
        ),
        HarborFpgaTarget.spartan7(
          device: 'xc7s50',
          package: 'csga324',
          useHimbaechel: true,
        ),
        HarborFpgaTarget.artix7(
          device: 'xc7a200t',
          package: 'fbg484',
          useOpenXc7: true,
        ),
        HarborFpgaTarget.kintex7(
          device: 'xc7k325t',
          package: 'ffg900',
          useOpenXc7: true,
        ),
      ];
      for (final target in targets) {
        for (final pll in [false, true]) {
          expect(
            target.generateMakefile('TopCell', pllClockScript: pll),
            isNot(contains('timing-allow-fail')),
            reason: '${target.name} pllClockScript $pll',
          );
        }
        expect(
          target.generateClockConstraintPy(
            coreClkMhz: 100,
            coreClockNet: 'core_clk',
            sourceClockNet: 'sysosc_clk',
            sourceClkMhz: 200,
            ddrCtrlMhz: 50,
          ),
          isNot(contains('timing-allow-fail')),
        );
      }
    });

    test('generateConstraints returns non-empty string', () {
      const target = HarborFpgaTarget.ice40(
        device: 'up5k',
        package: 'sg48',
        pinMap: {'clk': '35'},
      );
      final result = target.generateConstraints();
      expect(result, isNotEmpty);
    });

    test('knownPorts filters board pins the design does not expose', () {
      // A board carries an unused HDMI header, but this SoC has no gpdi port.
      const target = HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
        useOpenXc7: true,
        pinMap: {
          'clk': 'R2',
          'uart_tx': 'R12',
          'sdram_dq[0]': 'K2',
          'gpdi_dp[0]': 'N15',
        },
      );
      // Without knownPorts every pin is emitted (backward compatible).
      final all = target.generateConstraints();
      expect(all, contains('gpdi_dp[0]'));

      // With knownPorts, gpdi is dropped (no gpdi port), but the real ports,
      // including the sdram_dq bus bit whose base name is exposed, are kept.
      final filtered = target.generateConstraints(
        knownPorts: {'clk', 'uart_tx', 'sdram_dq'},
      );
      expect(filtered, contains('get_ports clk'));
      expect(filtered, contains('get_ports uart_tx'));
      expect(filtered, contains('get_ports sdram_dq[0]'));
      expect(filtered, isNot(contains('gpdi')));
    });

    test('generateYosysTcl contains synth target', () {
      const target = HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48');
      final result = target.generateYosysTcl('TopCell');
      expect(result, contains('synth_ice40'));
    });

    test('generateYosysTcl ecp5 contains synth target', () {
      const target = HarborFpgaTarget.ecp5(
        device: 'lfe5u-45f',
        package: 'CABGA381',
      );
      final result = target.generateYosysTcl('TopCell');
      expect(result, contains('synth_ecp5'));
    });

    test('generateYosysTcl ecp5 skips autoname by default', () {
      const target = HarborFpgaTarget.ecp5(
        device: 'lfe5u-45f',
        package: 'CABGA381',
      );
      final result = target.generateYosysTcl('TopCell');
      expect(result, contains('synth_ecp5 -top TopCell -run begin:check'));
      expect(result, isNot(contains('autoname')));
      expect(result, contains('write_json TopCell.json'));
    });

    test('generateYosysTcl ecp5 runs full synth_ecp5 when ecp5Autoname is '
        'true', () {
      const target = HarborFpgaTarget.ecp5(
        device: 'lfe5u-45f',
        package: 'CABGA381',
        ecp5Autoname: true,
      );
      final result = target.generateYosysTcl('TopCell');
      expect(result, contains('synth_ecp5 -top TopCell -json TopCell.json'));
    });

    test('generateNextpnrCommand returns non-null for ice40', () {
      const target = HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48');
      final result = target.generateNextpnrCommand('TopCell');
      expect(result, isNotNull);
      expect(result, contains('nextpnr-ice40'));
    });

    test('generateNextpnrCommand returns non-null for ecp5', () {
      const target = HarborFpgaTarget.ecp5(
        device: 'lfe5u-45f',
        package: 'CABGA381',
      );
      final result = target.generateNextpnrCommand('TopCell');
      expect(result, isNotNull);
      expect(result, contains('nextpnr-ecp5'));
    });

    test('generateMakefile returns string with all: target', () {
      const target = HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48');
      final result = target.generateMakefile('TopCell');
      expect(result, contains('all:'));
    });
  });

  group('HarborFpgaTarget extraConstraints', () {
    // One raw line for every family, in that family's own language. Harbor
    // writes each one without a change, it does not translate between them.
    const lpfLine = 'IOBUF PORT "usb_dp" SLEWRATE=SLOW;';
    const pcfLine = 'set_frequency usb_dp 12.0';
    const xdcLine = 'set_property LOC BUFHCE_X0Y12 [get_cells bufh]';

    test('ECP5 puts the lines in the LPF', () {
      const target = HarborFpgaTarget.ecp5(
        device: 'lfe5u-25f',
        package: 'CSFBGA285',
        frequency: 48000000,
        pinMap: {'clk': 'A9 LVCMOS33', 'usb_dp': 'N1 LVCMOS33'},
        extraConstraints: {'usb_dp_slew': lpfLine},
      );
      final lpf = target.generateConstraints();
      expect(lpf, contains(lpfLine));
      expect(lpf, contains('# BEGIN extraConstraints (raw LPF lines)'));
      expect(lpf, contains('# END extraConstraints'));
      // The pin constraints stay, the block only adds to them, and it comes
      // after the clock constraint at the end of the file.
      expect(lpf, contains('LOCATE COMP "usb_dp" SITE "N1";'));
      expect(
        lpf.indexOf(lpfLine),
        greaterThan(lpf.indexOf('FREQUENCY PORT "clk"')),
      );
    });

    test('iCE40 puts the lines in the PCF', () {
      const target = HarborFpgaTarget.ice40(
        device: 'up5k',
        package: 'sg48',
        frequency: 48000000,
        pinMap: {'clk': '35', 'usb_dp': '37'},
        extraConstraints: {'usb_dp_freq': pcfLine},
      );
      final pcf = target.generateConstraints();
      expect(pcf, contains(pcfLine));
      expect(pcf, contains('# BEGIN extraConstraints (raw PCF lines)'));
      expect(pcf, contains('# END extraConstraints'));
      expect(pcf, contains('set_io usb_dp 37'));
      expect(
        pcf.indexOf(pcfLine),
        greaterThan(pcf.indexOf('set_frequency clk')),
      );
    });

    test('Xilinx still puts the lines in the XDC', () {
      const target = HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
        useOpenXc7: true,
        frequency: 100000000,
        pinMap: {'clk': 'R2'},
        extraConstraints: {'bufh_loc': xdcLine},
      );
      final xdc = target.generateConstraints();
      expect(xdc, contains(xdcLine));
      expect(xdc, contains('# BEGIN extraConstraints (raw XDC lines)'));
      expect(xdc, contains('# END extraConstraints'));
      expect(xdc.indexOf(xdcLine), greaterThan(xdc.indexOf('create_clock')));
    });

    test('the lines keep their order', () {
      const target = HarborFpgaTarget.ecp5(
        device: 'lfe5u-25f',
        package: 'CSFBGA285',
        pinMap: {'clk': 'A9 LVCMOS33'},
        extraConstraints: {
          'first': 'BLOCK RESETPATHS;',
          'second': 'BLOCK ASYNCPATHS;',
        },
      );
      final lpf = target.generateConstraints();
      expect(
        lpf.indexOf('BLOCK RESETPATHS;'),
        lessThan(lpf.indexOf('BLOCK ASYNCPATHS;')),
      );
    });

    test('no block at all when there are no extra constraints', () {
      for (final target in const [
        HarborFpgaTarget.ecp5(
          device: 'lfe5u-25f',
          package: 'CSFBGA285',
          frequency: 48000000,
          pinMap: {'clk': 'A9 LVCMOS33'},
        ),
        HarborFpgaTarget.ice40(
          device: 'up5k',
          package: 'sg48',
          frequency: 48000000,
          pinMap: {'clk': '35'},
        ),
        HarborFpgaTarget.spartan7(
          device: 'xc7s50',
          package: 'csga324',
          useOpenXc7: true,
          frequency: 100000000,
          pinMap: {'clk': 'R2'},
        ),
      ]) {
        expect(
          target.generateConstraints(),
          isNot(contains('extraConstraints')),
          reason: '${target.vendor} emitted a stray block',
        );
      }
    });
  });

  group('HarborAsicTarget', () {
    late Sky130Provider pdk;

    setUp(() {
      pdk = Sky130Provider(pdkRoot: '/pdk/sky130A');
    });

    test('name', () {
      final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
      expect(target.name, equals('SkyWater SKY130-130nm'));
    });

    test('isHierarchical false when no macros', () {
      final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
      expect(target.isHierarchical, isFalse);
    });

    test('isHierarchical true when macros present', () {
      final target = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
        macros: const [HarborAsicMacro(moduleName: 'Core')],
      );
      expect(target.isHierarchical, isTrue);
    });

    test('generateSdc contains create_clock', () {
      final target = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
        frequency: 50000000,
      );
      final sdc = target.generateSdc();
      expect(sdc, contains('create_clock'));
    });

    test('generateOpenroadTcl sets the sky130 routing layers', () {
      final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
      const line = 'set_routing_layers -signal met1-met5 -clock met3-met5\n';
      final tcl = target.generateOpenroadTcl();
      expect(tcl, contains(line));
      expect(tcl.indexOf(line), lessThan(tcl.indexOf('global_placement')));
      expect(tcl.indexOf(line), greaterThan(tcl.indexOf('make_tracks')));
      final macro = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
        macros: const [HarborAsicMacro(moduleName: 'Core')],
      ).generateMacroOpenroadTcl(const HarborAsicMacro(moduleName: 'Core'));
      expect(macro.indexOf(line), lessThan(macro.indexOf('global_placement')));
      expect(macro.indexOf(line), greaterThan(macro.indexOf('make_tracks')));
      expect(macro, contains(line));
    });

    test('generateOpenroadTcl has no routing layers without pdk values', () {
      final target = HarborAsicTarget(
        provider: Sky130Provider(
          pdkRoot: '/pdk/sky130A',
          variant: Sky130Variant.hs,
        ),
        topCell: 'MySoC',
      );
      expect(
        target.generateOpenroadTcl(),
        isNot(contains('set_routing_layers')),
      );
    });

    test('generateSdc of one clock is unchanged', () {
      final target = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
        frequency: 50000000,
      );
      expect(
        target.generateSdc(),
        '# Auto-generated SDC for SkyWater SKY130-130nm\n'
        'create_clock -name clk -period 20.000 [get_ports {clk}]\n'
        'set_input_delay 0 -clock clk [all_inputs -no_clocks]\n'
        'set_output_delay 0 -clock clk [all_outputs]\n',
      );
    });

    test('generateSdc of two clocks puts them in async groups', () {
      final target = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
        frequency: 48000000,
      );
      final sdc = target.generateSdc(
        clockInputs: const [
          (domain: 'sd', port: 'sd_clk', frequency: 50000000),
        ],
      );
      expect(
        sdc,
        '# Auto-generated SDC for SkyWater SKY130-130nm\n'
        'create_clock -name clk -period 20.833 [get_ports {clk}]\n'
        'create_clock -name sd_clk -period 20.000 [get_ports {sd_clk}]\n'
        'set_input_delay 0 -clock clk [all_inputs -no_clocks]\n'
        'set_output_delay 0 -clock clk [all_outputs]\n'
        'set_clock_groups -asynchronous -group {clk} -group {sd_clk}\n',
      );
    });

    test('generateSdc refuses a clock input with no frequency', () {
      final target = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
        frequency: 48000000,
      );
      expect(
        () => target.generateSdc(
          clockInputs: const [(domain: 'sd', port: 'sd_clk', frequency: 0)],
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('"sd"'),
          ),
        ),
      );
    });

    test('a net clock domain on a top port is an asic clock input', () {
      final soc = HarborSoC(
        name: 'TwoClockSoc',
        compatible: 'test,two-clock',
        target: HarborAsicTarget(
          provider: pdk,
          topCell: 'TwoClockSoc',
          frequency: 48000000,
        ),
      );
      soc.addClockDomainFromNet(
        HarborClockConfig.fixed(name: 'sd', frequency: 50000000),
        soc.addInput('sd_clk', Logic()),
      );
      soc.addClockDomainFromNet(
        HarborClockConfig.fixed(name: 'inner', frequency: 25000000),
        Logic(name: 'inner_clk'),
      );
      expect(soc.asicClockInputs, [
        (domain: 'sd', port: 'sd_clk', frequency: 50000000),
      ]);
    });

    test('generateSdc puts a false path on an async reset input only', () {
      final target = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
        frequency: 50000000,
      );
      expect(
        target.generateSdc(asyncResetInputs: const ['reset']),
        '# Auto-generated SDC for SkyWater SKY130-130nm\n'
        'create_clock -name clk -period 20.000 [get_ports {clk}]\n'
        'set_input_delay 0 -clock clk [all_inputs -no_clocks]\n'
        'set_false_path -from [get_ports {reset}]\n'
        'set_output_delay 0 -clock clk [all_outputs]\n',
      );
    });

    group('asic async reset inputs', () {
      HarborSoC soc({List<HarborClockConfig> clocks = const []}) => HarborSoC(
        name: 'ResetSoc',
        compatible: 'test,reset',
        clocks: clocks,
        target: HarborAsicTarget(
          provider: pdk,
          topCell: 'ResetSoc',
          frequency: 48000000,
        ),
      );

      test('a reset that goes only through synchronizers', () {
        final s = soc();
        s.addClockDomainFromNet(
          HarborClockConfig.fixed(name: 'sys', frequency: 48000000),
          s.input('clk'),
        );
        s.addClockDomainFromNet(
          HarborClockConfig.fixed(name: 'sd', frequency: 50000000),
          s.addInput('sd_clk', Logic()),
        );
        expect(s.asicAsyncResetInputs, ['reset']);
      });

      test('a primary domain resets through a synchronizer', () {
        final s = soc(
          clocks: [
            HarborClockConfig.fixed(
              name: 'sys',
              frequency: 48000000,
              isPrimary: true,
            ),
          ],
        );
        expect(s.asicAsyncResetInputs, ['reset']);
      });

      test('a reset that is the reset of the logic stays timed', () {
        expect(soc().asicAsyncResetInputs, isEmpty);
        final pll = soc(
          clocks: [
            HarborClockConfig.fixed(
              name: 'sys',
              frequency: 48000000,
              sourceFrequency: 24000000,
            ),
          ],
        );
        expect(pll.asicAsyncResetInputs, isEmpty);
      });
    });

    test('generateYosysTcl contains synth', () {
      final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
      final tcl = target.generateYosysTcl();
      expect(tcl, contains('synth'));
    });

    test('generateYosysTcl imports yosys commands and flattens', () {
      final target = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
        macros: const [HarborAsicMacro(moduleName: 'Core')],
      );
      final tcl = target.generateYosysTcl();
      expect(tcl.split('\n').first, equals('yosys -import'));
      expect(tcl, contains('synth -top MySoC -flatten'));
      final macro = target.generateMacroYosysTcl(target.macros.first);
      expect(macro.split('\n').first, equals('yosys -import'));
      expect(macro, contains('synth -top Core -flatten'));
    });

    test('generateYosysTcl reads blackboxes.v only when told it exists', () {
      final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
      expect(target.generateYosysTcl(), isNot(contains('blackboxes.v')));
      expect(
        target.generateYosysTcl(hasBlackboxes: true),
        contains('read_verilog -lib \$ipdir/blackboxes.v'),
      );
      final hier = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
        macros: const [HarborAsicMacro(moduleName: 'Core')],
      );
      expect(hier.generateYosysTcl(), isNot(contains('blackboxes.v')));
    });

    test('generateOpenroadTcl contains read_liberty', () {
      final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
      final tcl = target.generateOpenroadTcl();
      expect(tcl, contains('read_liberty'));
    });

    test('generateOpenroadTcl repairs antennas and fills decap first', () {
      final gf = Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD');
      final tcl = HarborAsicTarget(
        provider: gf,
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      const prefix = 'gf180mcu_fd_sc_mcu7t5v0';
      expect(tcl, contains('set _diode ${prefix}__antenna'));
      expect(tcl, contains('${prefix}__fillcap_*'));
      final repair = tcl.indexOf('repair_antennas \$_diode -iterations 3');
      final order = [
        tcl.indexOf('global_route'),
        repair,
        tcl.indexOf('detailed_route', repair),
        tcl.indexOf('check_antennas'),
        tcl.indexOf('filler_placement'),
      ];
      expect(order, everyElement(isNonNegative));
      expect(order, orderedEquals([...order]..sort()));
      final fill = tcl.substring(tcl.indexOf('filler_placement'));
      expect(fill.indexOf('__fillcap_'), lessThan(fill.indexOf('__fill_1')));
      expect(tcl, isNot(contains('metal_fill')));
    });

    test('the tie cell pins come from the PDK preset', () {
      final sky = HarborAsicTarget(
        provider: Sky130Provider(pdkRoot: '/pdk/sky130A'),
        topCell: 'MySoC',
      ).generateYosysTcl();
      expect(
        sky,
        contains(
          'hilomap -hicell sky130_fd_sc_hd__conb_1 HI '
          '-locell sky130_fd_sc_hd__conb_1 LO',
        ),
      );
      final gf = HarborAsicTarget(
        provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
        topCell: 'MySoC',
      ).generateYosysTcl();
      expect(
        gf,
        contains(
          'hilomap -hicell gf180mcu_fd_sc_mcu7t5v0__tieh Z '
          '-locell gf180mcu_fd_sc_mcu7t5v0__tiel ZN',
        ),
      );
    });

    test('undefined bits are tied low right before the tie cell map', () {
      final target = HarborAsicTarget(
        provider: Sky130Provider(pdkRoot: '/pdk/sky130A'),
        topCell: 'MySoC',
        macros: const [HarborAsicMacro(moduleName: 'Core')],
      );
      for (final tcl in [
        target.generateYosysTcl(),
        target.generateMacroYosysTcl(target.macros.first),
      ]) {
        expect(tcl, contains('setundef -zero\nhilomap -hicell'));
        expect(tcl.indexOf('abc -liberty'), lessThan(tcl.indexOf('setundef')));
      }
      final fpga = const HarborFpgaTarget.ice40(
        device: 'up5k',
        package: 'sg48',
      ).generateYosysTcl('TopCell');
      expect(fpga, isNot(contains('setundef')));
    });

    test('the floorplan gives OpenROAD the utilization as a percent', () {
      final tcl = HarborAsicTarget(
        provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      expect(
        tcl,
        contains(r'-utilization [expr {$::env(UTILIZATION) * 100.0}]'),
      );
      expect(tcl, isNot(contains(r'-utilization $::env(UTILIZATION)')));
      final check = tcl.indexOf(r'$::env(UTILIZATION) <= 0.0');
      expect(check, isNonNegative);
      expect(tcl, contains(r'UTILIZATION must be in (0, 1], got'));
      expect(check, lessThan(tcl.indexOf('initialize_floorplan')));
    });

    test('the floorplan stops when the core does not fit the die', () {
      final tcl = HarborAsicTarget(
        provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      final check = tcl.indexOf(r'if {$_side > $_avail} {');
      expect(check, isNonNegative);
      expect(tcl, contains('core needs \${_side} um a side, die gives '));
      expect(tcl, contains(r'DIE_AREA $::env(DIE_AREA), UTILIZATION'));
      expect(tcl.indexOf('exit 1', check), isNonNegative);
      expect(check, lessThan(tcl.indexOf('initialize_floorplan')));
    });

    test('generateOpenroadTcl makes tracks and places pins first', () {
      final tcl = HarborAsicTarget(
        provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      final pins = tcl.indexOf(
        'place_pins -hor_layers Metal3 -ver_layers Metal2',
      );
      final order = [
        tcl.indexOf('initialize_floorplan'),
        tcl.indexOf('make_tracks'),
        tcl.indexOf('-skip_io'),
        pins,
        tcl.indexOf('global_placement -density', pins),
        tcl.indexOf('detailed_placement'),
      ];
      expect(order, everyElement(isNonNegative));
      expect(order, orderedEquals([...order]..sort()));

      final sky = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      expect(sky, contains('place_pins -hor_layers met3 -ver_layers met2'));

      final bare = HarborAsicTarget(
        provider: _BareCellProvider(),
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      expect(bare, contains('make_tracks'));
      expect(bare, isNot(contains('place_pins')));
      expect(bare, isNot(contains('-skip_io')));
    });

    test('generateMacroOpenroadTcl places pins on the PDK layers', () {
      final tcl = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
      ).generateMacroOpenroadTcl(const HarborAsicMacro(moduleName: 'Core'));
      final pins = tcl.indexOf('place_pins -hor_layers met3 -ver_layers met2');
      expect(tcl.indexOf('make_tracks'), allOf(isNonNegative, lessThan(pins)));
      expect(pins, lessThan(tcl.indexOf('global_placement')));
    });

    test('generateOpenroadTcl writes the powered netlist after fill', () {
      final target = HarborAsicTarget(
        provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
        topCell: 'MySoC',
      );
      final tcl = target.generateOpenroadTcl();
      final fill = tcl.indexOf('filler_placement');
      expect(tcl, contains('write_verilog MySoC_final.v'));
      expect(
        tcl.indexOf('global_connect', fill),
        lessThan(
          tcl.indexOf('write_verilog -include_pwr_gnd MySoC_final_pwr.v'),
        ),
      );
      final macro = target.generateMacroOpenroadTcl(
        const HarborAsicMacro(moduleName: 'Core'),
      );
      expect(
        macro,
        contains('write_verilog -include_pwr_gnd Core_final_pwr.v'),
      );
    });

    test('generateOpenroadTcl writes gf180 tap cells and a PDN', () {
      final tcl = HarborAsicTarget(
        provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      const prefix = 'gf180mcu_fd_sc_mcu7t5v0';
      for (final line in [
        r'add_global_connection -net VDD -pin_pattern {^VNW$} -power',
        r'add_global_connection -net VSS -pin_pattern {^VPW$} -ground',
        'tapcell -distance 20 \\\n'
            '    -tapcell_master ${prefix}__filltie \\\n'
            '    -endcap_master ${prefix}__endcap',
        'define_pdn_grid -name stdcell -voltage_domains CORE '
            '-pins {Metal4 Metal5}',
        'add_pdn_stripe -grid stdcell -layer Metal1 -width 0.6 -followpins',
        'add_pdn_stripe -grid stdcell -layer Metal4 -width 1.6 -pitch 40 '
            '-offset 10 -spacing 1.7 -starts_with POWER',
        'add_pdn_stripe -grid stdcell -layer Metal5 -width 1.6 '
            '-pitch 153.18 -offset 16.65 -spacing 1.7 -starts_with POWER',
        'add_pdn_connect -grid stdcell -layers {Metal1 Metal4}',
        'add_pdn_connect -grid stdcell -layers {Metal4 Metal5}',
      ]) {
        expect(tcl, contains(line));
      }
      final order = [
        tcl.indexOf('make_tracks'),
        tcl.indexOf('tapcell'),
        tcl.indexOf('pdngen'),
        tcl.indexOf('global_placement'),
      ];
      expect(order, everyElement(isNonNegative));
      expect(order, orderedEquals([...order]..sort()));
    });

    test('generateOpenroadTcl writes a PDN only for checked libraries', () {
      final hd = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      expect(hd, contains('-tapcell_master sky130_fd_sc_hd__tapvpwrvgnd_1'));
      expect(hd, contains('add_pdn_connect -grid stdcell -layers {met4 met5}'));
      expect(hd, contains(r'-pin_pattern {^VPWR$} -power'));

      for (final provider in [
        Sky130Provider(pdkRoot: '/pdk/sky130A', variant: Sky130Variant.hs),
        _BareCellProvider(),
      ]) {
        final tcl = HarborAsicTarget(
          provider: provider,
          topCell: 'MySoC',
        ).generateOpenroadTcl();
        expect(tcl, isNot(contains('tapcell')));
        expect(tcl, isNot(contains('pdngen')));
        expect(tcl, contains(r'-pin_pattern {^VDD$} -power'));
      }
    });

    test('hierarchical flow connects the top PDN to the tile PDN', () {
      final target = HarborAsicTarget(
        provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
        topCell: 'MySoC',
        macros: const [HarborAsicMacro(moduleName: 'Core')],
      );
      final tile = target.generateMacroOpenroadTcl(target.macros.first);
      expect(tile, contains('-pins {Metal4}'));
      expect(tile, isNot(contains('-layer Metal5')));
      expect(tile, contains('tapcell'));
      final top = target.generateOpenroadTcl();
      expect(
        top,
        contains(
          'define_pdn_grid -name macros -macro -cells {Core} '
          '-voltage_domains CORE -grid_over_boundary',
        ),
      );
      expect(
        top,
        contains('add_pdn_connect -grid macros -layers {Metal4 Metal5}'),
      );
      expect(top.indexOf('cut_rows'), lessThan(top.indexOf('tapcell')));
    });

    test('generateOpenroadTcl takes the core margin from the env', () {
      final auto = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      expect(auto, isNot(contains('set _m 200')));
      final env = auto.indexOf('if {[info exists ::env(CORE_MARGIN_UM)]} {');
      expect(env, isNonNegative);
      expect(env, lessThan(auto.indexOf('initialize_floorplan')));
      expect(auto, contains(r'set _m $::env(CORE_MARGIN_UM)'));
      expect(auto, contains('getInsts'));
      expect(
        auto,
        contains(
          r'set _side [expr {max(80.0, sqrt($_cells / $::env(UTILIZATION) '
          r'+ $_macros))}]',
        ),
      );
      expect(auto, contains(r'-core_area "$_cx0 $_cy0 $_cx1 $_cy1"'));
      expect(auto, contains('if {![info exists _m]} { set _m 10 }'));

      final fixed = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
        dieMarginUm: 40,
      ).generateOpenroadTcl();
      final head = fixed.substring(0, fixed.indexOf('initialize_floorplan'));
      expect(
        head,
        contains(
          'if {[info exists ::env(CORE_MARGIN_UM)]} {\n'
          '    set _m \$::env(CORE_MARGIN_UM)\n'
          '} else {\n'
          '    set _m 40\n'
          '}',
        ),
      );
    });

    test('generateOpenroadTcl repairs hold after CTS', () {
      final tcl = HarborAsicTarget(
        provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      expect(tcl, contains('set_wire_rc -layer Metal2'));
      final cts = tcl.indexOf('clock_tree_synthesis');
      final hold = tcl.indexOf('repair_timing -hold');
      expect(cts, isNonNegative);
      expect(tcl.indexOf('set_propagated_clock', cts), lessThan(hold));
      expect(hold, lessThan(tcl.indexOf('global_route')));
      expect(
        tcl.indexOf('detailed_placement', hold),
        lessThan(tcl.indexOf('global_route')),
      );
    });

    test('generateOpenroadTcl writes the database after CTS', () {
      final tcl = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      expect(
        tcl,
        contains(
          'set_propagated_clock [all_clocks]\n'
          'write_db MySoC_cts.odb\n'
          'detailed_placement\n',
        ),
      );
      expect(tcl, isNot(contains('-max_displacement')));
      expect(tcl, isNot(contains('setHalo')));
    });

    test('generateOpenroadTcl repairs the design before and after CTS', () {
      final tcl = HarborAsicTarget(
        provider: pdk,
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      final order = [
        'global_placement',
        'repair_design',
        'clock_tree_synthesis',
        'repair_timing -setup',
        'repair_timing -hold',
        'global_route',
      ];
      var at = 0;
      for (final step in order) {
        final i = tcl.indexOf(step, at);
        expect(i, isNonNegative, reason: step);
        at = i;
      }
      expect(tcl, contains('estimate_parasitics -placement\nrepair_design\n'));
      expect(
        tcl,
        contains('estimate_parasitics -placement\nrepair_timing -setup\n'),
      );
    });

    test('the sky130 hd flow keeps the PDK dont use cells out', () {
      final lib = pdk.standardCellLibrary;
      expect(lib.synthDontUseCells, isNotEmpty);
      expect(lib.pnrDontUseCells, contains('sky130_fd_sc_hd__lpflow_*'));
      final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
      final synth = target.generateYosysTcl();
      expect(synth, contains('abc -liberty \$::env(LIB_FILE) -dont_use '));
      expect(synth, contains('-dont_use sky130_fd_sc_hd__lpflow_*'));
      expect(synth, contains('dfflibmap -liberty \$::env(LIB_FILE) -dont_use'));
      final pnr = target.generateOpenroadTcl();
      const line =
          'set_dont_use {sky130_fd_sc_hd__lpflow_* '
          'sky130_fd_sc_hd__probe*}\n';
      expect(pnr, contains(line));
      expect(pnr.indexOf(line), lessThan(pnr.indexOf('repair_design')));
    });

    test('the gf180 libraries list the PDK dont use cells', () {
      final v3 = Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD');
      final v5 = Gf180mcuProvider(
        pdkRoot: '/pdk/gf180mcuD',
        voltage: Gf180mcuVoltage.v5_0,
      );
      expect(v3.standardCellLibrary.synthDontUseCells, hasLength(12));
      expect(v3.standardCellLibrary.pnrDontUseCells, hasLength(2));
      expect(v5.standardCellLibrary.synthDontUseCells, hasLength(12));
      expect(v5.standardCellLibrary.pnrDontUseCells, isEmpty);
    });

    test(
      'detailed routing writes a DRC report and timing has full reports',
      () {
        final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
        final tcl = target.generateOpenroadTcl();
        expect(
          tcl,
          contains(
            '    detailed_route -droute_end_iter \$::env(DROUTE_END_ITER) '
            '-output_drc MySoC.drc.rpt\n',
          ),
        );
        expect(tcl, contains('    detailed_route -output_drc MySoC.drc.rpt\n'));
        expect(
          tcl,
          isNot(contains(RegExp(r'detailed_route(?! -(droute|output_drc))'))),
        );
        for (final line in [
          'report_checks -path_delay min_max > timing.rpt\n',
          'report_checks -path_delay max -group_path_count 5 >> timing.rpt\n',
          'report_checks -path_delay min >> timing.rpt\n',
          'tee -append -file timing.rpt {report_wns}\n',
          'tee -append -file timing.rpt {report_tns}\n',
        ]) {
          expect(tcl, contains(line));
        }
        expect(tcl, isNot(contains('sram_outs')));
        final macro = target.generateMacroOpenroadTcl(
          const HarborAsicMacro(moduleName: 'Core'),
        );
        expect(macro, contains('detailed_route -output_drc Core.drc.rpt'));
        expect(macro, contains('repair_design'));
      },
    );

    test('every flow with a PDN checks the VDD and VSS grids after pdngen', () {
      final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
      const check =
          'check_power_grid -net \$net -floorplanning '
          '-dont_require_terminals -error_file \$pg_report';
      final macro = target.generateMacroOpenroadTcl(
        const HarborAsicMacro(moduleName: 'Core'),
      );
      for (final tcl in [target.generateOpenroadTcl(), macro]) {
        expect(tcl, contains('foreach net {VDD VSS} {'));
        expect(tcl, contains(check));
        expect(tcl.indexOf(check), greaterThan(tcl.indexOf('pdngen')));
        expect(tcl.indexOf(check), lessThan(tcl.indexOf('global_placement')));
        expect(tcl, contains('puts stderr "The \$net power grid is not '));
        expect(tcl, isNot(contains('has no net')));
      }
      final none = HarborAsicTarget(
        provider: Sky130Provider(
          pdkRoot: '/pdk/sky130A',
          variant: Sky130Variant.hs,
        ),
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      expect(none, isNot(contains('check_power_grid')));
    });

    test('the layout is written before a catch that marks a failed report', () {
      final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
      final macro = target.generateMacroOpenroadTcl(
        const HarborAsicMacro(moduleName: 'Core'),
      );
      for (final (tcl, writes) in [
        (
          target.generateOpenroadTcl(),
          ['write_def MySoC_final.def', 'write_verilog -include_pwr_gnd '],
        ),
        (macro, ['write_def Core_final.def', 'write_timing_model Core.lib']),
      ]) {
        final report = tcl.indexOf('if { [catch {\n  report_checks');
        expect(report, isNonNegative);
        for (final w in writes) {
          expect(tcl.indexOf(w), isNonNegative);
          expect(tcl.indexOf(w), lessThan(report));
        }
        final tail = tcl.substring(report);
        expect(tail, contains('} report_err] } {'));
        expect(tail, contains('puts stderr "A report failed: \$report_err"'));
        final marker = tcl == macro ? 'Core' : 'MySoC';
        expect(tail, contains('open $marker.report_failed w'));
        expect(tail, isNot(contains('exit 1')));
        expect(tcl.substring(0, report), isNot(contains('timing.rpt')));
      }
    });

    test('generateOpenroadTcl writes the area report with tee', () {
      final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
      expect(
        target.generateOpenroadTcl(),
        contains('tee -file area.rpt {report_design_area}'),
      );
      expect(
        target.generateMacroOpenroadTcl(
          const HarborAsicMacro(moduleName: 'Core'),
        ),
        contains('tee -file Core_area.rpt {report_design_area}'),
      );
    });

    test('generateOpenroadTcl applies the LAYER_ADJ env vars', () {
      final target = HarborAsicTarget(provider: pdk, topCell: 'MySoC');
      const loop =
          'foreach _name [array names ::env LAYER_ADJ_*] {\n'
          '    set_global_routing_layer_adjustment '
          '[string range \$_name 10 end] \$::env(\$_name)\n'
          '}';
      final tcl = target.generateOpenroadTcl();
      expect(tcl.indexOf(loop), greaterThan(tcl.indexOf('make_tracks')));
      expect(tcl.indexOf(loop), lessThan(tcl.indexOf('global_route')));
      expect(
        target.generateMacroOpenroadTcl(
          const HarborAsicMacro(moduleName: 'Core'),
        ),
        contains(loop),
      );
    });

    test('generateOpenroadTcl keeps the route guard in the antenna loop', () {
      final tcl = HarborAsicTarget(
        provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      final loop = tcl.substring(tcl.indexOf('for {set _i 0}'));
      expect(loop, contains('if {[info exists ::env(DROUTE_END_ITER)]}'));
      expect(loop, contains('detailed_route -droute_end_iter'));
    });

    test('generateMacroOpenroadTcl orders antenna and fill steps', () {
      final gf = Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD');
      final tcl = HarborAsicTarget(
        provider: gf,
        topCell: 'MySoC',
      ).generateMacroOpenroadTcl(const HarborAsicMacro(moduleName: 'Core'));
      expect(
        tcl.indexOf('global_route'),
        lessThan(tcl.indexOf('repair_antennas')),
      );
      expect(
        tcl.indexOf('repair_antennas'),
        lessThan(tcl.indexOf('detailed_route')),
      );
      expect(
        tcl.indexOf('check_antennas'),
        lessThan(tcl.indexOf('filler_placement')),
      );
    });

    test('generateOpenroadTcl omits antenna and decap steps when unset', () {
      final tcl = HarborAsicTarget(
        provider: _BareCellProvider(),
        topCell: 'MySoC',
      ).generateOpenroadTcl();
      expect(tcl, isNot(contains('repair_antennas')));
      expect(tcl, isNot(contains('check_antennas')));
      expect(tcl, isNot(contains('filler_placement')));
      expect(tcl, contains('detailed_route'));
    });
  });

  group('HarborAsicMacro', () {
    test('moduleName', () {
      const macro = HarborAsicMacro(moduleName: 'RiverCore');
      expect(macro.moduleName, equals('RiverCore'));
    });

    test('default utilization', () {
      const macro = HarborAsicMacro(moduleName: 'RiverCore');
      expect(macro.utilization, equals(0.6));
    });
  });

  group('HarborFpgaVendor', () {
    test('has 5 values', () {
      expect(HarborFpgaVendor.values, hasLength(5));
      expect(HarborFpgaVendor.values, contains(HarborFpgaVendor.ice40));
      expect(HarborFpgaVendor.values, contains(HarborFpgaVendor.ecp5));
      expect(HarborFpgaVendor.values, contains(HarborFpgaVendor.vivado));
      expect(HarborFpgaVendor.values, contains(HarborFpgaVendor.openXc7));
      expect(HarborFpgaVendor.values, contains(HarborFpgaVendor.cyclone4));
    });
  });

  group('harborSynthesisMarks', () {
    tearDown(Simulator.reset);

    test('gives the reserved names of marked modules', () async {
      final top = _Top([
        (c) => _Keep(c, 'KeepA', reserve: true),
        (c) => _Keep(c, 'KeepA', reserve: true),
        (c) => _Ram(c, 'RamA', prefer: true),
        (c) => _Ram(c, 'RamB', prefer: false),
      ]);
      await top.build();
      final marks = harborSynthesisMarks(top);
      expect(marks.preserve, ['KeepA']);
      expect(marks.blockRam, ['RamA']);
    });

    test('a marked module that does not reserve its name throws', () async {
      final top = _Top([(c) => _Keep(c, 'KeepB', reserve: false)]);
      await top.build();
      expect(
        () => harborSynthesisMarks(top),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('KeepB'),
          ),
        ),
      );
    });

    test('two different marked modules cannot share a name', () async {
      final top = _Top([
        (c) => _Keep(c, 'KeepC', reserve: true),
        (c) => _Keep(c, 'KeepC', reserve: true, width: 2),
      ]);
      await top.build();
      expect(
        () => SynthBuilder(top, SystemVerilogSynthesizer()),
        throwsA(predicate((e) => e.toString().contains('KeepC'))),
      );
    });
  });
}

class _Keep extends Module implements HarborPreserveRegisters {
  _Keep(
    Logic clk,
    String definitionName, {
    required bool reserve,
    int width = 1,
  }) : super(definitionName: definitionName, reserveDefinitionName: reserve) {
    final d = addInput('d', clk.replicate(width), width: width);
    clk = addInput('clk', clk);
    final q = addOutput('q', width: width);
    Sequential(clk, [q < d]);
  }
}

class _Ram extends Module implements HarborPreferBlockRam {
  @override
  final bool preferBlockRam;

  _Ram(Logic clk, String definitionName, {required bool prefer})
    : preferBlockRam = prefer,
      super(definitionName: definitionName, reserveDefinitionName: true) {
    addOutput('q') <= ~addInput('d', clk);
  }
}

class _Top extends Module {
  _Top(List<Module Function(Logic)> parts) : super(definitionName: 'Top') {
    final clk = addInput('clk', Logic());
    for (final (i, part) in parts.indexed) {
      final m = part(clk);
      addOutput('o$i', width: m.output('q').width) <= m.output('q');
    }
  }
}

class _BareCellProvider extends PdkProvider {
  @override
  String get name => 'bare';
  @override
  String get node => '0nm';
  @override
  int get metalLayers => 5;
  @override
  double get supplyVoltage => 1.0;
  @override
  StandardCellLibrary get standardCellLibrary => const StandardCellLibrary(
    name: 'bare',
    libertyPath: 'a.lib',
    lefPath: 'a.lef',
    cellPrefix: 'bare__',
    siteName: 'site',
    tieHighCell: 'bare__tieh',
    tieLowCell: 'bare__tiel',
    tieHighPin: 'Z',
    tieLowPin: 'ZN',
  );
  @override
  AnalogBlock ioCell({required int index}) => throw UnimplementedError();
  @override
  AnalogBlock pll({required int index}) => throw UnimplementedError();
}
