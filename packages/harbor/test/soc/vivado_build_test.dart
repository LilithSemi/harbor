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

    test('runs the timing constraints between synthesis and opt', () {
      final read = tcl.indexOf('open \${top}_timing.xdc');
      expect(read, greaterThan(tcl.indexOf('synth_design')));
      expect(read, lessThan(tcl.indexOf('opt_design')));
      expect(tcl, isNot(contains('read_xdc \${top}_timing')));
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

    test('an IDELAYCTRL copy with no RST stops the build', () {
      final gate = tcl.indexOf(
        'set_msg_config -id {Place 30-1113} -new_severity ERROR',
      );
      expect(gate, greaterThan(0));
      expect(gate, lessThan(tcl.indexOf('place_design')));
    });

    test('a timing constraint that fails stops the build and is listed', () {
      expect(tcl, contains('uplevel #0 \$line'));
      expect(tcl, contains('timing_constraint_errors.rpt'));
      expect(
        tcl.indexOf('timing_constraint_errors.rpt'),
        lessThan(tcl.indexOf('opt_design')),
      );
    });

    test('a differential port with a single buffer is fixed only when '
        'it has a constant', () {
      expect(tcl, contains('IOSTANDARD =~ DIFF_*'));
      expect(tcl, contains('get_nets -quiet -segments'));
      expect(tcl, contains('get_pins -quiet -leaf'));
      expect(tcl, contains(r'string match OBUF*DS* $ref'));
      expect(tcl, contains(r'$ref in {GND VCC}'));
      expect(tcl, contains(r'$ref eq "OBUF"'));
      expect(tcl, contains(r'single-ended driver, leaf cells: [join $found'));
      expect(tcl, isNot(contains('-of_objects [get_nets -quiet -of_objects')));
      final fix = tcl.indexOf('IOSTANDARD =~ DIFF_*');
      expect(fix, greaterThan(tcl.indexOf('synth_design')));
      expect(fix, lessThan(tcl.indexOf('place_design')));
    });

    test('a gate report is written before the build fails and echoed', () {
      expect(tcl, contains('proc write_report'));
      expect(tcl, contains(r'write_report $top.cdc_unsafe.rpt'));
      expect(tcl, contains(r'write_report $top.unsafe_crossings.rpt'));
      expect(
        tcl.indexOf(r'write_report $top.cdc_unsafe.rpt'),
        lessThan(tcl.indexOf('clock pairs have unsafe, unknown')),
      );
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

    test('the CDC gate reads the summary report and not the detail report', () {
      expect(tcl, contains('report_cdc -details -file \$top.cdc.rpt'));
      expect(tcl, contains('report_cdc -file \$top.cdc_summary.rpt'));
      expect(tcl, contains('set fh [open \$top.cdc_summary.rpt r]'));
      expect(tcl, isNot(contains('set fh [open \$top.cdc.rpt r]')));
    });

    group('the CDC gate row pattern', () {
      // The pattern in build.tcl. Tcl and Dart read it the same way.
      final pattern = RegExp(
        RegExp(
          r'regexp \{(\^\\S\+.*?)\} \$line -> total safe unsafe unknown noasync',
        ).firstMatch(tcl)!.group(1)!,
      );

      ({int rows, int bad}) gate(String report) {
        var rows = 0;
        var bad = 0;
        for (final line in report.split('\n')) {
          final m = pattern.firstMatch(line);
          if (m == null) continue;
          rows++;
          final unsafe = int.parse(m.group(3)!);
          final unknown = int.parse(m.group(4)!);
          final noasync = int.parse(m.group(5)!);
          if (unsafe > 0 || unknown > 0 || noasync > 0) bad++;
        }
        return (rows: rows, bad: bad);
      }

      // The report of a routed KC705 build, from plain report_cdc.
      const summary = '''

CDC Report

ID      Waived Endpoints
------  ----------------
CDC-1                  6
CDC-13                12

Severity  Source Clock           Destination Clock      CDC Type                 Exceptions               Endpoints  Safe  Unsafe  Unknown  No ASYNC_REG
--------  ---------------------  ---------------------  -----------------------  -----------------------  ---------  ----  ------  -------  ------------
Critical  I                      CLKOUT0                No Common Phase          False Path                       1     0       1        0             0
Critical  clk                    CLKOUT0                User Ignored             False Path                       1     0       1        0             0
Critical  I                      CLKOUT0_1              Safely Timed             Max Delay Datapath Only         16    14       2        0             0
Critical  clk                    CLKOUT0_1              User Ignored             False Path                       2     0       2        0             0
Critical  I                      CLKOUT1                No Common Phase          Max Delay Datapath Only         35    33       2        0             0
Critical  clk                    CLKOUT1                User Ignored             False Path                       1     0       1        0             0
Critical  I                      CLKOUT1_1              Safely Timed             Max Delay Datapath Only        148   146       2        0             0
Critical  CLKOUT0_1              I                      Safely Timed             Max Delay Datapath Only         18    17       1        0             0
Critical  CLKOUT1                I                      No Common Phase          Max Delay Datapath Only         53    52       1        0             0
Critical  clk                    I                      Safely Timed             Max Delay Datapath Only          8     1       5        2             0
Critical  eth0_gmii_rx_clk_bufr  I                      No Common Primary Clock  Max Delay Datapath Only         19    18       1        0             0
Critical  rcp_bscan_tck          I                      No Common Primary Clock  Max Delay Datapath Only         45    44       1        0             0
Critical  I                      clk                    Safely Timed             Max Delay Datapath Only         21    20       1        0             0
Critical  I                      eth0_gmii_rx_clk_bufr  No Common Primary Clock  Max Delay Datapath Only        129   128       1        0             0
Critical  CLKOUT0_1              eth0_gmii_tx_clk       No Common Primary Clock  Max Delay Datapath Only          9     8       1        0             0
Critical  I                      eth0_gmii_tx_clk       No Common Primary Clock  False Path                       1     0       1        0             0
Warning   eth0_gmii_tx_clk       CLKOUT0_1              No Common Primary Clock  Max Delay Datapath Only          4     4       0        0             0
Warning   CLKOUT1_1              I                      Safely Timed             Max Delay Datapath Only        129   129       0        0             0
Warning   I                      rcp_bscan_tck          No Common Primary Clock  Max Delay Datapath Only         42    42       0        0             0
Info      CLKOUT1                CLKOUT0                Safely Timed             None                            40    40       0        0             0
Info      CLKOUT1_1              CLKOUT5                Safely Timed             None                           585   585       0        0             0
Info      debug_jtag_bscan_tck   I                      No Common Primary Clock  Max Delay Datapath Only          1     1       0        0             0
Info      eth0_gmii_rx_clk       eth0_gmii_rx_clk_bufr  Safely Timed             None                            49    49       0        0             0

''';

      const detailsOnly = '''
CDC Report

ID      Severity  Count  Description
------  --------  -----  -------------------------------------------------------
CDC-3   Info         84  1-bit synchronized with ASYNC_REG property
CDC-10  Critical     19  Combinational logic detected before a synchronizer

ID      Waived Endpoints  
------  ----------------  
CDC-1                  6  
CDC-13                12  

Source Clock: I
Destination Clock: CLKOUT0
CDC Type: No Common Phase

Row  ID      Severity  Description                                         Depth  Exception   Source (From)        Destination (To)
---  ------  --------  --------------------------------------------------  -----  ----------  -------------------  --------------------------------------
  1  CDC-10  Critical  Combinational logic detected before a synchronizer      2  False Path  sysRstSync_reg[1]/C  adv7511_clocks/reset2x_pipe_reg[0]/CLR
''';

      test('a summary table gives its rows and the bad ones', () {
        final r = gate(summary);
        expect(r.rows, equals(23));
        expect(r.bad, equals(16));
      });

      test('a report with only a rule table and details has no row', () {
        expect(gate(detailsOnly).rows, equals(0));
        expect(tcl, contains('\$cdcRows == 0'));
      });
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

    test('the expected reset branch flop count is checked after synthesis', () {
      expect(tcl, isNot(contains('resetBranchFlops')));
      final withBranches = vivado.generateVivadoTcl(
        'Top',
        svFiles: ['rtl/Top.sv'],
        resetBranchCells: 'REF_NAME =~ FD* && (NAME =~ a/reset_q*_reg*)',
        resetBranchCount: 5,
      );
      expect(
        withBranches,
        contains(
          'set resetBranchFlops [get_cells -hierarchical -filter '
          '{REF_NAME =~ FD* && (NAME =~ a/reset_q*_reg*)}]',
        ),
      );
      expect(
        withBranches,
        contains('if {[llength \$resetBranchFlops] != 5} {'),
      );
      expect(withBranches, contains('5 registered reset branch flops'));
      expect(
        withBranches.indexOf('resetBranchFlops'),
        greaterThan(withBranches.indexOf('_timing.')),
      );
      expect(
        withBranches.indexOf('resetBranchFlops'),
        lessThan(withBranches.indexOf('opt_design')),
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
      await soc.generateAll(dir, docs: false);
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
