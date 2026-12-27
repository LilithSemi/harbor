import 'package:harbor_formal/harbor_formal.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'bench.dart';

class _Guarded extends Module {
  _Guarded(Logic valid, Logic ready, Logic data, {required bool hook})
    : super(name: 'guarded', definitionName: 'Guarded') {
    final clk = addInput('clk', SimpleClockGenerator(10).clk);
    final reset = addInput('reset', Logic());
    valid = addInput('valid', valid);
    ready = addInput('ready', ready);
    data = addInput('data', data, width: data.width);
    final q = flop(clk, data, reset: reset, en: valid & ready);
    addOutput('q', width: data.width) <= q;
    if (hook && HarborFormal.enabled) {
      HandshakeChecker(
        clk,
        reset,
        valid: valid,
        ready: ready,
        payload: [data],
        prefix: 'in_',
      );
    }
  }
}

Bench _one(void Function(FormalChecker f, Logic a) add) =>
    Bench({'a': 1}, (clk, reset, ins) {
      final f = FormalChecker(clk, reset);
      add(f, f.probe(ins['a']!, 'a'));
      return f;
    });

void main() {
  tearDown(Simulator.reset);

  group('assertAlways', () {
    test('a high signal passes', () async {
      final b = _one((f, a) => f.assertAlways(a, 'a_high'));
      await runSteps(b, stream(8, {'a': 1}));
    });

    test('a low signal throws at its cycle', () async {
      final b = _one((f, a) => f.assertAlways(a, 'a_high'));
      expect(
        runSteps(
          b,
          stream(
            8,
            {'a': 1},
            {
              5: {'a': 0},
            },
          ),
        ),
        violation('a_high', 5),
      );
    });

    test('reset hides a low signal', () async {
      final b = _one((f, a) => f.assertAlways(a, 'a_high'));
      await runSteps(
        b,
        stream(
          6,
          {'a': 1},
          {
            1: {'a': 0},
          },
        ),
      );
    });

    test('an X value throws', () async {
      final b = _one((f, a) => f.assertAlways(a, 'a_high'));
      expect(runSteps(b, stream(4, {})), violation('a_high', 2));
    });

    test('a name twice throws', () {
      expect(
        () => _one((f, a) {
          f.assertAlways(a, 'x');
          f.assertAlways(a, 'x');
        }),
        throwsArgumentError,
      );
    });
  });

  test('assume throws like an assertion', () async {
    final b = _one((f, a) => f.assume(a, 'a_assumed'));
    expect(
      runSteps(
        b,
        stream(
          6,
          {'a': 1},
          {
            3: {'a': 0},
          },
        ),
      ),
      throwsA(
        isA<FormalViolation>()
            .having((v) => v.kind, 'kind', FormalKind.assumption)
            .having((v) => v.cycle, 'cycle', 3),
      ),
    );
  });

  test('cover counts hits out of reset', () async {
    final b = _one((f, a) => f.cover(a, 'a_seen'));
    await runSteps(
      b,
      stream(
        8,
        {'a': 0},
        {
          0: {'a': 1},
          3: {'a': 1},
          6: {'a': 1},
        },
      ),
    );
    expect(b.checker.coverHits, {'a_seen': 2});
  });

  group('past', () {
    Bench bench(int n) => Bench({'a': 4, 'b': 4}, (clk, reset, ins) {
      final f = FormalChecker(clk, reset);
      final a = f.probe(ins['a']!, 'a');
      final b = f.probe(ins['b']!, 'b');
      f.assertAlways(f.past(a, n).eq(b), 'b_is_past_a');
      return f;
    });
    List<Map<String, int>> delayed(int n, {int? breakAt}) => [
      for (var i = 0; i < 10; i++)
        {'a': i, 'b': i == breakAt ? 15 : (i - n) & 0xf},
    ];

    test('n of 1 and 2 follow the signal', () async {
      await runSteps(bench(1), delayed(1));
      await Simulator.reset();
      await runSteps(bench(2), delayed(2));
    });

    test('a wrong value throws at its cycle', () async {
      expect(
        runSteps(bench(2), delayed(2, breakAt: 6)),
        violation('b_is_past_a', 6),
      );
    });

    test('n below 1 throws', () {
      expect(
        () => Bench({'a': 1}, (clk, reset, ins) {
          final f = FormalChecker(clk, reset);
          f.past(f.probe(ins['a']!, 'a'), 0);
          return f;
        }),
        throwsArgumentError,
      );
    });
  });

  group('stable', () {
    Bench bench() => Bench({'a': 4}, (clk, reset, ins) {
      final f = FormalChecker(clk, reset);
      f.assertAlways(f.stable(f.probe(ins['a']!, 'a')), 'a_stable');
      return f;
    });

    test('a held value passes', () async {
      await runSteps(bench(), stream(8, {'a': 9}));
    });

    test('a change throws at its cycle', () async {
      expect(
        runSteps(bench(), [
          for (var i = 0; i < 8; i++) {'a': i < 4 ? 9 : 3},
        ]),
        violation('a_stable', 4),
      );
    });
  });

  group('oneHot', () {
    Bench bench() => Bench({'a': 4}, (clk, reset, ins) {
      final f = FormalChecker(clk, reset);
      f.assertAlways(f.oneHot(f.probe(ins['a']!, 'a')), 'a_one_hot');
      return f;
    });

    test('each one hot value passes', () async {
      await runSteps(bench(), [
        for (var i = 0; i < 8; i++) {'a': 1 << (i % 4)},
      ]);
    });

    for (final bad in [0, 3, 15]) {
      test('$bad throws', () async {
        expect(
          runSteps(
            bench(),
            stream(
              6,
              {'a': 2},
              {
                4: {'a': bad},
              },
            ),
          ),
          violation('a_one_hot', 4),
        );
      });
    }
  });

  group('SystemVerilog', () {
    test('each property is an ifdef FORMAL block', () async {
      final b = Bench({'a': 1, 'b': 1}, (clk, reset, ins) {
        final f = FormalChecker(clk, reset);
        final a = f.probe(ins['a']!, 'a');
        final c = f.probe(ins['b']!, 'b');
        f.assertAlways(a, 'a_high');
        f.assume(c, 'b_high');
        f.cover(a & c, 'both');
        return f;
      });
      await b.build();
      final sv = svOf(b);
      for (final (kind, label, cond) in [
        ('assert', 'a_high', 'a'),
        ('assume', 'b_high', 'b'),
        ('cover', 'both', '(a & b)'),
      ]) {
        expect(
          sv,
          contains(
            '`ifdef FORMAL\n'
            '// $label\n'
            'always @(posedge clk) if (!reset) $kind ($cond);\n'
            '`endif',
          ),
        );
      }
      expect(sv, contains('module HarborFormalChecker ('));
      expect(sv, isNot(contains('module HarborFormalProperty')));
      expect(sv, contains('`ifdef FORMAL\ninitial assume (reset);\n`endif'));
      expect(sv, contains('past_valid'));
    });

    test('a disabled checker leaves the RTL byte for byte', () async {
      Future<String> sv({required bool hook}) async {
        final m = _Guarded(Logic(), Logic(), Logic(width: 8), hook: hook);
        await m.build();
        return svOf(m);
      }

      expect(HarborFormal.enabled, isFalse);
      final plain = await sv(hook: false);
      expect(await sv(hook: true), plain);
      expect(plain, isNot(contains('FORMAL')));
      HarborFormal.enabled = true;
      try {
        final checked = await sv(hook: true);
        expect(checked, contains('`ifdef FORMAL'));
        expect(checked, contains('// in_valid_held'));
        expect(checked, contains('// in_payload_stable'));
      } finally {
        HarborFormal.enabled = false;
      }
    });
  });
}
