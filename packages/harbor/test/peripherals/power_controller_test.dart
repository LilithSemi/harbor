import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

const _base = 0x10007000;

// 10 kHz always-on clock: one millisecond is 10 clock cycles.
const _clockHz = 10000;
const _cyclesPerMs = 10;

HarborPowerControllerConfig _config({
  Set<HarborSleepState> states = const {},
  bool warm = true,
  HarborColdReset cold = HarborColdReset.none,
  bool shutdownPin = false,
  HarborKeyPolarity polarity = HarborKeyPolarity.activeHigh,
  int debounceMs = 5,
  int forceOffMs = 100,
  List<String> wakeIrqs = const [],
  int scratchWords = 4,
  bool powerKey = true,
}) => HarborPowerControllerConfig(
  states: states,
  warm: warm,
  cold: cold,
  shutdownPin: shutdownPin,
  keyPolarity: polarity,
  debounceMs: debounceMs,
  forceOffMs: forceOffMs,
  wakeIrqs: wakeIrqs,
  scratchWords: scratchWords,
  powerKey: powerKey,
  wakeKey: powerKey,
  clockHz: _clockHz,
);

class _Bench {
  final HarborPowerController pc;
  final Logic clk;
  final Logic reset;
  final Logic key;
  final Logic irq;
  final Logic start;
  final Logic source;
  final RegBus bus;
  final bool activeLow;

  _Bench(
    this.pc,
    this.clk,
    this.reset,
    this.key,
    this.irq,
    this.start,
    this.source,
    this.bus,
  ) : activeLow = pc.config.keyPolarity == HarborKeyPolarity.activeLow;

  Future<void> cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  Future<void> ms(int n) => cycles(n * _cyclesPerMs);

  void pressKey(bool pressed) => key.inject(pressed != activeLow ? 1 : 0);

  Future<int> read(int offset) => bus.read(_base + offset);
  Future<void> write(int offset, int v) => bus.write(_base + offset, v);

  int out(String name) => pc.output(name).value.toInt();
}

Future<_Bench> _bench(
  HarborPowerControllerConfig config, {
  HarborFabricKind kind = HarborFabricKind.wishbone,
  int maxTime = 20000000,
  Future<void> Function(Logic clk, Logic reset)? beforeRun,
  Logic? keyInit,
}) async {
  final pc = HarborPowerController(
    config: config,
    baseAddress: _base,
    fabricKind: kind,
  );
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final key = keyInit ?? Logic(name: 'key');
  final irq = Logic(
    name: 'irq',
    width: config.wakeIrqs.isEmpty ? 1 : config.wakeIrqs.length,
  );
  pc.input('clk').srcConnection! <= clk;
  pc.input('reset').srcConnection! <= reset;
  pc.input('ext_reset').srcConnection! <= Const(0);
  final start = Logic(name: 'start');
  final source = Logic(name: 'source', width: 3);
  pc.input('reset_start').srcConnection! <= start;
  pc.input('reset_source').srcConnection! <= source;
  if (config.powerKey) pc.input('power_key').srcConnection! <= key;
  if (config.wakeIrqs.isNotEmpty) {
    pc.input('wake_irq').srcConnection! <= irq;
  }
  final bus = RegBus.attach(pc, clk);
  await pc.build();
  await beforeRun?.call(clk, reset);
  reset.inject(1);
  bus.idle();
  irq.inject(0);
  start.inject(0);
  source.inject(0);
  final b = _Bench(pc, clk, reset, key, irq, start, source, bus);
  if (keyInit == null) b.pressKey(false);
  Simulator.setMaxSimTime(maxTime);
  unawaited(Simulator.run());
  await b.cycles(3);
  reset.inject(0);
  await b.cycles(2);
  // The key arms after one debounced release.
  if (config.powerKey) await b.ms(config.debounceMs + 2);
  return b;
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('config', () {
    test('rejects a clock that is not whole milliseconds', () {
      expect(
        () => HarborPowerControllerConfig(clockHz: 12345),
        throwsArgumentError,
      );
    });

    test('rejects a force time under the debounce time', () {
      expect(
        () => HarborPowerControllerConfig(
          clockHz: 1000000,
          debounceMs: 30,
          forceOffMs: 30,
        ),
        throwsArgumentError,
      );
    });

    test('rejects a sleep state with no wake source', () {
      expect(
        () => HarborPowerControllerConfig(
          clockHz: 1000000,
          states: {HarborSleepState.s1},
          powerKey: false,
          wakeKey: false,
          wakeTimer: false,
        ),
        throwsArgumentError,
      );
    });

    test('s5 with a shutdown pin needs no wake source', () {
      HarborPowerControllerConfig(
        clockHz: 1000000,
        states: {HarborSleepState.s5},
        shutdownPin: true,
        powerKey: false,
        wakeKey: false,
        wakeTimer: false,
      );
    });

    test('rejects an ICAPE2 clock over 70 MHz', () {
      expect(
        () => HarborPowerControllerConfig(
          clockHz: 100000000,
          cold: HarborColdReset.xilinxIcap,
        ),
        throwsArgumentError,
      );
    });

    test('rejects repeated SLP_TYP values', () {
      expect(
        () => HarborPowerControllerConfig(
          clockHz: 1000000,
          states: {HarborSleepState.s1, HarborSleepState.s3},
          sleepTypes: {HarborSleepState.s1: 3, HarborSleepState.s3: 3},
        ),
        throwsArgumentError,
      );
    });

    test('defaults are 20 ms and 4000 ms', () {
      final c = HarborPowerControllerConfig(clockHz: 1000000);
      expect(c.debounceMs, 20);
      expect(c.forceOffMs, 4000);
    });

    test('check needs memory self-refresh for s3', () {
      final c = HarborPowerControllerConfig(
        clockHz: 1000000,
        states: {HarborSleepState.s3},
      );
      expect(() => c.check(memorySelfRefresh: false), throwsStateError);
      c.check(memorySelfRefresh: true);
    });

    test('check matches the cold reset kind to the target vendor', () {
      final ulx3s = HarborBoard.get('ulx3s-85f');
      final arty = HarborBoard.get('arty-s7-50');
      final icap = HarborPowerControllerConfig(
        clockHz: 50000000,
        cold: HarborColdReset.xilinxIcap,
        powerKey: false,
        wakeKey: false,
      );
      final prog = HarborPowerControllerConfig(
        clockHz: 50000000,
        cold: HarborColdReset.ecp5Programn,
        powerKey: false,
        wakeKey: false,
      );
      icap.check(target: arty.fpgaTarget(), memorySelfRefresh: true);
      prog.check(target: ulx3s.fpgaTarget(), memorySelfRefresh: true);
      expect(
        () => icap.check(target: ulx3s.fpgaTarget(), memorySelfRefresh: true),
        throwsStateError,
      );
      expect(
        () => prog.check(target: arty.fpgaTarget(), memorySelfRefresh: true),
        throwsStateError,
      );
    });

    test('check needs the board pins', () {
      final arty = HarborBoard.get('arty-s7-50');
      final ulx3s = HarborBoard.get('ulx3s-85f');
      final c = HarborPowerControllerConfig(
        clockHz: 1000000,
        shutdownPin: true,
      );
      expect(
        () => c.check(board: arty, memorySelfRefresh: true),
        throwsStateError,
      );
      c.check(board: ulx3s, memorySelfRefresh: true);
      final prog = HarborPowerControllerConfig(
        clockHz: 1000000,
        cold: HarborColdReset.ecp5Programn,
      );
      prog.check(board: ulx3s, memorySelfRefresh: true);
      expect(
        () => prog.check(
          board: HarborBoard(
            name: 'x',
            vendor: HarborFpgaVendor.ecp5,
            device: 'lfe5u-85f',
            package: 'CABGA381',
            oscillatorHz: 25000000,
            pins: {'power_key': 'D6'},
          ),
          memorySelfRefresh: true,
        ),
        throwsStateError,
      );
    });

    test('rejects a build with no reboot level', () {
      expect(
        () => HarborPowerControllerConfig(clockHz: 1000000, warm: false),
        throwsArgumentError,
      );
    });

    test('s4 with a shutdown pin needs no wake source', () {
      HarborPowerControllerConfig(
        clockHz: 1000000,
        states: {HarborSleepState.s4},
        shutdownPin: true,
        powerKey: false,
        wakeKey: false,
        wakeTimer: false,
      );
    });
  });

  group('ulx3s-85f pins', () {
    test('power_key and shutdown are in the catalog', () {
      final board = HarborBoard.get('ulx3s-85f');
      expect(board.pins['power_key'], startsWith('D6 '));
      expect(board.pins['shutdown'], startsWith('G16 '));
      expect(board.pins['rst_n'], startsWith('D6 '));
    });

    test('a SoC that binds them has no missing pins', () {
      final target = HarborBoard.get(
        'ulx3s-85f',
      ).fpgaTarget(pins: ['clk', 'power_key', 'shutdown']);
      expect(target.missingPins({'power_key': 1, 'shutdown': 1}), isEmpty);
      expect(target.pinMap.containsKey('rst_n'), isFalse);
    });

    test('all pins leave out the rst_n alias and keep programn', () {
      final all = HarborBoard.get('ulx3s-85f').fpgaTarget().pinMap;
      expect(all.containsKey('rst_n'), isFalse);
      expect(all['power_key'], startsWith('D6 '));
      expect(all['programn'], startsWith('M4 '));
    });

    test('two selected pins on one site throw', () {
      expect(
        () => HarborBoard.get(
          'ulx3s-85f',
        ).fpgaTarget(pins: ['power_key', 'rst_n']),
        throwsArgumentError,
      );
      HarborBoard.get('ulx3s-85f').fpgaTarget(pins: ['rst_n']);
    });

    test('an extra pin on a used site throws', () {
      expect(
        () => HarborBoard.get(
          'ulx3s-85f',
        ).fpgaTarget(pins: ['power_key'], extraPins: {'other': 'D6'}),
        throwsArgumentError,
      );
    });
  });

  group('registers', () {
    for (final kind in HarborFabricKind.values) {
      test('reset values and read-write registers on ${kind.name}', () async {
        final b = await _bench(
          _config(
            states: {HarborSleepState.s1, HarborSleepState.s3},
            wakeIrqs: ['uart_rx'],
            shutdownPin: true,
          ),
          kind: kind,
        );
        // reset, no cold reset, power off, s1, s3, key. 4 scratch. wake:
        // key, timer, uart_rx.
        expect(
          await b.read(HarborPowerController.capsOffset),
          (1 << 0) |
              (1 << 2) |
              (1 << 3) |
              (1 << 4) |
              (1 << 7) |
              (4 << 8) |
              (0x7 << 16),
        );
        expect(await b.read(HarborPowerController.resetOffset), 0);
        expect(await b.read(HarborPowerController.rebootModeOffset), 0);
        expect(await b.read(HarborPowerController.sleepStatusOffset), 0);
        expect(await b.read(HarborPowerController.wakeEnOffset), 0);
        expect(await b.read(HarborPowerController.wakeStatusOffset), 0);
        expect(await b.read(HarborPowerController.wakeTimerLoOffset), 0);
        expect(await b.read(HarborPowerController.wakeTimerHiOffset), 0);
        expect(
          await b.read(HarborPowerController.resetCauseOffset),
          HarborPowerController.causePor,
        );
        expect(await b.read(HarborPowerController.keyStatusOffset), 0);
        expect(await b.read(HarborPowerController.irqEnableOffset), 0);
        for (var i = 0; i < 4; i++) {
          expect(await b.read(HarborPowerController.scratchOffset + 8 * i), 0);
        }

        await b.write(HarborPowerController.wakeEnOffset, 0xFFFF);
        expect(await b.read(HarborPowerController.wakeEnOffset), 0x7);
        await b.write(HarborPowerController.scratchOffset + 8, 0xCAFEF00D);
        expect(
          await b.read(HarborPowerController.scratchOffset + 8),
          0xCAFEF00D,
        );
        expect(await b.read(HarborPowerController.scratchOffset), 0);
        await b.write(HarborPowerController.irqEnableOffset, 3);
        expect(await b.read(HarborPowerController.irqEnableOffset), 3);
        // The window past the scratch words reads 0.
        expect(await b.read(HarborPowerController.scratchOffset + 8 * 4), 0);
        await Simulator.endSimulation();
      });
    }

    test('a reset pin reads as an external cause', () async {
      final pc = HarborPowerController(config: _config(), baseAddress: _base);
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset');
      pc.input('clk').srcConnection! <= clk;
      pc.input('reset').srcConnection! <= reset;
      pc.input('ext_reset').srcConnection! <= Const(1);
      pc.input('reset_start').srcConnection! <= Const(0);
      pc.input('reset_source').srcConnection! <= Const(0, width: 3);
      pc.input('power_key').srcConnection! <= Const(0);
      final bus = RegBus.attach(pc, clk);
      await pc.build();
      reset.inject(1);
      bus.idle();
      Simulator.setMaxSimTime(100000);
      unawaited(Simulator.run());
      await clk.nextPosedge;
      await clk.nextPosedge;
      reset.inject(0);
      await clk.nextPosedge;
      expect(
        await bus.read(_base + HarborPowerController.resetCauseOffset),
        HarborPowerController.causeExternal,
      );
      await Simulator.endSimulation();
    });

    test('RESET_CAUSE bits clear with a write of 1', () async {
      final b = await _bench(_config());
      await b.write(HarborPowerController.resetCauseOffset, 0xFF);
      expect(await b.read(HarborPowerController.resetCauseOffset), 0);
      await Simulator.endSimulation();
    });
  });

  group('reboot', () {
    test(
      'RESET_VALUE requests a warm reset and a wrong value does not',
      () async {
        final b = await _bench(_config());
        var pulses = 0;
        final sub = b.clk.posedge.listen((_) {
          if (b.out('reset_request') == 1) pulses++;
        });
        await b.write(HarborPowerController.resetOffset, 0x5A);
        await b.cycles(5);
        expect(pulses, 0);
        expect(
          await b.read(HarborPowerController.resetCauseOffset),
          HarborPowerController.causePor,
        );
        await b.write(HarborPowerController.resetOffset, 0xA5);
        await b.cycles(5);
        await sub.cancel();
        expect(pulses, 1);
        expect(
          await b.read(HarborPowerController.resetCauseOffset),
          HarborPowerController.causePor | HarborPowerController.causeWarm,
        );
        await Simulator.endSimulation();
      },
    );

    test('level 1 on Xilinx drives the IPROG word sequence', () async {
      final csib = Logic(name: 'csib');
      final rdwrb = Logic(name: 'rdwrb');
      final data = Logic(name: 'data', width: 32);
      late Icape2SimModel model;
      final b = await _bench(
        _config(cold: HarborColdReset.xilinxIcap),
        beforeRun: (clk, reset) async {
          model = Icape2SimModel(
            clk: clk,
            csib: csib,
            rdwrb: rdwrb,
            data: data,
            reset: reset,
          );
          await model.build();
          csib.inject(1);
          rdwrb.inject(1);
          data.inject(0);
        },
      );
      final words = <int>[];
      final sub = b.clk.negedge.listen((_) {
        final c = b.pc.output('icap_csib').value;
        csib.inject(c);
        rdwrb.inject(b.pc.output('icap_rdwrb').value);
        data.inject(b.pc.output('icap_i').value);
        if (c.isValid && c.toInt() == 0) {
          words.add(b.pc.output('icap_i').value.toInt());
        }
      });
      var resetPulses = 0;
      final rsub = b.clk.posedge.listen((_) {
        if (b.out('reset_request') == 1) resetPulses++;
      });

      expect(await b.read(HarborPowerController.rebootModeOffset), 0);
      await b.write(HarborPowerController.rebootModeOffset, 1);
      expect(await b.read(HarborPowerController.rebootModeOffset), 1);
      await b.write(HarborPowerController.resetOffset, 0xA5);
      await b.cycles(20);
      await sub.cancel();
      await rsub.cancel();

      expect(resetPulses, 0);
      expect(words, [
        0xFFFFFFFF,
        0x5599AA66,
        0x04000000,
        0x0C400080,
        0x00000000,
        0x04000000,
        0x0C000180,
        0x000000F0,
        0x04000000,
        0x04000000,
      ]);
      expect(model.iprog.value.toInt(), 1);
      expect(model.wordCount.value.toInt(), 10);
      await Simulator.endSimulation();
    });

    test(
      'level 1 on ECP5 pulls PROGRAMN low for at least a millisecond',
      () async {
        final b = await _bench(_config(cold: HarborColdReset.ecp5Programn));
        var low = 0;
        final sub = b.clk.posedge.listen((_) {
          if (b.out('programn') == 0) low++;
        });
        expect(b.out('programn'), 1);
        await b.write(HarborPowerController.rebootModeOffset, 1);
        await b.write(HarborPowerController.resetOffset, 0xA5);
        await b.ms(5);
        await sub.cancel();
        expect(b.out('programn'), 1);
        expect(low, greaterThanOrEqualTo(_cyclesPerMs));
        await Simulator.endSimulation();
      },
    );

    test('REBOOT_MODE ignores 1 with no cold reset', () async {
      final b = await _bench(_config());
      await b.write(HarborPowerController.rebootModeOffset, 1);
      expect(await b.read(HarborPowerController.rebootModeOffset), 0);
      await Simulator.endSimulation();
    });
  });

  group('power key', () {
    for (final polarity in HarborKeyPolarity.values) {
      test('debounce, events and the interrupt, ${polarity.name}', () async {
        final b = await _bench(_config(polarity: polarity));
        const keyStatus = HarborPowerController.keyStatusOffset;
        await b.write(HarborPowerController.irqEnableOffset, 1);

        // A 1 ms bounce does not count.
        b.pressKey(true);
        await b.ms(1);
        b.pressKey(false);
        await b.ms(20);
        expect(await b.read(keyStatus), 0);
        expect(b.out('interrupt'), 0);

        // A press that holds counts after the debounce time.
        b.pressKey(true);
        await b.ms(2);
        expect(await b.read(keyStatus), 0);
        await b.ms(6);
        expect(await b.read(keyStatus), 0x3);
        expect(b.out('interrupt'), 1);

        // W1C of the press event drops the interrupt, the level stays.
        await b.write(keyStatus, 0x2);
        expect(await b.read(keyStatus), 0x1);
        expect(b.out('interrupt'), 0);

        // The release is an event of its own, and it is debounced too.
        b.pressKey(false);
        await b.ms(2);
        expect(await b.read(keyStatus) & 1, 1);
        await b.ms(6);
        expect(await b.read(keyStatus), 0x4);
        expect(b.out('interrupt'), 0);
        await b.write(HarborPowerController.irqEnableOffset, 2);
        expect(b.out('interrupt'), 1);
        await b.write(keyStatus, 0x4);
        expect(await b.read(keyStatus), 0);
        expect(b.out('interrupt'), 0);
        await Simulator.endSimulation();
      });
    }

    test(
      'a bounce that ends before the debounce time does not count',
      () async {
        final b = await _bench(_config());
        for (var i = 0; i < 6; i++) {
          b.pressKey(true);
          await b.ms(3);
          b.pressKey(false);
          await b.ms(3);
        }
        await b.ms(10);
        expect(await b.read(HarborPowerController.keyStatusOffset), 0);
        await Simulator.endSimulation();
      },
    );

    for (final shutdownPin in [true, false]) {
      test(
        'a long press forces ${shutdownPin ? 'shutdown' : 'a reset request'}',
        () async {
          final b = await _bench(
            _config(shutdownPin: shutdownPin, debounceMs: 5, forceOffMs: 100),
            maxTime: 40000000,
          );
          final signal = shutdownPin ? 'shutdown' : 'reset_request';
          var firstHigh = -1;
          var highCycles = 0;
          var start = 0;
          var n = 0;
          final sub = b.clk.posedge.listen((_) {
            n++;
            if (b.out(signal) == 1) {
              highCycles++;
              if (firstHigh < 0) firstHigh = n - start;
            }
          });
          start = n;
          b.pressKey(true);
          // Before the debounce plus the force time, nothing happens.
          await b.ms(100);
          expect(b.out(signal), 0);
          expect(
            await b.read(HarborPowerController.resetCauseOffset),
            HarborPowerController.causePor,
          );
          await b.ms(12);
          await b.cycles(2);
          if (shutdownPin) expect(b.out('shutdown'), 1);
          // The press passes the debounce after 5 to 6 ms, so the force
          // lands after 105 ms.
          expect(firstHigh, greaterThanOrEqualTo(105 * _cyclesPerMs));
          expect(firstHigh, lessThanOrEqualTo(108 * _cyclesPerMs));
          expect(
            await b.read(HarborPowerController.resetCauseOffset),
            HarborPowerController.causePor | HarborPowerController.causeForced,
          );
          // The action fires once for one hold.
          await b.ms(shutdownPin ? 700 : 20);
          await sub.cancel();
          if (shutdownPin) {
            expect(highCycles, greaterThanOrEqualTo(500 * _cyclesPerMs));
            expect(b.out('shutdown'), 0);
          } else {
            expect(highCycles, 1);
          }
          await Simulator.endSimulation();
        },
      );
    }

    test('without a power key the controller has no key port', () async {
      final b = await _bench(_config(powerKey: false));
      expect(b.pc.tryInput('power_key'), isNull);
      expect(await b.read(HarborPowerController.keyStatusOffset), 0);
      await Simulator.endSimulation();
    });
  });

  group('sleep and wake', () {
    const sleepControl = HarborPowerController.sleepControlOffset;
    const sleepStatus = HarborPowerController.sleepStatusOffset;
    const wakeEn = HarborPowerController.wakeEnOffset;
    const wakeStatus = HarborPowerController.wakeStatusOffset;
    const timerLo = HarborPowerController.wakeTimerLoOffset;
    const cause = HarborPowerController.resetCauseOffset;

    test('the wake timer counts down in ms and sets WAKE_STATUS', () async {
      final b = await _bench(_config(states: {HarborSleepState.s1}));
      await b.write(wakeEn, 2);
      await b.write(timerLo, 6);
      await b.ms(2);
      final left = await b.read(timerLo);
      expect(left, inInclusiveRange(2, 5));
      // Awake: the timer expires and WAKE_STATUS stays clear.
      await b.ms(8);
      expect(await b.read(timerLo), 0);
      expect(await b.read(wakeStatus), 0);
      await Simulator.endSimulation();
    });

    test('s1 gates the hart clock until the timer wakes it', () async {
      final b = await _bench(_config(states: {HarborSleepState.s1}));
      await b.write(wakeEn, 2);
      await b.write(timerLo, 10);
      // SLP_TYP 1, SLP_EN.
      await b.write(sleepControl, (1 << 2) | (1 << 5));
      await b.cycles(2);
      expect(b.out('s1_gate'), 1);
      expect(await b.read(sleepStatus), 1);
      await b.ms(15);
      expect(b.out('s1_gate'), 0);
      expect(await b.read(wakeStatus), 2);
      expect(await b.read(sleepStatus), 0x80);
      expect(
        await b.read(cause),
        HarborPowerController.causePor | HarborPowerController.causeResumeS1,
      );
      await b.write(sleepStatus, 0x80);
      await b.write(wakeStatus, 2);
      expect(await b.read(sleepStatus), 0);
      expect(await b.read(wakeStatus), 0);
      await Simulator.endSimulation();
    });

    test('a press of the key wakes s3', () async {
      final b = await _bench(
        _config(states: {HarborSleepState.s1, HarborSleepState.s3}),
      );
      await b.write(wakeEn, 1);
      await b.write(HarborPowerController.irqEnableOffset, 1);
      await b.write(sleepControl, (3 << 2) | (1 << 5));
      await b.cycles(2);
      expect(b.out('s3_active'), 1);
      expect(b.out('s1_gate'), 0);
      b.pressKey(true);
      await b.ms(10);
      expect(b.out('s3_active'), 0);
      expect(await b.read(wakeStatus), 1);
      // The wake press is not a key event.
      expect(await b.read(HarborPowerController.keyStatusOffset), 0x1);
      expect(b.out('interrupt'), 0);
      expect(
        await b.read(cause),
        HarborPowerController.causePor | HarborPowerController.causeResumeS3,
      );
      await Simulator.endSimulation();
    });

    test('a wake line wakes s1 and a masked line does not', () async {
      final b = await _bench(
        _config(states: {HarborSleepState.s1}, wakeIrqs: ['uart_rx', 'gpio']),
      );
      await b.write(wakeEn, 1 << 3);
      await b.write(sleepControl, (1 << 2) | (1 << 5));
      await b.cycles(2);
      b.irq.inject(1);
      await b.ms(2);
      expect(b.out('s1_gate'), 1);
      b.irq.inject(2);
      await b.ms(2);
      expect(b.out('s1_gate'), 0);
      expect(await b.read(wakeStatus), 1 << 3);
      await Simulator.endSimulation();
    });

    test('SLEEP_CONTROL ignores a state that the build lacks', () async {
      final b = await _bench(_config(states: {HarborSleepState.s1}));
      await b.write(wakeEn, 1);
      await b.write(sleepControl, (3 << 2) | (1 << 5));
      await b.write(sleepControl, (1 << 2));
      await b.cycles(2);
      expect(b.out('s1_gate'), 0);
      expect(b.out('s3_active'), 0);
      expect(await b.read(sleepStatus), 0);
      await Simulator.endSimulation();
    });

    test('s5 with a shutdown pin holds shutdown for over 0.5 s', () async {
      final b = await _bench(
        _config(states: {HarborSleepState.s5}, shutdownPin: true),
        maxTime: 40000000,
      );
      var high = 0;
      final sub = b.clk.posedge.listen((_) {
        if (b.out('shutdown') == 1) high++;
      });
      await b.write(wakeEn, 1);
      await b.write(sleepControl, (5 << 2) | (1 << 5));
      await b.cycles(2);
      expect(b.out('s5_active'), 1);
      expect(b.out('shutdown'), 1);
      await b.ms(700);
      await sub.cancel();
      expect(high, greaterThanOrEqualTo(500 * _cyclesPerMs));
      expect(b.out('shutdown'), 0);
      await Simulator.endSimulation();
    });

    test('s4 takes the soft off action', () async {
      final b = await _bench(
        _config(states: {HarborSleepState.s4}, shutdownPin: true),
      );
      await b.write(wakeEn, 1);
      await b.write(sleepControl, (4 << 2) | (1 << 5));
      await b.cycles(2);
      expect(b.out('s5_active'), 1);
      expect(b.out('shutdown'), 1);
      await Simulator.endSimulation();
    });

    test('a wake from soft off reboots the system', () async {
      final b = await _bench(_config(states: {HarborSleepState.s5}));
      var pulses = 0;
      final sub = b.clk.posedge.listen((_) {
        if (b.out('reset_request') == 1) pulses++;
      });
      await b.write(wakeEn, 1);
      await b.write(sleepControl, (5 << 2) | (1 << 5));
      await b.cycles(2);
      expect(b.out('s5_active'), 1);
      b.pressKey(true);
      await b.ms(10);
      await sub.cancel();
      expect(pulses, 1);
      expect(b.out('s5_active'), 0);
      expect(
        await b.read(cause),
        HarborPowerController.causePor |
            HarborPowerController.causeSoftOff |
            HarborPowerController.causeWarm,
      );
      await Simulator.endSimulation();
    });
  });

  group('reset interaction', () {
    const cause = HarborPowerController.resetCauseOffset;
    const sleepControl = HarborPowerController.sleepControlOffset;
    const wakeEn = HarborPowerController.wakeEnOffset;

    Future<void> startPulse(_Bench b, HarborResetSource src) async {
      b.source.inject(src.index);
      b.start.inject(1);
      await b.cycles(1);
      b.start.inject(0);
      await b.cycles(2);
    }

    test('a forced reset ends the sleep state with the request', () async {
      final b = await _bench(_config(states: {HarborSleepState.s1}));
      await b.write(wakeEn, 0);
      await b.write(sleepControl, (1 << 2) | (1 << 5));
      await b.cycles(2);
      expect(b.out('s1_gate'), 1);
      b.pressKey(true);
      var requests = 0;
      var gateAtRequest = -1;
      final sub = b.clk.posedge.listen((_) {
        if (b.out('reset_request') == 1) {
          requests++;
          gateAtRequest = b.out('s1_gate');
        }
      });
      await b.ms(120);
      await sub.cancel();
      expect(requests, 1);
      expect(gateAtRequest, 0);
      expect(b.out('s1_gate'), 0);
      await Simulator.endSimulation();
    });

    test('a warm reboot ends the sleep state', () async {
      final b = await _bench(_config(states: {HarborSleepState.s5}));
      await b.write(wakeEn, 1);
      await b.write(sleepControl, (5 << 2) | (1 << 5));
      await b.cycles(2);
      expect(b.out('s5_active'), 1);
      b.pressKey(true);
      await b.ms(10);
      expect(b.out('s5_active'), 0);
      await Simulator.endSimulation();
    });

    test('the cause follows the reset controller sources', () async {
      final b = await _bench(_config());
      await b.write(cause, 0xFF);
      await startPulse(b, HarborResetSource.watchdog);
      expect(await b.read(cause), HarborPowerController.causeWatchdog);
      await b.write(cause, 0xFF);
      await startPulse(b, HarborResetSource.software);
      expect(await b.read(cause), HarborPowerController.causeWarm);
      await b.write(cause, 0xFF);
      await startPulse(b, HarborResetSource.external_);
      expect(await b.read(cause), HarborPowerController.causeExternal);
      await b.write(cause, 0xFF);
      await startPulse(b, HarborResetSource.debug);
      expect(await b.read(cause), HarborPowerController.causeExternal);
      await Simulator.endSimulation();
    });

    test('a reset that this block asked for is one warm cause', () async {
      final b = await _bench(_config());
      await b.write(cause, 0xFF);
      await b.write(HarborPowerController.resetOffset, 0xA5);
      await b.cycles(3);
      await startPulse(b, HarborResetSource.software);
      expect(await b.read(cause), HarborPowerController.causeWarm);
      // A later syscon reboot is a warm reboot as well.
      await b.write(cause, 0xFF);
      await startPulse(b, HarborResetSource.software);
      expect(await b.read(cause), HarborPowerController.causeWarm);
      await Simulator.endSimulation();
    });

    test('a forced reset does not read as a warm reboot', () async {
      final b = await _bench(_config());
      b.pressKey(true);
      await b.ms(112);
      await startPulse(b, HarborResetSource.software);
      expect(
        await b.read(cause),
        HarborPowerController.causePor | HarborPowerController.causeForced,
      );
      await Simulator.endSimulation();
    });
  });

  group('key at power-on and wake', () {
    const keyStatus = HarborPowerController.keyStatusOffset;

    test('a key held through reset gives no event and no force', () async {
      final key = Logic(name: 'key')..inject(1);
      final b = await _bench(_config(), keyInit: key);
      var resets = 0;
      final sub = b.clk.posedge.listen((_) {
        if (b.out('reset_request') == 1) resets++;
      });
      await b.write(HarborPowerController.irqEnableOffset, 3);
      await b.ms(200);
      expect(resets, 0);
      expect(await b.read(keyStatus), 0x1);
      expect(b.out('interrupt'), 0);
      // The release arms the key, and the next press counts.
      key.inject(0);
      await b.ms(30);
      expect(await b.read(keyStatus), 0);
      key.inject(1);
      await b.ms(10);
      expect(await b.read(keyStatus), 0x3);
      await sub.cancel();
      await Simulator.endSimulation();
    });

    test('the release after a wake press is not a key event', () async {
      final b = await _bench(_config(states: {HarborSleepState.s1}));
      await b.write(HarborPowerController.wakeEnOffset, 1);
      await b.write(
        HarborPowerController.sleepControlOffset,
        (1 << 2) | (1 << 5),
      );
      await b.cycles(2);
      b.pressKey(true);
      await b.ms(10);
      expect(b.out('s1_gate'), 0);
      b.pressKey(false);
      await b.ms(10);
      expect(await b.read(keyStatus), 0);
      // The next press and release are events again.
      b.pressKey(true);
      await b.ms(10);
      b.pressKey(false);
      await b.ms(10);
      expect(await b.read(keyStatus), 0x6);
      await Simulator.endSimulation();
    });
  });

  group('crossed fabric clock', () {
    test('a fabric reset keeps scratch, cause and sleep state', () async {
      final pc = HarborPowerController(
        config: _config(states: {HarborSleepState.s1}),
        baseAddress: _base,
        crossFabricClock: true,
      );
      final clk = SimpleClockGenerator(10).clk;
      final fabricClk = SimpleClockGenerator(14).clk;
      final reset = Logic(name: 'reset');
      final fabricReset = Logic(name: 'fabric_reset');
      pc.input('clk').srcConnection! <= clk;
      pc.input('reset').srcConnection! <= reset;
      pc.input(BusSlavePort.fabricClkPort).srcConnection! <= fabricClk;
      pc.input(BusSlavePort.fabricResetPort).srcConnection! <= fabricReset;
      pc.input('ext_reset').srcConnection! <= Const(0);
      pc.input('reset_start').srcConnection! <= Const(0);
      pc.input('reset_source').srcConnection! <= Const(0, width: 3);
      pc.input('power_key').srcConnection! <= Const(0);
      final bus = RegBus.attach(pc, fabricClk);
      await pc.build();
      reset.inject(1);
      fabricReset.inject(1);
      bus.idle();
      Simulator.setMaxSimTime(4000000);
      unawaited(Simulator.run());
      Future<void> wait(int n) async {
        for (var i = 0; i < n; i++) {
          await fabricClk.nextPosedge;
        }
      }

      await wait(5);
      reset.inject(0);
      fabricReset.inject(0);
      await wait(5);
      await bus.write(_base + HarborPowerController.scratchOffset, 0xABCD1234);
      await bus.write(_base + HarborPowerController.wakeEnOffset, 0);
      await bus.write(
        _base + HarborPowerController.sleepControlOffset,
        (1 << 2) | (1 << 5),
      );
      await wait(5);
      expect(pc.output('s1_gate').value.toInt(), 1);
      fabricReset.inject(1);
      await wait(6);
      fabricReset.inject(0);
      await wait(6);
      expect(pc.output('s1_gate').value.toInt(), 1);
      expect(
        await bus.read(_base + HarborPowerController.scratchOffset),
        0xABCD1234,
      );
      expect(
        await bus.read(_base + HarborPowerController.resetCauseOffset),
        HarborPowerController.causePor,
      );
      await Simulator.endSimulation();
    });
  });

  group('DT and ACPI', () {
    final config = HarborPowerControllerConfig(
      clockHz: 50000000,
      states: {HarborSleepState.s3, HarborSleepState.s1, HarborSleepState.s5},
      wakeIrqs: ['uart_rx'],
      shutdownPin: true,
      cold: HarborColdReset.ecp5Programn,
      scratchWords: 8,
    );
    final pc = HarborPowerController(config: config, baseAddress: _base);

    test('the node lists the states and the SLP_TYP map', () {
      final dt = pc.dtNode;
      expect(dt.compatible, ['harbor,power-controller']);
      expect(dt.reg.start, _base);
      expect(dt.properties['sleep-states'], ['s1', 's3', 's5']);
      expect(dt.properties['sleep-types'], [1, 3, 5]);
      expect(dt.properties['wake-sources'], ['power-key', 'timer', 'uart_rx']);
      expect(dt.properties['reboot-levels'], ['warm', 'cold']);
      expect(dt.properties['reset-value'], 0xA5);
      expect(dt.properties['scratch-count'], 8);
      expect(dt.properties['debounce-ms'], 20);
      expect(dt.properties['force-off-ms'], 4000);
      expect(dt.properties['linux,code'], 116);
      expect(dt.properties['power-off'], true);
      expect(dt.children, isEmpty);
    });

    test('the device tree text has the properties', () {
      final dts = HarborDeviceTreeGenerator(
        model: 'test',
        compatible: 'test,soc',
        cpus: [HarborCpu(hartId: 0, isa: 'rv64imac')],
        peripherals: [pc],
      ).generate();
      expect(dts, contains('compatible = "harbor,power-controller"'));
      expect(dts, contains('sleep-states = "s1", "s3", "s5"'));
      expect(dts, contains('sleep-types = <0x1 0x3 0x5>'));
      expect(dts, contains('linux,code = <116>'));
      expect(dts, contains('power-off'));
    });

    test('the ACPI device carries the same data', () {
      final acpi = pc.acpiDevice;
      expect(acpi.hid, 'PRP0001');
      expect(acpi.properties['compatible'], ['harbor,power-controller']);
      expect(acpi.properties['sleep-types'], [1, 3, 5]);
      final asl = HarborAcpiGenerator(
        oemId: 'TEST',
        oemTableId: 'TEST',
        cpus: [HarborCpu(hartId: 0, isa: 'rv64imac')],
        peripherals: [pc],
      ).generate();
      expect(asl, contains('harbor,power-controller'));
      expect(asl, contains('sleep-states'));
    });

    test('a build with no state has no state properties', () {
      final bare = HarborPowerController(
        config: HarborPowerControllerConfig(clockHz: 1000000),
        baseAddress: _base,
      );
      expect(bare.dtNode.properties.containsKey('sleep-states'), isFalse);
      final dts = HarborDeviceTreeGenerator(
        model: 'test',
        compatible: 'test,soc',
        cpus: [HarborCpu(hartId: 0, isa: 'rv64imac')],
        peripherals: [bare],
      ).generate();
      expect(dts, isNot(contains('= ;')));
    });

    test('different options get different definition names', () {
      final a = HarborPowerController(
        config: HarborPowerControllerConfig(clockHz: 1000000),
        baseAddress: _base,
      );
      final b = HarborPowerController(
        config: HarborPowerControllerConfig(clockHz: 1000000, debounceMs: 30),
        baseAddress: _base,
      );
      expect(a.definitionName, isNot(b.definitionName));
    });
  });
}
