import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

void main() {
  group('Sky130Provider', () {
    late Sky130Provider pdk;

    setUp(() {
      pdk = Sky130Provider(pdkRoot: '/pdk/sky130A');
    });

    test('name', () {
      expect(pdk.name, equals('SkyWater SKY130'));
    });

    test('node', () {
      expect(pdk.node, equals('130nm'));
    });

    test('metalLayers', () {
      expect(pdk.metalLayers, equals(5));
    });

    test('supplyVoltage', () {
      expect(pdk.supplyVoltage, equals(1.8));
    });

    test('standardCellLibrary', () {
      final lib = pdk.standardCellLibrary;
      expect(lib.name, equals('sky130_fd_sc_hd'));
      expect(lib.libertyPath, contains('sky130_fd_sc_hd'));
    });

    test('ioCell returns AnalogBlock', () {
      final cell = pdk.ioCell(index: 0);
      expect(cell, isA<AnalogBlock>());
      expect(cell.pinMapping, containsPair('padIn', 'PAD'));
    });

    test('ioCell ties the gpio pad as a strong push-pull bidir', () {
      final cell = pdk.ioCell(index: 0);
      expect(cell.cell, 'sky130_fd_io__top_gpiov2');
      expect(cell.tieOffs, {
        'ANALOG_EN': "1'b0",
        'ANALOG_POL': "1'b0",
        'ANALOG_SEL': "1'b0",
        'ENABLE_VDDIO': "1'b1",
        'HLD_OVR': "1'b0",
        'IB_MODE_SEL': "1'b0",
        'SLOW': "1'b0",
        'VTRIP_SEL': "1'b0",
        'DM': "3'b110",
        'INP_DIS': "1'b0",
      });
      expect(cell.selfTies, {
        'ENABLE_H': 'TIE_HI_ESD',
        'HLD_H_N': 'TIE_HI_ESD',
        'ENABLE_INP_H': 'TIE_LO_ESD',
        'ENABLE_VDDA_H': 'TIE_LO_ESD',
        'ENABLE_VSWITCH_H': 'TIE_LO_ESD',
      });
    });

    test('gpioTieOffs sets the drive mode, input and output per pad kind', () {
      const ties = Sky130Provider.gpioTieOffs;
      String row(HarborPadKind k) => [
        for (final p in ['DM', 'INP_DIS', 'OE_N', 'OUT']) ties[k]![p] ?? '-',
      ].join(' ');
      expect(row(HarborPadKind.input), "3'b001 1'b0 1'b1 1'b0");
      expect(row(HarborPadKind.clockInput), "3'b001 1'b0 1'b1 1'b0");
      expect(row(HarborPadKind.output), "3'b110 1'b1 1'b0 -");
      expect(row(HarborPadKind.bidir), "3'b110 1'b0 - -");
      expect(row(HarborPadKind.spare), "3'b000 1'b1 1'b1 1'b0");
      for (final t in ties.values) {
        expect(t, containsPair('ENABLE_VDDIO', "1'b1"));
        expect(t, containsPair('ANALOG_EN', "1'b0"));
        expect(t.keys, isNot(contains('ENABLE_H')));
      }
    });
  });

  group('Gf180mcuProvider', () {
    test('3.3V variant', () {
      final pdk = Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD');
      expect(pdk.name, equals('GlobalFoundries GF180MCU'));
      expect(pdk.node, equals('180nm'));
      expect(pdk.metalLayers, equals(5));
      expect(pdk.supplyVoltage, equals(3.3));
      expect(pdk.standardCellLibrary.name, equals('gf180mcu_fd_sc_mcu7t5v0'));
      expect(
        pdk.standardCellLibrary.libertyPath,
        equals(
          '/pdk/gf180mcuD/libs.ref/gf180mcu_fd_sc_mcu7t5v0/lib/'
          'gf180mcu_fd_sc_mcu7t5v0__tt_025C_3v30.lib',
        ),
      );
    });

    test('5.0V variant', () {
      final pdk = Gf180mcuProvider(
        pdkRoot: '/pdk/gf180mcuD',
        voltage: Gf180mcuVoltage.v5_0,
      );
      expect(pdk.supplyVoltage, equals(5.0));
      expect(pdk.standardCellLibrary.name, equals('gf180mcu_fd_sc_mcu9t5v0'));
      expect(
        pdk.standardCellLibrary.libertyPath,
        equals(
          '/pdk/gf180mcuD/libs.ref/gf180mcu_fd_sc_mcu9t5v0/lib/'
          'gf180mcu_fd_sc_mcu9t5v0__tt_025C_5v00.lib',
        ),
      );
    });

    test('ioCell returns AnalogBlock', () {
      final pdk = Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD');
      final cell = pdk.ioCell(index: 0);
      expect(cell, isA<AnalogBlock>());
    });
  });

  for (final pdk in <PdkProvider>[
    Sky130Provider(pdkRoot: '/pdk/sky130A'),
    Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
  ]) {
    test('${pdk.name} has no PLL, eFuse or temperature sensor cell and names '
        'the PDK', () {
      expect(pdk.hasPll, isFalse);
      expect(pdk.hasEfuse, isFalse);
      expect(pdk.hasTemperatureSensor, isFalse);
      final named = isA<UnsupportedError>().having(
        (e) => e.message,
        'message',
        contains(pdk.name),
      );
      expect(() => pdk.pll(index: 0), throwsA(named));
      expect(() => pdk.efuse(bits: 128), throwsA(named));
      expect(pdk.temperatureSensor, throwsA(named));
      expect(
        () => HarborTemperatureSensor.fromTarget(
          baseAddress: 0x10009000,
          target: HarborAsicTarget(provider: pdk, topCell: 'top'),
        ),
        throwsA(named),
      );
    });
  }

  group('AnalogBlock', () {
    test('symbolPath and pinMapping', () {
      const block = AnalogBlock(
        symbolPath: '/path/to/cell.lef',
        pinMapping: {'a': 'A', 'b': 'B'},
      );
      expect(block.symbolPath, equals('/path/to/cell.lef'));
      expect(block.pinMapping, hasLength(2));
      expect(block.pinMapping['a'], equals('A'));
    });

    test('toPrettyString contains field info', () {
      const block = AnalogBlock(
        symbolPath: '/test.lef',
        pinMapping: {'in': 'IN'},
        properties: {'name': 'test'},
      );
      final pretty = block.toPrettyString();
      expect(pretty, contains('AnalogBlock'));
      expect(pretty, contains('/test.lef'));
      expect(pretty, contains('in -> IN'));
    });
  });

  group('HarborIoRing', () {
    late HarborIoRing ring;

    setUp(() {
      ring = HarborIoRing(
        pads: [
          const HarborIoPad(
            signalName: 'clk',
            edge: HarborIoPadEdge.west,
            position: 0,
          ),
          const HarborIoPad(
            signalName: 'reset',
            edge: HarborIoPadEdge.west,
            position: 1,
          ),
          const HarborIoPad(
            signalName: 'uart_tx',
            edge: HarborIoPadEdge.south,
            position: 0,
          ),
          const HarborIoPad.vdd(edge: HarborIoPadEdge.north, position: 0),
          const HarborIoPad.vss(edge: HarborIoPadEdge.north, position: 1),
        ],
      );
    });

    test('padsOnEdge returns sorted pads', () {
      final westPads = ring.padsOnEdge(HarborIoPadEdge.west);
      expect(westPads, hasLength(2));
      expect(westPads[0].signalName, equals('clk'));
      expect(westPads[1].signalName, equals('reset'));
    });

    test('signalPads excludes power', () {
      expect(ring.signalPads, hasLength(3));
    });

    test('powerPads only returns power', () {
      expect(ring.powerPads, hasLength(2));
      expect(ring.powerPads.every((p) => p.isPower), isTrue);
    });

    test('totalPads', () {
      expect(ring.totalPads, equals(5));
    });

    test('toPrettyString', () {
      final pretty = ring.toPrettyString();
      expect(pretty, contains('HarborIoRing'));
      expect(pretty, contains('clk'));
      expect(pretty, contains('VDD'));
    });
  });

  group('HarborIoPad', () {
    test('vdd constructor', () {
      const pad = HarborIoPad.vdd(edge: HarborIoPadEdge.north);
      expect(pad.signalName, equals('VDD'));
      expect(pad.isPower, isTrue);
      expect(pad.powerNet, equals('VDD'));
    });

    test('vss constructor', () {
      const pad = HarborIoPad.vss(edge: HarborIoPadEdge.south);
      expect(pad.signalName, equals('VSS'));
      expect(pad.isPower, isTrue);
      expect(pad.powerNet, equals('VSS'));
    });
  });

  group('HarborKlayoutScripts', () {
    late HarborKlayoutScripts scripts;

    setUp(() {
      scripts = HarborKlayoutScripts(
        pdkName: 'sky130',
        topCell: 'TestSoC',
        drc: const HarborKlayoutDrcConfig(deckPath: '/pdk/drc.lydrc'),
        lvsNetlistPath: '/build/netlist.v',
      );
    });

    test('generateGdsMerge returns non-empty string containing klayout', () {
      final result = scripts.generateGdsMerge(
        digitalGdsPath: '/build/digital.gds',
        analogGdsPaths: ['/pdk/io.gds'],
        outputGdsPath: '/build/final.gds',
      );
      expect(result, isNotEmpty);
      expect(result, contains('klayout'));
    });

    test('generateDrc returns non-empty string', () {
      final result = scripts.generateDrc(gdsPath: '/build/final.gds');
      expect(result, isNotEmpty);
      expect(result, contains('klayout'));
      expect(result, contains('DRC'));
    });

    test('generateDrc runs the deck and fails on violations', () {
      final result = HarborKlayoutScripts(
        pdkName: 'gf180',
        topCell: 'TestSoC',
        drc: const HarborKlayoutDrcConfig(
          deckPath: '/deck/main.drc',
          options: {'thr': '4'},
        ),
      ).generateDrc(gdsPath: 'TestSoC.gds');
      expect(result, contains('"/deck/main.drc"'));
      expect(result, contains('"input=TestSoC.gds"'));
      expect(result, contains('"report=TestSoC_drc.xml"'));
      expect(result, contains('"thr=4"'));
      expect(result, contains('db.load(report)'));
      expect(
        RegExp(r'sys\.exit\(1\)').allMatches(result),
        hasLength(3),
        reason: 'deck error, missing report and violations each fail',
      );
      expect(result, isNot(contains('exec(')));
    });

    test('generateDrc needs a deck', () {
      expect(
        () => const HarborKlayoutScripts(
          pdkName: 'gf180',
          topCell: 'TestSoC',
        ).generateDrc(gdsPath: 'TestSoC.gds'),
        throwsStateError,
      );
    });

    test('generateLvs returns non-empty string', () {
      final result = scripts.generateLvs(gdsPath: '/build/final.gds');
      expect(result, isNotEmpty);
      expect(result, contains('klayout'));
      expect(result, contains('LVS'));
    });

    test('generateDefToGds returns non-empty string', () {
      final result = scripts.generateDefToGds(
        defPath: '/build/top.def',
        techLefPath: '/pdk/tech.lef',
        outputGdsPath: '/build/top.gds',
      );
      expect(result, isNotEmpty);
      expect(result, contains('klayout'));
    });
  });
}
