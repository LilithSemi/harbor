import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'a bit whose eye holds the zero delay point deskews',
    () async {
      final r = await trainRun(
        hrSetup('hr_s', small: true),
        seed: 21,
        setup: (r) => r.pads!.readSkew[0][3] = 100,
      );
      expectTrained(r);
      await r.finish();
      expect(r.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'a retry starts from zero delays',
    () async {
      var cleared = <String, int>{'not seen': 1};
      var dead = false;
      final r = await trainRun(
        hrSetup('hr_s', small: true),
        seed: 22,
        setup: (r) {
          r.s.onFall(() {
            final a = r.s.dut.output('cal_attempts').value;
            final st = r.s.dut.output('cal_state').value;
            if (!a.isValid || !st.isValid) return;
            // Kill the delay port in the read center step of run 1, after
            // deskew loaded its delays.
            if (a.toInt() == 1 && st.toInt() == Ddr3CalState.center.index) {
              dead = true;
            }
            if (a.toInt() == 2) {
              dead = false;
              if (st.toInt() == Ddr3CalState.gate.index &&
                  cleared.containsKey('not seen')) {
                cleared = benchDelays(r);
              }
            }
            r.dfiBench.dlyDead = dead;
          });
        },
      );
      expect(r.out('cal_attempts'), 2);
      expect(cleared, isEmpty);
      expectTrained(r);
      await r.finish();
      expect(r.errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
