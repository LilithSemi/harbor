import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';

const _status = 0x08;
const _data = 0x10;
const _divider = 0x18;
const _dmaAddr = 0x28;
const _dmaLen = 0x30;
const _dmaStatus = 0x38;
const _dmaCtrl = 0x38;
const _irqEn = 0x40;
const _ctrl = 0x00;

class _Dut {
  final HarborSpiController spi;
  final Logic clk;
  final Logic reset;
  final RegBus bus;
  final Logic ack;
  final Logic err;
  int cycles = 0;

  /// The DMA responder acks every beat when [answer] is set, and answers with
  /// an error instead when [fail] is set.
  bool manual = false;
  bool answer = true;
  bool fail = false;
  final List<(int, int)> beats = [];

  _Dut(this.spi, this.clk, this.reset, this.bus, this.ack, this.err);

  Logic sig(String name) => spi.signals.firstWhere((s) => s.name == name);
}

HarborSpiController _spi(
  HarborFabricKind kind,
  int width,
  bool dma, {
  int csCount = 1,
  int spiDataWidth = 8,
  int dmaAddressWidth = 32,
}) => HarborSpiController(
  baseAddress: 0x1000,
  busDataWidth: width,
  fabricKind: kind,
  dma: dma,
  csCount: csCount,
  spiDataWidth: spiDataWidth,
  dmaAddressWidth: dmaAddressWidth,
);

Future<_Dut> _start({
  HarborFabricKind kind = HarborFabricKind.wishbone,
  int width = 32,
  bool dma = false,
  int csCount = 1,
  int spiDataWidth = 8,
  int dmaAddressWidth = 32,
}) async {
  final spi = _spi(
    kind,
    width,
    dma,
    csCount: csCount,
    spiDataWidth: spiDataWidth,
    dmaAddressWidth: dmaAddressWidth,
  );
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final ack = Logic(name: 'dma_ack');
  final err = Logic(name: 'dma_err');
  spi.input('clk').srcConnection! <= clk;
  spi.input('reset').srcConnection! <= reset;
  spi.input('spi_miso').srcConnection! <= Const(0);
  if (dma) {
    spi.input('dma_ACK').srcConnection! <= ack;
    spi.input('dma_ERR').srcConnection! <= err;
  }
  final bus = RegBus.attach(spi, clk);
  await spi.build();
  final d = _Dut(spi, clk, reset, bus, ack, err);
  clk.posedge.listen((_) => d.cycles++);
  if (dma) {
    final cyc = spi.output('dma_CYC');
    final stb = spi.output('dma_STB');
    clk.negedge.listen((_) {
      if (d.manual) return;
      final on = cyc.value.toInt() == 1 && stb.value.toInt() == 1;
      ack.inject(on && d.answer && !d.fail ? 1 : 0);
      err.inject(on && d.answer && d.fail ? 1 : 0);
      if (on && d.answer) {
        d.beats.add((
          spi.output('dma_ADR').value.toInt(),
          spi.output('dma_DAT_MOSI').value.toInt(),
        ));
      }
    });
  }
  reset.inject(1);
  bus.idle();
  ack.inject(0);
  err.inject(0);
  Simulator.setMaxSimTime(2000000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  await clk.nextPosedge;
  reset.inject(0);
  await clk.nextPosedge;
  return d;
}

Future<void> _tx(_Dut d, int value) async {
  await d.bus.write(_data, value);
  var st = await d.bus.read(_status);
  for (var i = 0; i < 2000 && st & 1 != 0; i++) {
    st = await d.bus.read(_status);
  }
  expect(st & 1, 0, reason: 'the transfer ends');
}

Future<void> _loop(_Dut d, {int divider = 1}) async {
  await d.bus.write(_divider, divider);
  await d.bus.write(_ctrl, 0x9);
}

Future<void> _dmaRun(_Dut d, {int addr = 0x8000, int len = 8}) async {
  await _loop(d);
  await d.bus.write(_dmaAddr, addr);
  await d.bus.write(_dmaLen, len);
  await d.bus.write(_dmaCtrl, 0x1);
}

Future<int> _dmaWait(_Dut d) async {
  var st = await d.bus.read(_dmaStatus);
  for (var i = 0; i < 2000 && st & 1 != 0; i++) {
    st = await d.bus.read(_dmaStatus);
  }
  return st;
}

Future<void> _idle(_Dut d, int n) async {
  for (var i = 0; i < n; i++) {
    await d.clk.nextPosedge;
  }
}

// The clock count of each rise of [s].
List<int> _rises(_Dut d, Logic s) {
  final out = <int>[];
  s.glitch.listen((e) {
    if (e.newValue.isValid && e.newValue.toInt() == 1) out.add(d.cycles);
  });
  return out;
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final (kind, width, dma, cs, bits, addr) in [
    (HarborFabricKind.wishbone, 32, false, 1, 8, 32),
    (HarborFabricKind.wishbone, 64, true, 1, 8, 32),
    (HarborFabricKind.axi4, 32, true, 1, 8, 32),
    (HarborFabricKind.wishbone, 32, false, 4, 16, 32),
    (HarborFabricKind.wishbone, 64, false, 3, 12, 32),
    (HarborFabricKind.wishbone, 64, true, 3, 8, 64),
    (HarborFabricKind.wishbone, 32, true, 8, 8, 24),
    (HarborFabricKind.wishbone, 32, true, 1, 8, 64),
  ]) {
    test('the spi matches its map on ${kind.name} $width dma $dma cs $cs '
        'data $bits address $addr', () async {
      final spi = _spi(
        kind,
        width,
        dma,
        csCount: cs,
        spiDataWidth: bits,
        dmaAddressWidth: addr,
      );
      final clk = SimpleClockGenerator(10).clk;
      final reset = Logic(name: 'reset');
      spi.input('clk').srcConnection! <= clk;
      spi.input('reset').srcConnection! <= reset;
      spi.input('spi_miso').srcConnection! <= Const(0);
      for (final e in spi.inputs.entries) {
        if (e.key.startsWith('dma_')) {
          e.value.srcConnection! <= Const(0, width: e.value.width);
        }
      }
      final bus = RegBus.attach(spi, clk);
      await spi.build();
      final walk = RegisterWalk(
        harborSpiRegisters(
          csCount: cs,
          spiDataWidth: bits,
          dataWidth: width,
          dma: dma,
          dmaAddressWidth: addr,
        ),
        bus,
        clk: clk,
        skip: {'TXDATA', if (dma) 'DMA_CTRL'},
        liveReset: {
          'STATUS.BUSY': 0,
          'STATUS.TX_EMPTY': 1,
          'STATUS.RX_READY': 0,
          'RXDATA.DATA': 0,
          if (dma) ...{
            'STATUS.DMA_BUSY': 0,
            'STATUS.DMA_DONE': 0,
            'DMA_STATUS.BUSY': 0,
            'DMA_STATUS.DONE': 0,
            'DMA_STATUS.ERROR': 0,
            'DMA_ADDR.ADDR': 0,
            'DMA_LEN.LEN': 0,
          },
        },
      );
      await walk.start(reset);
      await walk.run();
      // The walk on the decode before the register block gave 2 clocks for
      // each Wishbone access and 6 for each AXI4 access, and no err.
      final clocks = kind == HarborFabricKind.axi4 ? 6 : 2;
      final keys = {
        'CTRL',
        'STATUS',
        'RXDATA',
        'DIVIDER',
        'CS',
        if (dma) ...{'DMA_ADDR', 'DMA_LEN', 'DMA_STATUS'},
        'IRQ_EN',
        'hole',
      };
      for (final (what, m) in [
        ('read', walk.readLatencies),
        ('write', walk.writeLatencies),
      ]) {
        expect(m.keys.toSet(), keys, reason: '$what keys');
        m.forEach((k, v) => expect(v, {clocks}, reason: '$what latency of $k'));
      }
      for (final (what, m) in [
        ('read', walk.readErrors),
        ('write', walk.writeErrors),
      ]) {
        expect(m.keys.toSet(), keys, reason: '$what err keys');
        m.forEach((k, v) => expect(v, {false}, reason: '$what err of $k'));
      }
      await Simulator.endSimulation();
    });
  }

  test('the widest configurations build', () async {
    for (final (kind, width, dma, cs, bits, addr, cross) in [
      (HarborFabricKind.wishbone, 64, false, 64, 16, 32, false),
      (HarborFabricKind.wishbone, 64, true, 64, 8, 64, false),
      (HarborFabricKind.axi4, 64, true, 16, 8, 64, true),
      (HarborFabricKind.tilelink, 32, true, 1, 8, 32, false),
    ]) {
      final spi = HarborSpiController(
        baseAddress: 0x1000,
        busDataWidth: width,
        fabricKind: kind,
        dma: dma,
        csCount: cs,
        spiDataWidth: bits,
        dmaAddressWidth: addr,
        crossFabricClock: cross,
      );
      await spi.build();
      expect(spi.hasBuilt, isTrue);
      await Simulator.reset();
    }
  });

  group('spi side effects', () {
    test('a TXDATA write starts a transfer and RXDATA returns it', () async {
      final d = await _start();
      await _loop(d);
      expect(await d.bus.read(_status), 0x2);
      await d.bus.write(_data, 0xa5);
      expect(await d.bus.read(_status) & 0x3, 0x1, reason: 'busy, not empty');
      expect(await d.bus.read(_data), 0, reason: 'no word before the end');
      var st = await d.bus.read(_status);
      for (var i = 0; i < 2000 && st & 1 != 0; i++) {
        st = await d.bus.read(_status);
      }
      expect(st, 0x6, reason: 'empty and ready');
      expect(await d.bus.read(_data), 0xa5);
      await Simulator.endSimulation();
    });

    // The block acts on any lane that holds a bit of the field. The decode
    // before the block acted on lane 0 only, which differs for data above 8
    // bits.
    test('at 16 bits a store or a read of lane 1 alone takes part', () async {
      final d = await _start(spiDataWidth: 16);
      await _loop(d);
      await d.bus.write(_data, 0x34, sel: 0x2);
      expect(await d.bus.read(_status) & 1, 1, reason: 'a transfer runs');
      for (var i = 0; i < 2000 && await d.bus.read(_status) & 1 != 0; i++) {}
      expect(await d.bus.read(_status) & 4, 4);
      await d.bus.read(_data, sel: 0x2);
      expect(await d.bus.read(_status) & 4, 0);
      await Simulator.endSimulation();
    });

    test('a CTRL write needs lane 0 selected', () async {
      final d = await _start();
      await d.bus.write(_ctrl, 0xf, sel: 0x2);
      expect(await d.bus.read(_ctrl), 0x0);
      await d.bus.write(_ctrl, 0xf, sel: 0x0);
      expect(await d.bus.read(_ctrl), 0x0);
      await d.bus.write(_ctrl, 0xff, sel: 0x1);
      expect(await d.bus.read(_ctrl), 0xf);
      await Simulator.endSimulation();
    });

    test('a TXDATA write with no byte or another lane selected does '
        'nothing', () async {
      final d = await _start();
      await _loop(d);
      await d.bus.write(_data, 0xa5, sel: 0x0);
      expect(await d.bus.read(_status), 0x2);
      await d.bus.write(_data, 0xa5, sel: 0x2);
      expect(await d.bus.read(_status), 0x2);
      await Simulator.endSimulation();
    });

    test('a RXDATA read clears RX_READY and only on lane 0', () async {
      final d = await _start();
      await _loop(d);
      await _tx(d, 0x3c);
      expect(await d.bus.read(_status) & 0x4, 0x4);
      await d.bus.read(_data, sel: 0x2);
      expect(await d.bus.read(_status) & 0x4, 0x4, reason: 'lane 1 pops no');
      await d.bus.read(_data, sel: 0x0);
      expect(await d.bus.read(_status) & 0x4, 0x4, reason: 'no lane pops no');
      expect(await d.bus.read(_data), 0x3c);
      expect(await d.bus.read(_status) & 0x4, 0x0);
      expect(await d.bus.read(_data), 0x3c, reason: 'the word stays');
      await Simulator.endSimulation();
    });

    test('a byte store merges into the shift register at 16 bits', () async {
      final d = await _start(spiDataWidth: 16);
      await _loop(d);
      await _tx(d, 0xbeef);
      expect(await d.bus.read(_data), 0xbeef);
      await d.bus.write(_data, 0x12, sel: 0x1);
      var st = await d.bus.read(_status);
      for (var i = 0; i < 2000 && st & 1 != 0; i++) {
        st = await d.bus.read(_status);
      }
      expect(await d.bus.read(_data), 0xbe12, reason: 'the old high byte');
      await Simulator.endSimulation();
    });

    test('a CS write and a CS read use the chip select width', () async {
      final d = await _start(csCount: 4);
      expect(await d.bus.read(0x20), 0x0);
      await d.bus.write(0x20, 0xffff);
      expect(await d.bus.read(0x20), 0xf);
      expect(d.spi.output('spi_cs_n').value.toInt(), 0x0);
      await d.bus.write(0x20, 0x5);
      expect(d.spi.output('spi_cs_n').value.toInt(), 0xa);
      await Simulator.endSimulation();
    });

    test('the interrupt follows STATUS and IRQ_EN', () async {
      final d = await _start();
      final irq = d.spi.interrupt;
      await _loop(d);
      expect(await d.bus.read(_irqEn), 0x4);
      await _idle(d, 3);
      expect(irq.value.toInt(), 0, reason: 'nothing ready');
      await d.bus.write(_irqEn, 0x2);
      await _idle(d, 3);
      expect(irq.value.toInt(), 1, reason: 'tx empty enabled');
      await _tx(d, 0x11);
      await d.bus.write(_irqEn, 0x4);
      await _idle(d, 3);
      expect(irq.value.toInt(), 1, reason: 'rx ready enabled');
      await d.bus.read(_data);
      await _idle(d, 3);
      expect(irq.value.toInt(), 0);
      await Simulator.endSimulation();
    });
  });

  group('spi dma', () {
    test('DMA_ADDR and DMA_LEN take byte lanes', () async {
      final d = await _start(dma: true);
      for (final (r, m) in [(_dmaAddr, 0xffffffff), (_dmaLen, 0xffffffff)]) {
        await d.bus.write(r, 0x11223344);
        expect(await d.bus.read(r), 0x11223344 & m);
        await d.bus.write(r, 0xaabbccdd, sel: 0x2);
        expect(await d.bus.read(r), 0x1122cc44);
        await d.bus.write(r, 0xffffffff, sel: 0x0);
        expect(await d.bus.read(r), 0x1122cc44);
      }
      await Simulator.endSimulation();
    });

    test('a 64-bit address on a 32-bit bus keeps the high word', () async {
      final d = await _start(dma: true, dmaAddressWidth: 64);
      await d.bus.write(_dmaAddr, 0x55667788);
      await d.bus.write(_dmaAddr + 4, 0x11223344);
      expect(await d.bus.read(_dmaAddr), 0x55667788);
      expect(await d.bus.read(_dmaAddr + 4), 0x11223344);
      await d.bus.write(_dmaLen, 4);
      await _loop(d);
      await d.bus.write(_dmaCtrl, 0x1);
      await _dmaWait(d);
      expect(d.beats.single.$1, 0x1122334455667788);
      expect(await d.bus.read(_dmaAddr), 0x5566778c, reason: 'moved');
      expect(await d.bus.read(_dmaAddr + 4), 0x11223344);
      await Simulator.endSimulation();
    });

    test('64-bit addresses on a 64-bit bus', () async {
      final d = await _start(width: 64, dma: true, dmaAddressWidth: 64);
      await d.bus.write(_dmaAddr, 0x1122334455667788);
      expect(await d.bus.read(_dmaAddr), 0x1122334455667788);
      await Simulator.endSimulation();
    });

    test('a transfer moves bytes to memory and sets DONE', () async {
      final d = await _start(dma: true);
      await d.bus.write(_irqEn, 0x14);
      await _dmaRun(d, addr: 0x8000, len: 8);
      expect(await d.bus.read(_status) & 0x8, 0x8, reason: 'DMA_BUSY');
      final st = await _dmaWait(d);
      expect(st, 0x2, reason: 'done, no error');
      expect(d.beats, [(0x8000, 0xffffffff), (0x8004, 0xffffffff)]);
      expect(await d.bus.read(_dmaAddr), 0x8008);
      expect(await d.bus.read(_dmaLen), 0);
      expect(await d.bus.read(_status) & 0x18, 0x10);
      await Simulator.endSimulation();
    });

    test('a STATUS write clears DMA_DONE only for bit 4 on lane 0', () async {
      final d = await _start(dma: true);
      await d.bus.write(_irqEn, 0x10);
      await _dmaRun(d);
      await _dmaWait(d);
      await _idle(d, 3);
      expect(d.spi.interrupt.value.toInt(), 1);
      await d.bus.write(_status, 0xffffffef);
      expect(await d.bus.read(_status) & 0x10, 0x10, reason: 'bit 4 was 0');
      await d.bus.write(_status, 0x10, sel: 0x2);
      expect(await d.bus.read(_status) & 0x10, 0x10, reason: 'lane 1 only');
      await d.bus.write(_status, 0x10, sel: 0x0);
      expect(await d.bus.read(_status) & 0x10, 0x10, reason: 'no lane');
      await d.bus.write(_status, 0x10);
      expect(await d.bus.read(_status) & 0x10, 0x0);
      await _idle(d, 3);
      expect(d.spi.interrupt.value.toInt(), 0);
      await Simulator.endSimulation();
    });

    test('a start while busy does nothing and a start clears DONE', () async {
      final d = await _start(dma: true);
      d.answer = false;
      await _dmaRun(d, len: 4);
      await _idle(d, 200);
      expect(await d.bus.read(_dmaStatus), 0x1, reason: 'waits for the bus');
      await d.bus.write(_dmaAddr, 0x9000);
      await d.bus.write(_dmaCtrl, 0x1);
      d.answer = true;
      expect(await _dmaWait(d), 0x2);
      expect(d.beats.length, 1, reason: 'one transfer ran');
      expect(d.beats.single.$1, 0x8000);
      await d.bus.write(_dmaLen, 4);
      await d.bus.write(_dmaCtrl, 0x1);
      expect(await d.bus.read(_dmaStatus) & 0x2, 0x0, reason: 'start clears');
      expect(await d.bus.read(_status) & 0x10, 0x0);
      await _dmaWait(d);
      await Simulator.endSimulation();
    });

    test('a write response error sets ERROR and the next start clears '
        'it', () async {
      final d = await _start(dma: true);
      d.fail = true;
      await _dmaRun(d, len: 4);
      expect(await _dmaWait(d), 0x4, reason: 'error, not done');
      expect(await d.bus.read(_status) & 0x18, 0x0);
      d.fail = false;
      await d.bus.write(_dmaLen, 4);
      await d.bus.write(_dmaCtrl, 0x1);
      expect(await d.bus.read(_dmaStatus) & 0x4, 0x0);
      expect(await _dmaWait(d), 0x2);
      await Simulator.endSimulation();
    });

    // The first run finds the clocks from the DMA ack to the rise of
    // dma_done. The second run aims a STATUS clear write at the clock of that
    // rise, one clock before it or one clock after it, and compares the
    // clocks of the two events.
    for (final late in [-1, 0, 1]) {
      test(
        'a DMA_DONE set and a STATUS clear write $late clocks apart',
        () async {
          final d = await _start(dma: true);
          d.manual = true;
          final done = _rises(d, d.sig('dma_done'));
          final acks = _rises(d, d.spi.output('bus_ACK'));
          Future<int> arm() async {
            await d.bus.write(_dmaLen, 4);
            await d.bus.write(_dmaCtrl, 0x1);
            await _idle(d, 400);
            await d.clk.nextPosedge;
            return d.cycles;
          }

          void pulse() {
            d.ack.inject(1);
            unawaited(
              d.clk.nextPosedge
                  .then((_) => d.clk.nextPosedge)
                  .then((_) => d.ack.inject(0)),
            );
          }

          await _loop(d);
          await d.bus.write(_dmaAddr, 0x8000);
          final c0 = await arm();
          pulse();
          await _idle(d, 10);
          expect(done, hasLength(1));
          final n = done.single - c0;
          await d.bus.write(_status, 0x10);
          expect(await d.bus.read(_status) & 0x10, 0);

          done.clear();
          final c1 = await arm();
          final t = c1 + 5;
          Future<void> until(int c) async {
            while (d.cycles < c) {
              await d.clk.nextPosedge;
            }
          }

          acks.clear();
          final w = (() async {
            await until(t);
            await d.bus.write(_status, 0x10);
          })();
          await until(t - n - late);
          pulse();
          await w;
          await _idle(d, 3);
          expect(done, hasLength(1));
          expect(acks.first - done.single, late, reason: 'clock distance');
          expect(
            await d.bus.read(_status) & 0x10,
            late == 1 ? 0 : 0x10,
            reason: late == 0
                ? 'the set wins over the clear'
                : late == 1
                ? 'the clear lands after the set'
                : 'the clear lands before the set',
          );
          await Simulator.endSimulation();
        },
      );
    }

    // The last bit of a transfer sets RX_READY. A RXDATA read in the same
    // clock returns the old word and RX_READY stays set, so the next read
    // gets the new word.
    for (final late in [-1, 0, 1]) {
      test('an RX_READY set and a RXDATA read $late clocks apart', () async {
        final d = await _start();
        final busy = d.sig('busy');
        final falls = <int>[];
        busy.glitch.listen((e) {
          if (e.newValue.isValid && e.newValue.toInt() == 0)
            falls.add(d.cycles);
        });
        final acks = _rises(d, d.spi.output('bus_ACK'));
        await _loop(d);
        acks.clear();
        await d.bus.write(_data, 0x5a);
        final w0 = acks.last;
        await _idle(d, 200);
        final n = falls.last - w0;
        await d.bus.read(_data);
        await d.bus.write(_data, 0xc3);
        final w1 = acks.last;
        while (d.cycles < w1 + n + late) {
          await d.clk.nextPosedge;
        }
        acks.clear();
        final first = await d.bus.read(_data);
        await _idle(d, 3);
        expect(falls.last - acks.first, -late, reason: 'clock distance');
        expect(first, late == 1 ? 0xc3 : 0x5a, reason: 'the word of the read');
        expect(
          await d.bus.read(_status) & 0x4,
          late == 1 ? 0 : 0x4,
          reason: 'RX_READY after the read',
        );
        if (late == 0) expect(await d.bus.read(_data), 0xc3);
        await Simulator.endSimulation();
      });
    }
  });
}
