import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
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
    expect(facts.clocks.where((c) => c.primary), hasLength(1));
    expect(facts.clocks.firstWhere((c) => c.name == 'sys').devices, [
      'clint',
      'plic',
      'uart0',
      'ram',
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
}
