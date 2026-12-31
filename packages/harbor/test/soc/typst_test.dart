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
      expect(
        pages['$name.typ'],
        contains('#include ${harborTypstString(p)}'),
        reason: p,
      );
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

  test('the fields with a read side effect are the SVD readAction fields', () {
    final page = pages['peripherals/uart0.typ']!;
    final marked = <String>{};
    for (final line in page.split('\n')) {
      final reg = RegExp(r'^#register\("([A-Z0-9_]+)"').firstMatch(line);
      if (reg == null) continue;
      final starts = RegExp(
        r'\("\d+(?::\d+)?", "([A-Z0-9_]+)", ',
      ).allMatches(line).toList();
      for (final (i, s) in starts.indexed) {
        final end = i + 1 < starts.length ? starts[i + 1].start : line.length;
        if (line.substring(s.start, end).contains(RegExp(r', true\)[,)]'))) {
          marked.add('${reg[1]}.${s[1]}');
        }
      }
    }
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
    ).firstMatch(soc.generateSvd())![1]!;
    final withAction = <String>{};
    for (final r in RegExp(
      r'<register>\s*<name>([A-Z0-9_]+)</name>(.*?)</register>',
      dotAll: true,
    ).allMatches(uartBlock)) {
      for (final f in RegExp(
        r'<field>\s*<name>([A-Z0-9_]+)</name>(.*?)</field>',
        dotAll: true,
      ).allMatches(r[2]!)) {
        if (f[2]!.contains('<readAction>')) withAction.add('${r[1]}.${f[1]}');
      }
    }
    expect(marked, {'RBR.DATA', 'IIR.IID', 'LSR.OE'});
    expect(marked, withAction);
    expect(
      harborTypstTemplate,
      contains('#let read-effect(f) = f.len() > 6 and f.at(6)'),
    );
    expect(
      harborTypstTemplate,
      contains(
        '#super[R] A read of this field changes the device state, '
        'such as a FIFO pop.',
      ),
    );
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

  test('hostile text stays a string on every page', () {
    const bad = '"] #eval("1") [\\';
    const evil = HarborDocFacts(
      name: 'x',
      title: bad,
      fabricKind: 'wishbone',
      fabricDataWidth: 32,
      fabricDomain: 'sys',
      harts: [HarborDocHart(id: 0, isa: bad)],
      masters: [],
      memoryMap: [],
      clocks: [
        HarborDocClock(
          name: 'sys',
          frequency: 50000000,
          source: bad,
          primary: true,
          devices: ['d'],
        ),
      ],
      interrupts: [],
      pads: [],
      devices: [
        HarborDocDevice(
          name: 'd',
          title: 'D',
          description: bad,
          compatible: null,
          base: 0,
          size: 0x1000,
          domain: 'sys',
          fabricCrossed: false,
          kind: 'dev',
          irqs: [],
          controller: null,
          svd: [],
          sections: [
            HarborDocSection(title: bad, text: bad, rows: [(bad, bad)]),
          ],
        ),
      ],
    );
    final out = HarborTypstGenerator(evil).generate();
    for (final p in [
      'x.typ',
      'clocks.typ',
      'block-diagram.typ',
      'peripherals/d.typ',
    ]) {
      expect(out[p], contains(harborTypstString(bad)), reason: p);
    }
    for (final e in out.entries) {
      expect(e.value, isNot(contains('#eval("1")]')), reason: e.key);
    }
    expect(
      out['peripherals/d.typ'],
      contains('(${harborTypstString(bad)}, [#${harborTypstString(bad)}])'),
    );
  });

  test('no master and no pads print no zero width', () {
    const bare = HarborDocFacts(
      name: 'x',
      title: 'X',
      fabricKind: 'wishbone',
      fabricDataWidth: null,
      fabricDomain: 'sys',
      harts: [],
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

  test('the ethernet page lists the mac registers', () async {
    await Simulator.reset();
    final config = HarborEthernetConfig.basic(phy: HarborEthPhy.mii);
    final s = await buildDocSoc(
      extra: (soc) {
        final mac = HarborEthernetMac(
          baseAddress: 0x10002000,
          config: config,
          fabricKind: HarborFabricKind.wishbone,
          target: const HarborSimTarget(),
          busAddressWidth: 32,
          phyResetHoldMs: 0,
          name: 'eth0',
        );
        soc.addPeripheral(mac);
        soc.addMaster(
          mac,
          busInterfaceName: 'dma',
          memory: true,
          outstanding: 1,
        );
      },
    );
    final page = HarborTypstGenerator(
      s.docFacts(),
    ).generate()['peripherals/eth0.typ']!;
    final map = harborEthernetRegisters(
      config: config,
      dmaAddressWidth: 32,
      phyResetHold: false,
      idelayCalibrates: false,
    );
    for (final r in map.registers) {
      expect(
        page,
        contains('#register(${harborTypstString(r.name)}'),
        reason: r.name,
      );
    }
    expect(page, contains('("0x0040", "TX_HEAD", "ro", "0x00000000", '));
  });

  test('the sdio page lists the sdhci registers', () async {
    await Simulator.reset();
    const config = HarborSdioConfig.sd();
    final s = await buildDocSoc(
      extra: (soc) {
        final sdio = HarborSdioController(
          baseAddress: 0x10003000,
          config: config,
          busAddressWidth: 32,
          dmaOutstanding: 1,
          name: 'sdio0',
        );
        soc.addPeripheral(sdio);
        soc.addMaster(
          sdio,
          busInterfaceName: 'dma',
          memory: true,
          outstanding: 1,
        );
      },
    );
    final page = HarborTypstGenerator(
      s.docFacts(),
    ).generate()['peripherals/sdio0.typ']!;
    final map = harborSdioRegisters(config: config);
    for (final r in map.registers) {
      expect(
        page,
        contains('#register(${harborTypstString(r.name)}'),
        reason: r.name,
      );
    }
    expect(page, contains('("0x0010", "CLK_DIV", "rw", "0x0000007c", '));
    expect(page, contains('("0x0060", "INT_STATUS", "w1c", "0x00000000", '));
  });

  test('the printed reset and access follow the map', () {
    final clint = pages['peripherals/clint.typ']!;
    expect(clint, contains('("0x0000", "MSIP", "rw", "0x00000000", '));
    expect(clint, contains('("0", "MSIP", "rw", "0x0", '));
    expect(
      clint,
      contains('("0x4000", "MTIMECMP", "rw", "0xffffffffffffffff", '),
    );
    expect(
      clint,
      contains('("63:0", "MTIMECMP", "rw", "0xffffffffffffffff", '),
    );
    expect(clint, contains('((0, 0, "MSIP"),)'));
  });

  test('a register gets the access of its fields', () {
    HarborField f(String n, int bit, HarborAccess a) =>
        HarborField(n, bit: bit, description: 'x', access: a);
    final map = HarborRegisterMap(
      name: 'acc',
      description: 'Access.',
      size: 0x100,
      registers: [
        HarborRegister(
          'STATUS',
          offset: 0,
          description: 'a',
          fields: [f('A', 0, HarborAccess.w1c)],
        ),
        HarborRegister(
          'MIXED',
          offset: 4,
          description: 'b',
          fields: [f('A', 0, HarborAccess.w1c), f('B', 1, HarborAccess.ro)],
        ),
        HarborRegister(
          'PLAIN',
          offset: 8,
          description: 'c',
          fields: [f('A', 0, HarborAccess.rw), f('B', 1, HarborAccess.rw)],
        ),
      ],
    );
    final page = HarborTypstGenerator(
      HarborDocFacts(
        name: 'x',
        title: 'X',
        fabricKind: 'wishbone',
        fabricDataWidth: 32,
        fabricDomain: 'sys',
        harts: const [],
        masters: const [],
        memoryMap: const [],
        clocks: const [
          HarborDocClock(
            name: 'sys',
            frequency: 50000000,
            source: 'fixed',
            primary: true,
            devices: ['acc'],
          ),
        ],
        interrupts: const [],
        pads: const [],
        devices: [
          HarborDocDevice(
            name: 'acc',
            title: 'Acc',
            description: 'Access.',
            compatible: null,
            base: 0,
            size: 0x100,
            domain: 'sys',
            fabricCrossed: false,
            kind: 'dev',
            irqs: const [],
            controller: null,
            svd: [
              HarborSvdPeripheral(
                name: 'ACC',
                baseAddress: 0,
                size: 0x100,
                registers: map,
              ),
            ],
            lineNames: const [],
          ),
        ],
      ),
    ).generate()['peripherals/acc.typ']!;
    expect(page, contains('("0x0000", "STATUS", "w1c", '));
    expect(page, contains('("0x0004", "MIXED", "mixed", '));
    expect(page, contains('("0x0008", "PLAIN", "rw", '));
  });

  test('a sub region page has an info table with its base', () {
    final page = HarborTypstGenerator(
      const HarborDocFacts(
        name: 'sub',
        title: 'Sub',
        fabricKind: 'wishbone',
        fabricDataWidth: 32,
        fabricDomain: 'sys',
        harts: [],
        masters: [],
        memoryMap: [],
        clocks: [
          HarborDocClock(
            name: 'sys',
            frequency: 50000000,
            source: 'fixed',
            primary: true,
            devices: ['core'],
          ),
        ],
        interrupts: [],
        pads: [],
        devices: [
          HarborDocDevice(
            name: 'core',
            title: 'Core',
            description: 'Core.',
            compatible: null,
            base: 0x1000A000,
            size: 0x2000,
            domain: 'sys',
            fabricCrossed: false,
            kind: 'dev',
            irqs: [],
            controller: null,
            svd: [
              HarborSvdPeripheral(
                name: 'CORE',
                baseAddress: 0x1000A000,
                size: 0x1000,
              ),
              HarborSvdPeripheral(
                name: 'LED',
                baseAddress: 0x1000B000,
                size: 0x1000,
              ),
            ],
            lineNames: [],
          ),
        ],
      ),
    ).generate()['peripherals/core-led.typ']!;
    expect(page, contains('#info-table('));
    expect(page, contains('("Device", [#"Core (core)"])'));
    expect(page, contains('("Base", [#"0x1000b000"])'));
    expect(page, contains('("Size", [#"0x00001000"])'));
  });

  test('a two hart CLINT gives the hart stride and one MTIME', () {
    final clint = HarborTypstGenerator(
      buildDocTwoHartSoc().docFacts(),
    ).generate()['peripherals/clint.typ']!;
    expect(clint, contains('("0x0000 + n * 0x4", "MSIP[n]", "rw", '));
    expect(clint, contains('("0x4000 + n * 0x8", "MTIMECMP[n]", "rw", '));
    expect(clint, contains('("0xbff8", "MTIME", "ro", '));
    expect(clint, contains('n is 0 to 1.'));
    expect(clint, contains('#register("MSIP", "0x0000 + n * 0x4", '));
  });

  test('the ASIC clock page gives the clock pad', () {
    final page = HarborTypstGenerator(
      buildDocAsicSoc().docFacts(),
    ).generate()['clocks.typ']!;
    expect(page, contains('("sys", "12 MHz", "pad clk_PAD", "yes", '));
    expect(page, isNot(contains('"pll"')));
  });

  test('the manual title and the pinout of an ASIC', () {
    Simulator.reset();
    final out = HarborTypstGenerator(buildDocAsicSoc().docFacts()).generate();
    expect(out['DocAsicSoc.typ'], contains('title: "Doc ASIC"'));
    expect(
      out['pinout.typ'],
      contains(
        '("uart0_tx", "west 4", "output", "gf180mcu_fd_io__bi_24t", '
        '"3.3 V", "uart0.tx")',
      ),
    );
    expect(out['pinout.typ'], isNot(contains('"ioPower"')));
  });

  test('an ASIC pad note follows the function in the pin table', () {
    Simulator.reset();
    final out = HarborTypstGenerator(
      buildDocAsicSoc(
        padOptions: const [
          HarborPadOption(
            signalName: 'uart0_rx',
            pull: HarborPadPull.up,
            note: 'Keep the "rx" line below 3.3 V',
          ),
        ],
      ).docFacts(),
    ).generate();
    expect(
      out['pinout.typ'],
      contains(
        '"input, pull up", "gf180mcu_fd_io__in_c", "3.3 V", '
        r'"uart0.rx. Keep the \"rx\" line below 3.3 V")',
      ),
    );
  });

  test(
    'the SPI flash page has the XIP window and the write port registers',
    () {
      Simulator.reset();
      final out = HarborTypstGenerator(
        buildDocTwoHartSoc().docFacts(),
      ).generate();
      final page = out['peripherals/flash.typ']!;
      expect(page, contains('#heading(level: 3, "XIP window")'));
      expect(page, contains('("Access", [#"read only"])'));
      expect(page, contains('#heading(level: 3, "Partitions")'));
      final port = out['peripherals/flash-spiflash_port.typ']!;
      expect(port, contains('#register("CTRL", "0x0000", '));
    },
  );

  test('the block diagram has the cores, bases and clock sources', () {
    Simulator.reset();
    final out = HarborTypstGenerator(
      buildDocTwoHartSoc().docFacts(),
    ).generate();
    final page = out['block-diagram.typ']!;
    expect(
      page,
      contains(
        '#block-diagram(cores: (("harts 0-1", "rv64imac", none, '
        '"sys, 100 MHz", none),), cores-label: "cores, sys 100 MHz", '
        'masters: (("cpu", none, "sys, 100 MHz", none),), ',
      ),
    );
    expect(page, contains('("uart0", "dev", "0x10000000", "'));
    expect(page, contains('("flash", "mem", "0x20000000", none, none)'));
    expect(page, contains('("sys", "100 MHz", "PLL MMCME2_ADV", none, '));
  });

  test('a hart in the block diagram links to its master', () {
    HarborDocMaster m(String n, [int? hart]) =>
        HarborDocMaster(name: n, domain: 'sys', crossed: false, hart: hart);
    final facts = HarborDocFacts(
      name: 'x',
      title: 'X',
      fabricKind: 'axi4',
      fabricDataWidth: 64,
      fabricDomain: 'sys',
      harts: const [
        HarborDocHart(id: 0, isa: 'rv64i'),
        HarborDocHart(id: 1, isa: 'rv64i'),
      ],
      masters: [m('dma'), m('core1', 1), m('display'), m('core0', 0)],
      devices: const [],
      memoryMap: const [],
      clocks: const [],
      interrupts: const [],
      pads: const [],
    );
    final page = HarborTypstGenerator(facts).generate()['block-diagram.typ']!;
    expect(
      page,
      contains(
        'cores: (("hart 0", "rv64i", "", none, none), ("hart 1", "rv64i", "", none, none),)',
      ),
    );
    expect(
      page,
      contains(
        'masters: (("dma", none, "sys", none), ("display", none, "sys", none),)',
      ),
    );
  });

  test('a master that a hart names is not in the masters row', () {
    HarborDocMaster m(String n, {int? hart, bool crossed = false}) =>
        HarborDocMaster(name: n, domain: 'sys', crossed: crossed, hart: hart);
    final facts = HarborDocFacts(
      name: 'x',
      title: 'X',
      fabricKind: 'axi4',
      fabricDataWidth: 64,
      fabricDomain: 'sys',
      harts: const [HarborDocHart(id: 0, isa: 'rv64i')],
      masters: [m('dma'), m('core0', hart: 0, crossed: true)],
      devices: const [],
      memoryMap: const [],
      clocks: const [],
      interrupts: const [],
      pads: const [],
    );
    final page = HarborTypstGenerator(facts).generate()['block-diagram.typ']!;
    expect(page, contains('cores: (("hart 0", "rv64i", "CDC", none, none),)'));
    expect(page, contains('masters: (("dma", none, "sys", none),)'));
    expect(page, isNot(contains('"core0"')));
  });

  test('two harts on the ports of one module get a box each', () {
    final out = HarborTypstGenerator(buildDocSnoopSoc().docFacts()).generate();
    final page = out['block-diagram.typ']!;
    expect(
      page,
      contains(
        'cores: (("River RC1.f, hart 0", "rv64imac", "", "core, 100 MHz", '
        'none), ("River RC1.f, hart 1", "rv64imac", "", "core, 100 MHz", '
        'none),), ',
      ),
    );
    expect(page, contains('masters: (("dma", none, "bus, 100 MHz", none),)'));
    expect(page, contains('"+ ddr3clk_pll.CLKOUT0 333.333 MHz"'));
    expect(page, isNot(contains('"+ PLLE2_ADV"')));
    expect(
      out['peripherals/dram.typ'],
      contains('[#"inside: bus, ddr, ddr3clk_pll.CLKOUT0 333.333 MHz, sys"]'),
    );
  });

  test('the block diagram shows every domain and second domain tag', () {
    final out = HarborTypstGenerator(buildDocClockSoc().docFacts()).generate();
    final page = out['block-diagram.typ']!;
    expect(
      page,
      contains(
        'cores: (("River RC1.f, harts 0-1", "rv64imac", "", "core, 50 MHz", none),), '
        'cores-label: "cores, core 50 MHz", '
        'masters: (), ',
      ),
    );
    expect(
      page,
      contains('("mc0", "dev", "0x10002000", "2", ("+ ddr 75 MHz",))'),
    );
    expect(
      page,
      contains(
        'others: (("core", "50 MHz", "simulator port clk", "Used by cpu."), '
        '("ddr", "75 MHz", "simulator port ddr_clk", "Used by mc0."),)',
      ),
    );
    expect(
      out['peripherals/mc0.typ'],
      contains('("Crossing", [#"inside: sys, ddr"])'),
    );
    expect(
      out['peripherals/gpio0.typ'],
      contains('("Crossing", [#"CDC on the fabric port"])'),
    );
    expect(out['clocks.typ'], contains('("ddr", "75 MHz", '));
    expect(out['clocks.typ'], contains('[#"mc0"])'));
    expect(out['clocks.typ'], contains('[#"cpu"])'));
  });

  test('the peripherals chapter comes before the peripheral pages', () {
    final top = pages['${soc.name}.typ']!.split('\n');
    final chapter = top.indexOf('#include "peripherals.typ"');
    expect(chapter, greaterThan(top.indexOf('#include "pinout.typ"')));
    expect(chapter, lessThan(top.indexOf('#include "peripherals/uart0.typ"')));
    expect(
      pages['peripherals.typ'],
      contains('#heading(level: 1, "Peripherals")'),
    );
    expect(
      pages['peripherals.typ'],
      contains('("uart0", [#"UART"], "0x10000000", "0x1000", "sys", "'),
    );
    expect(pages['peripherals/uart0.typ'], contains('#heading(level: 2, '));
    expect(
      pages['peripherals/uart0.typ'],
      contains('#heading(level: 3, "Registers")'),
    );
  });

  test('a paragraph at the top of a page is no bracket text', () {
    for (final e in pages.entries.where((e) => e.key.endsWith('.typ'))) {
      if (e.key == 'harbor.typ') continue;
      for (final line in e.value.split('\n')) {
        expect(line, isNot(startsWith('[')), reason: e.key);
      }
    }
    expect(pages['peripherals/uart0.typ'], contains('\n#par("'));
  });

  group('alternate functions', () {
    HarborDocFacts facts(HarborGpio gpio, List<HarborDocPad> pads) =>
        HarborDocFacts(
          name: 'x',
          title: 'X',
          fabricKind: 'wishbone',
          fabricDataWidth: 32,
          fabricDomain: 'sys',
          harts: const [],
          masters: const [],
          memoryMap: const [],
          clocks: const [
            HarborDocClock(
              name: 'sys',
              frequency: 50000000,
              source: 'fixed',
              primary: true,
              devices: ['gpio'],
            ),
          ],
          interrupts: const [],
          pads: pads,
          devices: [
            HarborDocDevice(
              name: 'gpio',
              title: 'GPIO',
              description: 'Pins.',
              compatible: null,
              base: 0,
              size: 0x1000,
              domain: 'sys',
              fabricCrossed: false,
              kind: 'dev',
              irqs: const [],
              controller: null,
              svd: [gpio.svdPeripheral],
              lineNames: gpio.lineNames ?? const [],
            ),
          ],
        );

    HarborGpio make() => HarborGpio(
      baseAddress: 0,
      pinCount: 4,
      banks: const [
        HarborPinmuxBank(
          4,
          functions: [HarborPinFunction.output(0, 'uart1.tx')],
        ),
      ],
    )..lineNames = ['tx', '', '', ''];

    test('the pin table lists only the pads of this device', () {
      final page = HarborTypstGenerator(
        facts(make(), const [
          HarborDocPad(
            signal: 'tx',
            site: 'A1',
            type: 'output',
            standard: 'LVCMOS33',
            voltage: '3.3 V',
            function: 'gpio GPIO0',
            label: 'GPIO0/uart1.tx',
            pin: 'tx',
          ),
          HarborDocPad(
            signal: 'other',
            site: 'B2',
            type: 'output',
            standard: 'LVCMOS33',
            voltage: '3.3 V',
            function: 'gpio GPIO0',
            label: 'GPIO0/spi.sck',
            pin: 'other',
          ),
          HarborDocPad(
            signal: 'plain',
            site: 'C3',
            type: 'output',
            standard: 'LVCMOS33',
            voltage: '3.3 V',
            function: 'gpio GPIO0',
            label: '',
            pin: 'plain',
          ),
        ]),
      ).generate()['peripherals/gpio.typ']!;
      expect(page, contains('#heading(level: 3, "Alternate functions")'));
      expect(
        page,
        contains(
          '#pin-table((('
          '"tx", "A1", "output", "LVCMOS33", "3.3 V", "GPIO0/uart1.tx"),))',
        ),
      );
    });

    test('the FUNC fields are listed when the target has no pads', () {
      final page = HarborTypstGenerator(
        facts(make(), const []),
      ).generate()['peripherals/gpio.typ']!;
      expect(page, contains('#heading(level: 3, "Alternate functions")'));
      expect(page, contains('#info-table((("FUNC0.'));
      expect(page, isNot(contains('#pin-table')));
    });
  });

  test('a device in an unknown clock domain is refused', () {
    const lost = HarborDocFacts(
      name: 'x',
      title: 'X',
      fabricKind: 'wishbone',
      fabricDataWidth: 32,
      fabricDomain: 'sys',
      harts: [],
      masters: [],
      memoryMap: [],
      clocks: [],
      interrupts: [],
      pads: [],
      devices: [
        HarborDocDevice(
          name: 'd',
          title: 'D',
          description: '',
          compatible: null,
          base: 0,
          size: 0x1000,
          domain: 'nope',
          fabricCrossed: false,
          kind: 'dev',
          irqs: [],
          controller: null,
          svd: [],
        ),
      ],
    );
    expect(() => HarborTypstGenerator(lost).generate(), throwsStateError);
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

  test('a soc with no clock list draws its devices on clk', () {
    Simulator.reset();
    final plain = HarborSoC(
      name: 'Plain',
      compatible: 'test,plain',
      target: const HarborSimTarget(frequency: 50000000),
    );
    final cpu = plain.addMaster(DocCpu());
    plain.addPeripheral(
      HarborUart(
        baseAddress: 0x10000000,
        busAddressWidth: 32,
        busDataWidth: 32,
        regShift: 2,
        name: 'uart0',
      ),
    );
    cpu.pullUp(plain);
    plain.buildFabric();
    final facts = plain.docFacts();
    expect(facts.clocks, isEmpty);
    final diagram = HarborTypstGenerator(
      facts,
    ).generate()['block-diagram.typ']!;
    expect(diagram, contains('("clk", "rate set by the host", "input clk"'));
    expect(diagram, contains('("uart0", "dev", "0x10000000", "1", none)'));
    expect(diagram, contains(', clk"'));
    Simulator.reset();
  });

  group('power-up chapter', () {
    const bad = '"] #eval("1") [\\';
    late HarborSoC power;
    late Map<String, String> out;

    setUp(() {
      power = buildDocPowerUpSoc(
        sections: const [
          HarborDocSection(title: 'Boot flow', text: 'The mask ROM runs.'),
          HarborDocSection(title: bad, text: bad, rows: [(bad, bad)]),
        ],
      );
      out = HarborTypstGenerator(power.docFacts()).generate();
    });

    test('the chapter and the sections come after the clocks', () {
      final top = out['${power.name}.typ']!.split('\n');
      final at = [
        for (final p in [
          'clocks.typ',
          'power-up.typ',
          'section-1.typ',
          'section-2.typ',
          'pinout.typ',
        ])
          top.indexOf('#include ${harborTypstString(p)}'),
      ];
      expect(at, everyElement(greaterThan(0)));
      expect([...at]..sort(), at);
      expect(
        out['section-1.typ'],
        '#import "harbor.typ": *\n'
        '#heading(level: 1, "Boot flow")\n'
        '#par("The mask ROM runs.")\n',
      );
    });

    test('a section escapes its title, text and rows', () {
      final s = out['section-2.typ']!;
      expect(s, contains('#heading(level: 1, ${harborTypstString(bad)})'));
      expect(s, contains('#par(${harborTypstString(bad)})'));
      expect(
        s,
        contains('(${harborTypstString(bad)}, [#${harborTypstString(bad)}])'),
      );
      expect(s, isNot(contains('#eval("1")]')));
    });

    test('the sources, the order and the release table', () {
      final p = out['power-up.typ']!;
      expect(p, contains('#heading(level: 1, "Power-up and reset")'));
      expect(
        p,
        contains(
          '([#"power-on reset"], [#"porReset"], '
          '[#"128 cycles of clk (640 ns)"], ',
        ),
      );
      expect(p, contains('[#"watchdog wdt"], [#"reset_ctrl.wdog_reset"]'));
      expect(p, contains('[#"257 cycles of sys (2570 ns)"]'));
      expect(p, contains('The master dbg takes the hard reset'));
      expect(p, contains('The input clock clk runs at 200 MHz.'));
      expect(p, contains('A low reset_n pin holds the same resets'));
      expect(
        p,
        contains(
          'sys waits for a timer of 131072 cycles of clk '
          '(655360 ns) from power-up.',
        ),
      );
      expect(
        p,
        contains(
          '([#"1"], [#"osc, 200 MHz"], '
          '[#"the input reset only, then the soft reset"], '
          '[#"2 cycles of osc (10 ns)"], [#"657960 ns"],)',
        ),
      );
      expect(p, contains('[#"2"], [#"sys, 100 MHz"]'));
      expect(p, contains('[#"657970 ns"]'));
      expect(
        p,
        contains('The soft reset of the reset controller ends at 657950 ns'),
      );
      expect(p, isNot(contains('after a PLL lock')));
      expect(
        p,
        contains(
          '([#"0"], [#"sys, 100 MHz"], [#"cpu"], [#"system"], '
          '[#"set by the core"],)',
        ),
      );
    });

    test('a hart reset vector is in the harts table', () {
      Simulator.reset();
      final p = HarborTypstGenerator(
        buildDocPowerUpSoc(cpuResetVector: 0x1000).docFacts(),
      ).generate()['power-up.typ']!;
      expect(p, contains('[#"system"], [#"0x00001000"],)'));
      expect(p, isNot(contains('set by the core')));
    });

    test('a sim SoC gives its reset port and no lock wait', () async {
      Simulator.reset();
      final sim = HarborTypstGenerator(
        (await buildDocSoc()).docFacts(),
      ).generate()['power-up.typ']!;
      expect(sim, contains('The reset port holds every reset while it is'));
      expect(sim, contains('No domain waits for a PLL lock or a lock timer.'));
      expect(sim, contains('[#"set by the core"]'));
      expect(sim, isNot(contains('power-on reset')));
    });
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
