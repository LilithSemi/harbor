import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

// Byte-address register map (see HarborSpiController): each register is in
// its own 64-bit-aligned slot.
const _ctrl = 0x00;
const _status = 0x08;
const _data = 0x10;
const _divider = 0x18;
const _cs = 0x20;
const _irqEn = 0x40;

void main() {
  group('HarborSpiController', () {
    test('creates with defaults', () {
      final spi = HarborSpiController(baseAddress: 0x10002000);
      expect(spi.bus, isNotNull);
      expect(spi.interrupt.width, equals(1));
    });

    test('creates with multiple chip selects', () {
      final spi = HarborSpiController(baseAddress: 0x10002000, csCount: 4);
      final dt = spi.dtNode;
      expect(dt.properties['num-cs'], equals(4));
    });

    test('DT node is correct', () {
      final spi = HarborSpiController(baseAddress: 0x10002000);
      final dt = spi.dtNode;
      expect(dt.compatible.first, equals('harbor,spi'));
      expect(dt.reg.start, equals(0x10002000));
    });

    test('caller children follow the SD slot on the DT node', () {
      final spi = HarborSpiController(
        baseAddress: 0x10002000,
        sdCard: true,
        children: const [HarborDeviceTreeChild(name: 'dev@1')],
      );
      final names = [for (final c in spi.dtNode.children) c.name];
      expect(names, equals(['mmc@0', 'dev@1']));
      final plain = HarborSpiController(baseAddress: 0x10002000);
      expect(plain.dtNode.children, isEmpty);
    });

    test('a child needs a chip select the controller has', () {
      expect(
        () => HarborSpiController(
          baseAddress: 0x1000,
          children: const [
            HarborDeviceTreeChild(name: 'dev@1', properties: {'reg': 1}),
          ],
        ),
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'children')),
      );
      expect(
        HarborSpiController(
          baseAddress: 0x1000,
          csCount: 2,
          children: const [
            HarborDeviceTreeChild(name: 'dev@1', properties: {'reg': 1}),
          ],
        ).dtNode.children,
        hasLength(1),
      );
    });

    test('a child cannot take the chip select of the SD card', () {
      for (final child in const [
        HarborDeviceTreeChild(name: 'dev@0', properties: {'reg': 0}),
        HarborDeviceTreeChild(name: 'mmc@0', properties: {'reg': 1}),
      ]) {
        expect(
          () => HarborSpiController(
            baseAddress: 0x1000,
            csCount: 2,
            sdCard: true,
            children: [child],
          ),
          throwsA(
            isA<ArgumentError>().having((e) => e.name, 'name', 'children'),
          ),
        );
      }
    });

    test('supports both bus protocols', () {
      final wb = HarborSpiController(
        baseAddress: 0x1000,
        fabricKind: HarborFabricKind.wishbone,
      );
      final tl = HarborSpiController(
        baseAddress: 0x1000,
        fabricKind: HarborFabricKind.tilelink,
      );
      expect(wb.bus.kind, equals(HarborFabricKind.wishbone));
      expect(tl.bus.kind, equals(HarborFabricKind.tilelink));
    });

    test('two different parameter sets get different definition names', () {
      final a = HarborSpiController(baseAddress: 0x1000, csCount: 1);
      final b = HarborSpiController(baseAddress: 0x1000, csCount: 2);
      expect(a.definitionName, isNot(equals(b.definitionName)));
    });
  });

  for (final kind in HarborFabricKind.values) {
    _registerTests(kind);
  }
  _modeTests();
}

// Sends [masterBytes] back to back with CS held to a model SPI slave that
// answers with [slaveBytes]. Returns what each side received, the SCK pulse
// count and the SCK level after the last byte. The slave changes MISO
// [tvd] clk cycles after the half cycle in which it sees the SCK edge.
Future<({List<int> slaveGot, List<int> masterGot, int pulses, int idleAfter})>
_exchange({
  required int cpol,
  required int cpha,
  required int divider,
  required List<int> masterBytes,
  required List<int> slaveBytes,
  int tvd = 0,
}) async {
  final spi = HarborSpiController(baseAddress: 0x1000);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final miso = Logic(name: 'miso');
  spi.input('clk').srcConnection! <= clk;
  spi.input('reset').srcConnection! <= reset;
  spi.input('spi_miso').srcConnection! <= miso;
  final bus = RegBus.attach(spi, clk);
  await spi.build();

  reset.inject(1);
  bus.idle();
  miso.inject(0);
  Simulator.setMaxSimTime(1000000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  await clk.nextPosedge;
  reset.inject(0);
  await clk.nextPosedge;

  await bus.write(_divider, divider);
  await bus.write(_ctrl, 0x1 | (cpol << 1) | (cpha << 2));
  await bus.write(_cs, 0x1);

  final sck = spi.output('spi_clk');
  final mosi = spi.output('spi_mosi');
  expect(sck.value.toInt(), equals(cpol), reason: 'SCK idles at CPOL');

  var prevSck = cpol;
  var txBit = 0;
  var rxBits = 0;
  var shift = 0;
  final slaveGot = <int>[];
  var pulses = 0;
  var wait = 0;
  var next = 0;
  void drive() {
    final byte = txBit ~/ 8;
    final v = byte < slaveBytes.length
        ? (slaveBytes[byte] >> (7 - txBit % 8)) & 1
        : 0;
    txBit++;
    if (tvd == 0) {
      miso.inject(v);
    } else {
      wait = tvd;
      next = v;
    }
  }

  // CPHA 0: the first bit is on the line before the first edge.
  if (cpha == 0) drive();

  // The model looks at the lines on the falling edge of clk, half a cycle
  // after the controller changes them.
  final sub = clk.negedge.listen((_) {
    if (wait > 0 && --wait == 0) miso.inject(next);
    final s = sck.value.toInt();
    if (s == prevSck) return;
    prevSck = s;
    final leading = s != cpol;
    if (leading) pulses++;
    final sampleEdge = cpha == 0 ? leading : !leading;
    if (sampleEdge) {
      shift = (shift << 1 | mosi.value.toInt()) & 0xff;
      if (++rxBits % 8 == 0) slaveGot.add(shift);
    } else {
      drive();
    }
  });

  final masterGot = <int>[];
  for (final m in masterBytes) {
    await bus.write(_data, m);
    var st = await bus.read(_status);
    for (var i = 0; i < 1000 && st & 0x1 != 0; i++) {
      st = await bus.read(_status);
    }
    expect(st & 0x1, equals(0), reason: 'transfer should finish');
    masterGot.add(await bus.read(_data) & 0xff);
  }
  for (var i = 0; i < 4 * (divider + 1); i++) {
    await clk.nextPosedge;
  }
  final idleAfter = sck.value.toInt();
  await sub.cancel();
  await Simulator.endSimulation();
  return (
    slaveGot: slaveGot,
    masterGot: masterGot,
    pulses: pulses,
    idleAfter: idleAfter,
  );
}

String _hex(List<int> b) => b.map((v) => v.toRadixString(16)).join(' ');

Future<void> _expectExchange({
  required int mode,
  required int divider,
  required List<int> masterBytes,
  required List<int> slaveBytes,
  int tvd = 0,
}) async {
  final cpol = mode >> 1;
  final r = await _exchange(
    cpol: cpol,
    cpha: mode & 1,
    divider: divider,
    masterBytes: masterBytes,
    slaveBytes: slaveBytes,
    tvd: tvd,
  );
  expect(r.pulses, equals(8 * masterBytes.length), reason: 'SCK pulses');
  expect(r.idleAfter, equals(cpol), reason: 'SCK idle level');
  expect(
    r.slaveGot,
    equals(masterBytes),
    reason: 'MOSI bytes: ${_hex(r.slaveGot)}',
  );
  expect(
    r.masterGot,
    equals(slaveBytes),
    reason: 'MISO bytes: ${_hex(r.masterGot)}',
  );
  await Simulator.reset();
}

void _modeTests() {
  group('HarborSpiController SPI modes', () {
    tearDown(() async => Simulator.reset());

    for (var mode = 0; mode < 4; mode++) {
      for (final divider in [0, 1, 3]) {
        test('mode $mode, divider $divider: 8 clocks and a byte each '
            'way', () async {
          for (final (m, s) in [(0xc5, 0x3a), (0x81, 0x7e)]) {
            await _expectExchange(
              mode: mode,
              divider: divider,
              masterBytes: [m],
              slaveBytes: [s],
            );
          }
        });
      }

      for (final divider in [0, 1, 3]) {
        test('mode $mode, divider $divider: bytes back to back with CS '
            'held', () async {
          await _expectExchange(
            mode: mode,
            divider: divider,
            masterBytes: const [0xc5, 0x80, 0x01, 0x3c],
            slaveBytes: const [0x3a, 0x01, 0x80, 0xa5],
          );
        });
      }

      // The slave changes MISO 1.5 clk cycles after an SCK edge, so it is
      // valid only for the second half of a DIVIDER 1 half period.
      test('mode $mode, divider 1: a slow slave still reads right', () async {
        await _expectExchange(
          mode: mode,
          divider: 1,
          masterBytes: const [0xc5, 0x3c],
          slaveBytes: const [0x3a, 0xa5],
          tvd: 1,
        );
      });
    }
  });
}

void _registerTests(HarborFabricKind kind) {
  group('HarborSpiController register access (${kind.name})', () {
    late HarborSpiController spi;
    late Logic clk, reset, miso;
    late RegBus bus;

    Future<void> setUpDut({int dataWidth = 32}) async {
      spi = HarborSpiController(
        baseAddress: 0x1000,
        busDataWidth: dataWidth,
        fabricKind: kind,
      );
      clk = SimpleClockGenerator(10).clk;
      reset = Logic(name: 'reset');
      miso = Logic(name: 'miso');

      spi.input('clk').srcConnection! <= clk;
      spi.input('reset').srcConnection! <= reset;
      spi.input('spi_miso').srcConnection! <= miso;
      bus = RegBus.attach(spi, clk);

      await spi.build();
      reset.inject(1);
      bus.idle();
      miso.inject(0);
      Simulator.setMaxSimTime(1000000);
      unawaited(Simulator.run());
      await clk.nextPosedge;
      await clk.nextPosedge;
      reset.inject(0);
      await clk.nextPosedge;
    }

    tearDown(() async => Simulator.reset());

    test(
      'a byte written in loopback returns intact (no bit rotation)',
      () async {
        await setUpDut();

        // At reset STATUS must show tx_empty (bit1) set: proves the byte-address
        // decode reaches the right register (the old word-index decode read 0).
        expect(await bus.read(_status), equals(0x2));

        await bus.write(_divider, 1);
        await bus.write(_ctrl, 0x9); // enable | loopback
        await bus.write(_data, 0xA5); // start a transfer

        var st = await bus.read(_status);
        var guard = 0;
        while (st & 0x1 != 0 && guard < 200) {
          st = await bus.read(_status);
          guard++;
        }
        expect(st & 0x1, equals(0), reason: 'transfer should finish');

        // Loopback feeds MOSI back to MISO: an 8-bit exchange must return the
        // exact byte. A one-bit rotation here is the "capture before the 8th
        // shift" bug.
        expect(await bus.read(_data) & 0xFF, equals(0xA5));

        await Simulator.endSimulation();
      },
    );

    test('a byte store changes only the selected byte (32-bit bus)', () async {
      await setUpDut();

      await bus.write(_divider, 0x1234);
      // SEL=0b0001: only byte 0 of the write data is live.
      await bus.write(_divider, 0x00000099, sel: 0x1);
      expect(await bus.read(_divider), equals(0x1299));
      await Simulator.endSimulation();
    });

    test(
      'a halfword store changes only the selected halfword (32-bit bus)',
      () async {
        await setUpDut();

        await bus.write(_divider, 0x1234);
        await bus.write(_divider, 0x0000beef, sel: 0x3);
        expect(await bus.read(_divider), equals(0xbeef));
        await Simulator.endSimulation();
      },
    );

    // Regression: River aligns ADR to 8 bytes on a 64-bit bus and puts the
    // byte position of a narrower access in SEL, so a 32-bit store to
    // DIVIDER+4 arrives with ADR=DIVIDER and SEL selecting the upper 4
    // bytes. DIVIDER lives in the low 4 bytes of that 8-byte slot, so this
    // store must leave it alone.
    test('a store to the upper lane of a slot does not alias the register '
        'below it (64-bit bus)', () async {
      await setUpDut(dataWidth: 64);

      await bus.write(_divider, 0x1234, sel: 0x0f);
      final before = await bus.read(_divider);

      await bus.write(_divider, 0x5678 << 32, sel: 0xf0);
      final after = await bus.read(_divider);

      expect(before, equals(0x1234));
      expect(after, equals(before));
      await Simulator.endSimulation();
    });

    // DATA's read side effect (the RX pop) must only act on DATA's own
    // lane. A read of the padding upper half of its 8-byte slot (64-bit
    // bus) must leave the received byte in place.
    test('a read of the upper lane of DATA does not pop the RX byte '
        '(64-bit bus)', () async {
      await setUpDut(dataWidth: 64);

      await bus.write(_divider, 1);
      await bus.write(_ctrl, 0x9); // enable | loopback
      await bus.write(_data, 0x5a);

      var st = await bus.read(_status);
      var guard = 0;
      while (st & 0x1 != 0 && guard < 200) {
        st = await bus.read(_status);
        guard++;
      }
      expect(st & 0x4, equals(0x4), reason: 'rx_ready should be set');

      // A read of the upper lane does not pop it.
      await bus.read(_data, sel: 0xf0);
      expect(await bus.read(_status) & 0x4, equals(0x4));

      // Reading DATA's own lane pops it and returns the byte.
      expect(await bus.read(_data, sel: 0x0f) & 0xff, equals(0x5a));
      expect(await bus.read(_status) & 0x4, equals(0));

      await Simulator.endSimulation();
    });

    test('tx_empty clears for a transfer and sets again at its end', () async {
      await setUpDut();
      await bus.write(_divider, 3);
      await bus.write(_ctrl, 0x9); // enable | loopback
      await bus.write(_data, 0x5a);
      var st = await bus.read(_status);
      expect(st & 0x3, equals(0x1), reason: 'busy, tx_empty clear');
      for (var i = 0; i < 200 && st & 0x1 != 0; i++) {
        st = await bus.read(_status);
      }
      expect(st & 0x7, equals(0x6), reason: 'idle, tx_empty, rx_ready');
      await Simulator.endSimulation();
    });

    test('IRQ_EN resets to rx_ready and masks each source', () async {
      await setUpDut();
      expect(await bus.read(_irqEn), equals(0x4));
      expect(spi.interrupt.value.toInt(), equals(0));

      await bus.write(_divider, 1);
      await bus.write(_ctrl, 0x9); // enable | loopback
      await bus.write(_data, 0xa5);
      var st = await bus.read(_status);
      for (var i = 0; i < 200 && st & 0x1 != 0; i++) {
        st = await bus.read(_status);
      }
      expect(st & 0x4, equals(0x4));
      expect(spi.interrupt.value.toInt(), equals(1), reason: 'rx_ready');

      await bus.write(_irqEn, 0);
      expect(spi.interrupt.value.toInt(), equals(0), reason: 'masked');
      expect(await bus.read(_status) & 0x4, equals(0x4));

      await bus.write(_irqEn, 0x2);
      expect(spi.interrupt.value.toInt(), equals(1), reason: 'tx_empty');

      // Only the tx_empty and rx_ready bits exist without DMA.
      await bus.write(_irqEn, 0xffffffff);
      expect(await bus.read(_irqEn), equals(0x6));
      await Simulator.endSimulation();
    });

    test('a write with no byte selected changes nothing', () async {
      await setUpDut();

      await bus.write(_divider, 1);
      await bus.write(_ctrl, 0x9); // enable | loopback
      await bus.write(_data, 0xaa); // start and finish a transfer

      var st = await bus.read(_status);
      var guard = 0;
      while (st & 0x1 != 0 && guard < 200) {
        st = await bus.read(_status);
        guard++;
      }
      expect(st & 0x1, equals(0));
      expect(await bus.read(_data) & 0xff, equals(0xaa));

      // A write with SEL 0 to DATA must not touch the shift register or
      // start a new transfer: busy stays clear and DATA still reads the
      // byte from the finished transfer above.
      await bus.write(_data, 0x55, sel: 0x0);
      expect(await bus.read(_status) & 0x1, equals(0));
      expect(await bus.read(_data) & 0xff, equals(0xaa));

      // DIVIDER (a plain merge register) must also ignore a SEL-0 write.
      await bus.write(_divider, 0xffffffff, sel: 0x0);
      expect(await bus.read(_divider), equals(1));

      await Simulator.endSimulation();
    });
  });
}
