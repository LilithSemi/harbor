import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_device_core.dart';
import 'ddr3_pad_model.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test('the arty s7 odt option sets Rtt_Nom and the board name', () {
    final off = HarborDdr3Board.artyS7(odt: Ddr3Rtt.off);
    final on = HarborDdr3Board.artyS7(odt: Ddr3Rtt.rzq6);
    expect(HarborDdr3Board.artyS7().rttNom, Ddr3Rtt.rzq4);
    expect(off.rttNom, Ddr3Rtt.off);
    expect(on.rttNom, Ddr3Rtt.rzq6);
    expect(on.tag, isNot(off.tag));
  });

  for (final k in HarborDdr3Scheduler.values) {
    test('${k.name}: Arty hw with Rtt_Nom RZQ/6 drives ODT for each write '
        'burst', () async {
      // The sim setup comes from the board factory.
      final b = HarborDdr3Board.artyS7(odt: Ddr3Rtt.rzq6, scheduler: k);
      final setup = Ddr3CoreSetup(
        'arty_odt_${k.name}',
        config: b.config,
        waistBits: 64,
        idWidth: 2,
        rttNom: b.rttNom,
        rttWr: b.rttWr,
        perBitRead: true,
        capPads: true,
        pads: const Ddr3PadParams(),
        train: b.train,
        xilinx: b.xilinx,
        scheduler: b.scheduler,
      );
      final r = await trainRun(setup, seed: 1);
      expect(r.high('cal_done'), isTrue);
      expect(r.high('cal_failed'), isFalse);
      final ctrl = (r.s.dut as Ddr3CoreTop).ctrl;
      var odtCycles = 0;
      r.s.onRise(() {
        final v = ctrl.output('dfi_odt').value;
        if (v.isValid && v.toInt() != 0) odtCycles++;
      });
      final wr0 = r.opCounts()[Ddr3Op.wr] ?? 0;
      await r.drive(trainTraffic(r, 40));
      await r.finish();
      final wrs = (r.opCounts()[Ddr3Op.wr] ?? 0) - wr0;
      print('arty odt ${k.name}: $wrs WR, ODT high $odtCycles cycles');
      // The device model checks ODT high from WR + 1 through the burst
      // (ODTLon = CWL - 2), ODTH8, and ODT low around each read burst.
      expect(r.errors, isEmpty);
      expect(wrs, greaterThan(0));
      expect(odtCycles, greaterThan(wrs));
    }, timeout: const Timeout(Duration(minutes: 30)));
  }
}
