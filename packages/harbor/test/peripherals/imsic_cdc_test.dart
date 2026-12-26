import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/imsic_bench.dart';

// A model of the files of one hart, for xlen 32 and 127 identities.
class _Model {
  final eip = [0, 0];
  final eie = [0, 0];
  final deliv = [0, 0];
  final thr = [0, 0];

  // The words of [isel] for level [l], as a getter and a setter.
  (int Function(), void Function(int))? reg(int l, int isel) {
    if (isel == isDeliv) {
      return (() => deliv[l], (v) => deliv[l] = v & 1);
    }
    if (isel == isThr) return (() => thr[l], (v) => thr[l] = v & 0x7f);
    for (final (base, arr) in [(isEip, eip), (isEie, eie)]) {
      final k = isel - base;
      if (k < 0 || k >= 64) continue;
      if (k >= 4) return (() => 0, (_) {});
      int get() => (arr[l] >> (32 * k)) & 0xffffffff;
      void set(int v) {
        final mask = 0xffffffff << (32 * k);
        var n = (arr[l] & ~mask) | ((v & 0xffffffff) << (32 * k));
        if (k == 0) n &= ~1;
        arr[l] = n;
      }

      return (get, set);
    }
    return null;
  }

  int top(int l) {
    final pe = eip[l] & eie[l];
    if (pe == 0) return 0;
    var id = 0;
    while ((pe >> id) & 1 == 0) {
      id++;
    }
    if (thr[l] != 0 && id >= thr[l]) return 0;
    return id;
  }
}

void main() {
  tearDown(() async => Simulator.reset());

  test(
    'the crossed csr port with a random ready on another clock',
    () async {
      final b = await ImsicBench.start(
        xlen: 32,
        identities: 127,
        sameClock: false,
        corePeriod: 26,
        seed: 7,
      );
      b.readyChance = 0.3;
      // The model holds identities 0 to 63, so isel 0x82 and 0x83 stay out.
      final models = [_Model(), _Model()];
      final rng = Random(11);
      final isels = [isDeliv, isThr, 0x71, 0x80, 0x81, 0xc0, 0xc1, 0xc5];

      // The two harts share one bus driver.
      var busFree = Future<void>.value();
      Future<void> msi(int h, int id, bool machine) {
        final f = busFree.then((_) => b.msi(h, id, machine: machine));
        busFree = f;
        return f;
      }

      Future<void> run(int h) async {
        final m = models[h];
        for (var i = 0; i < 120; i++) {
          final l = rng.nextInt(2);
          final kind = rng.nextInt(10);
          if (kind < 2) {
            final id = 1 + rng.nextInt(63);
            await msi(h, id, l == 1);
            m.eip[l] |= 1 << id;
            continue;
          }
          if (kind < 4) {
            final claim = kind == 3;
            final r = await b.op(
              h,
              claim ? HarborImsicCsrOp.topeiClaim : HarborImsicCsrOp.topeiRead,
              machine: l == 1,
            );
            final id = m.top(l);
            expect(r.illegal, isFalse);
            expect(r.data.toInt(), (id << 16) | id, reason: 'hart $h op $i');
            if (claim && id != 0) m.eip[l] &= ~(1 << id);
            continue;
          }
          final isel = isels[rng.nextInt(isels.length)];
          final op = HarborImsicCsrOp.values[rng.nextInt(4)];
          var v = rng.nextInt(1 << 32);
          if (isel == isThr) v &= 0x3f;
          final r = await b.op(
            h,
            op,
            isel: isel,
            wdata: BigInt.from(v),
            machine: l == 1,
          );
          expect(r.illegal, isFalse);
          final (get, set) = m.reg(l, isel) ?? (() => 0, (int _) {});
          final old = get();
          expect(r.data.toInt(), old, reason: 'hart $h op $i isel $isel');
          switch (op) {
            case HarborImsicCsrOp.write:
              set(v);
            case HarborImsicCsrOp.set:
              set(old | v);
            case HarborImsicCsrOp.clear:
              set(old & ~v);
            default:
          }
        }
      }

      await Future.wait([run(0), run(1)]);
      for (var h = 0; h < 2; h++) {
        for (var l = 0; l < 2; l++) {
          final m = models[h];
          await b.cycles(4);
          final line = (m.deliv[l] == 1 && m.top(l) != 0) ? 1 : 0;
          expect((l == 0 ? b.seip : b.meip) >> h & 1, line);
        }
      }
      expect(b.illegalCount, 0);
      await b.end();
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test(
    'a crossed request waits for the response ready',
    () async {
      final b = await ImsicBench.start(harts: 1, sameClock: false);
      b.csr[0].respReady.inject(0);
      await b.send(
        0,
        HarborImsicCsrOp.write,
        isel: isEie,
        wdata: BigInt.from(6),
      );
      for (var i = 0; i < 20; i++) {
        await b.coreClk.nextPosedge;
      }
      expect(b.dut.output('csr0_resp_valid').value.toInt(), 1);
      // One request at a time is open.
      expect(b.dut.output('csr0_req_ready').value.toInt(), 0);
      expect((await b.response(0)).data, BigInt.zero);
      expect(await b.read(0, isEie), 6);
      await b.end();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  // A one-sided reset at each delay after the request is taken. The op runs
  // in full or not at all, and the port works again after the reset.
  for (final (same, corePeriod) in [(false, 2), (false, 26), (true, 10)]) {
    test('a core reset in the middle of an op, '
        '${same ? 'same clock' : 'core period $corePeriod'}', () async {
      final b = await ImsicBench.start(
        harts: 1,
        sameClock: same,
        corePeriod: corePeriod,
      );
      final c = b.csr[0];
      final ready = b.dut.output('csr0_req_ready');
      final eieAll = (BigInt.one << 64) - BigInt.two;
      var ran = 0;
      var dropped = 0;
      for (var d = 0; d < 10; d++) {
        for (final claim in [false, true]) {
          await b.op(
            0,
            HarborImsicCsrOp.write,
            isel: isEie,
            wdata: BigInt.zero,
          );
          if (claim) {
            await b.op(0, HarborImsicCsrOp.write, isel: isEie, wdata: eieAll);
            await b.msi(0, 5);
          }
          // The core never takes this response.
          c.respReady.inject(0);
          await b.send(
            0,
            claim ? HarborImsicCsrOp.topeiClaim : HarborImsicCsrOp.write,
            isel: isEie,
            wdata: eieAll,
          );
          for (var i = 0; i < d; i++) {
            await b.coreClk.nextPosedge;
          }
          c.coreReset.inject(1);
          for (var i = 0; i < 3; i++) {
            await b.coreClk.nextNegedge;
            expect(ready.value.toInt(), 0, reason: 'ready in core reset');
            await b.coreClk.nextPosedge;
          }
          c.coreReset.inject(0);
          c.respReady.inject(1);
          if (claim) {
            // A claim that the reset cut is skipped or put back.
            expect(await b.read(0, isEip), 1 << 5, reason: 'delay $d');
            expect(await b.topei(0, claim: true), (5 << 16) | 5);
          } else {
            final r = await b.op(0, HarborImsicCsrOp.read, isel: isEie);
            expect(r.illegal, isFalse);
            expect(
              r.data == BigInt.zero || r.data == eieAll,
              isTrue,
              reason: 'half write at delay $d: ${r.data}',
            );
            r.data == BigInt.zero ? dropped++ : ran++;
          }
        }
      }
      // The delays cover both sides of the synchronizer.
      expect(ran, greaterThan(0));
      if (corePeriod == 2) expect(dropped, greaterThan(0));
      // Each core reset found an open request.
      expect(b.dut.output('aborted_csr_count').value.toInt(), 20);
      expect(b.dut.output('put_back_count').value.toInt(), greaterThan(0));
      expect(b.dut.output('csr0_dropped_count').value.toInt(), 0);
      await b.end();
    }, timeout: const Timeout(Duration(minutes: 4)));
  }

  for (final same in [false, true]) {
    test(
      'an IMSIC reset in the middle of an op${same ? ', same clock' : ''}',
      () async {
        final b = await ImsicBench.start(harts: 1, sameClock: same);
        final ready = b.dut.output('csr0_req_ready');
        final eieAll = (BigInt.one << 64) - BigInt.two;
        var illegal = 0;
        var done = 0;
        for (var d = 0; d < 14; d++) {
          await b.op(
            0,
            HarborImsicCsrOp.write,
            isel: isEie,
            wdata: BigInt.zero,
          );
          b.csr[0].respReady.inject(0);
          await b.send(0, HarborImsicCsrOp.write, isel: isEie, wdata: eieAll);
          for (var i = 0; i < d; i++) {
            await b.clk.nextPosedge;
          }
          b.reset.inject(1);
          for (var i = 0; i < 3; i++) {
            await b.clk.nextPosedge;
          }
          b.reset.inject(0);
          final r = await b.response(0);
          if (r.illegal) {
            expect(r.data, BigInt.zero);
            illegal++;
          } else {
            // The op ran before the reset.
            expect(r.data, BigInt.zero);
            done++;
          }
          // The reset cleared the file, and the dropped request did not run.
          expect(await b.read(0, isEie), 0, reason: 'delay $d');
        }
        expect(illegal, greaterThan(0));
        expect(done, greaterThan(0));
        expect(b.dut.output('csr0_dropped_count').value.toInt(), illegal);

        // An idle port is not ready while the IMSIC side is in reset.
        b.reset.inject(1);
        for (var i = 0; i < 4; i++) {
          await b.coreClk.nextPosedge;
        }
        for (var i = 0; i < 6; i++) {
          await b.coreClk.nextNegedge;
          expect(ready.value.toInt(), 0);
          await b.coreClk.nextPosedge;
        }
        b.reset.inject(0);
        expect(await b.read(0, isEie), 0);
        expect(b.illegalCount, 0);
        await b.end();
      },
      timeout: const Timeout(Duration(minutes: 4)),
    );
  }

  // Both resets at each delay after the request is taken. Neither side may
  // wait for ever, and the port works again with an empty file.
  for (final (same, corePeriod) in [(false, 2), (false, 26), (true, 10)]) {
    test('both resets in the middle of an op, '
        '${same ? 'same clock' : 'core period $corePeriod'}', () async {
      final b = await ImsicBench.start(
        harts: 1,
        sameClock: same,
        corePeriod: corePeriod,
      );
      final c = b.csr[0];
      final eieAll = (BigInt.one << 64) - BigInt.two;
      for (var d = 0; d < 10; d++) {
        for (final claim in [false, true]) {
          if (claim) {
            await b.op(0, HarborImsicCsrOp.write, isel: isEie, wdata: eieAll);
            await b.msi(0, 5);
          }
          c.respReady.inject(0);
          await b.send(
            0,
            claim ? HarborImsicCsrOp.topeiClaim : HarborImsicCsrOp.write,
            isel: isEie,
            wdata: eieAll,
          );
          for (var i = 0; i < d; i++) {
            await b.coreClk.nextPosedge;
          }
          b.reset.inject(1);
          c.coreReset.inject(1);
          for (var i = 0; i < 4; i++) {
            await b.clk.nextPosedge;
            await b.coreClk.nextPosedge;
          }
          b.reset.inject(0);
          c.coreReset.inject(0);
          c.respReady.inject(1);
          final r = await b.op(0, HarborImsicCsrOp.read, isel: isEie);
          expect(r.illegal, isFalse, reason: 'delay $d claim $claim');
          expect(r.data, BigInt.zero, reason: 'delay $d claim $claim');
          expect(await b.read(0, isEip), 0, reason: 'delay $d claim $claim');
        }
      }
      await b.end();
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
}
