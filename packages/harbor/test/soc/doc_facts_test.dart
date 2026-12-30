import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/soc_fixtures.dart';

void main() {
  tearDown(Simulator.reset);

  test('the escape helper', () {
    expect(harborTypstString('a'), '"a"');
    expect(harborTypstString(r'a\b"c'), r'"a\\b\"c"');
    expect(harborTypstString('x\ny\tz\r'), r'"x\ny\tz\r"');
    expect(harborTypstString('\u0001\u007f'), r'"\u{1}\u{7f}"');
    expect(
      harborTypstString(r'#set $x$ *b* _i_ <l> @r'),
      r'"#set $x$ *b* _i_ <l> @r"',
    );
  });

  test('the template has no mock note and has the new functions', () {
    expect(harborTypstTemplate, isNot(contains('mock-note')));
    for (final f in [
      'bit-strip-row',
      'memory-map',
      'irq-table',
      'clock-table',
      'pin-table',
      'info-table',
      'dev-box',
      'block-diagram',
      'device-table',
    ]) {
      expect(harborTypstTemplate, contains('#let $f('), reason: f);
    }
  });

  test('the natural order puts gpio[2] before gpio[10]', () {
    final names = ['gpio[10]', 'gpio[2]', 'clk', 'gpio[1]']
      ..sort(harborNaturalCompare);
    expect(names, ['clk', 'gpio[1]', 'gpio[2]', 'gpio[10]']);
  });

  test('the facts follow the SoC', () async {
    final soc = await buildDocSoc();
    final facts = soc.docFacts();
    expect(
      facts.devices.map((d) => d.name),
      containsAll(['uart0', 'gpio0', 'clint', 'plic']),
    );
    final uart = facts.devices.firstWhere((d) => d.name == 'uart0');
    expect(uart.irqs, isNotEmpty);
    expect(uart.controller, 'plic');
    expect(uart.svd.first.registers, isNotNull);
    expect(facts.devices.firstWhere((d) => d.name == 'plic').kind, 'irqc');
    expect(facts.devices.firstWhere((d) => d.name == 'ram').kind, 'mem');
    expect(
      facts.memoryMap.map((r) => r.base).toList(),
      [...facts.memoryMap.map((r) => r.base)]..sort(),
    );
    expect(
      facts.interrupts.where((i) => i.device == 'uart0').single.line,
      uart.irqs.single,
    );
    expect(facts.clocks.map((c) => c.primary), [true, true]);
    expect(facts.clocks.firstWhere((c) => c.name == 'sys').devices, [
      'clint',
      'plic',
      'uart0',
      'ram',
      'cpu',
    ]);
    expect(facts.fabricDataWidth, 32);
  });

  test('a crossed peripheral and its interrupt', () async {
    final facts = (await buildDocSoc()).docFacts();
    final crossed = facts.devices.where((d) => d.crossed);
    expect(crossed.map((d) => d.name), ['gpio0']);
    expect(crossed.single.domain, 'periph');
    final gpio = facts.interrupts.where((i) => i.device == 'gpio0');
    expect(gpio.map((i) => i.crossing).toSet(), {'sync'});
    final uart = facts.interrupts.firstWhere((i) => i.device == 'uart0');
    expect(uart.crossing, 'none');
  });

  test('hart rows come from the CLINT and the PLIC contexts', () async {
    final facts = (await buildDocSoc()).docFacts();
    expect(
      facts.interrupts
          .where((i) => i.controller == 'clint')
          .map((i) => (i.device, i.line)),
      [('hart 0', 3), ('hart 0', 7)],
    );
    expect(
      facts.interrupts
          .where((i) => i.controller == 'plic' && i.device == 'context 0')
          .single
          .target,
      'hart 0 M external',
    );
    expect(
      facts.interrupts
          .where(
            (i) => i.controller == 'plic' && i.device.startsWith('context'),
          )
          .map((i) => (i.device, i.line)),
      [('context 0', 11)],
    );
  });

  test('a context of a hart with no cpu is left out', () async {
    final soc = await buildDocSoc(
      contexts: const [
        HarborInterruptContext.machine(0),
        HarborInterruptContext.machine(5),
      ],
    );
    final rows = soc.docFacts().interrupts.where(
      (i) => i.controller == 'plic' && i.device.startsWith('context'),
    );
    expect(rows.map((i) => i.device), ['context 0']);
  });

  test('a module on its own clock always crosses', () {
    final facts = buildDocOwnClockSoc().docFacts();
    final row = facts.interrupts.firstWhere((i) => i.device == 'uart_own');
    expect(row.crossing, 'sync');
    expect(row.controller, 'plic');
  });

  test('the pad label of a board GPIO pin has its alternate', () {
    final facts = buildDocBoardSoc().docFacts();
    final led0 = facts.pads.firstWhere((p) => p.signal == 'led[0]');
    expect(led0.label, 'GPIO16/geyser.out[0]');
    expect(led0.site, 'AB8');
    expect(facts.pads.firstWhere((p) => p.signal == 'led[1]').label, '');
    final leds = facts.pads
        .where((p) => p.signal.startsWith('led['))
        .map((p) => p.signal);
    expect(leds, [for (var i = 0; i < 8; i++) 'led[$i]']);
  });

  test('an ASIC clock comes from the clock pad at the pad rate', () {
    final clocks = buildDocAsicSoc().docFacts().clocks;
    expect(clocks.map((c) => (c.name, c.source, c.primary, c.frequency)), [
      ('periph', 'pad clk_PAD', true, 12000000),
      ('sys', 'pad clk_PAD', true, 12000000),
    ]);
  });

  test('an FPGA clock gives its PLL and a sim clock its port', () async {
    final pll = buildDocTwoHartSoc().docFacts().clocks.single;
    expect(pll.source, 'PLL MMCME2_ADV');
    expect(pll.primary, isFalse);
    expect(pll.frequency, 100000000);
    Simulator.reset();
    final sim = (await buildDocSoc()).docFacts().clocks;
    expect(sim.map((c) => (c.name, c.source, c.primary)), [
      ('periph', 'simulator port periph_clk', true),
      ('sys', 'simulator port clk', true),
    ]);
  });

  test('a Cyclone IV clock names its PLL', () {
    final board = HarborBoard.get('bladerf-x40');
    final soc = HarborSoC(
      name: 'CycloneSoc',
      compatible: 'test,cyclone',
      target: board.fpgaTarget(),
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 76800000,
          sourceFrequency: board.oscillatorHz,
        ),
      ],
    );
    soc.addMaster(DocCpu()).pullUp(soc);
    soc.buildFabric();
    final c = soc.docFacts().clocks.single;
    expect((c.source, c.primary), ('PLL cycloneive_pll', false));
  });

  test('a net clock from a flop divider says so', () {
    final soc = HarborSoC(
      name: 'DivSoc',
      compatible: 'test,div',
      target: const HarborSimTarget(frequency: 50000000),
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 50000000,
          isPrimary: true,
        ),
      ],
    );
    final (clk, _) = soc.defaultClock;
    final slow = Logic(name: 'slow_clk');
    Sequential(clk, [slow < ~slow]);
    soc.addClockDomainFromNet(
      HarborClockConfig.fixed(name: 'slow', frequency: 25000000),
      slow,
    );
    final cpu = soc.addMaster(DocCpu());
    cpu.pullUp(soc);
    soc.buildFabric();
    final c = soc.docFacts().clocks.firstWhere((c) => c.name == 'slow');
    expect((c.source, c.primary), ('flop divider, net slow_clk', false));
  });

  test('a board pin clock is primary and names the pin', () {
    final board = HarborBoard.get('kc705');
    final soc = HarborSoC(
      name: 'PinSoc',
      compatible: 'test,pin',
      target: board.fpgaTarget(),
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: board.oscillatorHz,
          isPrimary: true,
        ),
      ],
    );
    final cpu = soc.addMaster(DocCpu());
    cpu.pullUp(soc);
    soc.buildFabric();
    final c = soc.docFacts().clocks.single;
    expect(c.source, 'pin clk (AD12)');
    expect(c.primary, isTrue);
    expect(c.frequency, board.oscillatorHz);
  });

  test('the ASIC pads give their kind, cell, voltage and function', () {
    final pads = buildDocAsicSoc().docFacts().pads;
    HarborDocPad pad(String signal) =>
        pads.firstWhere((p) => p.signal == signal);
    final clk = pad('clk');
    expect(
      (clk.type, clk.standard, clk.voltage, clk.function),
      (
        'clock input, Schmitt',
        'gf180mcu_fd_io__in_s',
        '3.3 V',
        'SoC clock input',
      ),
    );
    expect(pad('uart0_tx').function, 'uart0.tx');
    expect(pad('uart0_tx').type, 'output');
    expect(pad('uart0_rx').function, 'uart0.rx');
    expect(pad('reset').function, 'SoC reset input');
    final power = pads.where((p) => p.type == 'I/O power').toList();
    expect(power, isNotEmpty);
    expect(power.map((p) => p.function).toSet(), {'I/O supply'});
    expect(
      pads.where((p) => p.type == 'core ground').map((p) => p.function).toSet(),
      {'core ground'},
    );
    for (final kind in ['core ground', 'I/O ground']) {
      expect(pads.where((p) => p.type == kind).map((p) => p.voltage).toSet(), {
        '',
      }, reason: kind);
    }
    expect(power.map((p) => p.voltage).toSet(), {'3.3 V'});
  });

  test('the ASIC pad type lists the Schmitt input and the pull', () {
    final pads = buildDocAsicSoc(
      padOptions: const [
        HarborPadOption(signalName: 'reset', pull: HarborPadPull.up),
        HarborPadOption(
          signalName: 'uart0_rx',
          pull: HarborPadPull.down,
          schmitt: true,
        ),
      ],
    ).docFacts().pads;
    HarborDocPad pad(String signal) =>
        pads.firstWhere((p) => p.signal == signal);
    expect(
      (pad('reset').type, pad('reset').standard),
      ('input, pull up', 'gf180mcu_fd_io__in_c'),
    );
    expect(
      (pad('uart0_rx').type, pad('uart0_rx').standard),
      ('input, Schmitt, pull down', 'gf180mcu_fd_io__in_s'),
    );
    expect(pad('uart0_tx').type, 'output');
  });

  test('an ASIC pad note goes to its doc pad only', () {
    final pads = buildDocAsicSoc(
      padOptions: const [
        HarborPadOption(
          signalName: 'reset',
          note: 'Hold low for 2 clocks to reset',
        ),
      ],
    ).docFacts().pads;
    expect(
      {
        for (final p in pads)
          if (p.note.isNotEmpty) p.signal: p.note,
      },
      {'reset': 'Hold low for 2 clocks to reset'},
    );
  });

  test('the board pads give their standard, voltage and GPIO line', () {
    final pads = buildDocBoardSoc().docFacts().pads;
    final led0 = pads.firstWhere((p) => p.signal == 'led[0]');
    expect(led0.type, 'output');
    expect((led0.standard, led0.voltage), ('LVCMOS15', '1.5 V'));
    expect(led0.function, 'gpio0 GPIO16/geyser.out[0]');
    expect(
      pads.firstWhere((p) => p.signal == 'led[1]').function,
      'gpio0 GPIO17',
    );
  });

  test('an inout flash pin and reset_n give their function', () {
    final soc = HarborSoC(
      name: 'PadSoc',
      compatible: 'test,pad',
      externalReset: true,
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 12000000,
          isPrimary: true,
        ),
      ],
      target: const HarborFpgaTarget.ice40(
        device: 'up5k',
        package: 'sg48',
        pinMap: {
          'clk': '35',
          'reset_n': '10',
          'flash_cs_n': '16',
          'flash_io[0]': '14',
          'flash_io[1]': '17',
          'flash_io[2]': '12',
          'flash_io[3]': '13',
        },
      ),
    );
    final flash = soc.addPeripheral(
      HarborSpiFlashController(
        clockHz: 50000000,
        config: const HarborSpiFlashConfig.w25q128(),
        baseAddress: 0x20000000,
        busAddressWidth: 32,
        ownPads: true,
        name: 'flash',
      ),
    );
    soc.exposePin(flash, 'spi_io', externalName: 'flash_io');
    soc.exposePin(flash, 'spi_cs_n', externalName: 'flash_cs_n');
    soc.addMaster(DocCpu()).pullUp(soc);
    soc.buildFabric();
    final pads = {for (final p in soc.docFacts().pads) p.signal: p};
    expect(
      (pads['flash_io[1]']!.type, pads['flash_io[1]']!.function),
      ('inout', 'flash.spi_io[1]'),
    );
    expect(pads['flash_cs_n']!.function, 'flash.spi_cs_n');
    expect(pads['reset_n']!.function, 'SoC reset input');
    expect(pads['clk']!.function, 'SoC clock input');
  });

  test('a voltage has one short form', () {
    expect([5.0, 3.3, 1.35, 1.8].map(harborVoltText), [
      '5 V',
      '3.3 V',
      '1.35 V',
      '1.8 V',
    ]);
  });

  test('the voltage of an I/O standard comes from its name only', () {
    expect(
      [
        'LVCMOS33',
        'LVCMOS18',
        'SSTL135',
        'DIFF_SSTL15',
        'SSTL18_II',
        'HSTL_I_18',
        'LVDS_25',
        'LVTTL',
        '3.3-V LVTTL',
        '2.5 V',
        'LVDS',
        'MGT',
        '-',
      ].map(harborIoStandardVoltage),
      [
        '3.3 V',
        '1.8 V',
        '1.35 V',
        '1.5 V',
        '1.8 V',
        '1.8 V',
        '2.5 V',
        '3.3 V',
        '3.3 V',
        '2.5 V',
        '',
        '',
        '',
      ],
    );
  });

  test('the title is the display name, or the name', () async {
    expect((await buildDocSoc()).docFacts().title, 'DocSoc');
    Simulator.reset();
    final soc = HarborSoC(
      name: 'stream_v1',
      displayName: 'Stream V1',
      compatible: 'test,stream',
    );
    soc.buildFabric();
    expect(soc.docFacts().title, 'Stream V1');
    expect(soc.docFacts().name, 'stream_v1');
  });

  test('the SPI flash gives its XIP window and partitions', () {
    final flash = buildDocTwoHartSoc().docFacts().devices.firstWhere(
      (d) => d.name == 'flash',
    );
    expect(flash.kind, 'mem');
    expect(flash.sections.map((s) => s.title), ['XIP window', 'Partitions']);
    final rows = Map.fromEntries(
      flash.sections.first.rows.map((r) => MapEntry(r.$1, r.$2)),
    );
    expect(rows['Base'], '0x20000000');
    expect(rows['Size'], '0x1000000 bytes');
    expect(rows['Access'], 'read only');
    expect(rows['SPI clock'], '50 MHz, half of the clk input');
    expect(rows['Read command'], startsWith('0x6b. '));
    expect(rows['Read command'], contains('8 dummy clocks'));
    expect(rows['Read command'], endsWith('the data on four lines.'));
    expect(rows['Read size'], startsWith('16 bytes for each command'));
    expect(rows['Quad enable'], contains('sr2Bit1'));
    expect(rows['Quad enable'], contains('command 0xb with 8 dummy clocks'));
    expect(rows['Erase and program'], 'Through the write port at 0x10004000');
    expect(rows['Quad enable'], contains('When QE is set, it sends no write.'));
    expect(
      rows['Quad enable'],
      contains('When the ID does not match, the register reads differ'),
    );
    expect(
      flash.sections.first.text,
      contains('acks a bus write as a read and discards the write data'),
    );
    expect(
      flash.sections.first.text,
      contains('On a line hit no flash command goes out.'),
    );
    expect(flash.sections.last.rows, [
      ('river-fsbl', 'Offset 0x0, size 0x10000'),
    ]);
  });

  test('the template draws with no package and has a contents outline', () {
    expect(harborTypstTemplate, isNot(contains('@preview')));
    expect(harborTypstTemplate, isNot(contains('#import')));
    expect(
      harborTypstTemplate,
      contains('outline(title: [Contents], depth: 2, indent: auto)'),
    );
  });

  test('the harts are in the facts by hart ID', () {
    final facts = buildDocTwoHartSoc().docFacts();
    expect(facts.harts.map((h) => (h.id, h.isa, h.domain, h.frequency)), [
      (0, 'rv64imac', 'sys', 100000000),
      (1, 'rv64imac', 'sys', 100000000),
    ]);
    expect(facts.masters.map((m) => m.name), ['cpu']);
  });

  test(
    'a bus port on a module with no device tree node is in the map',
    () async {
      final soc = await buildDocSoc(
        extra: (soc) {
          final bare = soc.addSubModule(_BareSlave());
          soc.addPeripheralSlave(
            bare,
            'bus',
            const BusAddressRange(0x20000000, 0x1000),
          );
        },
      );
      final facts = soc.docFacts();
      final row = facts.memoryMap.singleWhere((r) => r.base == 0x20000000);
      expect(row.name, 'bare.bus');
      expect(row.size, 0x1000);
      expect(row.kind, 'dev');
      expect(row.compatible, '-');
      expect(HarborTypstGenerator(facts).generate(), isNotEmpty);
    },
  );

  test('docFacts before the fabric is built throws', () {
    final soc = HarborSoC(name: 'EarlySoc', compatible: 'test,early');
    expect(soc.docFacts, throwsStateError);
  });

  test('pad facts drop the Cyclone IV quotes and give no ice40 standard', () {
    const cyclone = HarborFpgaTarget.cyclone4e(
      pinMap: {'a': 'AB10', 'b': 'AB11 "3.3-V LVTTL"'},
    );
    expect(cyclone.padFacts().map((p) => p.standard), ['2.5 V', '3.3-V LVTTL']);
    const ice = HarborFpgaTarget.ice40(
      device: 'up5k',
      package: 'sg48',
      pinMap: {'a': '34'},
    );
    expect(ice.padFacts().map((p) => p.standard), ['-']);
  });

  group('clock domains', () {
    late HarborDocFacts facts;

    setUpAll(() => facts = buildDocClockSoc().docFacts());

    test('the walk finds the domain of an extra clock port', () {
      final mc = facts.devices.singleWhere((d) => d.name == 'mc0');
      expect(mc.domains, ['sys', 'ddr']);
      expect(mc.fabricCrossed, isFalse);
      expect(mc.crossed, isTrue);
      final uart = facts.devices.singleWhere((d) => d.name == 'uart0');
      expect(uart.domains, ['sys']);
      expect(uart.crossed, isFalse);
      expect(facts.clocks.singleWhere((c) => c.name == 'ddr').devices, ['mc0']);
      expect(
        facts.clocks.singleWhere((c) => c.name == 'sys').devices,
        contains('mc0'),
      );
    });

    test('a domain with only a master lists the master', () {
      expect(facts.masters.single.domains, ['core']);
      expect(facts.clocks.singleWhere((c) => c.name == 'core').devices, [
        'cpu',
      ]);
    });

    test('a hart has its model and the clock of its master', () {
      expect(
        facts.harts.map(
          (h) => (h.id, h.model, h.domain, h.frequency, h.master),
        ),
        [
          (0, 'River RC1.f', 'core', 50000000, 'cpu'),
          (1, 'River RC1.f', 'core', 50000000, 'cpu'),
        ],
      );
    });
  });

  group('two cores on the ports of one module', () {
    late HarborDocFacts facts;

    setUpAll(() => facts = buildDocSnoopSoc().docFacts());

    test('each hart links to its own master port', () {
      expect(facts.masters.map((m) => (m.name, m.hart)), [
        ('dma_snoop.core0_down', 0),
        ('dma_snoop.core1_down', 1),
        ('dma', null),
      ]);
      expect(facts.harts.map((h) => (h.id, h.master, h.domain)), [
        (0, 'dma_snoop.core0_down', 'core'),
        (1, 'dma_snoop.core1_down', 'core'),
      ]);
    });

    test('a PLL net gives its domain, or its PLL output with none', () {
      final dram = facts.devices.singleWhere((d) => d.name == 'dram');
      expect(dram.domains, ['bus', 'ddr', 'ddr3clk_pll.CLKOUT0', 'sys']);
      expect(dram.domains, isNot(contains('PLLE2_ADV')));
      expect(facts.clockNets, {'ddr3clk_pll.CLKOUT0': 333333333});
      expect(facts.clocks.singleWhere((c) => c.name == 'sys').devices, [
        'dram',
      ]);
    });

    test('a master name that matches two ports or none throws', () {
      for (final (name, text) in [
        ('dma_snoop', 'dma_snoop.core0_down, dma_snoop.core1_down'),
        ('snoop', 'names no master'),
      ]) {
        expect(
          () => buildDocSnoopSoc(masters: [name]),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains(text),
            ),
          ),
        );
      }
    });
  });

  group('power-up', () {
    late HarborSoC soc;
    late HarborDocPowerUp p;

    setUp(() {
      soc = buildDocPowerUpSoc();
      p = soc.docFacts().powerUp!;
    });

    test('the board clock, the power-on reset and the reset pin', () {
      expect(p.inputHz, 200000000);
      expect(p.porCycles, HarborSoC.powerOnResetCycles);
      expect(p.porNs, 640);
      expect(p.resetPort, 'reset_n');
      expect(p.hardSyncStages, 2);
    });

    test('each reset source and what it resets', () {
      expect(p.sources.map((s) => (s.name, s.signal)), [
        ('power-on reset', 'porReset'),
        ('reset pin', 'reset_n'),
        ('soft reset', 'reset_ctrl.system_reset'),
        ('watchdog wdt', 'reset_ctrl.wdog_reset'),
      ]);
      final por = p.sources.first;
      expect(
        (por.holdCycles, por.holdClock, por.holdHz),
        (128, 'clk', 200000000),
      );
      final soft = p.sources[2];
      expect(
        (soft.holdCycles, soft.holdClock, soft.holdHz),
        (HarborResetController.holdTimeReset + 1, 'sys', 100000000),
      );
      expect(soft.resets, contains('SW_RST_KEY at 0x10005030'));
      expect(soft.resets, contains('HOLD_TIME + 1 cycles, which is 257'));
      expect(soft.resets, contains('Not the masters on the hard reset: dbg.'));
    });

    test('the domains release in order with the real sync depth', () {
      expect(p.domains.map((d) => d.domain), ['osc', 'sys']);
      final osc = p.domains.first;
      expect(osc.lock, isNull);
      expect(osc.timerCycles, 0);
      expect(osc.syncStages, HarborClockGenerator.resetSyncStages);
      expect(osc.softReset, isTrue);
      // The sys MMCM timer of 131072 clk cycles, 2 sys flops for the hard
      // reset of the controller, 257 sys cycles of soft reset hold, then 2
      // osc flops.
      expect(p.softReleaseNs, closeTo(131072 * 5 + 20 + 2570, 1e-6));
      expect(osc.releaseNs, closeTo(131072 * 5 + 20 + 2570 + 10, 1e-6));
      final sys = p.domains.last;
      expect(sys.timerCycles, HarborClockGenerator.defaultLockTimerCycles);
      expect(sys.timerAfterReset, isFalse);
      expect(sys.syncStages, 2);
      expect(sys.releaseNs, closeTo(131072 * 5 + 20 + 2570 + 20, 1e-6));
      expect(sys.latestNs, isNull);
    });

    test('the masters give their reset and the hart its vector', () {
      final f = soc.docFacts();
      expect(f.masters.map((m) => (m.name, m.hardReset)), [
        ('cpu', false),
        ('dbg', true),
      ]);
      expect(f.harts.single.resetVector, isNull);
      Simulator.reset();
      final seq = buildDocPowerUpSoc(bootSequencer: true).docFacts();
      expect(seq.harts.single.resetVector, 0x80000000);
    });

    test('the hart vector wins, and a conflict with the sequencer throws', () {
      Simulator.reset();
      final own = buildDocPowerUpSoc(cpuResetVector: 0x1000).docFacts();
      expect(own.harts.single.resetVector, 0x1000);
      Simulator.reset();
      final same = buildDocPowerUpSoc(
        bootSequencer: true,
        cpuResetVector: 0x80000000,
      ).docFacts();
      expect(same.harts.single.resetVector, 0x80000000);
      Simulator.reset();
      final clash = buildDocPowerUpSoc(
        bootSequencer: true,
        cpuResetVector: 0x1000,
      );
      expect(
        clash.docFacts,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('0x1000'), contains('0x80000000')),
          ),
        ),
      );
    });

    test('the counts are the widths of the built flops', () async {
      await soc.build();
      int width(String name) => soc.internalSignals
          .firstWhere((s) => s.name == name, orElse: () => throw name)
          .width;
      expect(1 << (width('porCount') - 1), p.porCycles);
      expect(width('oscRstSync'), p.domains.first.syncStages);
      expect(width('sysRstSync'), p.domains.last.syncStages);
      expect(1 << (width('sys_mmcmLockCnt') - 1), p.domains.last.timerCycles);
      final hard = soc.internalSignals
          .where((s) => s.name.startsWith('hardResetSync'))
          .length;
      expect(hard, p.hardSyncStages);
    });

    test('a sim target has a reset port and no PLL wait', () async {
      Simulator.reset();
      final sim = (await buildDocSoc()).docFacts().powerUp!;
      expect(sim.porCycles, 0);
      expect(sim.porNs, 0);
      expect(sim.resetPort, 'reset');
      expect(sim.inputHz, 50000000);
      expect(sim.sources.map((s) => s.name), ['reset port']);
      expect(sim.domains.map((d) => (d.domain, d.lock, d.timerCycles)), [
        ('sys', null, 0),
        ('periph', null, 0),
      ]);
      // Two cycles of each domain clock after the reset port releases.
      expect(sim.domains.map((d) => d.releaseNs), [40, 80]);
      expect(sim.memories, isEmpty);
    });

    test('the doc sections keep their call order', () {
      Simulator.reset();
      final f = buildDocPowerUpSoc(
        sections: const [
          HarborDocSection(title: 'Boot flow', text: 'a'),
          HarborDocSection(title: 'Firmware', text: 'b'),
        ],
      ).docFacts();
      expect(f.sections.map((s) => s.title), ['Boot flow', 'Firmware']);
    });
  });
}

class _BareSlave extends BridgeModule {
  _BareSlave() : super('BareSlave', name: 'bare') {
    final bus =
        addInterface(
              WishboneInterface(
                const WishboneConfig(addressWidth: 32, dataWidth: 32),
              ),
              name: 'bus',
              role: PairRole.consumer,
            ).internalInterface
            as WishboneInterface;
    bus.ack <= Const(0);
    bus.datMiso <= Const(0, width: 32);
  }
}
