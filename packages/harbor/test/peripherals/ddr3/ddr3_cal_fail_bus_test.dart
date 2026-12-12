import 'package:harbor/src/peripherals/ddr3/ddr3_compact.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_device_core.dart';
import 'ddr3_train_bench.dart';
import 'ddr3_waist_driver.dart';

Burst _rd(int addr) =>
    Burst(id: 0, write: false, addr: addr, len: 1, size: 2, burst: 1);

Burst _wr(int addr, int v) => Burst(
  id: 0,
  write: true,
  addr: addr,
  len: 1,
  size: 2,
  burst: 1,
  data: [v, v + 1],
  strb: [0xf, 0xf],
);

void main() {
  tearDown(() async => endAndReset());

  for (final k in HarborDdr3Scheduler.values) {
    test('${k.name}: after a failed calibration every access is an error '
        'and sends no command', () async {
      final r = await Ddr3CoreRun.start(
        hrSetup(
          'calfail_${k.name}',
          small: true,
          scheduler: k,
          train: const Ddr3TrainConfig(maxAttempts: 1),
        ),
        seed: 11,
        // The gate of lane 1 never opens.
        setup: (r) => r.pads!.gateCenter[0][1] = 200,
      );
      // Requests sent before calibration ends wait for the release.
      final w = r.req[0];
      w.send(_rd(0x40));
      w.send(_wr(0x80, 0x1234));
      await waitUntil(
        r.s,
        () => r.high('cal_failed') || r.high('cal_done'),
        limit: 400000,
      );
      expect(r.high('cal_failed'), isTrue);
      final failedAt = r.bench.cycle;
      expect(
        Ddr3CalFail.values[r.out('cal_fail_code')],
        isNot(Ddr3CalFail.none),
      );
      await r.s.cycles(80);
      // Requests sent after the release.
      for (var i = 0; i < 6; i++) {
        w.send(_wr(0x100 + 16 * i, i));
        w.send(_rd(0x100 + 16 * i));
      }
      await waitUntil(
        r.s,
        () =>
            w.readResp.where((x) => x.length == 2).length == 7 &&
            w.writeResp.length == 7,
        limit: 4000,
      );
      final cmds = [
        for (final (slot, c) in r.bench.commands)
          if (slot ~/ r.t.ratio >= failedAt &&
              (c.op == Ddr3Op.act ||
                  c.op == Ddr3Op.rd ||
                  c.op == Ddr3Op.wr ||
                  c.op == Ddr3Op.rda ||
                  c.op == Ddr3Op.wra))
            c,
      ];
      final reads = w.readResp.where((x) => x.isNotEmpty).toList();
      expect(reads, hasLength(7));
      for (final b in reads) {
        for (final beat in b) {
          expect(beat.$3, 1, reason: 'read beat without RDATA_ERR');
          expect(beat.$2, 0);
        }
      }
      expect(w.writeResp, hasLength(7));
      for (final b in w.writeResp) {
        expect(b.$2, 1, reason: 'write without WRESP_ERR');
      }
      expect(cmds, isEmpty, reason: 'DRAM commands after the failure');
      // Status is the training result, not an address error.
      expect(r.out('sched_err_cause') >> 5 & 1, 0);
      await r.finish();
    }, timeout: const Timeout(Duration(minutes: 20)));
  }
}
