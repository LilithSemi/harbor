import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:test/test.dart';

import 'ddr3_device_core.dart';

final _t = Ddr3Timings.forPart(Ddr3SpeedBin.s800e, DdrDensity.gb2, 2500);
final _c = _t.clocks();
const _geo = Ddr3DeviceGeometry(rowWidth: 14, colWidth: 10, dataWidth: 16);

int get _mr0 =>
    encodeMr0(cl: _c.cl, wr: ddr3WrForMr(_c.tWr), burst: Ddr3Burst.onTheFly);
int get _mr1 => encodeMr1();
int get _mr2 => encodeMr2(cwl: _c.cwl);
const _mr3 = 0;
int get _mr1Rtt => encodeMr1(rttNom: Ddr3Rtt.rzq4);

Ddr3DeviceCore _device({
  int ranks = 1,
  Ddr3Timings? t,
  Ddr3SpeedBin? speedBin,
  int rankSwitchGap = 2,
  bool checkOdt = true,
  int wlJitterPs = 0,
}) => Ddr3DeviceCore(
  _geo,
  t ?? _t,
  ranks: ranks,
  powerUpResetCycles: 10,
  resetToCkeCycles: 10,
  speedBin: speedBin,
  rankSwitchGap: rankSwitchGap,
  checkOdt: checkOdt,
  wlJitterPs: wlJitterPs,
);

/// Runs reset and the JESD79-3F 3.3.1 sequence on every rank. Returns the
/// first cycle of normal operation.
int _boot(Ddr3DeviceCore d, {int ranks = 1, int? mr0, int? mr1, int? mr2}) {
  final c = d.c;
  var cy = 10;
  d.resetRelease(cy);
  cy += 10;
  d.ckeHigh(cy);
  cy += c.tXpr;
  final values = [
    (2, mr2 ?? encodeMr2(cwl: c.cwl)),
    (3, _mr3),
    (1, mr1 ?? _mr1),
    (
      0,
      mr0 ??
          encodeMr0(
            cl: c.cl,
            wr: ddr3WrForMr(c.tWr),
            burst: Ddr3Burst.onTheFly,
          ),
    ),
  ];
  for (final (mr, v) in values) {
    for (var r = 0; r < ranks; r++) {
      d.command(cy, Ddr3Cmd.mrs(mr, v, rank: r));
    }
    cy += c.tMrd;
  }
  cy += c.tMod - c.tMrd;
  for (var r = 0; r < ranks; r++) {
    d.command(cy, Ddr3Cmd.zqcl(rank: r));
  }
  return cy + c.tZqInit;
}

Matcher _rule(String rule) =>
    throwsA(isA<Ddr3RuleViolation>().having((v) => v.rule, 'rule', rule));

List<int> _beats(int seed, int n) => [
  for (var i = 0; i < n; i++) (seed * 0x1111 + i * 0x0101) & 0xFFFF,
];

List<int> _noMask(int n) => List.filled(n, 0);

int _max(int a, int b) => a > b ? a : b;

void main() {
  group('legal sequences', () {
    test('mode register encoders decode to the timing set', () {
      final d = _device();
      _boot(d);
      expect(d.readLatency(), _c.cl);
      expect(d.writeLatency(), _c.cwl);
      expect(d.modeRegister(0), _mr0);
    });

    test('BL8 write then read returns the data', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(2, 0x123));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(2, 0x40));
      d.writeData(cy + _c.cwl, _beats(1, 8), _noMask(8));
      cy += _c.cwl + 4 + _c.tWtr;
      d.command(cy, const Ddr3Cmd.rd(2, 0x40));
      final burst = d.readData.removeFirst();
      expect(burst.cycle, cy + _c.cl);
      expect(burst.beats, _beats(1, 8));
      expect(d.peek(2, 0x123, 0x43), _beats(1, 8)[3]);
    });

    test('sequential read burst order follows the start column', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 1));
      for (var i = 0; i < 8; i++) {
        d.poke(0, 1, 8 + i, 0x100 + i);
      }
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.rd(0, 9));
      expect(d.readData.removeFirst().beats, [
        for (final i in [1, 2, 3, 0, 5, 6, 7, 4]) 0x100 + i,
      ]);
      cy += 4;
      d.command(cy, const Ddr3Cmd.rd(0, 13, bc4: true));
      expect(d.readData.removeFirst().beats, [
        for (final i in [5, 6, 7, 4]) 0x100 + i,
      ]);
    });

    test('interleaved read burst order', () {
      final d = _device();
      final mr0 = encodeMr0(
        cl: _c.cl,
        wr: ddr3WrForMr(_c.tWr),
        burst: Ddr3Burst.onTheFly,
        interleaved: true,
      );
      var cy = _boot(d, mr0: mr0);
      d.command(cy, const Ddr3Cmd.act(0, 1));
      for (var i = 0; i < 8; i++) {
        d.poke(0, 1, 8 + i, 0x100 + i);
      }
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.rd(0, 9));
      expect(d.readData.removeFirst().beats, [
        for (final i in [1, 0, 3, 2, 5, 4, 7, 6]) 0x100 + i,
      ]);
      d.command(cy + 4, const Ddr3Cmd.rd(0, 15, bc4: true));
      expect(d.readData.removeFirst().beats, [
        for (final i in [7, 6, 5, 4]) 0x100 + i,
      ]);
    });

    test('BC4 write and data mask keep masked bytes', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(1, 7));
      d.poke(1, 7, 4, 0xAAAA);
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(1, 4, bc4: true));
      d.writeData(cy + _c.cwl, [0x1234, 0x5678, 0x9ABC, 0xDEF0], [1, 0, 0, 2]);
      expect(d.peek(1, 7, 4), 0x12AA);
      expect(d.peek(1, 7, 5), 0x5678);
      expect(d.peek(1, 7, 7), 0x00F0);
    });

    test('RDA and WRA close the bank, ACT after the auto precharge', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(3, 5));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.rd(3, 0, ap: true));
      final preAt = _max(cy + _c.tRtp, cy - _c.tRcd + _c.tRas);
      d.command(preAt + _c.tRp, const Ddr3Cmd.act(3, 6));
      cy = preAt + _c.tRp + _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(3, 8, ap: true));
      d.writeData(cy + _c.cwl, _beats(2, 8), _noMask(8));
      final wr = ddr3WrForMr(_c.tWr);
      final apAt = _max(cy + _c.cwl + 4 + wr, preAt + _c.tRp + _c.tRas);
      d.command(apAt + _c.tRp, const Ddr3Cmd.act(3, 6));
      expect(d.peek(3, 6, 8), _beats(2, 8)[0]);
    });

    test('self refresh and power down round trip', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.sre());
      cy += _c.tCke + 1;
      d.command(cy, const Ddr3Cmd.srx());
      cy += _c.tXs;
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      cy = _max(cy, cy - _c.tRcd - _c.tXs + _c.tDllk);
      d.command(cy, const Ddr3Cmd.rd(0, 0));
      cy += _c.cl + 4 + 1;
      d.command(cy, const Ddr3Cmd.pde());
      cy += _c.tCke;
      d.command(cy, const Ddr3Cmd.pdx());
      cy += d.tXp;
      d.command(cy, const Ddr3Cmd.rd(0, 8));
    });

    test('MPR read returns the predefined pattern', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(3, encodeMr3(mprEnable: true)));
      cy += _c.tMod;
      d.command(cy, const Ddr3Cmd.rd(0, 0));
      expect(d.readData.removeFirst().beats, [
        for (var i = 0; i < 8; i++) i.isOdd ? 0xFFFF : 0,
      ]);
      cy += 4;
      d.command(cy, Ddr3Cmd.mrs(3, 0));
      cy += _c.tMod;
      d.command(cy, const Ddr3Cmd.act(0, 0));
    });

    test('two ranks keep separate banks and memory', () {
      final d = _device(ranks: 2);
      var cy = _boot(d, ranks: 2);
      d.command(cy, const Ddr3Cmd.act(0, 1));
      d.command(cy, const Ddr3Cmd.act(0, 1, rank: 1));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      d.writeData(cy + _c.cwl, _beats(3, 8), _noMask(8));
      cy += 4 + 2;
      d.command(cy, const Ddr3Cmd.wr(0, 0, rank: 1));
      d.writeData(cy + _c.cwl, _beats(4, 8), _noMask(8));
      expect(d.peek(0, 1, 0), _beats(3, 8)[0]);
      expect(d.peek(0, 1, 0, rank: 1), _beats(4, 8)[0]);
    });

    test('ODT high long enough around a BL8 write', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.odt(cy, true);
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      d.writeData(cy + _c.cwl, _beats(5, 8), _noMask(8));
      d.odt(cy + 6, false);
    });
  });

  group('refresh', () {
    test('REF exactly 9 x tREFI after the start passes, one later fails', () {
      final d = _device();
      final cy = _boot(d);
      final late = _device();
      _boot(late);
      expect(
        () => late.command(cy + 9 * _c.tRefi + 1, const Ddr3Cmd.ref()),
        _rule('tREFI'),
      );
      d.command(cy + 9 * _c.tRefi, const Ddr3Cmd.ref());
      d.checkAt(cy + 10 * _c.tRefi);
      expect(() => d.checkAt(cy + 10 * _c.tRefi + 1), _rule('tREFI'));
    });

    test('debt found by checkAt', () {
      final d = _device();
      final cy = _boot(d);
      d.checkAt(cy + 9 * _c.tRefi);
      expect(() => d.checkAt(cy + 9 * _c.tRefi + 1), _rule('tREFI'));
    });

    test('a 9th pulled-in REF is legal and earns no credit', () {
      final d = _device();
      var cy = _boot(d);
      final start = cy;
      for (var i = 0; i < 9; i++) {
        d.command(cy, const Ddr3Cmd.ref());
        cy += _c.tRfc;
      }
      d.checkAt(start + 17 * _c.tRefi);
      expect(() => d.checkAt(start + 17 * _c.tRefi + 1), _rule('tREFI'));
    });

    test('16 REF in 2 x tREFI pass, the 17th fails', () {
      final d = _device();
      var cy = _boot(d) + 9 * _c.tRefi;
      for (var i = 0; i < 16; i++) {
        d.command(cy, const Ddr3Cmd.ref());
        cy += _c.tRfc;
      }
      expect(() => d.command(cy, const Ddr3Cmd.ref()), _rule('tREFI'));
    });

    test('self refresh keeps the REF balance', () {
      final d = _device();
      var cy = _boot(d);
      final start = cy;
      cy += 4 * _c.tRefi;
      d.command(cy, const Ddr3Cmd.sre());
      final sr = 100 * _c.tRefi;
      cy += sr;
      d.command(cy, const Ddr3Cmd.srx());
      d.checkAt(start + sr + 9 * _c.tRefi);
      expect(() => d.checkAt(start + sr + 9 * _c.tRefi + 1), _rule('tREFI'));
    });

    test('REF and SRE wait for the last data burst', () {
      final t = _tweak(_t, tRp: 2 * _t.tCk);
      final d = _device(t: t);
      final s = _device(t: t);
      var cy = _boot(d);
      _boot(s);
      for (final dev in [d, s]) {
        dev.command(cy, const Ddr3Cmd.act(0, 0));
        dev.command(cy + _c.tRas, const Ddr3Cmd.rd(0, 0, ap: true));
      }
      cy += _c.tRas;
      // The bank is precharged after tRTP + tRP, before the burst ends.
      final early = cy + _c.tRtp + 2;
      final end = cy + _c.cl + 4;
      expect(
        () => d.command(early, const Ddr3Cmd.ref()),
        _rule('burst in flight'),
      );
      expect(
        () => s.command(early, const Ddr3Cmd.sre()),
        _rule('burst in flight'),
      );
      expect(
        () => d.command(end - 1, const Ddr3Cmd.ref()),
        _rule('burst in flight'),
      );
      d.command(end, const Ddr3Cmd.ref());
      s.command(end, const Ddr3Cmd.sre());
    });
  });

  group('additive latency', () {
    for (final al in [Ddr3Al.clMinus1, Ddr3Al.clMinus2]) {
      final a = al == Ddr3Al.clMinus1 ? _c.cl - 1 : _c.cl - 2;
      Ddr3DeviceCore dev() => _device();
      int boot(Ddr3DeviceCore d) => _boot(d, mr1: encodeMr1(al: al));

      group('AL $a', () {
        test('RL and WL', () {
          final d = dev();
          var cy = boot(d);
          expect(d.readLatency(), a + _c.cl);
          expect(d.writeLatency(), a + _c.cwl);
          d.command(cy, const Ddr3Cmd.act(0, 0));
          cy += _c.tRcd - a;
          d.command(cy, const Ddr3Cmd.wr(0, 0));
          expect(
            () => d.writeData(cy + _c.cwl, _beats(1, 8), _noMask(8)),
            _rule('write data'),
          );
          d.writeData(cy + a + _c.cwl, _beats(1, 8), _noMask(8));
          cy += _c.cwl + 4 + _c.tWtr;
          d.command(cy, const Ddr3Cmd.rd(0, 0));
          final b = d.readData.removeFirst();
          expect(b.cycle, cy + a + _c.cl);
          expect(b.beats, _beats(1, 8));
        });

        test('tRCD counts from the internal command', () {
          final d = dev();
          final cy = boot(d);
          d.command(cy, const Ddr3Cmd.act(0, 0));
          // With AL = CL - 1 and tRCD = CL the first legal cycle is ACT + 1.
          if (_c.tRcd - a - 1 > 0) {
            expect(
              () => d.command(cy + _c.tRcd - a - 1, const Ddr3Cmd.rd(0, 0)),
              _rule('tRCD'),
            );
          }
          d.command(cy + _c.tRcd - a, const Ddr3Cmd.rd(0, 0));
        });

        test('tWTR', () {
          final d = dev();
          var cy = boot(d);
          d.command(cy, const Ddr3Cmd.act(0, 0));
          cy += _c.tRcd;
          d.command(cy, const Ddr3Cmd.wr(0, 0));
          d.writeData(cy + a + _c.cwl, _beats(1, 8), _noMask(8));
          final rd = cy + _c.cwl + 4 + _c.tWtr;
          expect(
            () => d.command(rd - 1, const Ddr3Cmd.rd(0, 0)),
            _rule('tWTR'),
          );
          d.command(rd, const Ddr3Cmd.rd(0, 0));
        });

        test('tRTP', () {
          final d = dev();
          var cy = boot(d);
          d.command(cy, const Ddr3Cmd.act(0, 0));
          cy += _c.tRas;
          d.command(cy, const Ddr3Cmd.rd(0, 0));
          expect(
            () => d.command(cy + a + _c.tRtp - 1, const Ddr3Cmd.pre(0)),
            _rule('tRTP'),
          );
          d.command(cy + a + _c.tRtp, const Ddr3Cmd.pre(0));
        });

        test('RDA precharge starts after AL + tRTP', () {
          final d = dev();
          final cy = boot(d);
          d.command(cy, const Ddr3Cmd.act(0, 0));
          d.command(cy + 12, const Ddr3Cmd.rd(0, 0, ap: true));
          final act = _max(cy + 12 + a + _c.tRtp, cy + _c.tRas) + _c.tRp;
          expect(
            () => d.command(act - 1, const Ddr3Cmd.act(0, 1)),
            _rule('tRP'),
          );
          d.command(act, const Ddr3Cmd.act(0, 1));
        });

        test('RD to WR', () {
          final d = dev();
          var cy = boot(d);
          d.command(cy, const Ddr3Cmd.act(0, 0));
          cy += _c.tRcd;
          d.command(cy, const Ddr3Cmd.rd(0, 0));
          final gap = _c.cl + 4 + 2 - _c.cwl;
          expect(
            () => d.command(cy + gap - 1, const Ddr3Cmd.wr(0, 8)),
            _rule('RD to WR'),
          );
          d.command(cy + gap, const Ddr3Cmd.wr(0, 8));
        });
      });
    }
  });

  group('fixed BC4', () {
    final mr0 = encodeMr0(
      cl: _c.cl,
      wr: ddr3WrForMr(_c.tWr),
      burst: Ddr3Burst.fixedBc4,
    );

    test('4 beats each way', () {
      final d = _device();
      var cy = _boot(d, mr0: mr0);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(0, 4));
      d.writeData(cy + _c.cwl, _beats(6, 4), _noMask(4));
      cy += _c.cwl + 2 + _c.tWtr;
      d.command(cy, const Ddr3Cmd.rd(0, 4));
      expect(d.readData.removeFirst().beats, _beats(6, 4));
    });

    test('tWR is 2 clocks shorter', () {
      final d = _device();
      var cy = _boot(d, mr0: mr0);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      d.writeData(cy + _c.cwl, _beats(1, 4), _noMask(4));
      final pre = cy + _c.cwl + 2 + _c.tWr;
      expect(() => d.command(pre - 1, const Ddr3Cmd.pre(0)), _rule('tWR'));
      d.command(pre, const Ddr3Cmd.pre(0));
    });

    test('tWTR is 2 clocks shorter', () {
      final d = _device();
      var cy = _boot(d, mr0: mr0);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      d.writeData(cy + _c.cwl, _beats(1, 4), _noMask(4));
      final rd = cy + _c.cwl + 2 + _c.tWtr;
      expect(() => d.command(rd - 1, const Ddr3Cmd.rd(0, 0)), _rule('tWTR'));
      d.command(rd, const Ddr3Cmd.rd(0, 0));
    });
  });

  group('tXP by speed bin', () {
    test('1600 part at 400 MHz', () {
      final t = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb4, 2500);
      final d = _device(t: t, speedBin: Ddr3SpeedBin.s1600k);
      expect(d.tXp, 3);
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.pde());
      cy += d.c.tCke;
      d.command(cy, const Ddr3Cmd.pdx());
      expect(() => d.command(cy + 2, const Ddr3Cmd.act(0, 0)), _rule('tXP'));
      d.command(cy + 3, const Ddr3Cmd.act(0, 0));
    });

    test('the bin sets 6 ns, not the operating clock', () {
      // At tCK 2 ns, 6 ns is 3 clocks and 7.5 ns is 4.
      final t = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 2000);
      expect(_device(t: t, speedBin: Ddr3SpeedBin.s1600k).tXp, 3);
      final slow = Ddr3Timings.forPart(
        Ddr3SpeedBin.s1066f,
        DdrDensity.gb2,
        2000,
      );
      expect(_device(t: slow, speedBin: Ddr3SpeedBin.s1066f).tXp, 4);
    });
  });

  group('shared ZQ', () {
    Ddr3DeviceCore dev() => Ddr3DeviceCore(
      _geo,
      _t,
      ranks: 2,
      powerUpResetCycles: 10,
      resetToCkeCycles: 10,
      sharedZq: true,
    );

    int toZq(Ddr3DeviceCore d) {
      var cy = 10;
      d.resetRelease(cy);
      cy += 10;
      d.ckeHigh(cy);
      cy += _c.tXpr;
      for (final (mr, v) in [(2, _mr2), (3, _mr3), (1, _mr1), (0, _mr0)]) {
        for (var r = 0; r < 2; r++) {
          d.command(cy, Ddr3Cmd.mrs(mr, v, rank: r));
        }
        cy += _c.tMrd;
      }
      return cy + _c.tMod - _c.tMrd;
    }

    test('ZQCL on both ranks at once fails', () {
      final d = dev();
      final cy = toZq(d);
      d.command(cy, const Ddr3Cmd.zqcl());
      expect(
        () => d.command(cy, const Ddr3Cmd.zqcl(rank: 1)),
        _rule('tZQinit'),
      );
    });

    test('ZQCL tZQinit apart passes', () {
      final d = dev();
      final cy = toZq(d);
      d.command(cy, const Ddr3Cmd.zqcl());
      d.command(cy + _c.tZqInit, const Ddr3Cmd.zqcl(rank: 1));
      expect(d.initDone(rank: 1), isTrue);
    });
  });

  group('rank switch', () {
    late Ddr3DeviceCore d;
    late int cy;

    setUp(() {
      d = _device(ranks: 2);
      cy = _boot(d, ranks: 2);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      d.command(cy, const Ddr3Cmd.act(0, 0, rank: 1));
      cy += _c.tRcd;
    });

    test('RD to RD', () {
      d.command(cy, const Ddr3Cmd.rd(0, 0));
      expect(
        () => d.command(cy + 5, const Ddr3Cmd.rd(0, 0, rank: 1)),
        _rule('rank switch'),
      );
      d.command(cy + 6, const Ddr3Cmd.rd(0, 0, rank: 1));
    });

    test('WR to WR', () {
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      d.writeData(cy + _c.cwl, _beats(1, 8), _noMask(8));
      expect(
        () => d.command(cy + 5, const Ddr3Cmd.wr(0, 0, rank: 1)),
        _rule('rank switch'),
      );
      d.command(cy + 6, const Ddr3Cmd.wr(0, 0, rank: 1));
    });

    test('RD to WR', () {
      d.command(cy, const Ddr3Cmd.rd(0, 0));
      final wr = cy + _c.cl + 4 + 2 - _c.cwl;
      expect(
        () => d.command(wr - 1, const Ddr3Cmd.wr(0, 0, rank: 1)),
        _rule('rank switch'),
      );
      d.command(wr, const Ddr3Cmd.wr(0, 0, rank: 1));
    });

    test('WR to RD', () {
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      final rd = cy + _c.cwl + 4 + 2 - _c.cl;
      expect(
        () => d.command(rd - 1, const Ddr3Cmd.rd(0, 0, rank: 1)),
        _rule('rank switch'),
      );
      d.command(rd, const Ddr3Cmd.rd(0, 0, rank: 1));
    });

    test('gap is settable', () {
      final z = _device(ranks: 2, rankSwitchGap: 0);
      var at = _boot(z, ranks: 2);
      z.command(at, const Ddr3Cmd.act(0, 0));
      z.command(at, const Ddr3Cmd.act(0, 0, rank: 1));
      at += _c.tRcd;
      z.command(at, const Ddr3Cmd.rd(0, 0));
      z.command(at + 4, const Ddr3Cmd.rd(0, 0, rank: 1));
    });

    test('different commands to two ranks in one cycle', () {
      expect(() {
        d.command(cy, const Ddr3Cmd.rd(0, 0));
        d.command(cy, const Ddr3Cmd.wr(0, 0, rank: 1));
      }, _rule('command bus'));
    });

    test('an identical REF to both ranks is legal', () {
      final z = _device(ranks: 2);
      final at = _boot(z, ranks: 2);
      z.command(at, const Ddr3Cmd.ref());
      z.command(at, const Ddr3Cmd.ref(rank: 1));
    });
  });

  group('ODT with Rtt_Nom set', () {
    late Ddr3DeviceCore d;
    late int w;

    Ddr3DeviceCore start({bool checkOdt = true}) {
      final dev = _device(checkOdt: checkOdt);
      w = _boot(dev, mr1: _mr1Rtt);
      dev.command(w, const Ddr3Cmd.act(0, 0));
      w += _c.tRcd;
      dev.command(w, const Ddr3Cmd.wr(0, 0));
      dev.writeData(w + _c.cwl, _beats(1, 8), _noMask(8));
      return dev;
    }

    // ODTLon is WL - 2, so Rtt covers the preamble and the burst when the
    // pin is high from WR + 1 to WR + 6 (JESD79-3F 5.2).
    test('write window exact passes', () {
      d = start();
      d.odt(w + 1, true);
      d.odt(w + 6, false);
      d.checkAt(w + 20);
    });

    test('ODT one clock late fails', () {
      d = start();
      d.odt(w + 2, true);
      // The window ends at WR + 6, so the next call finds it.
      expect(() => d.odt(w + 7, false), _rule('ODT'));
    });

    test('finish checks a window that ends after the last call', () {
      d = start();
      d.odt(w + 1, true);
      d.odt(w + 5, false);
      expect(() => d.finish(w + 5), _rule('ODT'));
    });

    test('finish passes with the pin held high past the window', () {
      d = start();
      d.odt(w + 1, true);
      d.finish(w + 3);
    });

    test('finish fails on a WR with no data', () {
      final dev = _device();
      final cy = _boot(dev);
      dev.command(cy, const Ddr3Cmd.act(0, 0));
      dev.command(cy + _c.tRcd, const Ddr3Cmd.wr(0, 0));
      expect(() => dev.finish(cy + _c.tRcd + 1), _rule('write data'));
    });

    test('ODT one clock short fails', () {
      d = start();
      d.odt(w + 1, true);
      d.odt(w + 5, false);
      expect(() => d.checkAt(w + 20), _rule('ODT'));
    });

    test('checkOdt false skips the window check', () {
      d = start(checkOdt: false);
      d.odt(w + 2, true);
      d.odt(w + 7, false);
      d.checkAt(w + 20);
    });

    test('ODT must be low for a read from the same rank', () {
      for (final (fall, ok) in [(3, false), (2, true)]) {
        final dev = _device();
        var cy = _boot(dev, mr1: _mr1Rtt);
        dev.command(cy, const Ddr3Cmd.act(0, 0));
        cy += 20;
        dev.odt(cy - 10, true);
        dev.command(cy, const Ddr3Cmd.rd(0, 0));
        dev.odt(cy + fall, false);
        if (ok) {
          dev.checkAt(cy + 20);
        } else {
          expect(() => dev.checkAt(cy + 20), _rule('ODT'));
        }
      }
    });

    test('ODT changes during init fail', () {
      final dev = _device();
      dev.resetRelease(10);
      dev.ckeHigh(20);
      expect(() => dev.odt(25, true), _rule('ODT'));
      final ok = _device();
      final ready = _boot(ok, mr1: _mr1Rtt);
      expect(() => ok.odt(ready - 1, true), _rule('ODT'));
      ok.odt(ready, true);
    });

    test('Rtt_Nom set while ODT is held high in init fails', () {
      final dev = _device();
      dev.resetRelease(10);
      dev.odt(15, true);
      expect(() => _bootRest(dev, _mr1Rtt), _rule('ODT'));
    });

    test('ODT high in self refresh fails', () {
      final dev = _device();
      final cy = _boot(dev, mr1: _mr1Rtt);
      dev.command(cy, const Ddr3Cmd.sre());
      expect(() => dev.odt(cy + 5, true), _rule('ODT'));
      final hi = _device();
      final cy2 = _boot(hi, mr1: _mr1Rtt);
      hi.odt(cy2, true);
      expect(() => hi.command(cy2 + 4, const Ddr3Cmd.sre()), _rule('ODT'));
    });
  });

  group('write leveling', () {
    test('sees the per-lane CK skew after tWLO', () {
      final d = _device();
      var cy = _boot(d);
      d.setLaneSkew(0, 300);
      d.setLaneSkew(1, 900);
      d.command(cy, Ddr3Cmd.mrs(1, encodeMr1(writeLeveling: true)));
      d.wlDqs(cy + 25, true);
      cy += 40;
      int sample(int lane, int delay) =>
          d.writeLevelSample(cy, lane, delay).bit;
      // tWLO is 9 ns below DDR3-1600 (JESD79-3F Table 68).
      expect(d.writeLevelSample(cy, 0, 0).cycle, cy + 4);
      expect(sample(0, 200), 0);
      expect(sample(0, 300), 1);
      expect(sample(0, 1500), 1);
      expect(sample(1, 600), 0);
      expect(sample(1, 900), 1);
      expect(sample(1, 900 + 1250), 0);
      d.wlDqs(cy, false);
      d.command(cy + 1, Ddr3Cmd.mrs(1, _mr1));
      d.command(cy + 1 + _c.tMod, const Ddr3Cmd.act(0, 0));
    });

    test('tWLO is 7.5 ns for a 1600 part', () {
      final t = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb4, 1250);
      final d = _device(t: t, speedBin: Ddr3SpeedBin.s1600k);
      final cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(1, encodeMr1(writeLeveling: true)));
      d.wlDqs(cy + 25, true);
      expect(d.writeLevelSample(cy + 40, 0, 0).cycle, cy + 46);
    });

    test('jitter band gives both values near an edge only', () {
      final d = _device(wlJitterPs: 200);
      final cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(1, encodeMr1(writeLeveling: true)));
      d.wlDqs(cy + 25, true);
      Set<int> bits(int delay) => {
        for (var i = 0; i < 64; i++) d.writeLevelSample(cy + 40, 0, delay).bit,
      };
      expect(bits(50), {0, 1});
      expect(bits(1250 + 50), {0, 1});
      expect(bits(101), {1});
      expect(bits(1250 + 101), {0});
    });

    test('ODT must be high when Rtt_Nom is set', () {
      final d = _device();
      final cy = _boot(d, mr1: _mr1Rtt);
      d.command(
        cy,
        Ddr3Cmd.mrs(1, encodeMr1(writeLeveling: true, rttNom: Ddr3Rtt.rzq4)),
      );
      d.odt(cy + _c.tMod, true);
      d.wlDqs(cy + 30, true);
      d.writeLevelSample(cy + 40, 0, 0);
      d.odt(cy + 50, false);
      expect(() => d.writeLevelSample(cy + 51, 0, 0), _rule('ODT'));
    });
  });

  group('violations at the edge', () {
    test('tRCD', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tRcd - 1, const Ddr3Cmd.rd(0, 0)),
        _rule('tRCD'),
      );
      d.command(cy + _c.tRcd, const Ddr3Cmd.rd(0, 0));
    });

    test('tRP after PRE', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRas;
      d.command(cy, const Ddr3Cmd.pre(0));
      expect(
        () => d.command(cy + _c.tRp - 1, const Ddr3Cmd.act(0, 1)),
        _rule('tRP'),
      );
      d.command(cy + _c.tRp, const Ddr3Cmd.act(0, 1));
    });

    test('tRAS', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tRas - 1, const Ddr3Cmd.pre(0)),
        _rule('tRAS'),
      );
      d.command(cy + _c.tRas, const Ddr3Cmd.pre(0));
    });

    test('tRC', () {
      // tRC is tRAS + tRP for this bin, so lengthen it by one clock.
      final d = _device(t: _tweak(_t, tRc: _t.tRc + _t.tCk));
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      d.command(cy + _c.tRas, const Ddr3Cmd.pre(0));
      expect(
        () => d.command(cy + _c.tRas + _c.tRp, const Ddr3Cmd.act(0, 1)),
        _rule('tRC'),
      );
      d.command(cy + _c.tRas + _c.tRp + 1, const Ddr3Cmd.act(0, 1));
    });

    test('tRRD', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tRrd - 1, const Ddr3Cmd.act(1, 0)),
        _rule('tRRD'),
      );
      d.command(cy + _c.tRrd, const Ddr3Cmd.act(1, 0));
    });

    test('tFAW', () {
      final d = _device();
      final cy = _boot(d);
      for (var b = 0; b < 4; b++) {
        d.command(cy + b * _c.tRrd, Ddr3Cmd.act(b, 0));
      }
      expect(
        () => d.command(cy + _c.tFaw - 1, const Ddr3Cmd.act(4, 0)),
        _rule('tFAW'),
      );
      d.command(cy + _c.tFaw, const Ddr3Cmd.act(4, 0));
    });

    test('tCCD', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.rd(0, 0));
      expect(() => d.command(cy + 3, const Ddr3Cmd.rd(0, 8)), _rule('tCCD'));
      d.command(cy + 4, const Ddr3Cmd.rd(0, 8));
    });

    test('tWTR', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      d.writeData(cy + _c.cwl, _beats(1, 8), _noMask(8));
      final rd = cy + _c.cwl + 4 + _c.tWtr;
      expect(() => d.command(rd - 1, const Ddr3Cmd.rd(0, 0)), _rule('tWTR'));
      d.command(rd, const Ddr3Cmd.rd(0, 0));
    });

    test('tRTP', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRas;
      d.command(cy, const Ddr3Cmd.rd(0, 0));
      expect(
        () => d.command(cy + _c.tRtp - 1, const Ddr3Cmd.pre(0)),
        _rule('tRTP'),
      );
      d.command(cy + _c.tRtp, const Ddr3Cmd.pre(0));
    });

    test('tWR', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      d.writeData(cy + _c.cwl, _beats(1, 8), _noMask(8));
      final pre = cy + _c.cwl + 4 + _c.tWr;
      expect(() => d.command(pre - 1, const Ddr3Cmd.pre(0)), _rule('tWR'));
      d.command(pre, const Ddr3Cmd.pre(0));
    });

    test('tDAL after WRA', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRas;
      d.command(cy, const Ddr3Cmd.wr(0, 0, ap: true));
      d.writeData(cy + _c.cwl, _beats(1, 8), _noMask(8));
      final act = cy + _c.cwl + 4 + ddr3WrForMr(_c.tWr) + _c.tRp;
      expect(() => d.command(act - 1, const Ddr3Cmd.act(0, 1)), _rule('tDAL'));
      d.command(act, const Ddr3Cmd.act(0, 1));
    });

    test('tRFC', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.ref());
      expect(
        () => d.command(cy + _c.tRfc - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tRFC'),
      );
      d.command(cy + _c.tRfc, const Ddr3Cmd.act(0, 0));
    });

    test('tMRD', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(2, _mr2));
      expect(
        () => d.command(cy + _c.tMrd - 1, Ddr3Cmd.mrs(1, _mr1)),
        _rule('tMRD'),
      );
      d.command(cy + _c.tMrd, Ddr3Cmd.mrs(1, _mr1));
    });

    test('tMOD', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(2, _mr2));
      expect(
        () => d.command(cy + _c.tMod - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tMOD'),
      );
      d.command(cy + _c.tMod, const Ddr3Cmd.act(0, 0));
    });

    test('tXPR', () {
      final d = _device();
      d.resetRelease(10);
      d.ckeHigh(20);
      expect(
        () => d.command(20 + _c.tXpr - 1, Ddr3Cmd.mrs(2, _mr2)),
        _rule('tXPR'),
      );
      d.command(20 + _c.tXpr, Ddr3Cmd.mrs(2, _mr2));
    });

    test('tZQinit', () {
      final d = _device();
      final cy = _boot(d);
      expect(
        () => d.command(cy - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tZQinit'),
      );
      d.command(cy, const Ddr3Cmd.act(0, 0));
    });

    test('tZQoper', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.zqcl());
      expect(
        () => d.command(cy + _c.tZqOper - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tZQoper'),
      );
      d.command(cy + _c.tZqOper, const Ddr3Cmd.act(0, 0));
    });

    test('tZQCS', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.zqcs());
      expect(
        () => d.command(cy + _c.tZqCs - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tZQCS'),
      );
      d.command(cy + _c.tZqCs, const Ddr3Cmd.act(0, 0));
    });

    test('tCKE', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.pde());
      expect(
        () => d.command(cy + _c.tCke - 1, const Ddr3Cmd.pdx()),
        _rule('tCKE'),
      );
      d.command(cy + _c.tCke, const Ddr3Cmd.pdx());
    });

    test('tCKESR', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.sre());
      expect(
        () => d.command(cy + _c.tCke, const Ddr3Cmd.srx()),
        _rule('tCKESR'),
      );
      d.command(cy + _c.tCke + 1, const Ddr3Cmd.srx());
    });

    test('tXS', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.sre());
      cy += _c.tCke + 1;
      d.command(cy, const Ddr3Cmd.srx());
      expect(
        () => d.command(cy + _c.tXs - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tXS'),
      );
      d.command(cy + _c.tXs, const Ddr3Cmd.act(0, 0));
    });

    test('tXP', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.pde());
      cy += _c.tCke;
      d.command(cy, const Ddr3Cmd.pdx());
      expect(
        () => d.command(cy + d.tXp - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tXP'),
      );
      d.command(cy + d.tXp, const Ddr3Cmd.act(0, 0));
    });

    test('tDLLK before a read after DLL reset', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(0, _mr0));
      d.command(cy + _c.tMod, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tDllk - 1, const Ddr3Cmd.rd(0, 0)),
        _rule('tDLLK'),
      );
      d.command(cy + _c.tDllk, const Ddr3Cmd.rd(0, 0));
    });

    test('tDLLK before a read after self refresh exit', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.sre());
      cy += _c.tCke + 1;
      d.command(cy, const Ddr3Cmd.srx());
      d.command(cy + _c.tXs, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tDllk - 1, const Ddr3Cmd.rd(0, 0)),
        _rule('tDLLK'),
      );
      d.command(cy + _c.tDllk, const Ddr3Cmd.rd(0, 0));
    });

    test('bank state: RD to a closed bank', () {
      final d = _device();
      final cy = _boot(d);
      expect(() => d.command(cy, const Ddr3Cmd.rd(0, 0)), _rule('bank state'));
    });

    test('bank state: ACT to an open bank', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tRc, const Ddr3Cmd.act(0, 1)),
        _rule('bank state'),
      );
    });

    test('bank state: REF with a bank open', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tRas, const Ddr3Cmd.ref()),
        _rule('bank state'),
      );
    });

    test('RD to WR turnaround', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.rd(0, 0));
      // JESD79-3F 4.13: RL + tCCD + 2 - WL.
      final gap = _c.cl + 4 + 2 - _c.cwl;
      expect(
        () => d.command(cy + gap - 1, const Ddr3Cmd.wr(0, 8)),
        _rule('RD to WR'),
      );
      d.command(cy + gap, const Ddr3Cmd.wr(0, 8));
    });

    test('RD BC4 to WR turnaround is 2 clocks shorter', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.rd(0, 0, bc4: true));
      final gap = _c.cl + 2 + 2 - _c.cwl;
      expect(
        () => d.command(cy + gap - 1, const Ddr3Cmd.wr(0, 8)),
        _rule('RD to WR'),
      );
      d.command(cy + gap, const Ddr3Cmd.wr(0, 8));
    });

    test('init order: ACT before ZQCL', () {
      final d = _device();
      var cy = 10;
      d.resetRelease(cy);
      cy += 10;
      d.ckeHigh(cy);
      cy += _c.tXpr;
      for (final (mr, v) in [(2, _mr2), (3, _mr3), (1, _mr1), (0, _mr0)]) {
        d.command(cy, Ddr3Cmd.mrs(mr, v));
        cy += _c.tMrd;
      }
      expect(
        () => d.command(cy + _c.tMod, const Ddr3Cmd.act(0, 0)),
        _rule('init order'),
      );
    });

    test('init order: MR1 before MR2', () {
      final d = _device();
      d.resetRelease(10);
      d.ckeHigh(20);
      expect(
        () => d.command(20 + _c.tXpr, Ddr3Cmd.mrs(1, _mr1)),
        _rule('init order'),
      );
    });

    test('unsupported mode: DLL off after init', () {
      final d = _device();
      final cy = _boot(d);
      expect(
        () => d.command(cy, Ddr3Cmd.mrs(1, encodeMr1(dllEnable: false))),
        _rule('unsupported mode'),
      );
    });

    test('reset: command while RESET# is low', () {
      final d = _device();
      expect(() => d.command(5, Ddr3Cmd.mrs(2, _mr2)), _rule('reset'));
    });

    test('reset: CKE high too soon after reset release', () {
      final d = _device();
      d.resetRelease(10);
      expect(() => d.ckeHigh(19), _rule('reset'));
      d.ckeHigh(20);
    });

    test('write data at the wrong cycle', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      expect(
        () => d.writeData(cy + _c.cwl + 1, _beats(1, 8), _noMask(8)),
        _rule('write data'),
      );
      d.writeData(cy + _c.cwl, _beats(1, 8), _noMask(8));
    });

    test('write leveling: ACT in write leveling mode', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(1, encodeMr1(writeLeveling: true)));
      expect(
        () => d.command(cy + _c.tMod, const Ddr3Cmd.act(0, 0)),
        _rule('write leveling'),
      );
    });

    test('tWLMRD', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(1, encodeMr1(writeLeveling: true)));
      d.wlDqs(cy + 25, true);
      expect(() => d.writeLevelSample(cy + 39, 0, 0), _rule('tWLMRD'));
      d.writeLevelSample(cy + 40, 0, 0);
    });

    test('MPR: ACT in MPR mode', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(3, encodeMr3(mprEnable: true)));
      expect(
        () => d.command(cy + _c.tMod, const Ddr3Cmd.act(0, 0)),
        _rule('MPR'),
      );
    });

    test('PDEN: power down after a read', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.rd(0, 0));
      expect(
        () => d.command(cy + _c.cl + 4, const Ddr3Cmd.pde()),
        _rule('PDEN'),
      );
      d.command(cy + _c.cl + 5, const Ddr3Cmd.pde());
    });

    test('ODTH8 after a BL8 write', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.odt(cy, true);
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      expect(() => d.odt(cy + 5, false), _rule('ODTH'));
      d.odt(cy + 6, false);
    });

    test('ODTH4 without a write', () {
      final d = _device();
      final cy = _boot(d);
      d.odt(cy, true);
      expect(() => d.odt(cy + 3, false), _rule('ODTH'));
      d.odt(cy + 4, false);
    });

    test('mode register: CWL that does not fit tCK', () {
      final d = _device();
      d.resetRelease(10);
      d.ckeHigh(20);
      expect(
        () => d.command(20 + _c.tXpr, Ddr3Cmd.mrs(2, encodeMr2(cwl: 6))),
        _rule('mode register'),
      );
    });

    test('address out of range', () {
      final d = _device();
      final cy = _boot(d);
      expect(
        () => d.command(cy, const Ddr3Cmd.act(0, 1 << 14)),
        _rule('address'),
      );
    });

    test('power state: ACT in self refresh', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.sre());
      expect(
        () => d.command(cy + 100, const Ddr3Cmd.act(0, 0)),
        _rule('power state'),
      );
    });

    test('command order: cycle goes back', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy - 1, const Ddr3Cmd.act(1, 0)),
        _rule('command order'),
      );
    });
  });

  test('geometry from the KC705 preset', () {
    final g = Ddr3DeviceGeometry.fromConfig(const HarborDdrConfig.kc705());
    expect(g.rowWidth, 16);
    expect(g.colWidth, 11);
    expect(g.lanes, 8);
  });
}

/// The rest of [_boot] after RESET# release at cycle 10.
void _bootRest(Ddr3DeviceCore d, int mr1) {
  var cy = 20;
  d.ckeHigh(cy);
  cy += _c.tXpr;
  for (final (mr, v) in [(2, _mr2), (3, _mr3), (1, mr1), (0, _mr0)]) {
    d.command(cy, Ddr3Cmd.mrs(mr, v));
    cy += _c.tMrd;
  }
}

Ddr3Timings _tweak(Ddr3Timings t, {int? tRc, int? tRp}) =>
    t.copyWith(tRc: tRc, tRp: tRp);
