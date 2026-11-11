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

Ddr3DeviceCore _device({int ranks = 1}) => Ddr3DeviceCore(
  _geo,
  _t,
  ranks: ranks,
  powerUpResetCycles: 10,
  resetToCkeCycles: 10,
);

/// Runs reset and the JESD79-3F 3.3.1 sequence on every rank. Returns the
/// first cycle of normal operation.
int _boot(Ddr3DeviceCore d, {int ranks = 1}) {
  var cy = 10;
  d.resetRelease(cy);
  cy += 10;
  d.ckeHigh(cy);
  cy += _c.tXpr;
  for (final (mr, v) in [(2, _mr2), (3, _mr3), (1, _mr1), (0, _mr0)]) {
    for (var r = 0; r < ranks; r++) {
      d.command(cy, Ddr3Cmd.mrs(mr, v, rank: r));
    }
    cy += _c.tMrd;
  }
  cy += _c.tMod - _c.tMrd;
  for (var r = 0; r < ranks; r++) {
    d.command(cy, Ddr3Cmd.zqcl(rank: r));
  }
  return cy + _c.tZqInit;
}

Matcher _rule(String rule) =>
    throwsA(isA<Ddr3RuleViolation>().having((v) => v.rule, 'rule', rule));

List<int> _beats(int seed, int n) => [
  for (var i = 0; i < n; i++) (seed * 0x1111 + i * 0x0101) & 0xFFFF,
];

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
      d.writeData(cy + _c.cwl, _beats(1, 8), List.filled(8, 0));
      cy += _c.cwl + 4 + _c.tWtr;
      d.command(cy, const Ddr3Cmd.rd(2, 0x40));
      final burst = d.readData.removeFirst();
      expect(burst.cycle, cy + _c.cl);
      expect(burst.beats, _beats(1, 8));
      expect(d.peek(2, 0x123, 0x43), _beats(1, 8)[3]);
    });

    test('read burst order follows the start column', () {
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
      final preAt = [cy + _c.tRtp, cy - _c.tRcd + _c.tRas].reduce(_max);
      d.command(preAt + _c.tRp, const Ddr3Cmd.act(3, 6));
      cy = preAt + _c.tRp + _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(3, 8, ap: true));
      d.writeData(cy + _c.cwl, _beats(2, 8), List.filled(8, 0));
      final wr = ddr3WrForMr(_c.tWr);
      final apAt = [
        cy + _c.cwl + 4 + wr,
        preAt + _c.tRp + _c.tRas,
      ].reduce(_max);
      d.command(apAt + _c.tRp, const Ddr3Cmd.act(3, 6));
      expect(d.peek(3, 6, 8), _beats(2, 8)[0]);
    });

    test('refresh postponed 8 times is legal', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy + 9 * _c.tRefi - 1, const Ddr3Cmd.ref());
      d.checkAt(cy + 9 * _c.tRefi + _c.tRfc);
    });

    test('8 refreshes pulled in are legal', () {
      final d = _device();
      var cy = _boot(d);
      for (var i = 0; i < 8; i++) {
        d.command(cy, const Ddr3Cmd.ref());
        cy += _c.tRfc;
      }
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
      cy = [cy, cy - _c.tRcd - _c.tXs + _c.tDllk].reduce(_max);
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

    test('write leveling sees the per-lane CK skew', () {
      final d = _device();
      var cy = _boot(d);
      d.setLaneSkew(0, 300);
      d.setLaneSkew(1, 900);
      d.command(cy, Ddr3Cmd.mrs(1, encodeMr1(writeLeveling: true)));
      cy += 40;
      int sample(int lane, int delay) => d.writeLevelSample(cy, lane, delay);
      expect(sample(0, 200), 0);
      expect(sample(0, 300), 1);
      expect(sample(0, 1500), 1);
      expect(sample(1, 600), 0);
      expect(sample(1, 900), 1);
      expect(sample(1, 900 + 1250), 0);
      d.command(cy + 1, Ddr3Cmd.mrs(1, _mr1));
      d.command(cy + 1 + _c.tMod, const Ddr3Cmd.act(0, 0));
    });

    test('two ranks keep separate banks and memory', () {
      final d = _device(ranks: 2);
      var cy = _boot(d, ranks: 2);
      d.command(cy, const Ddr3Cmd.act(0, 1));
      d.command(cy, const Ddr3Cmd.act(0, 1, rank: 1));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      d.writeData(cy + _c.cwl, _beats(3, 8), List.filled(8, 0));
      cy += 4;
      d.command(cy, const Ddr3Cmd.wr(0, 0, rank: 1));
      d.writeData(cy + _c.cwl, _beats(4, 8), List.filled(8, 0));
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
      d.writeData(cy + _c.cwl, _beats(5, 8), List.filled(8, 0));
      d.odt(cy + 6, false);
    });
  });

  group('violations', () {
    test('tRCD', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tRcd - 1, const Ddr3Cmd.rd(0, 0)),
        _rule('tRCD'),
      );
    });

    test('tRP', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRas;
      d.command(cy, const Ddr3Cmd.pre(0));
      expect(
        () => d.command(cy + _c.tRp - 1, const Ddr3Cmd.act(0, 1)),
        _rule('tRP'),
      );
    });

    test('tRAS', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tRas - 1, const Ddr3Cmd.pre(0)),
        _rule('tRAS'),
      );
    });

    test('tRC', () {
      // tRC is tRAS + tRP for this bin, so lengthen it by one clock.
      final tight = Ddr3DeviceCore(
        _geo,
        _withTrc(_t.tRc + _t.tCk),
        powerUpResetCycles: 10,
        resetToCkeCycles: 10,
      );
      final cy2 = _boot(tight);
      tight.command(cy2, const Ddr3Cmd.act(0, 0));
      tight.command(cy2 + _c.tRas, const Ddr3Cmd.pre(0));
      expect(
        () => tight.command(cy2 + _c.tRas + _c.tRp, const Ddr3Cmd.act(0, 1)),
        _rule('tRC'),
      );
    });

    test('tRRD', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tRrd - 1, const Ddr3Cmd.act(1, 0)),
        _rule('tRRD'),
      );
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
    });

    test('tWTR', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      d.writeData(cy + _c.cwl, _beats(1, 8), List.filled(8, 0));
      expect(
        () => d.command(cy + _c.cwl + 4 + _c.tWtr - 1, const Ddr3Cmd.rd(0, 0)),
        _rule('tWTR'),
      );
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
    });

    test('tWR', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      d.writeData(cy + _c.cwl, _beats(1, 8), List.filled(8, 0));
      expect(
        () => d.command(cy + _c.cwl + 4 + _c.tWr - 1, const Ddr3Cmd.pre(0)),
        _rule('tWR'),
      );
    });

    test('tDAL after WRA', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRas;
      d.command(cy, const Ddr3Cmd.wr(0, 0, ap: true));
      d.writeData(cy + _c.cwl, _beats(1, 8), List.filled(8, 0));
      final wr = ddr3WrForMr(_c.tWr);
      expect(
        () => d.command(
          cy + _c.cwl + 4 + wr + _c.tRp - 1,
          const Ddr3Cmd.act(0, 1),
        ),
        _rule('tDAL'),
      );
    });

    test('tRFC', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.ref());
      expect(
        () => d.command(cy + _c.tRfc - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tRFC'),
      );
    });

    test('tREFI with 9 refreshes postponed', () {
      final d = _device();
      final cy = _boot(d);
      expect(
        () => d.command(cy + 9 * _c.tRefi, const Ddr3Cmd.ref()),
        _rule('tREFI'),
      );
    });

    test('tREFI with 9 refreshes pulled in', () {
      final d = _device();
      var cy = _boot(d);
      for (var i = 0; i < 8; i++) {
        d.command(cy, const Ddr3Cmd.ref());
        cy += _c.tRfc;
      }
      expect(() => d.command(cy, const Ddr3Cmd.ref()), _rule('tREFI'));
    });

    test('tREFI debt found by checkAt', () {
      final d = _device();
      final cy = _boot(d);
      expect(() => d.checkAt(cy + 9 * _c.tRefi), _rule('tREFI'));
    });

    test('tMRD', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(2, _mr2));
      expect(
        () => d.command(cy + _c.tMrd - 1, Ddr3Cmd.mrs(1, _mr1)),
        _rule('tMRD'),
      );
    });

    test('tMOD', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(2, _mr2));
      expect(
        () => d.command(cy + _c.tMod - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tMOD'),
      );
    });

    test('tXPR', () {
      final d = _device();
      d.resetRelease(10);
      d.ckeHigh(20);
      expect(
        () => d.command(20 + _c.tXpr - 1, Ddr3Cmd.mrs(2, _mr2)),
        _rule('tXPR'),
      );
    });

    test('tZQinit', () {
      final d = _device();
      final cy = _boot(d);
      final d2 = _device();
      _boot(d2);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      expect(
        () => d2.command(cy - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tZQinit'),
      );
    });

    test('tZQoper', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.zqcl());
      expect(
        () => d.command(cy + _c.tZqOper - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tZQoper'),
      );
    });

    test('tZQCS', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.zqcs());
      expect(
        () => d.command(cy + _c.tZqCs - 1, const Ddr3Cmd.act(0, 0)),
        _rule('tZQCS'),
      );
    });

    test('tCKE', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.pde());
      expect(
        () => d.command(cy + _c.tCke - 1, const Ddr3Cmd.pdx()),
        _rule('tCKE'),
      );
    });

    test('tCKESR', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, const Ddr3Cmd.sre());
      expect(
        () => d.command(cy + _c.tCke, const Ddr3Cmd.srx()),
        _rule('tCKESR'),
      );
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
    });

    test('tDLLK before a read after DLL reset', () {
      final d = _device();
      final cy = _boot(d);
      d.command(cy, Ddr3Cmd.mrs(0, _mr0));
      d.command(cy + _c.tMod, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tMod + _c.tRcd, const Ddr3Cmd.rd(0, 0)),
        _rule('tDLLK'),
      );
    });

    test('tDLLK before a read after self refresh exit', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.sre());
      cy += _c.tCke + 1;
      d.command(cy, const Ddr3Cmd.srx());
      cy += _c.tXs;
      d.command(cy, const Ddr3Cmd.act(0, 0));
      expect(
        () => d.command(cy + _c.tRcd, const Ddr3Cmd.rd(0, 0)),
        _rule('tDLLK'),
      );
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

    test('data bus overlap across ranks', () {
      final d = _device(ranks: 2);
      var cy = _boot(d, ranks: 2);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      d.command(cy, const Ddr3Cmd.act(0, 0, rank: 1));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.rd(0, 0));
      expect(
        () => d.command(cy + 3, const Ddr3Cmd.rd(0, 0, rank: 1)),
        _rule('data bus'),
      );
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

    test('reset: command while RESET# is low', () {
      final d = _device();
      expect(() => d.command(5, Ddr3Cmd.mrs(2, _mr2)), _rule('reset'));
    });

    test('reset: CKE high too soon after reset release', () {
      final d = _device();
      d.resetRelease(10);
      expect(() => d.ckeHigh(19), _rule('reset'));
    });

    test('write data at the wrong cycle', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      expect(
        () => d.writeData(cy + _c.cwl + 1, _beats(1, 8), List.filled(8, 0)),
        _rule('write data'),
      );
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
      expect(() => d.writeLevelSample(cy + 39, 0, 0), _rule('tWLMRD'));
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

    test('PDEN: power down too soon after a read', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.command(cy, const Ddr3Cmd.rd(0, 0));
      expect(
        () => d.command(cy + _c.cl + 4, const Ddr3Cmd.pde()),
        _rule('PDEN'),
      );
    });

    test('ODTH8: ODT low too soon after a BL8 write', () {
      final d = _device();
      var cy = _boot(d);
      d.command(cy, const Ddr3Cmd.act(0, 0));
      cy += _c.tRcd;
      d.odt(cy, true);
      d.command(cy, const Ddr3Cmd.wr(0, 0));
      expect(() => d.odt(cy + 5, false), _rule('ODTH'));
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

int _max(int a, int b) => a > b ? a : b;

Ddr3Timings _withTrc(int tRc) => Ddr3Timings(
  tCk: _t.tCk,
  cl: _t.cl,
  cwl: _t.cwl,
  tRcd: _t.tRcd,
  tRp: _t.tRp,
  tRas: _t.tRas,
  tRc: tRc,
  tRrd: _t.tRrd,
  tFaw: _t.tFaw,
  tWr: _t.tWr,
  tWtr: _t.tWtr,
  tRtp: _t.tRtp,
  tRfc: _t.tRfc,
  tRefi: _t.tRefi,
  tXpr: _t.tXpr,
  tMod: _t.tMod,
  tMrd: _t.tMrd,
  tZqInit: _t.tZqInit,
  tZqOper: _t.tZqOper,
  tZqCs: _t.tZqCs,
  tCke: _t.tCke,
  tXs: _t.tXs,
  tDllk: _t.tDllk,
);
