import 'dart:async';

import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

final _preset = Ddr3Timings.forPart(
  Ddr3SpeedBin.s1600k,
  DdrDensity.gb2,
  2500,
).clocks();

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('widths hold the largest SPD value at 938 ps', () {
    for (final f in Ddr3TimerField.values) {
      expect(
        f.width,
        greaterThanOrEqualTo(f.maxValue.bitLength),
        reason: f.name,
      );
    }
    expect(Ddr3TimerField.tRfc.maxValue, greaterThanOrEqualTo(8700));
    expect(Ddr3TimerField.tRefi.maxValue, 7800000 ~/ 938);
    expect(Ddr3TimerField.cl.width, 4);
  });

  test('a preset value above its field width is rejected', () {
    final t = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 2500);
    final big = Ddr3Timings(
      tCk: t.tCk,
      cl: t.cl,
      cwl: t.cwl,
      tRcd: t.tRcd,
      tRp: t.tRp,
      tRas: t.tRas,
      tRc: t.tRc,
      tRrd: t.tRrd,
      tFaw: t.tFaw,
      tWr: t.tWr,
      tWtr: t.tWtr,
      tRtp: t.tRtp,
      tRfc: t.tRfc,
      tRefi: t.tRefi,
      tXpr: t.tXpr,
      tMod: 1000000,
      tMrd: t.tMrd,
      tZqInit: t.tZqInit,
      tZqOper: t.tZqOper,
      tZqCs: t.tZqCs,
      tCke: t.tCke,
      tXs: t.tXs,
      tDllk: t.tDllk,
    ).clocks();
    expect(
      () => Ddr3Timers(Logic(), Logic(), preset: big),
      throwsA(isA<ArgumentError>()),
    );
  });

  test(
    'reset loads the preset and the load port overwrites one field',
    () async {
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic();
      final load = Logic();
      final index = Logic(width: Ddr3Timers.indexWidth);
      final value = Logic(width: Ddr3Timers.valueWidth);
      final t = Ddr3Timers(
        clk,
        reset,
        preset: _preset,
        load: load,
        loadIndex: index,
        loadValue: value,
      );
      await t.build();

      reset.inject(1);
      load.inject(0);
      index.inject(0);
      value.inject(0);
      Simulator.setMaxSimTime(1000);
      unawaited(Simulator.run());

      await clk.nextPosedge;
      await clk.nextPosedge;
      reset.inject(0);
      await clk.nextPosedge;
      for (final f in Ddr3TimerField.values) {
        expect(t.field(f).value.toInt(), f.of(_preset), reason: f.name);
      }

      index.inject(Ddr3TimerField.tRfc.index);
      value.inject(0x123);
      load.inject(1);
      await clk.nextPosedge;
      load.inject(0);
      index.inject(Ddr3TimerField.cl.index);
      value.inject(0x3FFF);
      await clk.nextPosedge;
      await clk.nextPosedge;
      expect(t.field(Ddr3TimerField.tRfc).value.toInt(), 0x123);
      expect(t.field(Ddr3TimerField.cl).value.toInt(), _preset.cl);
      expect(t.field(Ddr3TimerField.tRp).value.toInt(), _preset.tRp);

      // A wide value keeps only the low bits of the field.
      index.inject(Ddr3TimerField.cl.index);
      value.inject(0x1F7);
      load.inject(1);
      await clk.nextPosedge;
      load.inject(0);
      await clk.nextPosedge;
      expect(t.field(Ddr3TimerField.cl).value.toInt(), 7);

      reset.inject(1);
      await clk.nextPosedge;
      await clk.nextPosedge;
      expect(t.field(Ddr3TimerField.tRfc).value.toInt(), _preset.tRfc);
      Simulator.endSimulation();
      await Simulator.simulationEnded;
    },
  );

  test('names are unique per preset', () {
    final a = Ddr3Timers(Logic(), Logic(), preset: _preset);
    final b = Ddr3Timers(
      Logic(),
      Logic(),
      preset: Ddr3Timings.forPart(
        Ddr3SpeedBin.s1600k,
        DdrDensity.gb4,
        2500,
      ).clocks(),
    );
    expect(a.definitionName, isNot(b.definitionName));
  });
}
