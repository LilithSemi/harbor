import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_init.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_device_core.dart';
import 'ddr3_dfi_bench.dart';

/// Timers and init on a DFI, with the init command on phase 0.
class _InitTop extends Module {
  late final Ddr3Init init;

  _InitTop(
    Logic clk,
    Logic reset,
    Logic start,
    Ddr3Dfi dfi, {
    required Ddr3Clocks preset,
    required int tCkPs,
    required bool fastInit,
    Ddr3Rtt rttNom = Ddr3Rtt.off,
    int readyTimeout = 1 << 24,
  }) : super(name: 'init_top') {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    start = addInput('start', start);
    final d = dfi.clone()
      ..connectIO(
        this,
        dfi,
        inputTags: {PairDirection.fromProvider},
        outputTags: {PairDirection.fromConsumer},
      );
    final c = d.config;
    final timers = Ddr3Timers(clk, reset, preset: preset);
    init = Ddr3Init(
      clk,
      reset,
      start: start,
      phyReady: d.initComplete,
      timers: timers,
      dfi: c,
      tCkPs: tCkPs,
      fastInit: fastInit,
      rttNom: rttNom,
      readyTimeout: readyTimeout,
    );
    addOutput('done') <= init.done;
    addOutput('failed') <= init.failed;

    Logic rep(Logic x) => [for (var p = 0; p < c.ratio; p++) x].rconcat();
    Logic phase0(Logic x, Logic idle) =>
        [x, for (var p = 1; p < c.ratio; p++) idle].rconcat();
    final ones = (int w) => Const((1 << w) - 1, width: w);

    d.resetN <= init.resetN;
    d.cke <= rep(init.cke.replicate(c.ranks));
    d.csN <= phase0(init.csN, ones(c.ranks));
    d.odt <= Const(0, width: d.odt.width);
    d.rasN <= phase0(init.rasN, Const(1));
    d.casN <= phase0(init.casN, Const(1));
    d.weN <= phase0(init.weN, Const(1));
    d.bank <= phase0(init.bank, Const(0, width: c.bankWidth));
    d.address <= phase0(init.address, Const(0, width: c.addressWidth));
    for (final l in [
      d.wrdataEn,
      d.wrdata,
      d.wrdataMask,
      d.rddataEn,
      d.wrlvlEn,
      d.wrlvlStrobe,
      d.rdlvlGateEn,
      d.dlyLoad,
      d.dlySel,
      d.dlyValue,
    ]) {
      l <= Const(0, width: l.width);
    }
    d.initStart <= init.initStart;
  }
}

class _Preset {
  final String name;
  final HarborDdrConfig config;
  final int deviceWidth;

  const _Preset(this.name, this.config, this.deviceWidth);

  Ddr3Timings get timings => Ddr3Timings.forPart(
    Ddr3SpeedBin.s1600k,
    config.density,
    config.tCkPs,
    deviceWidth: deviceWidth,
  );
}

const _presets = [
  _Preset('artyS7', HarborDdrConfig.artyS7(), 16),
  _Preset('ax7203', HarborDdrConfig.ax7203(), 16),
  _Preset('orangeCrab', HarborDdrConfig.orangeCrab(), 16),
  _Preset('kc705', HarborDdrConfig.kc705(), 8),
];

class _Run {
  final Ddr3DfiDeviceBench bench;
  final _InitTop top;
  final Ddr3DeviceCore device;

  _Run(this.bench, this.top, this.device);
}

Future<_Run> _run(
  _Preset p,
  int ratio, {
  Ddr3Clocks? preset,
  bool fastInit = true,
  bool fastModel = true,
  bool start = true,
  Ddr3Rtt rttNom = Ddr3Rtt.off,
  int readyTimeout = 1 << 24,
  int maxCycles = 4000,
}) async {
  final t = p.timings;
  final cfg = Ddr3DfiConfig.fromConfig(p.config, ratio: ratio);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final startIn = Logic(name: 'start');
  final dfi = Ddr3Dfi(cfg);
  final top = _InitTop(
    clk,
    reset,
    startIn,
    dfi,
    preset: preset ?? t.clocks(),
    tCkPs: p.config.tCkPs,
    fastInit: fastInit,
    rttNom: rttNom,
    readyTimeout: readyTimeout,
  );
  await top.build();
  final device = Ddr3DeviceCore(
    Ddr3DeviceGeometry.fromConfig(p.config),
    t,
    ranks: p.config.ranks,
    powerUpResetCycles: fastModel ? top.init.powerUpCk : null,
    resetToCkeCycles: fastModel ? top.init.resetToCkeCk : null,
  );
  final bench = Ddr3DfiDeviceBench(clk, dfi, device);
  reset.inject(1);
  startIn.inject(start ? 1 : 0);
  Simulator.registerAction(22, () => reset.put(0));
  await runUntil(
    clk,
    () =>
        bench.violation != null ||
        top.init.done.value == LogicValue.one ||
        top.init.failed.value == LogicValue.one,
    maxCycles: maxCycles,
  );
  bench.finish();
  return _Run(bench, top, device);
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  for (final p in _presets) {
    for (final ratio in [4, 8]) {
      test('${p.name} 1:$ratio init passes the model', () async {
        final r = await _run(p, ratio);
        expect(r.bench.violation, isNull);
        expect(r.top.init.done.value == LogicValue.one, isTrue);
        expect(r.top.init.state.value.toInt(), Ddr3InitState.done.index);
        final c = p.timings.clocks();
        for (var rank = 0; rank < p.config.ranks; rank++) {
          expect(r.device.initDone(rank: rank), isTrue);
          expect(r.device.readLatency(rank: rank), c.cl);
          expect(r.device.writeLatency(rank: rank), c.cwl);
          final mr0 = r.device.modeRegister(0, rank: rank);
          expect(
            mr0,
            encodeMr0(cl: c.cl, wr: ddr3WrForMr(c.tWr)),
            reason: 'MR0 0x${mr0.toRadixString(16)}',
          );
        }
        final ops = r.bench.commands.map((e) => e.$2).toList();
        final perRank = [
          for (final cmd in ops.where((c) => c.rank == 0))
            cmd.op == Ddr3Op.mrs ? 'MR${cmd.bank}' : cmd.op.name,
        ];
        expect(perRank, ['MR2', 'MR3', 'MR1', 'MR0', 'zqcl']);
        expect(ops.length, 5 * p.config.ranks);
        // Done comes no sooner than tZQinit after ZQCL.
        final zq = r.bench.commands.last.$1;
        expect(r.bench.slot - zq, greaterThanOrEqualTo(c.tZqInit));
        expect(
          r.bench.ckeSlot! - r.bench.resetReleaseSlot!,
          greaterThanOrEqualTo(r.top.init.resetToCkeCk),
        );
      });
    }
  }

  test('artyS7 1:8 full length power up passes', () async {
    final r = await _run(
      _presets[0],
      8,
      fastInit: false,
      fastModel: false,
      maxCycles: 40000,
    );
    expect(r.bench.violation, isNull);
    expect(r.top.init.done.value == LogicValue.one, isTrue);
    expect(r.bench.resetReleaseSlot, greaterThanOrEqualTo(200000000 ~/ 3000));
  });

  test('Rtt_Nom in MR1 passes with ODT held low', () async {
    final r = await _run(_presets[0], 4, rttNom: Ddr3Rtt.rzq4);
    expect(r.bench.violation, isNull);
    expect(r.device.modeRegister(1) & 0x244, isNot(0));
  });

  group('the bench catches a bad init', () {
    test('a short tMOD before ZQCL', () async {
      final p = _presets[1];
      final c = p.timings;
      final short = Ddr3Timings(
        tCk: c.tCk,
        cl: c.cl,
        cwl: c.cwl,
        tRcd: c.tRcd,
        tRp: c.tRp,
        tRas: c.tRas,
        tRc: c.tRc,
        tRrd: c.tRrd,
        tFaw: c.tFaw,
        tWr: c.tWr,
        tWtr: c.tWtr,
        tRtp: c.tRtp,
        tRfc: c.tRfc,
        tRefi: c.tRefi,
        tXpr: c.tXpr,
        tMod: 4 * c.tCk,
        tMrd: c.tMrd,
        tZqInit: c.tZqInit,
        tZqOper: c.tZqOper,
        tZqCs: c.tZqCs,
        tCke: c.tCke,
        tXs: c.tXs,
        tDllk: c.tDllk,
      ).clocks();
      final r = await _run(p, 4, preset: short);
      expect(r.bench.violation?.rule, 'tMOD');
    });

    test('a fast power up on a full length model', () async {
      final r = await _run(_presets[1], 4, fastModel: false);
      expect(r.bench.violation?.rule, 'reset');
    });

    test('MR3 before MR2', () async {
      final p = _presets[0];
      final c = p.timings.clocks();
      final cfg = Ddr3DfiConfig.fromConfig(p.config);
      final clk = SimpleClockGenerator(10).clk;
      final dfi = Ddr3Dfi(cfg);
      final device = Ddr3DeviceCore(
        Ddr3DeviceGeometry.fromConfig(p.config),
        p.timings,
        powerUpResetCycles: 8,
        resetToCkeCycles: 8,
      );
      final script = Ddr3DfiScript(clk, dfi)
        ..resetHighAt = 8
        ..ckeHighAt = 16;
      final first = 16 + c.tXpr;
      script
        ..command(first, Ddr3Cmd.mrs(3, 0))
        ..command(first + c.tMrd, Ddr3Cmd.mrs(2, encodeMr2(cwl: c.cwl)));
      final bench = Ddr3DfiDeviceBench(clk, dfi, device);
      await runUntil(clk, () => bench.violation != null, maxCycles: 200);
      expect(bench.violation?.rule, 'init order');
    });
  });

  test('init waits for start and fails after the timeout', () async {
    final r = await _run(_presets[0], 4, start: false, readyTimeout: 50);
    expect(r.bench.violation, isNull);
    expect(r.top.init.failed.value == LogicValue.one, isTrue);
    expect(r.top.init.done.value == LogicValue.one, isFalse);
    expect(r.top.init.resetN.value == LogicValue.one, isFalse);
    expect(r.top.init.state.value.toInt(), Ddr3InitState.failed.index);
  });

  test('definition names differ per parameter set', () {
    final cfg4 = Ddr3DfiConfig.fromConfig(const HarborDdrConfig.artyS7());
    final cfg8 = Ddr3DfiConfig.fromConfig(
      const HarborDdrConfig.artyS7(),
      ratio: 8,
    );
    final timers = Ddr3Timers(
      Logic(),
      Logic(),
      preset: _presets[0].timings.clocks(),
    );
    Ddr3Init make(Ddr3DfiConfig c, {bool fast = false}) => Ddr3Init(
      Logic(),
      Logic(),
      start: Logic(),
      phyReady: Logic(),
      timers: timers,
      dfi: c,
      tCkPs: 3000,
      fastInit: fast,
    );
    final names = {
      make(cfg4).definitionName,
      make(cfg8).definitionName,
      make(cfg4, fast: true).definitionName,
    };
    expect(names.length, 3);
  });
}
