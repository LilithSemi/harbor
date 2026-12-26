/// Bench for the SPD reader tests: the reader, a timer file and the I2C bus
/// model on open drain lines.
library;

import 'dart:async';

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_front.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_spd.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_spd_reader.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'i2c_spd_model.dart';

const kc705 = HarborDdrConfig.kc705();

/// The kc705 parts with a case temperature above 85 C.
const kc705Hot = HarborDdrConfig(
  speedBin: Ddr3SpeedBin.s1600k,
  deviceWidth: 8,
  type: HarborDdrType.ddr3,
  size: 1024 * 1024 * 1024,
  dataWidth: 64,
  frequency: 400000000,
  ranks: 2,
  rowWidth: 16,
  colWidth: 11,
  casLatency: 6,
  density: DdrDensity.gb8,
  extendedTemp: true,
  spd: Ddr3SpdSource(i2cAddr: 0x50, muxAddr: 0x74, muxChannel: 6),
);

class SpdBuild {
  final HarborDdrConfig config;
  final int tCkPs;
  final int clockHz;
  final int busHz;

  const SpdBuild({
    this.config = kc705,
    int? tCkPs,
    this.clockHz = 200000,
    this.busHz = 100000,
  }) : tCkPs = tCkPs ?? 2500;

  /// Nanoseconds in one simulation time unit, 10 units per clock.
  int get nsPerUnit => 1000000000 ~/ clockHz ~/ 10;

  /// The timings the controller holds at reset.
  Ddr3Clocks get preset => Ddr3Timings.forPart(
    config.speedBin,
    config.density,
    tCkPs,
    deviceWidth: config.deviceWidth,
    extendedTemp: config.extendedTemp,
  ).clocks();
}

/// The reader, a timer file with geometry on its load port, and the open
/// drain bus lines.
class SpdTop extends Module {
  late final Ddr3SpdReader reader;
  late final Ddr3Timers timers;
  final busSda = Logic(name: 'bus_sda');
  final busScl = Logic(name: 'bus_scl');

  SpdTop(
    Logic clk,
    Logic reset,
    Logic sdaPull,
    Logic sclPull,
    Logic sclForce,
    SpdBuild b,
  ) : super(name: 'spd_top') {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    sdaPull = addInput('sda_pull', sdaPull);
    sclPull = addInput('scl_pull', sclPull);
    sclForce = addInput('scl_force', sclForce);
    final dfi = Ddr3DfiConfig.fromConfig(b.config);
    final maxGeo = Ddr3Geometry(
      colWidth: dfi.colWidth,
      rowWidth: dfi.rowWidth,
      ranks: dfi.ranks,
      sizeMb: (dfi.dataWidth << Ddr3AddressMap(dfi).burstAddrBits) >> 20,
    );
    final baseBits = dfi.bankWidth + (dfi.dataWidth ~/ 8).bitLength - 1;
    final load = Logic(name: 'load');
    final index = Logic(name: 'load_index', width: Ddr3Timers.indexWidth);
    final value = Logic(name: 'load_value', width: Ddr3Timers.valueWidth);
    final done = Logic(name: 'done');
    timers = Ddr3Timers(
      clk,
      reset,
      preset: b.preset,
      geometry: Ddr3Geometry.fromConfig(b.config),
      maxGeometry: maxGeo,
      baseBits: baseBits,
      start: done,
      load: load,
      loadIndex: index,
      loadValue: value,
    );
    reader = Ddr3SpdReader(
      clk,
      reset,
      sclIn: busScl | sclForce,
      sdaIn: busSda,
      source: b.config.spd!,
      clockHz: b.clockHz,
      busHz: b.busHz,
      tCkPs: b.tCkPs,
      dataWidth: dfi.dataWidth,
      maxGeometry: maxGeo,
      baseBits: baseBits,
      extendedTemp: b.config.extendedTemp,
    );
    load <= reader.load;
    index <= reader.loadIndex;
    value <= reader.loadValue;
    done <= reader.done;
    busSda <= ~(reader.sdaOe | sdaPull);
    busScl <= ~(reader.sclOe | sclPull);
  }
}

class SpdRun {
  final SpdTop top;
  final I2cSpdModel model;
  final SpdBuild build;

  /// Times in ns of the mux reset release and the first SDA fall.
  int? released;
  int? firstStart;

  /// First valid `status` value after reset.
  int? firstStatus;

  /// Clock cycles to `done`, or to the cycle limit.
  int cycles = 0;

  SpdRun(this.top, this.model, this.build);

  int get status => top.reader.status.value.toInt();
  bool get done => top.reader.done.value == LogicValue.one;
  int field(Ddr3TimerField f) => top.timers.field(f).value.toInt();
  int geo(Ddr3GeomField g) => top.timers.geo(g).value.toInt();
  int get loadErr => top.timers.loadErr.value.toInt();
}

Future<SpdRun> readSpd(
  List<int> image, {
  SpdBuild build = const SpdBuild(),
  I2cSpdMode mode = I2cSpdMode.good,
  I2cSpeed speed = I2cSpeed.standard,
  int muxAddr = 0x74,
  int stretchNs = 0,
  int stuckPulses = 0,
  bool stuckMain = false,
  bool sclStuckHigh = false,
  int maxCycles = 300000,
}) async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final sdaPull = Logic(name: 'sda_pull');
  final sclPull = Logic(name: 'scl_pull');
  final sclForce = Logic(name: 'scl_force');
  final top = SpdTop(clk, reset, sdaPull, sclPull, sclForce, build);
  await top.build();
  final spd = build.config.spd!;
  final model = I2cSpdModel(
    scl: top.busScl,
    sda: top.busSda,
    muxResetN: top.reader.muxResetN,
    image: image,
    muxAddr: muxAddr,
    spdAddr: spd.i2cAddr,
    muxChannel: spd.muxChannel!,
    mode: mode,
    speed: speed,
    nsPerUnit: build.nsPerUnit,
    stretchNs: stretchNs,
    stuckPulses: stuckPulses,
    stuckMain: stuckMain,
    aborted: sclStuckHigh
        ? () => top.reader.busErr.value == LogicValue.one
        : null,
  );
  sdaPull <= model.sdaLow;
  sclPull <= model.sclLow;
  final run = SpdRun(top, model, build);
  int now() => Simulator.time * build.nsPerUnit;
  top.reader.muxResetN.glitch.listen((e) {
    if (e.newValue == LogicValue.one) run.released ??= now();
  });
  top.busSda.glitch.listen((e) {
    if (e.previousValue == LogicValue.one &&
        e.newValue == LogicValue.zero &&
        top.busScl.value == LogicValue.one) {
      run.firstStart ??= now();
    }
  });
  top.reader.status.glitch.listen((e) {
    if (e.newValue.isValid) run.firstStatus ??= e.newValue.toInt();
  });
  sclForce.inject(sclStuckHigh ? 1 : 0);
  reset.inject(1);
  Simulator.registerAction(22, () => reset.put(0));
  // A bus timing violation ends the simulation, so the loop must not be
  // the one the run waits for.
  Simulator.setMaxSimTime(10 * maxCycles + 20);
  final sim = Simulator.run();
  var ended = false;
  unawaited(Simulator.simulationEnded.then((_) => ended = true));
  unawaited(() async {
    var i = 0;
    while (i < maxCycles && !run.done && !ended) {
      await clk.nextPosedge;
      i++;
    }
    run.cycles = i;
    if (!ended) await Simulator.endSimulation();
  }());
  await sim;
  return run;
}

Ddr3Clocks spdClocks(List<int> img, int tCk, {bool hot = false}) =>
    Ddr3SpdInfo.decode(img).timings!.toTimings(tCk, extendedTemp: hot).clocks();

Ddr3Geometry spdGeometry(List<int> img) {
  final i = Ddr3SpdInfo.decode(img);
  return Ddr3Geometry(
    colWidth: i.colWidth,
    rowWidth: i.rowWidth,
    ranks: i.ranks,
    sizeMb: i.capacityBytes >> 20,
  );
}

void expectLoaded(SpdRun r, Ddr3Clocks c, Ddr3Geometry g, {String? reason}) {
  for (final f in Ddr3TimerField.values) {
    expect(r.field(f), f.of(c), reason: '${f.name} $reason');
  }
  for (final f in Ddr3GeomField.values) {
    expect(r.geo(f), f.of(g), reason: '${f.name} $reason');
  }
  expect(r.loadErr, 0, reason: 'load_err $reason');
}

void expectPreset(SpdRun r) => expectLoaded(
  r,
  r.build.preset,
  Ddr3Geometry.fromConfig(r.build.config),
  reason: 'preset',
);
