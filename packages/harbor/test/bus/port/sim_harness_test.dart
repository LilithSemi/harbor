@Timeout(Duration(seconds: 60))
library;

import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import 'port_harness.dart';

class _Top extends BridgeModule {
  _Top() : super('SimHarnessTop', name: 'top') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('fail', PortDirection.input);
    final c = FormalChecker(input('clk'), input('reset'), name: 'chk');
    c.assertAlways(~c.probe(input('fail'), 'fail'), 'no_fail');
  }
}

// Drives fail high at falling edge [at], counted from the first edge after
// reset.
Sim _sim(int at, {void Function()? onFall}) {
  final s = Sim(_Top());
  var falls = 0;
  s.onFall(() {
    falls++;
    if (falls == at) s.set('fail', 1);
    if (falls == at) onFall?.call();
  });
  return s;
}

final _violation = isA<FormalViolation>().having(
  (v) => v.name,
  'name',
  'no_fail',
);

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('a violation before the last awaited edge fails cycles', () async {
    final s = _sim(2);
    await s.start();
    await expectLater(s.cycles(3), throwsA(_violation));
  });

  test('an error in the last tick before stop fails the test', () async {
    final errors = <Object>[];
    final s = _sim(
      2,
      onFall: () =>
          Simulator.throwException(Exception('last tick'), StackTrace.current),
    );
    final done = Completer<void>();
    runZonedGuarded(() async {
      try {
        await s.start();
        await s.cycles(1);
        await s.stop();
      } catch (e) {
        errors.add(e);
      }
      done.complete();
    }, (e, _) => errors.add(e));
    await done.future;
    expect(errors, isNotEmpty);
    expect(errors.map((e) => '$e'), everyElement('Exception: last tick'));
  });

  test('a tracked completer gets the violation', () async {
    final s = _sim(2);
    await s.start();
    final done = s.track(Completer<void>());
    await expectLater(done.future, throwsA(_violation));
  });

  test('a violation with nothing waiting is uncaught', () async {
    final errors = <Object>[];
    final s = _sim(2);
    await runZonedGuarded(s.start, (e, _) => errors.add(e));
    await Simulator.simulationEnded;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(errors, [_violation]);
  });

  test('stop throws an error that a background wait caught', () async {
    final s = _sim(2);
    await s.start();
    unawaited(s.cycles(10).catchError((Object _) {}));
    await Simulator.simulationEnded;
    await expectLater(s.stop(), throwsA(_violation));
  });

  test('a clean stop does not throw', () async {
    final s = _sim(1000);
    await s.start();
    await s.cycles(4);
    await s.stop();
  });
}
