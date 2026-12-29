import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import '../util/soc_fixtures.dart';

void main() {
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

  test('the facts follow the SoC', () async {
    final soc = await buildDocSoc();
    final facts = soc.docFacts();
    expect(
      facts.devices.map((d) => d.name),
      containsAll(['uart0', 'gpio0', 'clint', 'plic']),
    );
    final uart = facts.devices.firstWhere((d) => d.name == 'uart0');
    expect(uart.irqs, isNotEmpty);
    expect(uart.svd.first.registers, isNotNull);
    expect(
      facts.memoryMap.map((r) => r.base).toList(),
      [...facts.memoryMap.map((r) => r.base)]..sort(),
    );
    expect(
      facts.interrupts.where((i) => i.device == 'uart0').single.line,
      uart.irqs.single,
    );
    expect(facts.clocks.where((c) => c.primary), hasLength(1));
  });
}
