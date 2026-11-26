import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_phy_xilinx_bench.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

Ddr3CoreSetup _arty(String name, {bool ones = false}) => Ddr3CoreSetup(
  name,
  config: const HarborDdrConfig.artyS7(),
  perBitRead: true,
  capPads: true,
  pads: const Ddr3PadParams(),
  train: Ddr3TrainConfig(forceWritePattern: ones),
  xilinx: Ddr3PhyXilinxConfig(
    bank: Ddr3XilinxBank.hr,
    tCkPs: 3000,
    maxRoundTripPs: 2000,
    writePhase: true,
  ),
);

Future<Ddr3CoreRun> _train(Ddr3CoreSetup t) => trainRun(
  t,
  seed: 1,
  setup: (r) => (r.bench as Ddr3XilinxPinBench).hrLaneBeats = [1, 0],
);

BigInt _big(Ddr3CoreRun r, String n) => r.s.dut.output(n).value.toBigInt();

int _bits(BigInt v, int lo, int n) =>
    (v >> lo & ((BigInt.one << n) - BigInt.one)).toInt();

/// The 16 DFI beats of the two captured cycles, oldest first.
List<int> _dfiBeats(BigInt v) => [
  for (var cy = 0; cy < 2; cy++)
    for (var b = 0; b < 8; b++) _bits(v, cy * 128 + b * 16, 16),
];

/// The 16 OSERDESE2 beats of lane [l] over the two captured cycles.
List<int> _laneBeats(BigInt v, int l) => [
  for (var cy = 0; cy < 2; cy++)
    for (var j = 0; j < 8; j++) _bits(v, cy * 128 + l * 64 + j * 8, 8),
];

/// Where the 8 beats of [want] start in [got], or -1.
int _find(List<int> got, List<int> want) {
  for (var o = 0; o + want.length <= got.length; o++) {
    var ok = true;
    for (var j = 0; j < want.length; j++) {
      if (got[o + j] != want[j]) ok = false;
    }
    if (ok) return o;
  }
  return -1;
}

void main() {
  tearDown(() async => endAndReset());

  test(
    'the first write burst and the first array read show at the PHY',
    () async {
      final r = await _train(_arty('cap_pat'));
      expect(r.high('cal_done'), isTrue);
      final pat = [
        for (var b = 0; b < 8; b++) Ddr3Train.patternWord(b, 16).toInt(),
      ];
      final en = r.out('phy_dbg_wr_en');
      final dfi = _dfiBeats(_big(r, 'phy_dbg_wr_data'));
      final dq = _big(r, 'phy_dbg_dq_d');
      final rd = _big(r, 'phy_dbg_rd_q');
      final slot = _find(dfi, pat);
      print(
        'cap: rd width ${r.s.dut.output('phy_dbg_rd_q').width} wr_en ${en.toRadixString(2)} dfi slot $slot '
        'dq ${dq.toRadixString(16)} rd ${rd.toRadixString(16)}',
      );
      expect(en, isNot(0));
      expect(slot, 2 * (en & -en).bitLength - 2, reason: 'slot of wr_en');
      for (var l = 0; l < 2; l++) {
        final o = _find(_laneBeats(dq, l), [
          for (final w in pat) w >> 8 * l & 0xFF,
        ]);
        expect(o, greaterThanOrEqualTo(0), reason: 'lane $l at the OSERDESE2');
      }
      expect(rd, isNot(BigInt.zero), reason: 'the read words hold data');
      await r.finish();
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'forceWritePattern writes all ones and the first read gets them',
    () async {
      final r = await _train(_arty('cap_ones', ones: true));
      final en = r.out('phy_dbg_wr_en');
      final dfi = _dfiBeats(_big(r, 'phy_dbg_wr_data'));
      final dq = _big(r, 'phy_dbg_dq_d');
      final word = _big(r, 'cal_wlane_word');
      print(
        'ones: done ${r.high('cal_done')} fail ${r.high('cal_failed')} '
        'dq ${dq.toRadixString(16)} word ${word.toRadixString(16)}',
      );
      expect(r.high('cal_done'), isTrue);
      expect(_find(dfi, List.filled(8, 0xFFFF)), greaterThanOrEqualTo(0));
      expect(en, isNot(0));
      for (var l = 0; l < 2; l++) {
        expect(_find(_laneBeats(dq, l), List.filled(8, 0xFF)), isNot(-1));
      }
      // Each DQ pin reads ones in the raw words. The first read comes before
      // the write is trained, so it can miss beats of the burst.
      final rd = _big(r, 'phy_dbg_rd_q');
      final words = r.s.dut.output('phy_dbg_rd_q').width ~/ 128;
      for (var pin = 0; pin < 16; pin++) {
        var n = 0;
        for (var w = 0; w < words; w++) {
          n += _bits(
            rd,
            w * 128 + pin * 8,
            8,
          ).toRadixString(2).replaceAll('0', '').length;
        }
        expect(n, greaterThan(0), reason: 'DQ $pin');
      }
      await r.finish();
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
