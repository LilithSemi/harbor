import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_init.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_device_core.dart';
import 'ddr3_dfi_bench.dart';

/// Timers, init and the address mirror on a DFI, with the init command on
/// phase 0. Timer loads come in on `load`, `load_index` and `load_value`.
class _InitTop extends Module {
  late final Ddr3Init init;
  late final Ddr3Timers timers;

  _InitTop(
    Logic clk,
    Logic reset,
    Logic start,
    Logic mirror,
    Logic load,
    Logic loadIndex,
    Logic loadValue,
    Ddr3Dfi dfi, {
    Logic? hold,
    required Ddr3Clocks preset,
    required int tCkPs,
    required bool fastInit,
    Ddr3Rtt rttNom = Ddr3Rtt.off,
    bool extendedTemp = false,
    int readyTimeout = 1 << 24,
  }) : super(name: 'init_top') {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    start = addInput('start', start);
    mirror = addInput('mirror', mirror);
    load = addInput('load', load);
    loadIndex = addInput('load_index', loadIndex, width: loadIndex.width);
    loadValue = addInput('load_value', loadValue, width: loadValue.width);
    if (hold != null) hold = addInput('hold', hold);
    final d = dfi.clone()
      ..connectIO(
        this,
        dfi,
        inputTags: {PairDirection.fromProvider},
        outputTags: {PairDirection.fromConsumer},
      );
    final c = d.config;
    timers = Ddr3Timers(
      clk,
      reset,
      preset: preset,
      start: start,
      load: load,
      loadIndex: loadIndex,
      loadValue: loadValue,
    );
    init = Ddr3Init(
      clk,
      reset,
      start: start,
      phyReady: d.initComplete,
      hold: hold,
      timers: timers,
      dfi: c,
      tCkPs: tCkPs,
      fastInit: fastInit,
      rttNom: rttNom,
      extendedTemp: extendedTemp,
      readyTimeout: readyTimeout,
    );

    Logic rep(Logic x) => [for (var p = 0; p < c.ratio; p++) x].rconcat();
    Logic phase0(Logic x, Logic idle) =>
        [x, for (var p = 1; p < c.ratio; p++) idle].rconcat();
    Const ones(int w) => Const((1 << w) - 1, width: w);

    final csN = phase0(init.csN, ones(c.ranks));
    final m = Ddr3AddrMirror(
      csN: csN,
      bank: phase0(init.bank, Const(0, width: c.bankWidth)),
      address: phase0(init.address, Const(0, width: c.addressWidth)),
      mirror: mirror,
      config: c,
    );
    d.resetN <= init.resetN;
    d.cke <= rep(init.cke.replicate(c.ranks));
    d.csN <= csN;
    d.odt <= rep(init.odt);
    d.rasN <= phase0(init.rasN, Const(1));
    d.casN <= phase0(init.casN, Const(1));
    d.weN <= phase0(init.weN, Const(1));
    d.bank <= m.bankOut;
    d.address <= m.addressOut;
    for (final l in [
      d.wrdataEn,
      d.wrdata,
      d.wrdataMask,
      d.rddataEn,
      d.rddataCs,
      d.ctrlupdReq,
      d.phyupdAck,
      d.wrlvlEn,
      d.wrlvlStrobe,
      d.rdlvlGateEn,
      d.dlyReq,
      d.dlyRank,
      d.dlyLane,
      d.dlyBit,
      d.dlySel,
      d.dlyOp,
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

  const _Preset(this.name, this.config);

  Ddr3Timings get timings => config.timings;
}

const _presets = [
  _Preset('artyS7', HarborDdrConfig.artyS7()),
  _Preset('ax7203', HarborDdrConfig.ax7203()),
  _Preset('orangeCrab', HarborDdrConfig.orangeCrab()),
  _Preset('kc705', HarborDdrConfig.kc705()),
];

class _Run {
  final Ddr3DfiDeviceBench bench;
  final _InitTop top;
  final Ddr3DeviceCore device;

  _Run(this.bench, this.top, this.device);
}

bool _high(Logic l) => l.value == LogicValue.one;

Future<_Run> _run(
  _Preset p,
  int ratio, {
  Ddr3Clocks? preset,
  bool fastInit = true,
  bool fastModel = true,
  bool start = true,
  bool mirror = false,
  bool modelMirror = false,
  Ddr3Rtt rttNom = Ddr3Rtt.off,
  int readyTimeout = 1 << 24,
  int maxCycles = 4000,
}) async {
  final t = p.timings;
  final cfg = Ddr3DfiConfig.fromConfig(p.config, ratio: ratio);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final startIn = Logic(name: 'start');
  final mirrorIn = Logic(name: 'mirror');
  final load = Logic(name: 'load');
  final index = Logic(name: 'index', width: Ddr3Timers.indexWidth);
  final value = Logic(name: 'value', width: Ddr3Timers.valueWidth);
  final dfi = Ddr3Dfi(cfg);
  final top = _InitTop(
    clk,
    reset,
    startIn,
    mirrorIn,
    load,
    index,
    value,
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
    sharedZq: true,
  )..mirrorOddRanks = modelMirror;
  final bench = Ddr3DfiDeviceBench(clk, dfi, device);
  reset.inject(1);
  startIn.inject(start ? 1 : 0);
  mirrorIn.inject(mirror ? 1 : 0);
  load.inject(0);
  index.inject(0);
  value.inject(0);
  Simulator.registerAction(22, () => reset.put(0));
  await runUntil(
    clk,
    () =>
        bench.violation != null ||
        _high(top.init.done) ||
        _high(top.init.failed),
    maxCycles: maxCycles,
  );
  bench.finish();
  return _Run(bench, top, device);
}

/// MRS and ZQCL commands from init, read on the init outputs.
class _Mrs {
  final Map<int, int> mr = {};
  bool zq = false;
}

/// Loads [loads] into the timers, starts init and records what it sends to
/// rank 0 up to the first ZQCL or a failure. No device model: this checks
/// the mode register values only.
Future<(_Mrs, int, int)> _sweep(
  Map<Ddr3TimerField, int> loads, {
  bool hot = false,
  Ddr3Clocks? preset,
  int loadErr = 0,
  bool inReady = false,
}) async {
  const p = HarborDdrConfig.ax7203();
  final cfg = Ddr3DfiConfig.fromConfig(p);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final startIn = Logic(name: 'start');
  final mirrorIn = Logic(name: 'mirror');
  final load = Logic(name: 'load');
  final index = Logic(name: 'index', width: Ddr3Timers.indexWidth);
  final value = Logic(name: 'value', width: Ddr3Timers.valueWidth);
  final dfi = Ddr3Dfi(cfg);
  final top = _InitTop(
    clk,
    reset,
    startIn,
    mirrorIn,
    load,
    index,
    value,
    dfi,
    preset: preset ?? p.timings.clocks(),
    tCkPs: p.tCkPs,
    fastInit: true,
    extendedTemp: hot,
  );
  await top.build();
  final seen = _Mrs();
  final init = top.init;
  clk.negedge.listen((_) {
    if (init.csN.value != LogicValue.zero) return;
    final pins = Ddr3Pins(
      _high(init.rasN),
      _high(init.casN),
      _high(init.weN),
      init.bank.value.toInt(),
      init.address.value.toInt(),
    ).decode(0);
    if (pins.op == Ddr3Op.mrs) seen.mr[pins.bank] = pins.row;
    if (pins.op == Ddr3Op.zqcl) seen.zq = true;
  });
  dfi.initComplete.inject(1);
  reset.inject(1);
  startIn.inject(0);
  mirrorIn.inject(0);
  load.inject(0);
  index.inject(0);
  value.inject(0);
  Simulator.registerAction(22, () => reset.put(0));
  final run = Simulator.run();
  Simulator.setMaxSimTime(20000);
  await clk.nextPosedge;
  await clk.nextPosedge;
  await clk.nextPosedge;
  while (inReady && init.state.value.toInt() != Ddr3InitState.ready.index) {
    await clk.nextPosedge;
  }
  for (final e in loads.entries) {
    index.inject(e.key.index);
    value.inject(e.value);
    load.inject(1);
    await clk.nextPosedge;
  }
  load.inject(0);
  startIn.inject(1);
  for (var i = 0; i < 1500 && !seen.zq && !_high(init.failed); i++) {
    await clk.nextPosedge;
  }
  final err = top.timers.loadErr.value.toInt();
  final code = init.failCode.value.toInt();
  Simulator.endSimulation();
  await run;
  expect(err, loadErr, reason: 'load_err');
  return (seen, code, init.state.value.toInt());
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
        expect(_high(r.top.init.done), isTrue);
        expect(r.top.init.state.value.toInt(), Ddr3InitState.done.index);
        expect(r.top.init.failCode.value.toInt(), 0);
        final c = p.timings.clocks();
        for (var rank = 0; rank < p.config.ranks; rank++) {
          expect(r.device.initDone(rank: rank), isTrue);
          expect(r.device.readLatency(rank: rank), c.cl);
          expect(r.device.writeLatency(rank: rank), c.cwl);
          expect(
            r.device.modeRegister(0, rank: rank),
            encodeMr0(cl: c.cl, wr: ddr3WrForMr(c.tWr)),
          );
        }
        for (var rank = 0; rank < p.config.ranks; rank++) {
          final mine = [
            for (final (_, cmd) in r.bench.commands)
              if (cmd.rank == rank)
                cmd.op == Ddr3Op.mrs ? 'MR${cmd.bank}' : cmd.op.name,
          ];
          expect(mine, ['MR2', 'MR3', 'MR1', 'MR0', 'zqcl']);
        }
        // One rank per command, and the ZQCLs tZQinit apart.
        final slots = r.bench.commands.map((e) => e.$1).toList();
        expect(slots.toSet().length, slots.length);
        final zqs = [
          for (final (s, cmd) in r.bench.commands)
            if (cmd.op == Ddr3Op.zqcl) s,
        ];
        for (var i = 1; i < zqs.length; i++) {
          expect(zqs[i] - zqs[i - 1], greaterThanOrEqualTo(c.tZqInit));
        }
        expect(r.bench.slot - zqs.last, greaterThanOrEqualTo(c.tZqInit));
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
    expect(_high(r.top.init.done), isTrue);
    expect(r.bench.resetReleaseSlot, greaterThanOrEqualTo(200000000 ~/ 3000));
  });

  test('Rtt_Nom in MR1 passes with ODT held low', () async {
    final r = await _run(_presets[0], 4, rttNom: Ddr3Rtt.rzq4);
    expect(r.bench.violation, isNull);
    expect(r.device.modeRegister(1) & 0x244, isNot(0));
  });

  group('rank 1 mirroring', () {
    final kc = _presets[3];

    test('MR values land in the right register on a mirrored rank', () async {
      final r = await _run(
        kc,
        4,
        mirror: true,
        modelMirror: true,
        rttNom: Ddr3Rtt.rzq4,
      );
      expect(r.bench.violation, isNull);
      final c = kc.timings.clocks();
      for (var rank = 0; rank < 2; rank++) {
        expect(
          r.device.modeRegister(1, rank: rank),
          encodeMr1(rttNom: Ddr3Rtt.rzq4),
        );
        expect(r.device.modeRegister(2, rank: rank), encodeMr2(cwl: c.cwl));
        expect(
          r.device.modeRegister(0, rank: rank),
          encodeMr0(cl: c.cl, wr: ddr3WrForMr(c.tWr)),
        );
      }
    });

    test('a mirrored rank without the swap breaks the init order', () async {
      final r = await _run(kc, 4, modelMirror: true);
      expect(r.bench.violation?.rule, 'init order');
      expect(r.bench.violation?.detail, contains('r1'));
    });

    test('the swap on a plain rank breaks the init order', () async {
      final r = await _run(kc, 4, mirror: true);
      expect(r.bench.violation?.rule, 'init order');
    });
  });

  group('the bench catches a bad init', () {
    test('a short tMOD before ZQCL', () async {
      final p = _presets[1];
      final c = p.timings;
      final short = c.copyWith(tMod: 4 * c.tCk).clocks();
      final r = await _run(p, 4, preset: short);
      expect(r.bench.violation?.rule, 'tMOD');
    });

    test('a short tZQinit before the rank 1 ZQCL', () async {
      final p = _presets[3];
      final c = p.timings;
      final short = c.copyWith(tZqInit: 100 * c.tCk, tDllk: 100 * c.tCk);
      final r = await _run(p, 4, preset: short.clocks());
      expect(r.bench.violation?.rule, 'tZQinit');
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
    expect(_high(r.top.init.failed), isTrue);
    expect(_high(r.top.init.done), isFalse);
    expect(_high(r.top.init.resetN), isFalse);
    expect(r.top.init.state.value.toInt(), Ddr3InitState.failed.index);
    expect(r.top.init.failCode.value.toInt(), Ddr3InitFail.startTimeout.index);
  });

  group('mode register values through the load port', () {
    final ax = HarborDdrConfig.ax7203().timings.clocks();
    int mr0(int cl, int wr) => encodeMr0(cl: cl, wr: ddr3WrForMr(wr));

    for (var cl = 5; cl <= 14; cl++) {
      test('CL $cl', () async {
        final (seen, code, _) = await _sweep({Ddr3TimerField.cl: cl});
        expect(code, 0);
        expect(seen.mr[0], mr0(cl, ax.tWr));
        expect(seen.mr[2], encodeMr2(cwl: ax.cwl));
      });
    }

    for (var cwl = 5; cwl <= 10; cwl++) {
      test('CWL $cwl', () async {
        final (seen, code, _) = await _sweep({Ddr3TimerField.cwl: cwl});
        expect(code, 0);
        expect(seen.mr[2], encodeMr2(cwl: cwl));
        expect(seen.mr[0], mr0(ax.cl, ax.tWr));
      });
    }

    for (var wr = 1; wr <= 16; wr++) {
      test('tWR $wr', () async {
        final (seen, code, _) = await _sweep({Ddr3TimerField.tWr: wr});
        expect(code, 0);
        expect(seen.mr[0], mr0(ax.cl, wr));
        expect(seen.mr[1], encodeMr1());
        expect(seen.mr[3], encodeMr3());
      });
    }

    for (final (field, v, fail) in [
      (Ddr3TimerField.tWr, 17, Ddr3InitFail.badWr),
    ]) {
      test('${field.name} $v fails with ${fail.name}', () async {
        final (seen, code, state) = await _sweep({field: v});
        expect(code, fail.index);
        expect(state, Ddr3InitState.failed.index);
        expect(seen.mr, isEmpty);
      });
    }

    // Init already waits for start, as after an SPD read. The last load is
    // in the cycle before start, the last cycle the timers take a load.
    test('tWR 17 loaded the cycle before start fails with badWr', () async {
      final (seen, code, state) = await _sweep({
        Ddr3TimerField.tWr: 17,
      }, inReady: true);
      expect(code, Ddr3InitFail.badWr.index);
      expect(state, Ddr3InitState.failed.index);
      expect(seen.mr, isEmpty);
    });

    // The timers refuse a value outside JESD79-3 (CL 5 to 14, CWL 5 to 10),
    // so init keeps the preset and runs.
    for (final (field, v) in [
      (Ddr3TimerField.cl, 4),
      (Ddr3TimerField.cwl, 4),
      (Ddr3TimerField.cl, 15),
      (Ddr3TimerField.cwl, 11),
    ]) {
      test('${field.name} $v is refused by the timers', () async {
        final (seen, code, _) = await _sweep({field: v}, loadErr: 1);
        expect(code, 0);
        expect(seen.mr[0], mr0(ax.cl, ax.tWr));
        expect(seen.mr[2], encodeMr2(cwl: ax.cwl));
      });
    }

    // Init checks its own bound on a preset, which has no load port.
    for (final (name, cl, cwl, fail) in [
      ('cl 4', 4, null, Ddr3InitFail.badCl),
      ('cwl 4', null, 4, Ddr3InitFail.badCwl),
      ('cl 15', 15, null, Ddr3InitFail.badCl),
      ('cwl 11', null, 11, Ddr3InitFail.badCwl),
    ]) {
      test('a preset with $name fails with ${fail.name}', () async {
        final t = HarborDdrConfig.ax7203().timings;
        final bad = t.copyWith(cl: cl, cwl: cwl).clocks();
        final (seen, code, state) = await _sweep({}, preset: bad);
        expect(code, fail.index);
        expect(state, Ddr3InitState.failed.index);
        expect(seen.mr, isEmpty);
      });
    }
  });

  group('hold', () {
    // Counts the cycles with `start` low and `hold` high. The wait for start
    // stops while hold is high, and times out after it.
    Future<(int, int)> run(int holdCycles) async {
      const p = HarborDdrConfig.ax7203();
      final cfg = Ddr3DfiConfig.fromConfig(p);
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset');
      final hold = Logic(name: 'hold');
      final index = Logic(name: 'index', width: Ddr3Timers.indexWidth);
      final value = Logic(name: 'value', width: Ddr3Timers.valueWidth);
      final dfi = Ddr3Dfi(cfg);
      final top = _InitTop(
        clk,
        reset,
        Logic(name: 'start'),
        Logic(name: 'mirror'),
        Logic(name: 'load'),
        index,
        value,
        dfi,
        hold: hold,
        preset: p.timings.clocks(),
        tCkPs: p.tCkPs,
        fastInit: true,
        readyTimeout: 100,
      );
      await top.build();
      dfi.initComplete.inject(1);
      reset.inject(1);
      hold.inject(1);
      for (final l in [
        top.input('start'),
        top.input('mirror'),
        top.input('load'),
      ]) {
        l.srcConnection!.inject(0);
      }
      index.inject(0);
      value.inject(0);
      Simulator.registerAction(22, () => reset.put(0));
      final sim = Simulator.run();
      Simulator.setMaxSimTime(40000);
      var heldFailed = false;
      var failedAt = -1;
      for (var i = 0; i < 1500; i++) {
        await clk.nextPosedge;
        if (i == holdCycles) hold.inject(0);
        if (_high(top.init.failed)) {
          if (i < holdCycles) heldFailed = true;
          failedAt = i;
          break;
        }
      }
      Simulator.endSimulation();
      await sim;
      return (heldFailed ? 1 : 0, failedAt);
    }

    test('the wait for start does not time out while hold is high', () async {
      final (heldFailed, failedAt) = await run(600);
      expect(heldFailed, 0);
      expect(failedAt, greaterThan(600));
    });

    test('the wait for start times out after hold goes low', () async {
      final (_, failedAt) = await run(600);
      expect(failedAt - 600, closeTo(100, 5));
    });
  });

  test('definition names differ per parameter set', () {
    final cfg4 = Ddr3DfiConfig.fromConfig(_presets[0].config);
    final cfg8 = Ddr3DfiConfig.fromConfig(_presets[0].config, ratio: 8);
    final timers = Ddr3Timers(
      Logic(),
      Logic(),
      preset: _presets[0].timings.clocks(),
    );
    Ddr3Init make(Ddr3DfiConfig c, {bool fast = false, bool hot = false}) =>
        Ddr3Init(
          Logic(),
          Logic(),
          start: Logic(),
          phyReady: Logic(),
          timers: timers,
          dfi: c,
          tCkPs: 3000,
          fastInit: fast,
          extendedTemp: hot,
        );
    final names = {
      make(cfg4).definitionName,
      make(cfg8).definitionName,
      make(cfg4, fast: true).definitionName,
      make(cfg4, hot: true).definitionName,
    };
    expect(names.length, 4);
  });

  test('extended temperature sets MR2 SRT', () async {
    final ax = HarborDdrConfig.ax7203().timings.clocks();
    final (seen, code, _) = await _sweep({}, hot: true);
    expect(code, 0);
    expect(seen.mr[2], encodeMr2(cwl: ax.cwl, srtExtended: true));
  });
}
