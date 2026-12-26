import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/imsic_bench.dart';

const _op = HarborImsicCsrOp.values;
final _all64 = (BigInt.one << 64) - BigInt.one;

int _top(int id) => (id << 16) | id;

Logic _signal(Module m, String name) =>
    m.signals.singleWhere((s) => s.name == name);

void main() {
  tearDown(() async => Simulator.reset());

  test(
    'seteipnum le and be set the bit, bad identities are counted',
    () async {
      final b = await ImsicBench.start(harts: 3);
      await b.msi(0, 5);
      await b.msi(1, 40, be: true);
      await b.msi(2, 62);
      expect(await b.read(0, isEip), 1 << 5);
      expect(await b.read(1, isEip), 1 << 40);
      expect(await b.read(2, isEip), 1 << 62);
      expect(await b.read(0, isEip, machine: true), 0);
      expect(b.ignored, 0);

      await b.msi(0, 0);
      await b.msi(0, 64);
      await b.msi(0, 0x10003);
      // An le value on the be register is a large identity.
      await b.bus.write(b.page(0) + 4, 5);
      expect(b.ignored, 4);
      expect(await b.read(0, isEip), 1 << 5);

      // Not counted: other words, part words and pages with no file.
      await b.bus.write(b.page(0) + 8, 7);
      await b.bus.write(b.page(0), 7, sel: 0x1);
      await b.bus.write(b.page(3), 7);
      await b.bus.write(b.page(3), 0);
      expect(await b.read(0, isEip), 1 << 5);
      expect(b.ignored, 4);

      expect(await b.bus.read(b.page(0)), 0);
      expect(await b.bus.read(b.page(0) + 4), 0);
      expect(await b.bus.read(b.page(1) + 0x10), 0);

      await b.msi(0, 7, machine: true);
      expect(await b.read(0, isEip, machine: true), 1 << 7);
      expect(await b.read(0, isEip), 1 << 5);
      await b.end();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'eip, eie, eidelivery and eithreshold return the old value',
    () async {
      final b = await ImsicBench.start();
      expect(await b.write(0, isEie, 0x0f), 0);
      expect(await b.write(0, isEie, 0xf0, kind: HarborImsicCsrOp.set), 0x0e);
      expect(await b.write(0, isEie, 0x3c, kind: HarborImsicCsrOp.clear), 0xfe);
      expect(await b.read(0, isEie), 0xc2);

      expect(await b.write(0, isEip, 0x6, kind: HarborImsicCsrOp.set), 0);
      expect(await b.write(0, isEip, 0x2, kind: HarborImsicCsrOp.clear), 6);
      expect(await b.write(0, isEip, 0x31), 4);
      expect(await b.read(0, isEip), 0x30);

      // AIA 3.8.1: only 0 and 1 are legal.
      expect(await b.write(0, isDeliv, 1), 0);
      expect(await b.write(0, isDeliv, 0x40000000), 1);
      expect(await b.read(0, isDeliv), 0);
      expect(await b.write(0, isDeliv, 3, kind: HarborImsicCsrOp.set), 0);
      expect(await b.read(0, isDeliv), 1);

      expect(await b.write(0, isThr, 0xffff), 0);
      expect(await b.write(0, isThr, 5), 63);
      expect(await b.read(0, isThr), 5);

      // Past the identities and the reserved registers: 0, no trap.
      expect(await b.write(0, isEip + 2, 0xff), 0);
      expect(await b.read(0, isEip + 2), 0);
      expect(await b.write(0, isEie + 62, 0xff), 0);
      expect(await b.read(0, isEie + 62), 0);
      for (final isel in [0x71, 0x73, 0x7f]) {
        final r = await b.op(
          0,
          HarborImsicCsrOp.write,
          isel: isel,
          wdata: BigInt.from(9),
        );
        expect(r.illegal, isFalse);
        expect(await b.read(0, isel), 0);
      }

      // The machine file and the other hart are separate.
      expect(await b.read(0, isEie, machine: true), 0);
      expect(await b.read(1, isEie), 0);
      await b.write(1, isEie, 0x100, machine: true);
      expect(await b.read(1, isEie, machine: true), 0x100);
      expect(await b.read(0, isEie), 0xc2);
      expect(b.illegalCount, 0);
      await b.end();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'topei order, threshold and eidelivery',
    () async {
      final b = await ImsicBench.start();
      await b.op(0, HarborImsicCsrOp.write, isel: isEie, wdata: _all64);
      expect(await b.topei(0), 0);
      await b.msi(0, 10);
      await b.msi(0, 20);
      await b.msi(0, 3);
      expect(await b.topei(0), _top(3));
      expect(b.seip, 0);

      await b.write(0, isThr, 3);
      expect(await b.topei(0), 0);
      await b.write(0, isThr, 4);
      expect(await b.topei(0), _top(3));
      await b.write(0, isThr, 0);

      await b.write(0, isDeliv, 1);
      await b.cycles(2);
      expect(b.seip, 1);
      await b.write(0, isDeliv, 0);
      await b.cycles(2);
      expect(b.seip, 0);
      expect(await b.topei(0), _top(3));
      await b.write(0, isDeliv, 1);

      // A disabled identity does not count.
      await b.write(0, isEie, 1 << 3, kind: HarborImsicCsrOp.clear);
      expect(await b.topei(0), _top(10));
      await b.write(0, isEie, 1 << 3, kind: HarborImsicCsrOp.set);

      expect(await b.topei(0, claim: true), _top(3));
      expect(await b.topei(0, claim: true), _top(10));
      await b.write(0, isThr, 20);
      expect(await b.topei(0, claim: true), 0);
      expect(await b.read(0, isEip), 1 << 20);
      await b.write(0, isThr, 0);
      expect(await b.topei(0, claim: true), _top(20));
      expect(await b.topei(0), 0);
      await b.cycles(2);
      expect(b.seip, 0);
      expect(await b.read(0, isEip), 0);
      await b.end();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'a claim keeps a seteipnum of the same cycle',
    () async {
      final b = await ImsicBench.start();
      final claim = _signal(b.dut, 'csr0_claim');
      final set = _signal(b.dut, 's_seteipnum_wr');
      var both = 0;
      b.clk.negedge.listen((_) {
        if (claim.value.toBool() && set.value.toBool()) both++;
      });
      await b.op(0, HarborImsicCsrOp.write, isel: isEie, wdata: _all64);
      await b.msi(0, 5);

      Future<int> claimWith(int id) async {
        final ready = b.dut.output('csr0_req_ready');
        do {
          await b.clk.nextPosedge;
        } while (!ready.value.toBool());
        b.request(0, HarborImsicCsrOp.topeiClaim);
        // The request is taken at this edge, accepted at the next one, and
        // runs in the cycle after that.
        await b.clk.nextPosedge;
        b.csr[0].valid.inject(0);
        await b.clk.nextPosedge;
        final msi = b.msi(0, id);
        final r = await b.response(0);
        await msi;
        return r.data.toInt();
      }

      expect(await claimWith(5), _top(5));
      expect(both, 1);
      expect(await b.read(0, isEip), 1 << 5);

      expect(await claimWith(9), _top(5));
      expect(both, 2);
      expect(await b.read(0, isEip), 1 << 9);
      await b.end();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'seip and meip follow their own files',
    () async {
      final b = await ImsicBench.start();
      for (var h = 0; h < 2; h++) {
        for (final m in [false, true]) {
          await b.op(
            h,
            HarborImsicCsrOp.write,
            isel: isEie,
            wdata: _all64,
            machine: m,
          );
          await b.write(h, isDeliv, 1, machine: m);
        }
      }
      await b.msi(1, 8, machine: true);
      await b.cycles(2);
      expect(b.meip, 2);
      expect(b.seip, 0);
      await b.msi(0, 9);
      await b.cycles(2);
      expect(b.seip, 1);
      expect(b.meip, 2);
      expect(await b.topei(0, machine: true), 0);
      expect(await b.topei(1), 0);
      expect(await b.topei(1, machine: true, claim: true), _top(8));
      await b.cycles(2);
      expect(b.meip, 0);
      expect(b.seip, 1);
      expect(await b.topei(0, claim: true), _top(9));
      await b.cycles(2);
      expect(b.seip, 0);
      await b.end();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'xlen 64 has no odd eip and eie registers',
    () async {
      final b = await ImsicBench.start(harts: 1, identities: 127);
      for (final isel in [0x81, 0xbf, 0xc1, 0xff]) {
        final r = await b.op(0, HarborImsicCsrOp.read, isel: isel);
        expect(r.illegal, isTrue, reason: 'isel 0x${isel.toRadixString(16)}');
        expect(r.data, BigInt.zero);
      }
      expect(b.illegalCount, 4);
      await b.msi(0, 100);
      expect(await b.read(0, 0x82), 1 << 36);
      await b.end();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'xlen 32 has odd eip and eie registers',
    () async {
      final b = await ImsicBench.start(harts: 1, xlen: 32);
      await b.msi(0, 40);
      expect(await b.read(0, 0x81), 1 << 8);
      expect(await b.read(0, 0x80), 0);
      expect(await b.write(0, 0xc1, 0xffffffff), 0);
      expect(await b.read(0, 0xc1), 0xffffffff);
      expect(await b.read(0, 0xc0), 0);
      // eip2 is past identity 63.
      expect(await b.read(0, 0x82), 0);
      expect(await b.topei(0), _top(40));
      expect(b.illegalCount, 0);
      await b.end();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test('illegal isel, op and level', () async {
    final b = await ImsicBench.start(
      harts: 1,
      levels: HarborImsicLevels.supervisor,
    );
    Future<bool> illegal(
      HarborImsicCsrOp op, {
      int isel = isEie,
      bool machine = false,
      int code = -1,
    }) async => (await b.op(
      0,
      op,
      isel: isel,
      wdata: BigInt.one << 4,
      machine: machine,
      opCode: code,
    )).illegal;

    expect(await illegal(_op[1], isel: 0x6f), isTrue);
    expect(await illegal(_op[0], isel: 0x00), isTrue);
    expect(await illegal(_op[0], isel: 0x30), isTrue);
    expect(await illegal(_op[0], code: 6), isTrue);
    expect(await illegal(_op[0], code: 7), isTrue);
    expect(await illegal(_op[1], machine: true), isTrue);
    expect(await illegal(_op[4], machine: true), isTrue);
    expect(await illegal(_op[5], machine: true), isTrue);
    expect(b.illegalCount, 8);
    expect(await b.read(0, isEie), 0);
    // topei ignores isel.
    expect(await illegal(_op[4], isel: 0), isFalse);
    expect(await illegal(_op[2]), isFalse);
    expect(await b.read(0, isEie), 0x10);
    expect(b.illegalCount, 8);
    await b.end();
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final (ids, latency) in [(63, 0), (255, 0), (2047, 1)]) {
    test(
      '$ids identities: topei latency $latency',
      () async {
        final b = await ImsicBench.start(harts: 1, identities: ids);
        expect(b.dut.topeiLatency, latency);
        final hi = ids - 1;
        final lo = ids ~/ 2;
        for (final id in [hi, lo]) {
          await b.write(
            0,
            isEie + 2 * (id ~/ 64),
            1 << (id % 64),
            kind: HarborImsicCsrOp.set,
          );
        }
        await b.write(0, isDeliv, 1);
        final set = _signal(b.dut, 's_seteipnum_wr');
        var cycle = 0;
        int? setAt;
        int? seipAt;
        b.clk.negedge.listen((_) {
          cycle++;
          if (setAt == null && set.value.toBool()) setAt = cycle;
          if (seipAt == null && b.seip == 1) seipAt = cycle;
        });
        await b.msi(0, hi);
        await b.cycles(4);
        expect(seipAt! - setAt!, 2 + latency);
        expect(await b.topei(0), _top(hi));
        await b.msi(0, lo);
        expect(await b.topei(0, claim: true), _top(lo));
        expect(await b.topei(0, claim: true), _top(hi));
        expect(await b.topei(0), 0);
        await b.msi(0, ids + 1);
        expect(b.ignored, 1);
        await b.end();
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }

  test('axi4 fabric', () async {
    final b = await ImsicBench.start(kind: HarborFabricKind.axi4);
    await b.msi(1, 33);
    await b.msi(0, 2, machine: true, be: true);
    await b.msi(0, 0);
    expect(await b.bus.read(b.page(1)), 0);
    expect(await b.read(1, isEip), 1 << 33);
    expect(await b.read(0, isEip, machine: true), 1 << 2);
    expect(b.ignored, 1);
    await b.end();
  }, timeout: const Timeout(Duration(minutes: 3)));

  test(
    'a guest index stride leaves the guest pages empty',
    () async {
      final b = await ImsicBench.start(guestIndexBits: 2);
      await b.msi(1, 6);
      await b.bus.write(b.page(1) + 0x1000, 7);
      await b.bus.write(b.page(0) + 0x3000, 8);
      expect(await b.read(1, isEip), 1 << 6);
      expect(await b.read(0, isEip), 0);
      expect(b.ignored, 0);
      await b.end();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
