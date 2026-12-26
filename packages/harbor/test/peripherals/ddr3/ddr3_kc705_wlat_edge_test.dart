@Tags(['slow'])
library;

import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import 'ddr3_kc705_wlat_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('both lanes one tCK late: the first attempt keeps step 0 and fails, '
      'the second moves the chain by +1', () async {
    final r = await wlatRun(
      'kc705_wlat_edge',
      wlatBoardTrain,
      flyByPs: wlatEdgeFlyByPs,
      // With no per bit write skew the writes need no wcenter or dmCheck,
      // which keeps the three attempts short. The stress pass, which
      // rejects the wrong chain, stays.
      pads: const Ddr3PadParams(
        tckOffIsolatedOk: true,
        writeBitPs: 0,
        dmSkewPs: 0,
      ),
      skip: const {Ddr3CalState.wcenter, Ddr3CalState.dmCheck},
    );
    expect(r.out('cal_attempts'), greaterThanOrEqualTo(2));
    await expectWlatRight(r, want: const [1, 1]);
  }, timeout: const Timeout(Duration(minutes: 58)));
}
