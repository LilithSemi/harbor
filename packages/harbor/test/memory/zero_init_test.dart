import 'package:harbor/src/memory/zero_init.dart';
import 'package:test/test.dart';

void main() {
  final loop = RegExp(
    r'for \(int i = 0; i < (\d+); i\+\+\) mem\[(?:(\d+) \+ )?i\]',
  );

  List<(int, int)> spans(String sv) => loop.allMatches(sv).map((m) {
    final lo = int.parse(m[2] ?? '0');
    return (lo, lo + int.parse(m[1]!));
  }).toList();

  test('depth 4096 splits into loops of at most 1024 words', () {
    expect(spans(harborZeroInitLoops(4096)), [
      (0, 1024),
      (1024, 2048),
      (2048, 3072),
      (3072, 4096),
    ]);
  });

  test('every loop variable stays under the Yosys limit of 4000', () {
    final sv = harborZeroInitLoops(65536);
    final bounds = RegExp(r'i < (\d+);').allMatches(sv);
    expect(bounds, isNotEmpty);
    for (final m in bounds) {
      expect(int.parse(m[1]!), lessThanOrEqualTo(1024));
    }
    expect(spans(sv).last, (64512, 65536));
  });

  test('a depth that is not a multiple of 1024 covers every word', () {
    expect(spans(harborZeroInitLoops(2500)), [
      (0, 1024),
      (1024, 2048),
      (2048, 2500),
    ]);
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
