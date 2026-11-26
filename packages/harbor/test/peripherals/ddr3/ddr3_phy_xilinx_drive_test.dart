import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_waist_driver.dart';

Ddr3CoreSetup _arty(
  String name, {
  int slip = 0,
  bool widen = false,
  int dqs = 0,
}) => Ddr3CoreSetup(
  name,
  config: const HarborDdrConfig.artyS7(),
  perBitRead: true,
  xilinx: Ddr3PhyXilinxConfig(
    bank: Ddr3XilinxBank.hr,
    tCkPs: 3000,
    maxRoundTripPs: 2000,
    writePhase: true,
    writeDriveSlip: slip,
    writeDriveWiden: widen,
    dqsBeatSlip: dqs,
  ),
);

/// First and last cycle with lane 0 DQ T low, for the T flop input and the
/// T1 pin, over one write burst.
Future<(int, int, int, int)> _window(Ddr3CoreSetup t) async {
  final r = await Ddr3CoreRun.start(t);
  final src = <int>[];
  final pin = <int>[];
  var n = 0;
  r.s.onRise(() {
    n++;
    final s = r.s.dut.output('sim_dq_t_src').value;
    final p = r.s.dut.output('sim_dq_t').value;
    if (s.isValid && s.toInt() & 1 == 0) src.add(n);
    if (p.isValid && p.toInt() & 1 == 0) pin.add(n);
  });
  r.req[0].send(
    Burst(
      id: 0,
      write: true,
      addr: 0x40,
      len: 0,
      size: 2,
      burst: 1,
      data: [0x12345678],
      strb: [0xF],
    ),
  );
  await waitUntil(r.s, () => r.req[0].writeResp.isNotEmpty, limit: 4000);
  await r.s.cycles(20);
  await endAndReset();
  return (src.first, src.last, pin.first, pin.last);
}

void main() {
  tearDown(() async => endAndReset());

  test(
    'writeDriveSlip and writeDriveWiden move the T1 window',
    () async {
      final base = await _window(_arty('drv0'));
      // The pin drives a cycle before the flop input asks, and stops on
      // time.
      final start = base.$3 - base.$1;
      final end = base.$4 - base.$2;
      expect(end - start, 1);
      for (final slip in [-1, 1]) {
        final w = await _window(_arty('drv${slip + 1}', slip: slip));
        expect(w.$3 - w.$1, start + slip, reason: 'start, slip $slip');
        expect(w.$4 - w.$2, end + slip, reason: 'end, slip $slip');
      }
      final wide = await _window(_arty('drvw', widen: true));
      expect(wide.$3 - wide.$1, start - 1, reason: 'one cycle early');
      expect(wide.$4 - wide.$2, end + 1, reason: 'one cycle late');
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test('the turnaround gaps grow with the drive', () {
    const base = Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: 3000,
      maxRoundTripPs: 2000,
    );
    Ddr3PhyXilinxConfig cfg({int slip = 0, bool widen = false}) =>
        Ddr3PhyXilinxConfig(
          bank: Ddr3XilinxBank.hr,
          tCkPs: 3000,
          maxRoundTripPs: 2000,
          writeDriveSlip: slip,
          writeDriveWiden: widen,
        );
    int rw(Ddr3PhyXilinxConfig p) => Ddr3PhyXilinx.rdWrGapSlots(p, p.gateTaps);
    int wr(Ddr3PhyXilinxConfig p) => Ddr3PhyXilinx.wrRdGapSlots(p, p.gateTaps);
    expect(rw(cfg(widen: true)), rw(base) + 4);
    expect(wr(cfg(widen: true)), wr(base) + 4);
    expect(rw(cfg(slip: -1)), rw(base) + 4);
    expect(wr(cfg(slip: -1)), wr(base));
    expect(wr(cfg(slip: 1)), wr(base) + 4);
    expect(rw(cfg(slip: 1)), rw(base));
  });

  test(
    'dqsBeatSlip moves only DQS by one tCK',
    () async {
      /// First beat with DQS high and first cycle with lane 0 DQ data.
      Future<(int, int)> first(int dqs) async {
        final r = await Ddr3CoreRun.start(_arty('dqs${dqs + 2}', dqs: dqs));
        int? qBeat;
        int? dCycle;
        var n = 0;
        r.s.onRise(() {
          n++;
          final q = r.s.dut.output('sim_dqs_d').value;
          final d = r.s.dut.output('sim_dq_d').value;
          if (qBeat == null && q.isValid && q.toInt() & 0xFF != 0) {
            final v = q.toInt() & 0xFF;
            qBeat = 8 * n + (v & -v).bitLength - 1;
          }
          if (dCycle == null &&
              d.isValid &&
              d.getRange(0, 64).toBigInt() != BigInt.zero)
            dCycle = n;
        });
        r.req[0].send(
          Burst(
            id: 0,
            write: true,
            addr: 0x40,
            len: 0,
            size: 2,
            burst: 1,
            data: [0x12345678],
            strb: [0xF],
          ),
        );
        await waitUntil(r.s, () => r.req[0].writeResp.isNotEmpty, limit: 4000);
        await r.s.cycles(20);
        await endAndReset();
        return (qBeat!, dCycle!);
      }

      final base = await first(0);
      for (final dqs in [-2, 2]) {
        final w = await first(dqs);
        expect(w.$1 - base.$1, dqs, reason: 'DQS moves $dqs beats');
        expect(w.$2, base.$2, reason: 'DQ stays');
      }
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
