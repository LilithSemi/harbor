import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(() async => Simulator.reset());

  final vivado = HarborBoard.get('kc705:2:toolchain=vivado').fpgaTarget();

  group('build.tcl', () {
    final tcl = vivado.generateVivadoTcl(
      'Top',
      svFiles: ['rtl/Top.sv', 'rtl/Uart.sv'],
    );

    test('has the part and the sources', () {
      expect(tcl, contains('set part xc7k325tffg900-2'));
      expect(
        tcl,
        contains('read_verilog -sv {\n  rtl/Top.sv\n  rtl/Uart.sv\n}'),
      );
      expect(tcl, contains('read_xdc \$top.xdc'));
    });

    test('does not wait for DCI match in startup', () {
      final set = tcl.indexOf(
        'set_property BITSTREAM.STARTUP.MATCH_CYCLE NoWait [current_design]',
      );
      expect(set, greaterThan(0));
      expect(set, lessThan(tcl.indexOf('write_bitstream')));
    });

    test('runs the flow in order', () {
      final steps = [
        'synth_design -top \$top -part \$part',
        'opt_design',
        'place_design',
        'phys_opt_design',
        'route_design',
        'report_timing_summary',
        'report_utilization',
        'write_bitstream -force \$top.bit',
      ];
      var at = 0;
      for (final s in steps) {
        final i = tcl.indexOf(s, at);
        expect(i, greaterThanOrEqualTo(at), reason: s);
        at = i;
      }
    });

    test('reads the timing constraints between synthesis and opt', () {
      final read = tcl.indexOf('read_xdc \${top}_timing.xdc');
      expect(read, greaterThan(tcl.indexOf('synth_design')));
      expect(read, lessThan(tcl.indexOf('opt_design')));
      expect(
        tcl.indexOf('read_xdc \$top.xdc'),
        lessThan(tcl.indexOf('synth_design')),
      );
    });

    test('a constraint that matches nothing is an error', () {
      for (final id in [
        'Constraints 18-540',
        'Vivado 12-4739',
        'Vivado 12-180',
        'Common 17-55',
      ]) {
        expect(tcl, contains('{$id}'));
      }
      expect(tcl, contains('set_msg_config -id \$id -new_severity ERROR'));
      expect(tcl.indexOf('foreach id'), lessThan(tcl.indexOf('read_xdc')));
    });

    test('unclocked pins and unsafe clock pairs fail the build', () {
      expect(tcl, contains('check_timing -override_defaults {no_clock}'));
      expect(tcl, contains('fail "\$n register pins have no clock"'));
      expect(tcl, contains('report_clock_interaction -file'));
      expect(tcl, contains('"(unsafe)"'));
      expect(tcl, contains('unsafe_crossings.rpt'));
      expect(tcl, contains('negative slack: \$line'));
      expect(tcl, contains('{Constraints 18-402}'));
      expect(
        tcl.indexOf('unsafe_crossings'),
        lessThan(tcl.indexOf('write_bitstream')),
      );
    });

    test('unsafe CDC endpoints without a waiver fail the build', () {
      expect(tcl, contains('report_cdc -details -file \$top.cdc.rpt'));
      expect(tcl, contains('\${top}_cdc_waivers.tcl'));
      expect(tcl, contains('\$top.cdc_unsafe.rpt'));
      expect(
        tcl.indexOf('report_cdc'),
        lessThan(tcl.indexOf('write_bitstream')),
      );
      expect(
        tcl.indexOf('report_cdc'),
        greaterThan(tcl.indexOf('route_design')),
      );
    });

    test('the CDC gate counts the rows it reads and the Unknown column', () {
      expect(tcl, contains('incr cdcRows'));
      expect(tcl, contains('\$cdcRows == 0'));
      expect(tcl, contains('\$unknown > 0'));
      expect(
        tcl.indexOf('\$cdcRows == 0'),
        lessThan(tcl.indexOf('write_bitstream')),
      );
    });

    test('fails on a negative slack before the bitstream', () {
      expect(tcl, contains('if {\$wns < 0 || \$whs < 0}'));
      expect(tcl, contains('exit 1'));
      expect(
        tcl.indexOf('\$whs < 0'),
        lessThan(tcl.indexOf('write_bitstream')),
      );
      expect(tcl, isNot(contains('allow-fail')));
    });

    test('no RTL file is an error', () {
      expect(() => vivado.generateVivadoTcl('Top'), throwsStateError);
    });

    test('an openXC7 target has no build.tcl', () {
      final t = HarborBoard.get('kc705').fpgaTarget();
      expect(
        () => t.generateVivadoTcl('Top', svFiles: ['rtl/Top.sv']),
        throwsStateError,
      );
    });
  });

  group('Makefile', () {
    final mk = vivado.generateMakefile('Top');

    test('runs vivado in batch mode', () {
      expect(mk, contains('vivado -mode batch -source build.tcl'));
      expect(mk, contains('all: \$(TOP).bit'));
      expect(mk, contains('prog: all'));
      expect(mk, contains('\$(TOP)_timing.xdc'));
    });

    test('has no nextpnr or yosys rule', () {
      for (final word in ['nextpnr', 'yosys', 'fasm', 'xc7frames2bit']) {
        expect(mk, isNot(contains(word)), reason: word);
      }
    });

    test('the openXC7 Makefile keeps its flow', () {
      final open = HarborBoard.get(
        'kc705',
      ).fpgaTarget().generateMakefile('Top');
      expect(open, contains('nextpnr-himbaechel'));
      expect(open, isNot(contains('vivado')));
    });
  });

  test('generateAll writes build.tcl and no synth.tcl for Vivado', () async {
    final soc = HarborSoC(
      name: 'VivadoBuild',
      compatible: 'test,vivado-build',
      target: const HarborFpgaTarget.spartan7(
        device: 'xc7s50',
        package: 'csga324',
        frequency: 100000000,
        pinMap: {'clk': 'R2 LVCMOS33'},
      ),
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 50000000,
          sourceFrequency: 100000000,
        ),
      ],
    );
    soc.addPeripheral(
      HarborSram(baseAddress: 0x80000000, size: 0x1000, busAddressWidth: 32),
    );
    final dir = Directory.systemTemp.createTempSync('harbor_vivado_build_');
    try {
      await soc.generateAll(dir);
      final tcl = File('${dir.path}/build.tcl').readAsStringSync();
      expect(tcl, contains('set top VivadoBuild'));
      expect(tcl, contains('set part xc7s50csga324-1'));
      expect(tcl, contains('rtl/VivadoBuild.sv'));
      expect(File('${dir.path}/synth.tcl').existsSync(), isFalse);
      expect(File('${dir.path}/VivadoBuild.xdc').existsSync(), isTrue);
      final mk = File('${dir.path}/Makefile').readAsStringSync();
      expect(mk, contains('vivado -mode batch -source build.tcl'));
    } finally {
      dir.deleteSync(recursive: true);
    }
  });
}
