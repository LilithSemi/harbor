import 'dart:math';

import 'package:harbor_formal/harbor_formal.dart';
import 'package:rohd/rohd.dart';

/// The limits of the health tests of NIST SP 800-90B, 4.4, for samples of one
/// bit.
class HarborNoiseLimits {
  /// This number of equal samples in a row is a failure.
  final int repetition;
  final int window;

  /// This number of samples equal to the first one of a window is a failure.
  final int proportion;

  const HarborNoiseLimits({
    required this.repetition,
    required this.window,
    required this.proportion,
  });

  /// The limits for a source with [entropy] bits in each sample. A good source
  /// fails a test with a probability of 2^-[alarm].
  factory HarborNoiseLimits.of({
    double entropy = 1 / 8,
    int window = 1024,
    int alarm = 20,
  }) => HarborNoiseLimits(
    repetition: 1 + (alarm / entropy).ceil(),
    window: window,
    proportion: 1 + _critical(window, pow(2, -entropy).toDouble(), alarm),
  );

  /// The lowest k for which more than k of [n] samples have the likely value
  /// [p] with a probability of 2^-[alarm] or less.
  static int _critical(int n, double p, int alarm) {
    final limit = pow(2, -alarm);
    var term = pow(p, n).toDouble();
    var above = 0.0;
    var k = n;
    while (above + term <= limit) {
      above += term;
      term *= k / (n - k + 1) * (1 - p) / p;
      k--;
    }
    return k;
  }
}

/// The two health tests for one noise source of one bit.
///
/// `failed` stays high until a reset. `done` is high after a full window with no
/// failure. A low `enable` starts the tests again and keeps `failed`.
class HarborNoiseHealth extends Module {
  Logic get failed => output('failed');
  Logic get done => output('done');

  HarborNoiseHealth({
    required Logic clk,
    required Logic reset,
    required Logic enable,
    required Logic valid,
    required Logic sample,
    required HarborNoiseLimits limits,
    super.name = 'health',
  }) : super(
         definitionName:
             'HarborNoiseHealth_${limits.repetition}_${limits.window}'
             '_${limits.proportion}',
       ) {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    enable = addInput('enable', enable);
    valid = addInput('valid', valid);
    sample = addInput('sample', sample);

    final last = Logic(name: 'last');
    final run = Logic(name: 'run', width: limits.repetition.bitLength);
    final position = Logic(name: 'position', width: limits.window.bitLength);
    final first = Logic(name: 'first');
    final alike = Logic(name: 'alike', width: limits.window.bitLength);
    final failed = Logic(name: 'has_failed');
    final done = Logic(name: 'is_done');

    final repeats = (run.neq(0) & sample.eq(last)).named('repeats');
    final newRun = mux<Logic>(
      repeats,
      run + 1,
      Const(1, width: run.width),
    ).named('new_run');
    final starts = position.eq(0).named('starts_window');
    final newAlike = mux<Logic>(
      starts,
      Const(1, width: alike.width),
      alike + sample.eq(first).zeroExtend(alike.width),
    ).named('new_alike');
    final ends = position.eq(limits.window - 1).named('ends_window');
    final fails =
        (enable &
                valid &
                (newRun.gte(limits.repetition) |
                    newAlike.gte(limits.proportion)))
            .named('fails');

    Sequential(clk, reset: reset, [
      If(fails, then: [failed < 1]),
      If.block([
        Iff(~enable, [run < 0, position < 0, done < 0]),
        // The counters are not needed after a failure.
        ElseIf(valid & ~failed & ~fails, [
          last < sample,
          run < newRun,
          If(starts, then: [first < sample]),
          alike < newAlike,
          position <
              mux<Logic>(ends, Const(0, width: position.width), position + 1),
          If(ends, then: [done < 1]),
        ]),
      ]),
    ]);
    addOutput('failed') <= failed;
    addOutput('done') <= done & ~failed;

    if (HarborFormal.enabled) {
      HarborNoiseHealthChecker(
        clk,
        reset,
        limits: limits,
        enable: enable,
        valid: valid,
        sample: sample,
        last: last,
        run: run,
        position: position,
        first: first,
        alike: alike,
        failed: failed,
        done: output('done'),
      );
    }
  }
}

/// Checks a [HarborNoiseHealth] against counters of its own.
class HarborNoiseHealthChecker extends FormalChecker {
  HarborNoiseHealthChecker(
    super.clk,
    super.reset, {
    required HarborNoiseLimits limits,
    required Logic enable,
    required Logic valid,
    required Logic sample,
    required Logic last,
    required Logic run,
    required Logic position,
    required Logic first,
    required Logic alike,
    required Logic failed,
    required Logic done,
    super.name = 'noise_health_check',
  }) : super(definitionName: 'HarborNoiseHealthChecker') {
    enable = probe(enable, 'enable');
    valid = probe(valid, 'valid');
    sample = probe(sample, 'sample');
    last = probe(last, 'last');
    run = probe(run, 'run');
    position = probe(position, 'position');
    first = probe(first, 'first');
    alike = probe(alike, 'alike');
    failed = probe(failed, 'failed');
    done = probe(done, 'done');

    Logic given(Logic when, Logic then) => ~when | then;
    Logic before(Logic when) => pastValid & past(when);
    final width = limits.window.bitLength + 1;
    Logic wide(Logic value) => value.zeroExtend(width);
    Logic zero() => Const(0, width: width);

    // The number of zeros and of ones since the last change, and in the window.
    final takes = (enable & valid & ~failed).named('takes');
    List<Logic> count(String name, Logic Function(int bit) clears) => [
      for (final bit in [0, 1])
        () {
          final all = Logic(name: '${name}_$bit', width: width);
          final base = mux<Logic>(clears(bit), zero(), all);
          final adds = sample.eq(bit).zeroExtend(width);
          all <=
              flop(
                clk,
                mux<Logic>(enable, mux<Logic>(takes, base + adds, all), zero()),
                reset: reset,
              );
          return all;
        }(),
    ];
    final row = count('row', (bit) => sample.neq(bit));
    final total = Logic(name: 'total', width: width);
    final window = count('window', (_) => total.eq(limits.window));
    total <= window[0] + window[1];
    final rowIsLong =
        (row[0].gte(limits.repetition) | row[1].gte(limits.repetition)).named(
          'row_is_long',
        );
    final firstSample = Logic(name: 'first_sample');
    firstSample <=
        flop(
          clk,
          sample,
          en: takes & (total.eq(0) | total.eq(limits.window)),
          reset: reset,
        );
    final like = mux<Logic>(firstSample, window[1], window[0]);
    final isBiased = (total.neq(0) & like.gte(limits.proportion)).named(
      'is_biased',
    );

    final atReset = ~pastValid;
    assertAlways(
      given(rowIsLong & before(takes), failed),
      'a_long_row_is_a_failure',
    );
    assertAlways(
      given(isBiased & before(takes), failed),
      'a_biased_window_is_a_failure',
    );
    assertAlways(
      given(failed, before(failed) | rowIsLong | isBiased),
      'a_good_source_does_not_fail',
    );
    assertAlways(given(before(failed), failed), 'a_failure_stays');
    assertAlways(atReset | ~done | ~failed, 'no_done_with_a_failure');
    final samples = Logic(name: 'samples', width: width);
    samples <=
        flop(
          clk,
          mux<Logic>(
            enable,
            mux<Logic>(takes & samples.lt(limits.window), samples + 1, samples),
            zero(),
          ),
          reset: reset,
        );
    assertAlways(
      given(~failed, done.eq(samples.eq(limits.window))),
      'done_after_a_full_window',
    );

    // These join the counters, so that the induction holds.
    assertAlways(
      given(~failed, ~rowIsLong & ~isBiased),
      'the_counts_are_below_the_limits',
    );
    assertAlways(
      given(
        ~failed,
        wide(run).eq(row[0] | row[1]) &
            (row[0].eq(0) | row[1].eq(0)) &
            given(run.neq(0), last.eq(row[1].neq(0))),
      ),
      'run_is_the_row',
    );
    assertAlways(
      given(
        ~failed,
        mux<Logic>(
              total.eq(limits.window),
              position.eq(0),
              wide(position).eq(total),
            ) &
            total.lte(limits.window) &
            (total.eq(0) | (wide(alike).eq(like) & first.eq(firstSample))) &
            samples.lte(limits.window) &
            window[0].lte(limits.window) &
            window[1].lte(limits.window) &
            given(samples.lt(limits.window), samples.eq(total)) &
            given(samples.eq(limits.window), total.neq(0)),
      ),
      'the_window_is_the_same',
    );
    cover(rowIsLong & failed, 'a_long_row');
    cover(isBiased & ~rowIsLong & failed, 'a_biased_window');
    cover(done, 'done');
    cover(done & ~enable, 'a_stop_after_done');
  }
}
