import 'dart:async';
import 'dart:math';

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_phy_xilinx_ref.dart';

class PhyCase {
  final String name;
  final HarborDdrConfig cfg;
  final Ddr3PhyXilinxConfig p;

  const PhyCase(this.name, this.cfg, this.p);
}

const phyCases = <PhyCase>[
  PhyCase(
    'Arty hw',
    HarborDdrConfig.artyS7(),
    Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: 3000,
      maxRoundTripPs: 2000,
      fixedWriteShift: true,
    ),
  ),
  PhyCase(
    'Arty rt',
    HarborDdrConfig.artyS7(),
    Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: 3000,
      maxRoundTripPs: 2000,
    ),
  ),
  PhyCase(
    'AX7203',
    HarborDdrConfig.ax7203(),
    Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hr,
      tCkPs: 2500,
      fixedWriteShift: true,
    ),
  ),
  PhyCase(
    'AX7203 read slack 1',
    HarborDdrConfig.ax7203(),
    Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hr, tCkPs: 2500, readSlack: 1),
  ),
  PhyCase(
    'KC705',
    HarborDdrConfig.kc705(),
    Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hp,
      tCkPs: 2500,
      maxRoundTripPs: 3500,
    ),
  ),
];

Ddr3PhyXilinx buildPhy(PhyCase t, {Logic? clk}) {
  final c = Ddr3PhyXilinx.dfiFor(t.cfg, t.p);
  return Ddr3PhyXilinx(
    clk ?? Logic(),
    Logic(),
    dfi: Ddr3Dfi(c),
    config: t.p,
    standIn: true,
  );
}

Map<String, Logic> signalsOf(Module m) => {
  for (final s in m.signals)
    if (s.naming != Naming.unnamed) s.name: s,
};

void main() {
  tearDown(Simulator.reset);

  for (final t in phyCases) {
    test(
      'read capture math of ${t.name} equals the RTL',
      () async {
        final m = buildPhy(t);
        await m.build();
        final sig = signalsOf(m);
        final c = m.dfiConfig;
        final ref = XilinxRef(t.p, c);
        final rng = Random(3);
        final ranks = c.ranks;
        final lanes = c.lanes;
        var checked = 0;
        for (var g = 0; g < c.gateTaps; g++) {
          for (var dqs = 0; dqs < 32; dqs++) {
            final rank = rng.nextInt(ranks);
            final lane = rng.nextInt(lanes);
            final i = rank * lanes + lane;
            if (ranks > 1) sig['dly_rank_q']!.put(rank);
            sig['dly_lane_q']!.put(lane);
            sig['sh_gate_$i']!.put(g);
            sig['sh_rd_dqs_$i']!.put(dqs);
            final dq = [
              for (var b = 0; b < 8; b++)
                rng.nextInt(3) == 0
                    ? [0, 31, dqs][rng.nextInt(3)]
                    : rng.nextInt(32),
            ];
            for (var b = 0; b < 8; b++) {
              sig['sh_rd_dq_${i * 8 + b}']!.put(dq[b]);
            }
            final why = 'gate $g dqs $dqs dq $dq';
            expect(
              sig['ru_coarse']!.value.toInt(),
              ref.coarseOfGate(g),
              reason: why,
            );
            expect(
              sig['ru_fine']!.value.toInt(),
              ref.fineOfGate(g),
              reason: why,
            );
            for (var b = 0; b < 8; b++) {
              expect(
                sig['ru_code_$b']!.value.toInt(),
                ref.ruCode(g, dqs, dq[b]),
                reason: '$why bit $b',
              );
            }
            // The IDELAYE2 counts of the rank in effect.
            final rr = rng.nextInt(ranks);
            if (ranks > 1) sig['rd_rank']!.put(rr);
            final fine = ref.fineOfGate(g);
            for (var l = 0; l < lanes; l++) {
              final j = rr * lanes + l;
              final d = l == lane && rr == rank ? dqs : rng.nextInt(32);
              sig['sh_rd_dqs_$j']!.put(d);
              sig['rd_fine_$j']!.put(fine);
              expect(
                sig['idly_dqs_cnt_$l']!.value.toInt(),
                ref.idlyDqsCnt(fine),
              );
              for (var b = 0; b < 8; b++) {
                final q = rng.nextInt(32);
                sig['sh_rd_dq_${j * 8 + b}']!.put(q);
                expect(
                  sig['idly_dq_cnt_$l$b']!.value.toInt(),
                  ref.idlyDqCnt(d, q),
                  reason: 'lane $l bit $b',
                );
              }
            }
            checked++;
          }
        }
        print(
          '${t.name}: $checked read samples, shMax ${ref.shMax}, '
          'exMin ${ref.exMin} exMax ${ref.exMax}',
        );
      },
      timeout: const Timeout(Duration(minutes: 10)),
    );

    test(
      'delay request math of ${t.name} equals the RTL',
      () async {
        final m = buildPhy(t);
        await m.build();
        final sig = signalsOf(m);
        final c = m.dfiConfig;
        final ref = XilinxRef(t.p, c);
        final rng = Random(5);
        final dw = c.delayWidth;
        void both(String shadow, int width, int max) {
          for (
            var old = 0;
            old <= max;
            old += old < 3 || old > max - 3 ? 1 : 7
          ) {
            for (var op = 0; op < 3; op++) {
              for (final val in [
                ...List.generate(70, (i) => i),
                max - 1,
                max,
                max + 1,
                (1 << dw) - 1,
                rng.nextInt(1 << dw),
              ].where((v) => v < 1 << dw)) {
                m.input('dfi_dly_op').put(op);
                m.input('dfi_dly_value').put(val);
                sig['${shadow}_old']!.put(old);
                expect(
                  sig['${shadow}_next']!.value.toInt(),
                  ref.next(old, op, val, width, max),
                  reason: '$shadow old $old op $op val $val',
                );
              }
            }
          }
        }

        both('sh_rd_dqs', 5, 31);
        both('sh_rd_dq', 5, 31);
        both('sh_gate', _bits(c.gateTaps), c.gateTaps - 1);
        if (t.p.hasOdelay) {
          both('sh_wr_dqs', 6, 63);
          both('sh_wr_dq', 6, 63);
        }
        if (!t.p.fixedWriteShift) {
          for (var old = 0; old < 8; old++) {
            for (var op = 0; op < 3; op++) {
              for (var val = 0; val < 1 << dw; val++) {
                m.input('dfi_dly_op').put(op);
                m.input('dfi_dly_value').put(val);
                sig['sh_wr_lat_old']!.put(old);
                expect(
                  sig['sh_wr_lat_next']!.value.toInt(),
                  ref.nextLat(old, op, val),
                  reason: 'lat old $old op $op val $val',
                );
              }
            }
          }
        }
      },
      timeout: const Timeout(Duration(minutes: 10)),
    );

    if (!t.p.fixedWriteShift) {
      test(
        'registered write shift of ${t.name} equals the RTL',
        () async {
          final clk = SimpleClockGenerator(10).clk;
          final m = buildPhy(t, clk: clk);
          for (final input in m.inputs.values) {
            final src = input.srcConnection;
            if (input.name != 'clk' &&
                src != null &&
                src.srcConnections.isEmpty) {
              src.put(0);
            }
          }
          await m.build();
          Simulator.setMaxSimTime(100000000);
          unawaited(Simulator.run());
          final sig = signalsOf(m);
          final c = m.dfiConfig;
          final ref = XilinxRef(t.p, c);
          final hp = t.p.hasOdelay;
          final rng = Random(13);
          void set(String n, int v) {
            final l = sig[n]!;
            l.inject(
              LogicValue.ofBigInt(BigInt.from(v).toUnsigned(l.width), l.width),
            );
          }

          for (var dqs = 0; dqs < (hp ? 64 : 1); dqs++) {
            for (var lat = -4; lat < 4; lat++) {
              final i = rng.nextInt(c.ranks * c.lanes);
              await clk.nextNegedge;
              if (hp) set('sh_wr_dqs_$i', dqs);
              set('sh_wr_lat_$i', lat & 7);
              await clk.nextNegedge;
              final want = ref.shiftSum(lat, hp ? ref.coarseOfDqs(dqs) : 0);
              expect(
                sig['shift_$i']!.value.toInt(),
                want,
                reason: 'dqs $dqs lat $lat',
              );
              expect(sig['shift_oh_$i']!.value.toInt(), 1 << want);
            }
          }
          await Simulator.endSimulation();
        },
        timeout: const Timeout(Duration(minutes: 10)),
      );
    }

    if (t.p.hasOdelay || !t.p.fixedWriteShift) {
      test(
        'write shift and ODELAY math of ${t.name} equal the RTL',
        () async {
          final m = buildPhy(t);
          await m.build();
          final sig = signalsOf(m);
          final c = m.dfiConfig;
          final ref = XilinxRef(t.p, c);
          final rng = Random(9);
          final ranks = c.ranks;
          final lanes = c.lanes;
          final hp = t.p.hasOdelay;
          var checked = 0;
          for (var dqs = 0; dqs < 64; dqs++) {
            for (var lat = -4; lat < 4; lat++) {
              final rank = rng.nextInt(ranks);
              final lane = rng.nextInt(lanes);
              final i = rank * lanes + lane;
              if (hp) sig['sh_wr_dqs_$i']!.put(dqs);
              sig['sh_wr_lat_$i']!.put(lat & 7);
              final cc = hp ? ref.coarseOfDqs(dqs) : 0;
              if (hp) {
                expect(sig['coarse_$i']!.value.toInt(), cc, reason: 'dqs $dqs');
              }
              expect(
                sig['shift_sum_$i']!.value.toInt() & 63,
                (2 * c.wrdataLead + 2 * lat + cc) & 63,
                reason: 'dqs $dqs lat $lat',
              );
              if (!hp) continue;
              if (ranks > 1) sig['w_arank_$lane']!.put(rank);
              final dq = [for (var b = 0; b < 9; b++) rng.nextInt(64)];
              for (var b = 0; b < 9; b++) {
                sig['sh_wr_dq_${i * 9 + b}']!.put(dq[b]);
              }
              expect(
                sig['odly_dqs_cnt_$lane']!.value.toInt(),
                ref.odlyDqs(dqs),
                reason: 'dqs $dqs',
              );
              for (var b = 0; b < 8; b++) {
                expect(
                  sig['odly_dq_cnt_$lane$b']!.value.toInt(),
                  ref.odlyDq(dqs, dq[b]),
                  reason: 'dqs $dqs dq ${dq[b]} bit $b',
                );
              }
              expect(
                sig['odly_dm_$lane']!.value.toInt(),
                ref.odlyDq(dqs, dq[8]),
                reason: 'dqs $dqs dm ${dq[8]}',
              );
              checked++;
            }
          }
          print('${t.name}: $checked write samples');
        },
        timeout: const Timeout(Duration(minutes: 10)),
      );
    }
  }
}

int _bits(int n) => n <= 2 ? 1 : (n - 1).bitLength;
