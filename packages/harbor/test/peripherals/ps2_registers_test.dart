import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';
import '../util/soc_fixtures.dart';

void main() {
  tearDown(() async => Simulator.reset());

  for (final (kind, width) in [
    (HarborFabricKind.wishbone, 32),
    (HarborFabricKind.wishbone, 64),
    (HarborFabricKind.axi4, 32),
    (HarborFabricKind.axi4, 64),
    (HarborFabricKind.tilelink, 32),
    (HarborFabricKind.tilelink, 64),
  ]) {
    test('the ps2 host matches its map on ${kind.name} $width', () async {
      final ps2 = HarborPs2(
        baseAddress: 0x1000,
        clockFrequency: 1000000,
        busDataWidth: width,
        fabricKind: kind,
      );
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset');
      ps2.input('clk').srcConnection! <= clk;
      ps2.input('reset').srcConnection! <= reset;
      ps2.input('ps2_clk_in').srcConnection! <= Const(1);
      ps2.input('ps2_data_in').srcConnection! <= Const(1);
      final bus = RegBus.attach(ps2, clk);
      await ps2.build();
      final walk = RegisterWalk(
        harborPs2Registers(),
        bus,
        clk: clk,
        skip: {'TXDATA'},
        liveReset: {
          'ID.VERSION': harborPs2Version,
          'ID.BLOCK': harborPs2BlockId,
          'STATUS.RXCOUNT': 0,
          'STATUS.TXBUSY': 0,
          'STATUS.CLK': 1,
          'STATUS.DATA': 1,
          'RXDATA.DATA': 0,
          'RXDATA.FRMERR': 0,
          'RXDATA.PARERR': 0,
          'RXDATA.VALID': 0,
          'IRQ.RX': 0,
          'IRQ.ERR': 0,
        },
      );
      await walk.start(reset);
      await walk.run();
      for (final m in [walk.readLatencies, walk.writeLatencies]) {
        expect(m.values.expand((s) => s).toSet(), hasLength(1));
      }
      for (final m in [walk.readErrors, walk.writeErrors]) {
        m.forEach((k, v) => expect(v, {false}, reason: k));
      }
      await Simulator.endSimulation();
    });
  }

  test('the map has no issues and describes every field', () {
    final map = harborPs2Registers();
    expect(map.check(), isEmpty);
    for (final r in map.registers) {
      expect(r.description, isNotEmpty, reason: r.name);
      for (final f in r.fields) {
        expect(f.description.length, greaterThan(20), reason: f.name);
      }
    }
  });

  group('on a SoC', () {
    late HarborSoC soc;

    setUpAll(() async {
      soc = await buildDocSoc(
        extra: (soc) {
          final ctx = HarborDeviceContext.fromValues(
            target: soc.target,
            fabricHz: 50000000,
            busAddressWidth: 32,
            busDataWidth: 32,
            clocks: const {'periph': 25000000},
          );
          final set = HarborDeviceSet.standard();
          final issues = <HarborDeviceIssue>[];
          final specs = set.parseAll(
            ['ps2=ps2:0x10003000:clock=periph,depth=32'],
            ctx,
            issues,
          );
          expect(issues, isEmpty);
          set.apply(soc, specs, ctx);
        },
      );
    });

    test('the device tree node', () {
      final dts = soc.generateDts();
      final node = RegExp(r'ps2@10003000 \{[^}]*\}').firstMatch(dts)?.group(0);
      expect(node, isNotNull, reason: dts);
      expect(node, contains('compatible = "harbor,ps2";'));
      expect(node, contains('reg = <0x10003000 0x1000>;'));
      expect(node, matches(RegExp(r'interrupts = <0x[0-9a-f]+>;')));
      expect(node, contains('clocks = <&periph>;'));
    });

    test('the SVD peripheral', () {
      final svd = soc.generateSvd();
      expect(svd, contains('<name>PS2</name>'));
      expect(svd, contains('<baseAddress>0x10003000</baseAddress>'));
      for (final r in harborPs2Registers().registers) {
        expect(svd, contains('<name>${r.name}</name>'), reason: r.name);
      }
      expect(svd, contains('<modifiedWriteValues>oneToClear'));
      expect(svd, contains('<readAction>modify</readAction>'));
    });

    test('the manual page', () {
      final pages = HarborTypstGenerator(soc.docFacts()).generate();
      final page = pages['peripherals/ps2.typ'];
      expect(page, isNotNull, reason: pages.keys.join(', '));
      for (final text in [
        'removes the byte from the FIFO',
        'writes 1 to it',
        'TXBUSY was 1 or EN was 0',
        'EN does not gate',
        'odd parity',
      ]) {
        expect(page, contains(text), reason: text);
      }
    });

    test('the error counts are status ports', () {
      for (final p in HarborPs2.countPorts) {
        expect(soc.statusPorts, contains('ps2_$p'));
      }
      final ps2 = soc.peripherals.whereType<HarborPs2>().single;
      expect(ps2.fifoDepth, 32);
      expect(ps2.clockFrequency, 25000000);
      expect(ps2.filterCycles, 25);
    });
  });
}
