import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_device_core.dart';
import 'ddr3_dfi_bench.dart';

const _cfgDdr = HarborDdrConfig.artyS7(speedBin: Ddr3SpeedBin.s1600k);
final _t = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 3000);
final _c = _t.clocks();

/// Plays the init sequence and returns the first free slot.
int _init(Ddr3DfiScript s) {
  s
    ..resetHighAt = 8
    ..ckeHighAt = 16;
  var cy = 16 + _c.tXpr;
  for (final (mr, v) in [
    (2, encodeMr2(cwl: _c.cwl)),
    (3, 0),
    (1, encodeMr1()),
    (0, encodeMr0(cl: _c.cl, wr: ddr3WrForMr(_c.tWr))),
  ]) {
    s.command(cy, Ddr3Cmd.mrs(mr, v));
    cy += _c.tMrd;
  }
  cy += _c.tMod - _c.tMrd;
  s.command(cy, const Ddr3Cmd.zqcl());
  return cy + _c.tZqInit;
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  for (final ratio in [4, 8]) {
    for (final wrlat in [0, -2]) {
      test('1:$ratio write then read, tphyWrlat $wrlat', () async {
        final cfg = Ddr3DfiConfig.fromConfig(
          _cfgDdr,
          ratio: ratio,
          tphyWrlat: wrlat,
          tphyRdlat: 3,
        );
        final clk = SimpleClockGenerator(10).clk;
        final dfi = Ddr3Dfi(cfg);
        final device = Ddr3DeviceCore(
          Ddr3DeviceGeometry.fromConfig(_cfgDdr),
          _t,
          powerUpResetCycles: 8,
          resetToCkeCycles: 8,
        );
        final s = Ddr3DfiScript(clk, dfi);
        var cy = _init(s) + 1;
        final beats = [for (var i = 0; i < 8; i++) 0x1100 * (i + 1) + i];
        final masks = [0, 0, 1, 0, 0, 0, 0, 2];
        s.command(cy, const Ddr3Cmd.act(3, 0x55));
        cy += _c.tRcd;
        s.write(cy, const Ddr3Cmd.wr(3, 0x10), _c.cwl, beats, masks);
        final wrAt = cy;
        cy += _c.cwl + 4 + _c.tWtr;
        s.read(cy, const Ddr3Cmd.rd(3, 0x10), _c.cl);
        final end = cy + _c.cl + 3 + 4 * ratio;
        final bench = Ddr3DfiDeviceBench(clk, dfi, device);
        await runUntil(
          clk,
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
        expect(device.peek(3, 0x55, 0x13), beats[3]);
        expect(bench.commands.map((e) => e.$1), contains(wrAt));
      });
    }
  }

  test('write data one slot late is caught', () async {
    final cfg = Ddr3DfiConfig.fromConfig(_cfgDdr);
    final clk = SimpleClockGenerator(10).clk;
    final dfi = Ddr3Dfi(cfg);
    final device = Ddr3DeviceCore(
      Ddr3DeviceGeometry.fromConfig(_cfgDdr),
      _t,
      powerUpResetCycles: 8,
      resetToCkeCycles: 8,
    );
    final s = Ddr3DfiScript(clk, dfi);
    var cy = _init(s);
    s.command(cy, const Ddr3Cmd.act(0, 1));
    cy += _c.tRcd;
    s.write(
      cy,
      const Ddr3Cmd.wr(0, 0),
      _c.cwl + 1,
      List.filled(8, 1),
      List.filled(8, 0),
    );
    final bench = Ddr3DfiDeviceBench(clk, dfi, device);
    await runUntil(clk, () => bench.violation != null, maxCycles: cy ~/ 4 + 20);
    expect(bench.violation?.rule, 'write data');
  });

  test('a missing read enable is caught', () async {
    final cfg = Ddr3DfiConfig.fromConfig(_cfgDdr);
    final clk = SimpleClockGenerator(10).clk;
    final dfi = Ddr3Dfi(cfg);
    final device = Ddr3DeviceCore(
      Ddr3DeviceGeometry.fromConfig(_cfgDdr),
      _t,
      powerUpResetCycles: 8,
      resetToCkeCycles: 8,
    );
    final s = Ddr3DfiScript(clk, dfi);
    var cy = _init(s);
    s.command(cy, const Ddr3Cmd.act(0, 1));
    cy += _c.tRcd;
    s.command(cy, const Ddr3Cmd.rd(0, 0));
    final bench = Ddr3DfiDeviceBench(clk, dfi, device);
    await runUntil(clk, () => bench.violation != null, maxCycles: cy ~/ 4 + 20);
    expect(bench.violation?.rule, 'DFI');
  });

  test('pins round trip through the decoder', () {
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
      final back = Ddr3Pins.of(cmd).decode(0);
      expect(back.toString(), cmd.toString());
      expect(back.op, cmd.op);
    }
  });
}
