// A reboot through the power controller resets the SoC with the reset
// controller and keeps the scratch words of the power controller.

import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

const _reset = 0x10005000;
const _power = 0x10007000;
const _gpio = 0x10001000;
const _output = 0x08;

class _Cpu extends BridgeModule {
  _Cpu(HarborFabricKind kind) : super('ResetCpu_${kind.name}', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final PairInterface intf = switch (kind) {
      HarborFabricKind.wishbone => WishboneInterface(
        const WishboneConfig(addressWidth: 32, dataWidth: 32, useErr: true),
      ),
      HarborFabricKind.axi4 => Axi4LiteInterface(
        addressWidth: 32,
        dataWidth: 32,
      ),
      HarborFabricKind.tilelink => TileLinkInterface(
        const TileLinkConfig(addressWidth: 32, dataWidth: 32),
      ),
    };
    final i = addInterface(
      intf,
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final e in i.getPorts([PairDirection.fromProvider]).entries) {
      final w = e.value.width;
      e.value <= addInput('p_${e.key}', Logic(width: w), width: w);
    }
    for (final e in i.getPorts([PairDirection.fromConsumer]).entries) {
      addOutput('p_${e.key}', width: e.value.width) <= e.value;
    }
  }

  void pullUp(HarborSoC soc) {
    for (final n in [...inputs.keys, ...outputs.keys]) {
      if (!n.startsWith('p_')) continue;
      soc.pullUpPort(port(n), newPortName: 'cpu_${n.substring(2)}');
    }
  }
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('a reboot keeps the scratch words and records the cause', () async {
    const kind = HarborFabricKind.wishbone;
    final soc = HarborSoC(
      name: 'power_soft',
      compatible: 'test,power',
      softReset: true,
      target: const HarborSimTarget(frequency: 50000000),
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 50000000,
          sourceFrequency: 50000000,
          isPrimary: true,
        ),
      ],
    );
    final cpu = soc.addMaster(_Cpu(kind));
    final gpio = soc.addPeripheral(
      HarborGpio(
        baseAddress: _gpio,
        pinCount: 32,
        busAddressWidth: 32,
        fabricKind: kind,
        name: 'gpio',
      ),
    );
    final rc = soc.addResetController(
      HarborResetController(baseAddress: _reset, fabricKind: kind),
    );
    final pc = soc.addPeripheral(
      HarborPowerController(
        config: HarborPowerControllerConfig(
          clockHz: 50000000,
          powerKey: false,
          wakeKey: false,
          scratchWords: 2,
        ),
        baseAddress: _power,
        fabricKind: kind,
      ),
    );
    cpu.pullUp(soc);
    soc.buildFabric();

    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset')..inject(1);
    soc.input('clk').srcConnection! <= clk;
    soc.input('reset').srcConnection! <= reset;
    gpio.input('gpio_in').srcConnection! <= Const(0, width: 32);
    final bus = RegBus.attach(soc, clk, name: 'cpu', kind: kind);
    await soc.build();
    bus.idle();
    Simulator.setMaxSimTime(4000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 8; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    for (var i = 0; i < 300; i++) {
      await clk.nextPosedge;
    }

    await bus.write(_power + HarborPowerController.scratchOffset, 0x12345678);
    await bus.write(
      _power + HarborPowerController.scratchOffset + 8,
      0x0BADCAFE,
    );
    await bus.write(_gpio + _output, 0x1234);
    expect(gpio.gpioOut.value.toInt(), 0x1234);

    // A wrong value changes nothing.
    await bus.write(_power + HarborPowerController.resetOffset, 0x11);
    await clk.nextPosedge;
    expect(rc.systemReset.value.toInt(), 0);

    var held = 0;
    final count = clk.posedge.listen((_) {
      if (rc.systemReset.value.toInt() == 1) held++;
    });
    await bus.write(_power + HarborPowerController.resetOffset, 0xA5);
    for (var i = 0; i < 400; i++) {
      await clk.nextPosedge;
    }
    await count.cancel();
    expect(held, greaterThanOrEqualTo(256));
    expect(rc.systemReset.value.toInt(), 0);

    // The peripheral lost its state, the power controller did not.
    expect(gpio.gpioOut.value.toInt(), 0);
    expect(
      await bus.read(_power + HarborPowerController.scratchOffset),
      0x12345678,
    );
    expect(
      await bus.read(_power + HarborPowerController.scratchOffset + 8),
      0x0BADCAFE,
    );
    expect(
      await bus.read(_power + HarborPowerController.resetCauseOffset),
      HarborPowerController.causeExternal | HarborPowerController.causeWarm,
    );
    // A SoC with a reset pin and no power-on reset reads external at boot.
    // The reset controller read a software reset.
    expect(await bus.read(_reset + 0x08) & 7, HarborResetSource.software.index);
    expect(pc.resetRequest.value.toInt(), 0);
    await Simulator.endSimulation();
  });

  test('RESET_CAUSE follows the real reset controller sources', () async {
    const kind = HarborFabricKind.wishbone;
    final soc = HarborSoC(
      name: 'power_cause',
      compatible: 'test,power',
      softReset: true,
      target: const HarborSimTarget(frequency: 50000000),
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 50000000,
          sourceFrequency: 50000000,
          isPrimary: true,
        ),
      ],
    );
    final cpu = soc.addMaster(_Cpu(kind));
    final wd = Logic(name: 'wd')..inject(0);
    soc.addResetController(
      HarborResetController(baseAddress: _reset, fabricKind: kind),
      watchdog: wd,
    );
    final pc = soc.addPeripheral(
      HarborPowerController(
        config: HarborPowerControllerConfig(
          clockHz: 50000000,
          powerKey: false,
          wakeKey: false,
        ),
        baseAddress: _power,
        fabricKind: kind,
      ),
    );
    cpu.pullUp(soc);
    soc.buildFabric();

    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset')..inject(1);
    soc.input('clk').srcConnection! <= clk;
    soc.input('reset').srcConnection! <= reset;
    final bus = RegBus.attach(soc, clk, name: 'cpu', kind: kind);
    await soc.build();
    bus.idle();
    Simulator.setMaxSimTime(8000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 8; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    for (var i = 0; i < 300; i++) {
      await clk.nextPosedge;
    }

    final causeSet = pc.internalSignals.firstWhere(
      (s) => s.name == 'cause_set',
    );
    var warmEvents = 0;
    final sub = clk.posedge.listen((_) {
      final v = causeSet.value;
      if (v.isValid && (v.toInt() & HarborPowerController.causeWarm) != 0) {
        warmEvents++;
      }
    });
    Future<void> settle() async {
      for (var i = 0; i < 400; i++) {
        await clk.nextPosedge;
      }
    }

    Future<int> cause() =>
        bus.read(_power + HarborPowerController.resetCauseOffset);
    Future<void> clear() =>
        bus.write(_power + HarborPowerController.resetCauseOffset, 0xFF);

    // The syscon write of 0xDEAD sets the warm bit once.
    await clear();
    warmEvents = 0;
    await bus.write(_reset + 0x30, 0xDEAD);
    await settle();
    expect(await cause(), HarborPowerController.causeWarm);
    expect(warmEvents, 1);

    // A watchdog reset sets the watchdog bit.
    await clear();
    await bus.write(_reset + 0x28, 1);
    wd.inject(1);
    await clk.nextPosedge;
    wd.inject(0);
    await settle();
    expect(await cause(), HarborPowerController.causeWatchdog);

    // The warm reboot of the controller itself is one warm event.
    await clear();
    warmEvents = 0;
    await bus.write(_power + HarborPowerController.resetOffset, 0xA5);
    await settle();
    expect(await cause(), HarborPowerController.causeWarm);
    expect(warmEvents, 1);
    await sub.cancel();
    await Simulator.endSimulation();
  });

  HarborSoC twoDomains() => HarborSoC(
    name: 'power_domains',
    compatible: 'test,power',
    softReset: true,
    target: const HarborSimTarget(frequency: 50000000),
    clocks: [
      HarborClockConfig.fixed(
        name: 'sys',
        frequency: 50000000,
        sourceFrequency: 50000000,
        isPrimary: true,
      ),
      HarborClockConfig.fixed(
        name: 'slow',
        frequency: 25000000,
        sourceFrequency: 50000000,
      ),
    ],
  );

  HarborPowerController powerAt(int hz, {Set<HarborSleepState>? states}) =>
      HarborPowerController(
        config: HarborPowerControllerConfig(
          clockHz: hz,
          powerKey: false,
          wakeKey: false,
          states: states ?? const {},
        ),
        baseAddress: _power,
      );

  test('the power controller clock must match its domain', () {
    expect(
      () => twoDomains().addPeripheral(
        powerAt(50000000),
        clockDomainName: 'slow',
      ),
      throwsArgumentError,
    );
    twoDomains().addPeripheral(powerAt(25000000), clockDomainName: 'slow');
  });

  test('the SoC check rejects s3 with no self-refresh', () {
    expect(
      () => twoDomains().addPeripheral(
        powerAt(50000000, states: {HarborSleepState.s3}),
      ),
      throwsStateError,
    );
  });

  test('a named and a default domain that are one domain are accepted', () {
    final soc = twoDomains();
    soc.addResetController(
      HarborResetController(baseAddress: _reset),
      clockDomainName: 'sys',
    );
    soc.addPeripheral(powerAt(50000000));
    soc.buildFabric();
  });

  test('the power and reset controllers must share a domain', () {
    final soc = twoDomains();
    soc.addResetController(HarborResetController(baseAddress: _reset));
    soc.addPeripheral(powerAt(25000000), clockDomainName: 'slow');
    expect(soc.buildFabric, throwsStateError);
  });

  test('a power controller needs softReset and a reset controller', () {
    final plain = HarborSoC(name: 'power_plain', compatible: 'test,power');
    expect(
      () => plain.addPeripheral(
        HarborPowerController(
          config: HarborPowerControllerConfig(
            clockHz: 50000000,
            powerKey: false,
            wakeKey: false,
          ),
          baseAddress: _power,
        ),
      ),
      throwsStateError,
    );
    final soc = HarborSoC(
      name: 'power_no_rc',
      compatible: 'test,power',
      softReset: true,
    );
    soc.addPeripheral(
      HarborPowerController(
        config: HarborPowerControllerConfig(
          clockHz: 50000000,
          powerKey: false,
          wakeKey: false,
        ),
        baseAddress: _power,
      ),
    );
    expect(soc.buildFabric, throwsStateError);
  });
}
