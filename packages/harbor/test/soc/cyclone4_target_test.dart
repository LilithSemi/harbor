import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

void main() {
  const target = HarborFpgaTarget.cyclone4e(
    frequency: 38400000,
    pinMap: {
      'clk': 'A11 "1.8 V"',
      'led': 'AA7 "1.8 V"',
      'plain': 'AB7',
      'attr': 'AB10 "3.3-V LVTTL"',
    },
  );

  test('the part string follows device, package and grade', () {
    expect(target.cyclone4Part, 'EP4CE40F23C8');
    expect(target.vendor, HarborFpgaVendor.cyclone4);
    expect(target.name, 'cyclone4-ep4ce40');
    expect(target.speedGrade, '8');
    expect(target.bitstreamExtension, 'rbf');
    expect(target.constraintExtension, 'xdc');
    expect(target.placer, HarborPlacer.static_);
    expect(target.smallPart, isTrue);
    expect(target.jtagIdcode, 0x020F40DD);
  });

  test('a part or grade other than EP4CE40F23C8 throws', () {
    for (final bad in const [
      HarborFpgaTarget.cyclone4e(speedGrade: '1'),
      HarborFpgaTarget.cyclone4e(speedGrade: '7'),
      HarborFpgaTarget.cyclone4e(device: 'ep4ce22'),
      HarborFpgaTarget.cyclone4e(package: 'u19'),
    ]) {
      expect(
        () => bad.cyclone4Part,
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            anyOf(contains('EP4CE40F23C8 only'), contains('speed grade')),
          ),
        ),
      );
      expect(() => bad.generateMakefile('Top'), throwsArgumentError);
    }
  });

  test('a pin attribute with KEY=VAL throws and names the pin', () {
    const t = HarborFpgaTarget.cyclone4e(
      pinMap: {'attr': 'AB10 "3.3-V LVTTL" PULLMODE=UP'},
    );
    expect(
      () => t.generateConstraints(),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.toString(),
          'message',
          allOf(contains('attr'), contains('PULLMODE=UP')),
        ),
      ),
    );
  });

  test('an unclosed quote throws', () {
    const t = HarborFpgaTarget.cyclone4e(pinMap: {'a': 'A1 "1.8 V'});
    expect(
      () => t.generateConstraints(),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.toString(),
          'message',
          contains('unclosed double quote'),
        ),
      ),
    );
  });

  test('a board gives grade 8 and the static placer', () {
    const board = HarborBoard(
      name: 'b',
      vendor: HarborFpgaVendor.cyclone4,
      device: 'ep4ce40',
      package: 'f23',
      oscillatorHz: 38400000,
      pins: {'clk': 'A11 "1.8 V"', 'sd_cmd': 'B1 "1.8 V"'},
    );
    expect(board.speedGrade, '8');
    final t = board.fpgaTarget(pins: ['clk'], placer: HarborPlacer.static_);
    expect(t.cyclone4Part, 'EP4CE40F23C8');
    expect(t.placer, HarborPlacer.static_);
    expect(() => board.fpgaTarget(pins: ['sd_cmd']), throwsArgumentError);
  });

  test('yosys script runs the strata script and writes the json', () {
    expect(
      target.generateYosysTcl('Top', svFiles: ['rtl/Top.sv']),
      '# Auto-generated Yosys synthesis for cyclone4-ep4ce40\n'
      '# Target: cyclone4 (ep4ce40)\n'
      '\n'
      'read_verilog -sv rtl/Top.sv\n'
      'hierarchy -top Top\n'
      'setattr -mod -set top 1 Top\n',
    );
  });

  test('nextpnr and pack commands', () {
    expect(
      target.generateNextpnrCommand('Top'),
      r'$(NEXTPNR) --device $(PART) --json Top.json -o xdc=Top.xdc '
      r'-o fasm=Top.fasm --write Top_routed.json --placer $(PLACER) '
      r'--router $(ROUTER) --report Top_report.json',
    );
    expect(
      target.generatePackCommand('Top'),
      r'$(STRATA) pack cyclone4 $(CYCLONE4_DB) Top.fasm -o Top.rbf',
    );
  });

  test('makefile', () {
    final mk = target.generateMakefile('Top');
    expect(
      mk,
      '# Auto-generated Makefile for cyclone4-ep4ce40\n'
      'TOP = Top\n'
      'DEVICE = ep4ce40\n'
      'PACKAGE = f23\n'
      '\n'
      r'SV_FILES = $(wildcard rtl/*.sv)'
      '\n\n'
      '# Extra nextpnr flags, such as --seed 3.\n'
      'PNRFLAGS ?=\n'
      '\n'
      '# Directory of synth_cyclone4.ys, which is '
      '<prefix>/share/nextpnr/himbaechel/cyclone4.\n'
      'CYCLONE4_SHARE ?=\n'
      '# Directory of the strata database.\n'
      'CYCLONE4_DB ?=\n'
      'NEXTPNR ?= nextpnr-himbaechel\n'
      'STRATA ?= strata\n'
      '\n'
      '.PHONY: all synth pnr pack clean\n'
      '\n'
      r'all: $(TOP).rbf'
      '\n\n'
      r'synth: $(TOP).json'
      '\n'
      r'$(TOP).json: $(SV_FILES) synth.tcl'
      '\n'
      '\t@test -n "\$(CYCLONE4_SHARE)" || '
      "{ echo 'Set CYCLONE4_SHARE to the directory of synth_cyclone4.ys' "
      '>&2; exit 1; }\n'
      "\tyosys -s synth.tcl -p 'script \$(CYCLONE4_SHARE)/synth_cyclone4.ys; "
      "write_json \$(TOP).json'\n"
      '\n'
      'PART ?= EP4CE40F23C8\n'
      'PLACER ?= static\n'
      'ROUTER ?= router2\n'
      'SEED ?= 1\n'
      r'THREADS ?= $(shell nproc)'
      '\n\n'
      '.DELETE_ON_ERROR:\n'
      '\n'
      r'pnr: $(TOP).fasm'
      '\n'
      r'$(TOP).fasm: $(TOP).json $(TOP).xdc'
      '\n'
      '\t\$(NEXTPNR) --device \$(PART) --json Top.json -o xdc=Top.xdc '
      '-o fasm=Top.fasm --write Top_routed.json --placer \$(PLACER) '
      '--router \$(ROUTER) --report Top_report.json '
      '--threads \$(THREADS) --seed \$(SEED) -l \$(TOP)_pnr.log '
      '\$(PNRFLAGS)\n'
      "\t! grep -E 'matched nothing, so the .*constraint was NOT applied|"
      "ignoring XDC' \$(TOP)_pnr.log || { echo 'A clock "
      "constraint or XDC line was dropped, see \$(TOP)_pnr.log' >&2; "
      "exit 1; }\n"
      '\n'
      r'pack: $(TOP).rbf'
      '\n'
      r'$(TOP).rbf: $(TOP).fasm'
      '\n'
      '\t@test -n "\$(CYCLONE4_DB)" || '
      "{ echo 'Set CYCLONE4_DB to the strata database' >&2; exit 1; }\n"
      '\t\$(STRATA) pack cyclone4 \$(CYCLONE4_DB) Top.fasm -o Top.rbf\n'
      '\n'
      'clean:\n'
      '\trm -f \$(TOP).json \$(TOP).asc \$(TOP).config \$(TOP).fasm '
      '\$(TOP).frames \$(TOP)_routed.json \$(TOP).bin \$(TOP).bit\n'
      '\trm -f \$(TOP).rbf \$(TOP)_report.json\n',
    );
  });

  test('constraints use the quoted standard and the default', () {
    expect(
      target.generateConstraints(),
      '# Auto-generated XDC for cyclone4-ep4ce40\n'
      'set_property PACKAGE_PIN A11 [get_ports clk]\n'
      'set_property IOSTANDARD "1.8 V" [get_ports clk]\n'
      'set_property PACKAGE_PIN AA7 [get_ports led]\n'
      'set_property IOSTANDARD "1.8 V" [get_ports led]\n'
      'set_property PACKAGE_PIN AB7 [get_ports plain]\n'
      'set_property IOSTANDARD "2.5 V" [get_ports plain]\n'
      'set_property PACKAGE_PIN AB10 [get_ports attr]\n'
      'set_property IOSTANDARD "3.3-V LVTTL" [get_ports attr]\n'
      'create_clock -period 26.042 [get_ports clk]\n',
    );
  });

  test('defaultIoStandard', () {
    expect(target.defaultIoStandard, '"2.5 V"');
    expect(
      const HarborFpgaTarget.artix7(
        device: 'xc7a35t',
        package: 'csg324',
      ).defaultIoStandard,
      'LVCMOS33',
    );
  });

  test('an unquoted pin string parses as before', () {
    const t = HarborFpgaTarget.artix7(
      device: 'xc7a35t',
      package: 'csg324',
      pinMap: {
        'a': 'A1',
        'b': 'B2 LVCMOS18',
        'c': 'C3 SSTL135_I IN_TERM=UNTUNED_SPLIT_50',
      },
    );
    expect(
      t.generateConstraints(),
      '# Auto-generated XDC for artix7-xc7a35t\n'
      'set_property -dict {PACKAGE_PIN A1 IOSTANDARD LVCMOS33} '
      '[get_ports a]\n'
      'set_property -dict {PACKAGE_PIN B2 IOSTANDARD LVCMOS18} '
      '[get_ports b]\n'
      'set_property -dict {PACKAGE_PIN C3 IOSTANDARD SSTL135_I '
      'IN_TERM UNTUNED_SPLIT_50} [get_ports c]\n',
    );
  });

  test('the block RAM is the M9K and the part has no efuse or sensor', () {
    expect(target.blockRam, HarborBlockRam.m9k);
    expect(target.hasEfuse, isFalse);
    expect(target.hasTemperatureSensor, isFalse);
  });

  test('the JTAG facts are present and the tunnel refuses', () {
    expect(target.jtagIrLength, 10);
    expect(target.jtagUserInstruction, 0x00e);
    expect(target.jtagIdcode, 0x020F40DD);
    expect(
      () => target.generateOpenocdConfig(innerIrWidth: 5),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('cycloneive_jtag'),
        ),
      ),
    );
  });
}
