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

class _Bench {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic();
  final start = Logic();
  final load = Logic();
  final index = Logic(width: Ddr3Timers.indexWidth);
  final value = Logic(width: Ddr3Timers.valueWidth);
  late final Ddr3Timers t;

  Future<void> boot({
    Ddr3Geometry? geometry,
    Ddr3Geometry? max,
    int baseBits = 0,
  }) async {
    t = Ddr3Timers(
      clk,
      reset,
      preset: _preset,
      geometry: geometry,
      maxGeometry: max,
      baseBits: baseBits,
      start: start,
      load: load,
      loadIndex: index,
      loadValue: value,
    );
    await t.build();
    reset.inject(1);
    start.inject(0);
    load.inject(0);
    index.inject(0);
    value.inject(0);
    Simulator.setMaxSimTime(2000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    await clk.nextPosedge;
    reset.inject(0);
    await clk.nextPosedge;
  }

  Future<void> write(Ddr3TimerField f, int v, {int? rawIndex}) async {
    index.inject(rawIndex ?? f.index);
    value.inject(v);
    load.inject(1);
    await clk.nextPosedge;
    load.inject(0);
    await clk.nextPosedge;
  }

  int get(Ddr3TimerField f) => t.field(f).value.toInt();
  bool get err => t.loadErr.value == LogicValue.one;

  Future<void> end() async {
    Simulator.endSimulation();
    await Simulator.simulationEnded;
  }
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('with no load port every field is the preset with no clock', () async {
    final t = Ddr3Timers(Logic(), Logic(), preset: _preset);
    await t.build();
    for (final f in Ddr3TimerField.values) {
      expect(t.field(f).value.toInt(), f.of(_preset), reason: f.name);
    }
    expect(t.loadErr.value.toInt(), 0);
    expect(t.geoOk.value.toInt(), 1);
  });

  test('geometry presets at reset and loads in range before start', () async {
    final b = _Bench();
    await b.boot(
      geometry: const Ddr3Geometry(
        colWidth: 11,
        rowWidth: 16,
        ranks: 2,
        sizeMb: 16384,
      ),
      baseBits: 6,
    );
    int geo(Ddr3GeomField g) => b.t.geo(g).value.toInt();
    Future<void> load(Ddr3GeomField g, int v) =>
        b.write(Ddr3TimerField.cl, v, rawIndex: g.loadIndex);
    expect(geo(Ddr3GeomField.colWidth), 11);
    expect(geo(Ddr3GeomField.sizeMb), 16384);
    await load(Ddr3GeomField.colWidth, 10);
    await load(Ddr3GeomField.rowWidth, 14);
    await load(Ddr3GeomField.ranks, 1);
    await load(Ddr3GeomField.sizeMb, 1024);
    expect(b.err, isFalse);
    expect(geo(Ddr3GeomField.colWidth), 10);
    expect(geo(Ddr3GeomField.rowWidth), 14);
    expect(geo(Ddr3GeomField.ranks), 1);
    expect(geo(Ddr3GeomField.sizeMb), 1024);
    await load(Ddr3GeomField.colWidth, 12);
    expect(b.err, isTrue);
    expect(geo(Ddr3GeomField.colWidth), 10);
    await b.end();
  });

  test('start refuses a size past the loaded capacity', () async {
    final b = _Bench();
    await b.boot(
      geometry: const Ddr3Geometry(
        colWidth: 11,
        rowWidth: 16,
        ranks: 2,
        sizeMb: 16384,
      ),
      baseBits: 6,
    );
    Future<void> load(Ddr3GeomField g, int v) =>
        b.write(Ddr3TimerField.cl, v, rawIndex: g.loadIndex);
    bool ok() => b.t.geoOk.value == LogicValue.one;
    expect(ok(), isTrue);
    await load(Ddr3GeomField.colWidth, 10);
    await load(Ddr3GeomField.rowWidth, 14);
    await load(Ddr3GeomField.ranks, 1);
    expect(b.err, isFalse);
    expect(ok(), isFalse);
    b.start.inject(1);
    await b.clk.nextPosedge;
    await b.clk.nextPosedge;
    expect(b.err, isTrue);
    await b.end();
  });

  test('timer loads stop at the largest JEDEC or SPD value', () async {
    final b = _Bench();
    await b.boot();
    await b.write(Ddr3TimerField.cl, 14);
    expect(b.err, isFalse);
    expect(b.get(Ddr3TimerField.cl), 14);
    await b.write(Ddr3TimerField.cwl, 10);
    expect(b.err, isFalse);
    await b.write(Ddr3TimerField.cwl, 11);
    expect(b.err, isTrue);
    expect(b.get(Ddr3TimerField.cwl), 10);
    await b.write(Ddr3TimerField.cl, 15);
    expect(b.get(Ddr3TimerField.cl), 14);
    await b.end();
  });

  test('widths hold the largest SPD or JEDEC value at 938 ps', () {
    for (final f in Ddr3TimerField.values) {
      expect(f.width, f.maxValue.bitLength, reason: f.name);
    }
    expect(Ddr3TimerField.tRfc.maxValue, greaterThanOrEqualTo(8700));
    expect(Ddr3TimerField.tRefi.maxValue, 7800000 ~/ 938);
    expect(Ddr3TimerField.cl.width, 4);
    expect(Ddr3TimerField.tXpdll.maxValue, 26);
    expect(Ddr3TimerField.tWlmrd.maxValue, 40);
    expect(Ddr3TimerField.tCkesr.maxValue, 9);
    expect(Ddr3TimerField.values.map((f) => f.name), isNot(contains('al')));
  });

  test('a preset CWL below 5 is rejected with a clear message', () {
    final t = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 2500);
    expect(
      () => Ddr3Timers(Logic(), Logic(), preset: t.copyWith(cwl: 4).clocks()),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.toString(),
          'message',
          allOf(contains('cwl'), contains('below 5')),
        ),
      ),
    );
    expect(
      () => Ddr3Timers(Logic(), Logic(), preset: t.clocks()),
      returnsNormally,
    );
  });

  test('a preset value above its field width is rejected', () {
    final t = Ddr3Timings.forPart(Ddr3SpeedBin.s1600k, DdrDensity.gb2, 2500);
    final big = t.copyWith(tMod: 1000000).clocks();
    expect(
      () => Ddr3Timers(Logic(), Logic(), preset: big),
      throwsA(isA<ArgumentError>()),
    );
  });

  test(
    'reset loads the preset and a load before start changes one field',
    () async {
      final b = _Bench();
      await b.boot();
      for (final f in Ddr3TimerField.values) {
        expect(b.get(f), f.of(_preset), reason: f.name);
      }
      await b.write(Ddr3TimerField.tRfc, 0x123);
      await b.write(Ddr3TimerField.tWlo, 7);
      expect(b.get(Ddr3TimerField.tRfc), 0x123);
      expect(b.get(Ddr3TimerField.tWlo), 7);
      expect(b.get(Ddr3TimerField.tRp), _preset.tRp);
      expect(b.err, isFalse);

      b.reset.inject(1);
      await b.clk.nextPosedge;
      await b.clk.nextPosedge;
      expect(b.get(Ddr3TimerField.tRfc), _preset.tRfc);
      await b.end();
    },
  );

  test('a value wider than the field sets load_err', () async {
    final b = _Bench();
    await b.boot();
    await b.write(Ddr3TimerField.cl, 0x17);
    expect(b.get(Ddr3TimerField.cl), _preset.cl);
    expect(b.err, isTrue);
    // Sticky: a good load later does not clear it.
    await b.write(Ddr3TimerField.cl, 7);
    expect(b.err, isTrue);
    expect(b.get(Ddr3TimerField.cl), 7);
    await b.end();
  });

  for (final f in [Ddr3TimerField.cwl, Ddr3TimerField.cl]) {
    test('a ${f.name} below 5 sets load_err', () async {
      final b = _Bench();
      await b.boot();
      await b.write(f, 0);
      expect(b.err, isTrue);
      expect(b.get(f), f.of(_preset));
      await b.end();
    });
  }

  test('an index past the last field sets load_err', () async {
    final b = _Bench();
    await b.boot();
    await b.write(Ddr3TimerField.cl, 3, rawIndex: Ddr3TimerField.values.length);
    expect(b.err, isTrue);
    for (final f in Ddr3TimerField.values) {
      expect(b.get(f), f.of(_preset), reason: f.name);
    }
    await b.end();
  });

  test('a load after start sets load_err and changes nothing', () async {
    final b = _Bench();
    await b.boot();
    b.start.inject(1);
    await b.clk.nextPosedge;
    b.start.inject(0);
    await b.write(Ddr3TimerField.tRp, 9);
    expect(b.get(Ddr3TimerField.tRp), _preset.tRp);
    expect(b.err, isTrue);

    b.reset.inject(1);
    await b.clk.nextPosedge;
    await b.clk.nextPosedge;
    b.reset.inject(0);
    await b.clk.nextPosedge;
    expect(b.err, isFalse);
    await b.write(Ddr3TimerField.tRp, 9);
    expect(b.get(Ddr3TimerField.tRp), 9);
    await b.end();
  });

  test('a load in the start cycle is refused', () async {
    final b = _Bench();
    await b.boot();
    b.start.inject(1);
    await b.write(Ddr3TimerField.tRp, 9);
    expect(b.get(Ddr3TimerField.tRp), _preset.tRp);
    expect(b.err, isTrue);
    await b.end();
  });

  test('names are unique per preset and port set', () {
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
    final c = Ddr3Timers(
      Logic(),
      Logic(),
      preset: _preset,
      start: Logic(),
      load: Logic(),
      loadIndex: Logic(width: Ddr3Timers.indexWidth),
      loadValue: Logic(width: Ddr3Timers.valueWidth),
    );
    expect({a.definitionName, b.definitionName, c.definitionName}.length, 3);
  });
}
