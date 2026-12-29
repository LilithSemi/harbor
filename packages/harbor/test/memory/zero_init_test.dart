import 'package:harbor/src/memory/zero_init.dart';
import 'package:test/test.dart';

void main() {
  final loop = RegExp(r'for \(int i = (\d+); i < (\d+); i\+\+\) mem\[i\]');

  test('depth 4096 splits into loops of at most 1024 words', () {
    final spans = loop
        .allMatches(harborZeroInitLoops(4096))
        .map((m) => (int.parse(m[1]!), int.parse(m[2]!)))
        .toList();
    expect(spans, [(0, 1024), (1024, 2048), (2048, 3072), (3072, 4096)]);
  });

  test('a depth that is not a multiple of 1024 covers every word', () {
    final spans = loop
        .allMatches(harborZeroInitLoops(2500))
        .map((m) => (int.parse(m[1]!), int.parse(m[2]!)))
        .toList();
    expect(spans, [(0, 1024), (1024, 2048), (2048, 2500)]);
  });

  test('depth 512 emits one loop', () {
    expect(
      harborZeroInitLoops(512),
      "    for (int i = 0; i < 512; i++) mem[i] = '0;\n",
    );
  });

  test('prefix and indent apply to every loop', () {
    final sv = harborZeroInitLoops(2048, indent: '  ', prefix: 'initial ');
    expect(
      sv.split('\n').where((l) => l.startsWith("  initial for")).length,
      2,
    );
  });
}
