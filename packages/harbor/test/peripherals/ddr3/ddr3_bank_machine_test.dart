import 'package:harbor/src/peripherals/ddr3/ddr3_bank_machine.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_refresh.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(() async => Simulator.reset());

  group('bank machine', () {
    late Logic clk, reset;
    late Map<String, Logic> i;
    late Ddr3BankMachine b;

    Future<void> build(int cap) async {
      clk = SimpleClockGenerator(10).clk;
      reset = Logic();
      i = {
        for (final n in [
          'enq_valid',
          'enq_write',
          'cas_grant',
          'act_grant',
          'pre_grant',
          'want_write',
        ])
          n: Logic(name: n),
        'enq_row': Logic(width: 14),
        'act_grant_row': Logic(width: 14),
        'enq_col': Logic(width: 7),
        'enq_tag': Logic(width: 4),
        'age_cap': Logic(width: 10),
      };
      Logic k(int v) => Const(v, width: Ddr3BankMachine.kWidth);
      b = Ddr3BankMachine(
        clk,
        reset,
        enqValid: i['enq_valid']!,
        enqWrite: i['enq_write']!,
        enqRow: i['enq_row']!,
        enqCol: i['enq_col']!,
        enqTag: i['enq_tag']!,
        casGrant: i['cas_grant']!,
        actGrant: i['act_grant']!,
        actGrantRow: i['act_grant_row']!,
        preGrant: i['pre_grant']!,
        wantWrite: i['want_write']!,
        ageCap: i['age_cap']!,
        kRcd: k(1),
        kRas: k(2),
        kRc: k(3),
        kRp: k(1),
        kRtp: k(0),
        kWrPre: k(2),
        depth: 4,
        rowWidth: 14,
        colWidth: 7,
        tagWidth: 4,
      );
      await b.build();
      for (final l in i.values) {
        l.inject(0);
      }
      i['age_cap']!.inject(cap);
      reset.inject(1);
      Simulator.setMaxSimTime(100000);
      unawaitedRun();
      await clk.nextPosedge;
      await clk.nextPosedge;
      reset.inject(0);
    }

    Future<void> cycle([Map<String, int> drive = const {}]) async {
      drive.forEach((n, v) => i[n]!.inject(v));
      await clk.nextPosedge;
      for (final n in drive.keys) {
        if (n.endsWith('grant') || n == 'enq_valid') i[n]!.inject(0);
      }
    }

    bool hi(Logic l) => l.value == LogicValue.one;

    Future<void> enq(int row, int col, {bool write = false}) async {
      await clk.nextNegedge;
      for (var n = 0; n < 8 && !hi(b.enqReady); n++) {
        await cycle();
        await clk.nextNegedge;
      }
      expect(hi(b.enqReady), isTrue);
      await cycle({
        'enq_valid': 1,
        'enq_row': row,
        'enq_col': col,
        'enq_write': write ? 1 : 0,
        'enq_tag': col & 15,
      });
    }

    test('row hits go before an older miss until the age cap', () async {
      await build(12);
      // Offers are registered. As in the scheduler, a CAS grant comes one
      // cycle after the pick of its offer, and no grant comes in the two
      // cycles after it.
      Future<void> settle() async {
        await cycle();
        await clk.nextNegedge;
      }

      await enq(5, 0);
      await settle();
      await settle();
      expect(hi(b.actValid), isTrue);
      expect(b.actRow.value.toInt(), 5);
      await cycle({'act_grant': 1, 'act_grant_row': b.actRow.value.toInt()});
      await enq(9, 1); // miss, older than the next hits
      await enq(5, 2);
      await enq(5, 3);
      final issued = <int>[];
      var preAt = -1;
      for (var n = 0; n < 60 && preAt < 0; n++) {
        await clk.nextNegedge;
        if (hi(b.casValid)) {
          issued.add(b.casCol.value.toInt());
          await cycle();
          await cycle({'cas_grant': 1});
          if (b.count.value.toInt() < 3) await enq(5, 4 + n % 3);
          await cycle();
        } else if (hi(b.preValid)) {
          preAt = n;
          expect(hi(b.urgent), isTrue);
          await cycle({'pre_grant': 1});
          await cycle();
        } else {
          await cycle();
        }
      }
      expect(issued.first, 0);
      expect(issued.skip(1).take(2), [2, 3]);
      expect(preAt, greaterThan(0));
      for (var n = 0; n < 20; n++) {
        await clk.nextNegedge;
        if (hi(b.actValid)) break;
        await cycle();
      }
      expect(b.actRow.value.toInt(), 9);
      await Simulator.endSimulation();
    });

    test('a CAS grant one cycle after its pick is issued once', () async {
      await build(1023);
      await enq(5, 2);
      for (var n = 0; n < 8 && !hi(b.actValid); n++) {
        await cycle();
        await clk.nextNegedge;
      }
      await cycle({'act_grant': 1, 'act_grant_row': 5});
      for (var n = 0; n < 8 && !hi(b.casValid); n++) {
        await cycle();
        await clk.nextNegedge;
      }
      expect(hi(b.casValid), isTrue);
      expect(b.casCol.value.toInt(), 2);
      // The pick cycle, then the grant, which takes the offer picked.
      await cycle();
      await cycle({'cas_grant': 1});
      await clk.nextNegedge;
      expect(b.casTagGranted.value.toInt(), 2);
      expect(b.count.value.toInt(), 0);
      for (var n = 0; n < 4; n++) {
        await cycle();
        await clk.nextNegedge;
        expect(hi(b.casValid), isFalse);
      }
      await Simulator.endSimulation();
    });

    test('a read and a write to one address never wait together', () async {
      await build(1023);
      await enq(3, 7, write: true);
      await enq(3, 7);
      // The read waits in the input register while the write is queued.
      for (var n = 0; n < 4; n++) {
        await cycle();
      }
      await clk.nextNegedge;
      expect(b.count.value.toInt(), 2);
      expect(hi(b.enqReady), isFalse);
      await Simulator.endSimulation();
    });
  });

  test('refresh debt counts tREFI and forces at 8', () async {
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic();
    final enable = Logic();
    final done = Logic(width: 1);
    final r = Ddr3Refresh(
      clk,
      reset,
      enable: enable,
      tRefi: Const(40, width: 13),
      refDone: done,
      zqDone: Const(0, width: 1),
      ranks: 1,
      ratio: 4,
      zqPeriod: 25,
    );
    await r.build();
    reset.inject(1);
    enable.inject(0);
    done.inject(0);
    Simulator.setMaxSimTime(100000);
    unawaitedRun();
    await clk.nextPosedge;
    reset.inject(0);
    enable.inject(1);
    final wants = <int>[];
    for (var n = 0; n < 95; n++) {
      await clk.nextPosedge;
      wants.add(r.debt.value.toInt());
    }
    expect(wants[8], 0);
    expect(wants[9], 1);
    expect(wants.last, 9);
    expect(r.refForce.value.toInt(), 1);
    expect(r.zqWant.value.toInt(), 1);
    await clk.nextNegedge;
    done.inject(1);
    await clk.nextPosedge;
    await clk.nextNegedge;
    done.inject(0);
    expect(r.debt.value.toInt(), 8);
    await Simulator.endSimulation();
  });
}

void unawaitedRun() {
  Simulator.run();
}
