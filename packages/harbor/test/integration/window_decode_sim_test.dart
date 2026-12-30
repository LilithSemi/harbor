import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import 'test_harness.dart';

/// Writes [value] to register [offset] at the absolute address [base] +
/// [offset], cut to the port width the way a fabric connects it, and reads it
/// back. An unused offset 0x100 higher in the window must read 0.
Future<void> _absoluteRoundTrip(
  BridgeModule dut,
  int base,
  int offset,
  int value, {
  int mask = 0xFFFFFFFF,
}) async {
  final tb = PeripheralTestBench(dut);
  await tb.init();
  final aw = tb.input('adr').width;
  int at(int a) => a & ((1 << aw) - 1);

  await tb.write(at(base + offset), value);
  expect(await tb.read(at(base + offset)) & mask, equals(value));
  expect(await tb.read(at(base + 0x100 + offset)), equals(0));

  await Simulator.endSimulation();
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  group('absolute address decode', () {
    test('gpio', () async {
      final gpio = HarborGpio(
        baseAddress: 0x10001000,
        pinCount: 8,
        busAddressWidth: 32,
      );
      gpio.port('gpio_in').getsLogic(Const(0, width: 8));
      await _absoluteRoundTrip(gpio, 0x10001000, 0x08, 0xA5);
    });

    test('i2c', () async {
      final i2c = HarborI2cController(
        baseAddress: 0x10006000,
        busAddressWidth: 32,
      );
      i2c.port('scl_in').getsLogic(Const(1));
      i2c.port('sda_in').getsLogic(Const(1));
      await _absoluteRoundTrip(i2c, 0x10006000, 0x20, 200);
    });

    test('spi', () async {
      final spi = HarborSpiController(
        baseAddress: 0x10005000,
        busAddressWidth: 32,
      );
      spi.port('spi_miso').getsLogic(Const(0));
      await _absoluteRoundTrip(spi, 0x10005000, 0x00, 0x01, mask: 0x01);
    });

    test('sdio', () async {
      final sdio = HarborSdioController(
        baseAddress: 0x10010000,
        busAddressWidth: 32,
      );
      sdio.port('sd_cmd_in').getsLogic(Const(1));
      sdio.port('sd_dat_in').getsLogic(Const(0, width: 4));
      sdio.port('sd_cd').getsLogic(Const(0));
      for (final p in sdio.inputs.keys.where((p) => p.startsWith('dma_'))) {
        sdio.port(p).getsLogic(Const(0, width: sdio.input(p).width));
      }
      await _absoluteRoundTrip(sdio, 0x10010000, 0x10, 50);
    });

    test('efuse', () async {
      final efuse = HarborEfuseDevice(baseAddress: 0x1000A000);
      efuse.port('fuse_rdata').getsLogic(Const(0, width: 32));
      efuse.port('fuse_done').getsLogic(Const(0));
      await _absoluteRoundTrip(efuse, 0x1000A000, 0x10, 5);
    });

    test('ethernet', () async {
      final eth = HarborEthernetMac(
        config: HarborEthernetConfig.basic(phy: HarborEthPhy.mii),
        baseAddress: 0x1000B000,
        fabricKind: HarborFabricKind.wishbone,
        target: const HarborSimTarget(),
        phyResetHoldMs: 0,
      );
      for (final p in eth.inputs.keys.where(
        (p) => p.startsWith('mii_') || p.startsWith('dma_') || p == 'mdio_in',
      )) {
        eth.port(p).getsLogic(Const(0, width: eth.input(p).width));
      }
      await _absoluteRoundTrip(eth, 0x1000B000, HarborEthReg.macLo, 0xAABBCCDD);
    });

    test('temperature sensor', () async {
      final temp = HarborTemperatureSensor(baseAddress: 0x10013000);
      temp.port('temp_raw_in').getsLogic(Const(0, width: 12));
      temp.port('temp_valid_in').getsLogic(Const(0));
      await _absoluteRoundTrip(temp, 0x10013000, 0x00, 0x03, mask: 0x03);
    });

    test('watchdog', () async {
      final wdt = HarborWatchdog(baseAddress: 0x10002000);
      await _absoluteRoundTrip(wdt, 0x10002000, 0x10, 5000);
    });

    test('aplic', () async {
      // The base has bit 16 set, above the 0x10000 window.
      final aplic = HarborAplic(baseAddress: 0x0C010000, sources: 4, harts: 1);
      for (var i = 0; i < 4; i++) {
        aplic.port('src_irq_$i').getsLogic(Const(0));
      }
      await _absoluteRoundTrip(aplic, 0x0C010000, 0x0004, 0x01);
    });

    test('trace encoder', () async {
      final trace = HarborTraceEncoder(baseAddress: 0x30000000);
      for (final p in [
        'valid',
        'is_branch',
        'branch_taken',
        'is_exception',
        'is_eret',
        'priv_change',
      ]) {
        trace.port(p).getsLogic(Const(0));
      }
      trace.port('pc').getsLogic(Const(0, width: 64));
      trace.port('exception_cause').getsLogic(Const(0, width: 5));
      trace.port('priv_mode').getsLogic(Const(0, width: 2));
      await _absoluteRoundTrip(trace, 0x30000000, 0x10, 0x1000);
    });

    test('trng', () async {
      // A constant noise input fails the repetition test after 21 samples.
      const base = 0x40000010;
      final trng = HarborTrng(
        target: null,
        testNoise: true,
        interval: 8,
        limits: HarborNoiseLimits.of(entropy: 1),
        baseAddress: base,
        busAddressWidth: 32,
      );
      trng.port('noise').getsLogic(Const(0, width: 4));
      final tb = PeripheralTestBench(trng);
      await tb.init();
      final aw = tb.input('adr').width;
      int at(int a) => a & ((1 << aw) - 1);

      expect(await tb.read(at(base)), equals(0));
      await tb.write(at(base + 0x8), HarborTrng.startCode);
      for (var i = 0; i < 400; i++) {
        await tb.clk.nextPosedge;
      }
      expect(await tb.read(at(base)), equals(0xF2));
      expect(await tb.read(at(base + 0x4)), equals(0));

      await Simulator.endSimulation();
    });
  });
}
