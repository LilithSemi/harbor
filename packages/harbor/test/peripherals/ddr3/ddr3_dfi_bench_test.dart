import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_device_core.dart';
import 'ddr3_dfi_bench.dart';

const _cfgDdr = HarborDdrConfig.artyS7();
final _t = _cfgDdr.timings;
final _c = _t.clocks();

/// Plays the init sequence and returns the first free slot.
int _init(Ddr3DfiScript s, {int mr1 = 0}) {
  s
    ..resetHighAt = 8
    ..ckeHighAt = 16;
  var cy = 16 + _c.tXpr;
  for (final (mr, v) in [
    (2, encodeMr2(cwl: _c.cwl)),
    (3, 0),
    (1, mr1),
    (0, encodeMr0(cl: _c.cl, wr: ddr3WrForMr(_c.tWr))),
  ]) {
    s.command(cy, Ddr3Cmd.mrs(mr, v));
    cy += _c.tMrd;
  }
  cy += _c.tMod - _c.tMrd;
  s.command(cy, const Ddr3Cmd.zqcl());
  return cy + _c.tZqInit;
}

class _Setup {
  final clk = SimpleClockGenerator(10).clk;
  late final Ddr3Dfi dfi;
  late final Ddr3DeviceCore device;
  late final Ddr3DfiScript s;
  late final int ready;

  _Setup({
    int ratio = 4,
    int? tphyWrlat,
    int tphyRdlat = 8,
    bool hasOdelay = false,
    int mr1 = 0,
  }) {
    dfi = Ddr3Dfi(
      Ddr3DfiConfig.fromConfig(
        _cfgDdr,
        ratio: ratio,
        tphyWrlat: tphyWrlat,
        tphyRdlat: tphyRdlat,
        hasOdelay: hasOdelay,
      ),
    );
    device = Ddr3DeviceCore(
      Ddr3DeviceGeometry.fromConfig(_cfgDdr),
      _t,
      powerUpResetCycles: 8,
      resetToCkeCycles: 8,
    );
    s = Ddr3DfiScript(clk, dfi);
    ready = _init(s, mr1: mr1);
  }
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  for (final ratio in [4, 8]) {
    for (final extra in [0, 2]) {
      for (final rdDelay in [ratio, 12]) {
        test('1:$ratio write then read, tphyWrlat +$extra, read delay '
            '$rdDelay', () async {
          final wrlat = ratio - Ddr3DfiConfig.minWl + extra;
          final b = _Setup(ratio: ratio, tphyWrlat: wrlat, tphyRdlat: 12);
          final s = b.s;
          var cy = b.ready + 1;
          final beats = [for (var i = 0; i < 8; i++) 0x1100 * (i + 1) + i];
          final masks = [0, 0, 1, 0, 0, 0, 0, 2];
          s.command(cy, const Ddr3Cmd.act(3, 0x55));
          cy += _c.tRcd;
          s.write(cy, const Ddr3Cmd.wr(3, 0x10), _c.cwl, beats, masks);
          cy += _c.cwl + 4 + _c.tWtr;
          s.read(cy, const Ddr3Cmd.rd(3, 0x10), _c.cl);
          final end = cy + _c.cl + 12 + 4 * ratio;
          final bench = Ddr3DfiDeviceBench(
            b.clk,
            b.dfi,
            b.device,
            rdDelay: rdDelay,
          );
          await runUntil(
            b.clk,
            () => bench.violation != null || bench.slot > end,
            maxCycles: end ~/ ratio + 10,
          );
          bench.finish();
          expect(bench.violation, isNull);
          final want = [
            for (var i = 0; i < 8; i++)
              switch (masks[i]) {
                1 => beats[i] & 0xFF00,
                2 => beats[i] & 0x00FF,
                _ => beats[i],
              },
          ];
          expect(s.readBeats, want);
          expect(b.device.peek(3, 0x55, 0x13), beats[3]);
        });
      }
    }
  }

  group('config checks', () {
    test('write data must start in a later cycle than its WR', () {
      expect(
        () => Ddr3DfiConfig.fromConfig(
          _cfgDdr,
          ratio: 8,
          tphyWrlat: 2,
        ).validate(),
        throwsArgumentError,
      );
      expect(
        Ddr3DfiConfig.fromConfig(_cfgDdr, ratio: 8).tphyWrlat,
        8 - Ddr3DfiConfig.minWl,
      );
    });

    test('read latency covers at least one cycle', () {
      expect(
        () => Ddr3DfiConfig.fromConfig(
          _cfgDdr,
          ratio: 8,
          tphyRdlat: 7,
        ).validate(),
        throwsArgumentError,
      );
    });

    test('the bench refuses a read delay outside the window', () {
      final b = _Setup();
      expect(
        () => Ddr3DfiDeviceBench(b.clk, b.dfi, b.device, rdDelay: 3),
        throwsArgumentError,
      );
      expect(
        () => Ddr3DfiDeviceBench(b.clk, b.dfi, b.device, rdDelay: 9),
        throwsArgumentError,
      );
    });

    test('the tag covers every field', () {
      const base = Ddr3DfiConfig(rowWidth: 14, colWidth: 10, dataWidth: 16);
      final tags = {
        base.tag,
        const Ddr3DfiConfig(
          rowWidth: 14,
          colWidth: 10,
          dataWidth: 16,
          perBitRead: true,
        ).tag,
        const Ddr3DfiConfig(
          rowWidth: 14,
          colWidth: 10,
          dataWidth: 16,
          gateTaps: 8,
        ).tag,
        const Ddr3DfiConfig(
          rowWidth: 14,
          colWidth: 10,
          dataWidth: 16,
          tUpdMax: 9,
        ).tag,
        const Ddr3DfiConfig(rowWidth: 14, colWidth: 9, dataWidth: 16).tag,
        const Ddr3DfiConfig(
          rowWidth: 14,
          colWidth: 10,
          dataWidth: 16,
          tPhyupdResp: 9,
        ).tag,
      };
      expect(tags.length, 6);
    });
  });

  group('the bench catches', () {
    test('write data one slot late', () async {
      final b = _Setup();
      var cy = b.ready;
      b.s.command(cy, const Ddr3Cmd.act(0, 1));
      cy += _c.tRcd;
      b.s.write(
        cy,
        const Ddr3Cmd.wr(0, 0),
        _c.cwl + 1,
        List.filled(8, 1),
        List.filled(8, 0),
      );
      final bench = Ddr3DfiDeviceBench(b.clk, b.dfi, b.device);
      await runUntil(
        b.clk,
        () => bench.violation != null,
        maxCycles: cy ~/ 4 + 20,
      );
      expect(bench.violation?.rule, 'write data');
    });

    test('a missing read enable', () async {
      final b = _Setup();
      var cy = b.ready;
      b.s.command(cy, const Ddr3Cmd.act(0, 1));
      cy += _c.tRcd;
      b.s.command(cy, const Ddr3Cmd.rd(0, 0));
      final bench = Ddr3DfiDeviceBench(b.clk, b.dfi, b.device);
      await runUntil(
        b.clk,
        () => bench.violation != null,
        maxCycles: cy ~/ 4 + 20,
      );
      expect(bench.violation?.detail, contains('dfi_rddata_en'));
    });

    test('an MRS to both ranks when rank 1 is mirrored', () async {
      const kc = HarborDdrConfig.kc705();
      final clk = SimpleClockGenerator(10).clk;
      final dfi = Ddr3Dfi(Ddr3DfiConfig.fromConfig(kc));
      final device = Ddr3DeviceCore(
        Ddr3DeviceGeometry.fromConfig(kc),
        kc.timings,
        ranks: 2,
        powerUpResetCycles: 8,
        resetToCkeCycles: 8,
      )..mirrorOddRanks = true;
      final c = kc.timings.clocks();
      final s = Ddr3DfiScript(clk, dfi)
        ..resetHighAt = 8
        ..ckeHighAt = 16;
      final cy = 16 + c.tXpr;
      s.command(cy, Ddr3Cmd.mrs(2, encodeMr2(cwl: c.cwl)), rankMask: 3);
      final bench = Ddr3DfiDeviceBench(clk, dfi, device);
      await runUntil(
        clk,
        () => bench.violation != null || bench.slot > cy + 8,
        maxCycles: cy ~/ 4 + 10,
      );
      expect(bench.violation?.detail, 'MRS to both mirrored ranks');
    });

    test('a command while dfi_ctrlupd_req is high', () async {
      final b = _Setup();
      final n = b.ready ~/ 4 + 2;
      b.s.ctrlupdReq.addAll({n, n + 1, n + 2});
      b.s.command((n + 1) * 4, const Ddr3Cmd.act(0, 1));
      final bench = Ddr3DfiDeviceBench(b.clk, b.dfi, b.device);
      await runUntil(
        b.clk,
        () => bench.violation != null || bench.cycle > n + 4,
        maxCycles: n + 20,
      );
      expect(bench.violation?.detail, 'command in an update');
    });

    test('a late dfi_phyupd_ack', () async {
      final b = _Setup();
      final n = b.ready ~/ 4 + 2;
      final bench = Ddr3DfiDeviceBench(b.clk, b.dfi, b.device, phyupdAt: {n});
      await runUntil(
        b.clk,
        () => bench.violation != null,
        maxCycles: n + b.dfi.config.tPhyupdResp + 20,
      );
      expect(bench.violation?.detail, contains('dfi_phyupd_ack'));
    });

    test('a delay request dropped before its ack', () async {
      final b = _Setup();
      final bench = Ddr3DfiDeviceBench(b.clk, b.dfi, b.device, dlyAckCycles: 5);
      b.s.delay(3, lane: 0, bit: 0, sel: Ddr3DlySel.readDq, value: 4);
      b.s.dlyHoldCycles = 2;
      await runUntil(
        b.clk,
        () => bench.violation != null || bench.cycle > 20,
        maxCycles: 30,
      );
      expect(bench.violation?.detail, contains('dfi_dly'));
    });
  });

  test('updates: ctrlupd ack while idle, phyupd answered', () async {
    final b = _Setup();
    final n = b.ready ~/ 4 + 2;
    b.s.ctrlupdReq.addAll({for (var i = n; i < n + 6; i++) i});
    b.s.phyupdAck.addAll({for (var i = n + 21; i < n + 26; i++) i});
    final bench = Ddr3DfiDeviceBench(
      b.clk,
      b.dfi,
      b.device,
      phyupdAt: {n + 20},
    );
    await runUntil(
      b.clk,
      () => bench.violation != null || bench.cycle > n + 30,
      maxCycles: n + 40,
    );
    expect(bench.violation, isNull);
    expect(b.s.ctrlupdAcks, [for (var i = n + 1; i <= n + 4; i++) i]);
  });

  test('delay port: load, steps, a missing delay acks unchanged', () async {
    final b = _Setup(hasOdelay: false);
    final bench = Ddr3DfiDeviceBench(b.clk, b.dfi, b.device);
    b.s
      ..delay(3, lane: 1, bit: 5, sel: Ddr3DlySel.readDq, value: 10)
      ..delay(3, lane: 1, bit: 5, sel: Ddr3DlySel.readDq, op: Ddr3DlyOp.stepUp)
      ..delay(3, lane: 0, bit: ddr3DlyBitDqs, sel: Ddr3DlySel.readDqs, value: 3)
      ..delay(
        3,
        lane: 0,
        bit: ddr3DlyBitDqs,
        sel: Ddr3DlySel.readDqs,
        op: Ddr3DlyOp.stepDown,
      )
      ..delay(
        3,
        lane: 0,
        bit: ddr3DlyBitDqs,
        sel: Ddr3DlySel.writeDqs,
        value: 9,
      );
    await runUntil(
      b.clk,
      () => bench.violation != null || b.s.dlyAcks.length == 5,
      maxCycles: 100,
    );
    expect(bench.violation, isNull);
    expect(b.s.dlyAcks.length, 5);
    // A lane level PHY keeps the read DQ delay under bit 0.
    expect(bench.delay(0, 1, 0, Ddr3DlySel.readDq), 11);
    expect(bench.delay(0, 0, ddr3DlyBitDqs, Ddr3DlySel.readDqs), 2);
    expect(bench.delay(0, 0, ddr3DlyBitDqs, Ddr3DlySel.writeDqs), 0);
  });

  test('write leveling: the DQS delay moves the sample', () async {
    final b = _Setup(hasOdelay: true);
    final s = b.s;
    final wl = b.ready ~/ 4 + 1;
    s.command(wl * 4, Ddr3Cmd.mrs(1, encodeMr1(writeLeveling: true)));
    // 20 taps of 78 ps put lane 1 past half of the 3000 ps clock.
    s.delay(
      1,
      lane: 1,
      bit: ddr3DlyBitDqs,
      sel: Ddr3DlySel.writeDqs,
      value: 20,
    );
    final strobe = wl + 40 ~/ 4 + 2;
    // DQS starts tWLDQSEN (25 nCK) after the MRS.
    s.wrlvlEn.addAll({for (var i = wl + 7; i < strobe + 20; i++) i});
    s.wrlvlStrobe.add(strobe);
    final bench = Ddr3DfiDeviceBench(b.clk, b.dfi, b.device);
    await runUntil(
      b.clk,
      () => bench.violation != null || s.wrlvlResps.isNotEmpty,
      maxCycles: strobe + 30,
    );
    expect(bench.violation, isNull);
    expect(s.wrlvlResps.single.$2, 0x1);
    expect(s.wrlvlResps.single.$1, greaterThan(strobe));
  });

  test('read on rank 1 needs dfi_rddata_cs 1', () async {
    const kc = HarborDdrConfig.kc705();
    final t = kc.timings;
    final c = t.clocks();
    final clk = SimpleClockGenerator(10).clk;
    final dfi = Ddr3Dfi(Ddr3DfiConfig.fromConfig(kc));
    final device = Ddr3DeviceCore(
      Ddr3DeviceGeometry.fromConfig(kc),
      t,
      ranks: 2,
      powerUpResetCycles: 8,
      resetToCkeCycles: 8,
    );
    final s = Ddr3DfiScript(clk, dfi)
      ..resetHighAt = 8
      ..ckeHighAt = 16;
    var cy = 16 + c.tXpr;
    for (final (mr, v) in [
      (2, encodeMr2(cwl: c.cwl)),
      (3, 0),
      (1, 0),
      (0, encodeMr0(cl: c.cl, wr: ddr3WrForMr(c.tWr))),
    ]) {
      s.command(cy, Ddr3Cmd.mrs(mr, v), rankMask: 3);
      cy += c.tMrd;
    }
    cy += c.tMod - c.tMrd;
    s.command(cy, const Ddr3Cmd.zqcl(rank: 1), rankMask: 2);
    cy += c.tZqInit;
    s.command(cy, const Ddr3Cmd.zqcl(), rankMask: 1);
    cy += c.tZqInit;
    s.command(cy, const Ddr3Cmd.act(0, 1, rank: 1), rankMask: 2);
    cy += c.tRcd;
    s.read(cy, const Ddr3Cmd.rd(0, 0, rank: 1), c.cl);
    final end = cy + c.cl + 20;
    final bench = Ddr3DfiDeviceBench(clk, dfi, device);
    await runUntil(
      clk,
      () => bench.violation != null || bench.slot > end,
      maxCycles: end ~/ 4 + 10,
    );
    bench.finish();
    expect(bench.violation, isNull);
    expect(s.readBeats.length, 8);
  });

  test('pins round trip through the decoder and the mirror', () {
    for (final cmd in const [
      Ddr3Cmd.act(5, 0x7FFF),
      Ddr3Cmd.rd(1, 0x7F8, bc4: true),
      Ddr3Cmd.rd(1, 0x3F0, ap: true),
      Ddr3Cmd.wr(7, 0x408),
      Ddr3Cmd.pre(4),
      Ddr3Cmd.prea(),
      Ddr3Cmd.ref(),
      Ddr3Cmd.mrs(2, 0x18),
      Ddr3Cmd.zqcl(),
      Ddr3Cmd.zqcs(),
    ]) {
      final pins = Ddr3Pins.of(cmd);
      expect(pins.decode(0).toString(), cmd.toString());
      expect(pins.mirrored().mirrored().decode(0).toString(), cmd.toString());
    }
    final m = Ddr3Pins.of(Ddr3Cmd.mrs(1, 0x0008)).mirrored();
    expect((m.bank, m.address), (2, 0x0010));
  });
}
