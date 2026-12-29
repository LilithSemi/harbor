import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart' show Simulator;
import 'package:test/test.dart';

import '../util/soc_fixtures.dart';
import 'svd_map_test.dart' show svdRegisters;

void main() {
  late HarborSoC soc;
  late Map<String, String> pages;

  setUpAll(() async {
    soc = await buildDocSoc();
    pages = HarborTypstGenerator(soc.docFacts()).generate();
  });

  test('the page set', () {
    final name = soc.name;
    expect(
      pages.keys,
      containsAll([
        'harbor.typ',
        '$name.typ',
        'block-diagram.typ',
        'memory-map.typ',
        'interrupts.typ',
        'clocks.typ',
        'pinout.typ',
        'peripherals/uart0.typ',
      ]),
    );
    for (final p in pages.keys.where((p) => p.startsWith('peripherals/'))) {
      expect(pages['$name.typ'], contains('#include "$p"'), reason: p);
    }
  });

  test('the field tables follow the map', () {
    final uart = pages['peripherals/uart0.typ']!;
    final map = soc
        .docFacts()
        .devices
        .firstWhere((d) => d.name == 'uart0')
        .svd
        .first
        .registers!;
    for (final r in map.registers) {
      expect(
        uart,
        contains('#register(${harborTypstString(r.name)}'),
        reason: r.name,
      );
      for (final f in r.fields) {
        final bits = f.width == 1 ? '${f.bit}' : '${f.msb}:${f.bit}';
        expect(
          uart,
          contains('(${harborTypstString(bits)}, ${harborTypstString(f.name)}'),
          reason: '${r.name}.${f.name}',
        );
      }
    }
  });

  test('the SVD and the pages agree both ways', () {
    final svd = soc.generateSvd();
    final svdName = soc
        .docFacts()
        .devices
        .firstWhere((d) => d.name == 'uart0')
        .svd
        .first
        .name;
    final uartBlock = RegExp(
      '<peripheral>\\s*<name>$svdName</name>(.*?)</peripheral>',
      dotAll: true,
    ).firstMatch(svd)![1]!;
    final page = pages['peripherals/uart0.typ']!;
    final inPage = RegExp(
      r'#register\("([A-Z0-9_]+)"',
    ).allMatches(page).map((m) => m[1]).toSet();
    final inSvd = svdRegisters(
      uartBlock,
    ).map((r) => r.$1.replaceAll('[%s]', '')).toSet();
    expect(inPage, inSvd);
  });

  test('the memory and interrupt pages follow the SoC', () {
    final facts = soc.docFacts();
    for (final r in facts.memoryMap) {
      expect(
        pages['memory-map.typ'],
        contains(harborTypstString(r.name)),
        reason: r.name,
      );
    }
    for (final i in facts.interrupts) {
      expect(
        pages['interrupts.typ'],
        contains(harborTypstString(i.device)),
        reason: i.device,
      );
    }
    expect(pages['block-diagram.typ'], contains('#block-diagram('));
    for (final d in facts.devices) {
      expect(
        pages['block-diagram.typ'],
        contains(harborTypstString(d.name)),
        reason: d.name,
      );
    }
  });

  test('a hostile description stays a string', () {
    const evil = HarborDocFacts(
      name: 'x',
      fabricKind: 'wishbone',
      fabricDataWidth: 32,
      fabricDomain: 'sys',
      masters: [],
      memoryMap: [],
      clocks: [],
      interrupts: [],
      pads: [],
      devices: [
        HarborDocDevice(
          name: 'd',
          title: 'D',
          description: '"] #eval("1") [\\',
          compatible: null,
          base: 0,
          size: 0x1000,
          domain: 'sys',
          crossed: false,
          kind: 'dev',
          irqs: [],
          controller: null,
          svd: [],
        ),
      ],
    );
    final page = HarborTypstGenerator(evil).generate()['peripherals/d.typ']!;
    expect(page, contains(harborTypstString('"] #eval("1") [\\')));
    expect(page, isNot(contains('#eval("1")]')));
  });

  test('no master and no pads print no zero width', () {
    const bare = HarborDocFacts(
      name: 'x',
      fabricKind: 'wishbone',
      fabricDataWidth: null,
      fabricDomain: 'sys',
      masters: [],
      memoryMap: [],
      clocks: [],
      interrupts: [],
      pads: [],
      devices: [],
    );
    final out = HarborTypstGenerator(bare).generate();
    expect(out['x.typ'], isNot(contains('0-bit')));
    expect(out['block-diagram.typ'], isNot(contains('0-bit')));
    expect(out['pinout.typ'], contains('The target has no pin map.'));
  });

  test('generateAll needs the fabric unless docs is false', () async {
    Simulator.reset();
    HarborSoC bare() {
      final b = HarborSoC(
        name: 'Bare',
        compatible: 'test,bare',
        target: const HarborSimTarget(frequency: 50000000),
      );
      b.addPeripheral(HarborUart(baseAddress: 0x10000000));
      return b;
    }

    final dir = Directory.systemTemp.createTempSync('harbor_nodoc');
    addTearDown(() => dir.deleteSync(recursive: true));
    await expectLater(
      bare().generateAll(dir),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('docs: false'),
        ),
      ),
    );
    Simulator.reset();
    await bare().generateAll(dir, docs: false);
    expect(Directory('${dir.path}/doc').existsSync(), isFalse);
    Simulator.reset();
  });

  test('generateDocs writes the files', () {
    final dir = Directory.systemTemp.createTempSync('harbor_doc');
    addTearDown(() => dir.deleteSync(recursive: true));
    soc.generateDocs(dir);
    expect(
      File('${dir.path}/harbor.typ').readAsStringSync(),
      harborTypstTemplate,
    );
    expect(File('${dir.path}/peripherals/uart0.typ').existsSync(), isTrue);
  });
}
