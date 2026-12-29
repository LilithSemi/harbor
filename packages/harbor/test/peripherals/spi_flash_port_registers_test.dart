import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_walk.dart';
import '../util/spi_nor_model.dart';

const _parts = [
  HarborFlashPartition(label: 'fpga-bitstream', offset: 0, size: 0x20000),
  HarborFlashPartition(label: 'river-fsbl', offset: 0x20000, size: 0x10000),
  HarborFlashPartition(label: 'river-firmware', offset: 0x30000, size: 0x20000),
];

const _ctrl = 0x00;
const _addr = 0x04;
const _len = 0x08;
const _status = 0x0c;
const _lockMask = 0x10;
const _claim = 0x1c;
const _page = 0x100;

const _busy = 1;
const _done = 2;
const _err = 4;
const _locked = 8;

const _erase = 1;
const _program = 2;
const _go = 1 << 31;

class _Port {
  _Port(
    int width, {
    int clockHz = 100000000,
    int eraseMs = 3000,
    int programMs = 50,
    HarborFabricKind kind = HarborFabricKind.wishbone,
    this.model,
  }) {
    clk = SimpleClockGenerator(10).clk;
    flash = HarborSpiFlashController(
      config: HarborSpiFlashConfig(
        size: 1 << 20,
        partitions: _parts,
        eraseTimeoutMs: eraseMs,
        programTimeoutMs: programMs,
      ),
      baseAddress: 0x20000000,
      busAddressWidth: 32,
      busDataWidth: width,
      clockHz: clockHz,
      cpuPortBase: 0x30000000,
      fabricKind: kind,
    );
    flash.input('clk').srcConnection! <= clk;
    flash.input('reset').srcConnection! <= reset;
    flash.input('spi_miso').srcConnection! <= miso;
    xip = RegBus.attach(flash, clk, name: 'bus');
    cpu = RegBus.attach(flash, clk, name: 'cpu_bus');
  }

  final SpiNorModel? model;
  late final Logic clk;
  final reset = Logic(name: 'reset');
  final miso = Logic(name: 'miso');
  late final HarborSpiFlashController flash;
  late final RegBus xip;
  late final RegBus cpu;
  SpiNorPins? pins;

  int cycles = 0;

  Future<void> build() async {
    await flash.build();
    miso.inject(0);
    xip.idle();
  }

  Future<void> settle() async {
    for (var i = 0; i < 2 * HarborSpiFlashController.startupClocks + 4; i++) {
      await clk.nextPosedge;
    }
    final m = model;
    if (m != null) {
      pins = m.attach(
        clk: clk,
        csN: flash.output('spi_cs_n'),
        spiClk: flash.output('spi_clk'),
        mosi: flash.output('spi_mosi'),
        miso: miso,
      );
    }
  }

  Future<void> stop() async {
    await pins?.stop();
    await Simulator.endSimulation();
  }

  Future<int> waitIdle() async {
    for (var i = 0; i < 2000; i++) {
      final s = await cpu.read(_status);
      if (s & _busy == 0) return s;
    }
    fail('port stayed busy');
  }

  Future<void> start1(int op, int addr, {int len = 0}) async {
    await cpu.write(_addr, addr);
    await cpu.write(_len, len);
    await cpu.write(_ctrl, op | _go);
  }

  Future<int> run(int op, int addr, {int len = 0}) async {
    await start1(op, addr, len: len);
    return waitIdle();
  }
}

_Port _port(int width, {SpiNorModel? model}) => _Port(width, model: model);

Future<RegisterWalk> _walk(
  _Port port,
  HarborRegisterMap map, {
  Set<String> skip = const {},
  Map<String, int> liveReset = const {
    'STATUS.BUSY': 0,
    'STATUS.DONE': 0,
    'STATUS.ERR': 0,
    'STATUS.LOCKED': 0,
    'ADDR.ADDR': 0,
    'LEN.LEN': 0,
    'QE_STATUS.DONE': 1,
    'QE_STATUS.SET': 0,
    'QE_STATUS.ERR': 0,
    'QE_STATUS.ID_ERR': 0,
  },
}) async {
  await port.build();
  final walk = RegisterWalk(
    map,
    port.cpu,
    clk: port.clk,
    liveReset: liveReset,
    skip: skip,
  );
  await walk.start(port.reset);
  return walk;
}

Future<_Port> _rig({
  int width = 32,
  int clockHz = 100000000,
  int eraseMs = 3000,
  int programMs = 50,
  bool stuckWip = false,
  HarborFabricKind kind = HarborFabricKind.wishbone,
}) async {
  final port = _Port(
    width,
    kind: kind,
    clockHz: clockHz,
    eraseMs: eraseMs,
    programMs: programMs,
    model: SpiNorModel(stuckWip: stuckWip),
  );
  await port.build();
  port.cpu.idle();
  port.reset.inject(1);
  Simulator.setMaxSimTime(400000000);
  unawaited(Simulator.run());
  await port.clk.nextPosedge;
  await port.clk.nextPosedge;
  port.reset.inject(0);
  await port.settle();
  return port;
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final width in [32, 64]) {
    test('the write port matches its map on wishbone $width', () async {
      final walk = await _walk(
        _port(width),
        harborSpiFlashPortRegisters(),
        skip: {'CTRL', 'CLAIM'},
      );
      await walk.run();
      const keys = {'ADDR', 'LEN', 'STATUS', 'LOCK_MASK', 'QE_STATUS', 'hole'};
      for (final (what, m) in [
        ('read', walk.readLatencies),
        ('write', walk.writeLatencies),
      ]) {
        expect(m.keys.toSet(), keys, reason: '$what keys');
        m.forEach((k, v) => expect(v, {2}, reason: '$what latency of $k'));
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

  test('ADDR and LEN take a write while idle, CLAIM gives 1 then 0', () async {
    final port = _port(32);
    final walk = await _walk(
      port,
      harborSpiFlashPortRegisters(),
      skip: {'CTRL', 'CLAIM'},
    );
    await walk.write('ADDR', BigInt.from(0x12340));
    await walk.write('LEN', BigInt.from(256));
    expect(await walk.read('ADDR'), BigInt.from(0x12340));
    expect(await walk.read('LEN'), BigInt.from(256));
    expect(await walk.read('CLAIM'), BigInt.one);
    expect(await walk.read('CLAIM'), BigInt.zero);
    await walk.write('CLAIM', BigInt.one);
    expect(await walk.read('CLAIM'), BigInt.one);
    await Simulator.endSimulation();
  });

  group('side effects', () {
    test('a go starts an erase and a program', () async {
      final r = await _rig();
      await r.cpu.write(_addr, 0x1000);
      await r.cpu.write(_len, 0);
      await r.cpu.write(_ctrl, _erase | _go);
      expect(await r.cpu.read(_status), _busy);
      expect(await r.waitIdle(), _done);
      expect(r.model!.log, [(0x20, 0x1000)]);
      await r.cpu.write(_page, 0x44332211);
      expect(await r.run(_program, 0x1004, len: 4), _done);
      expect(r.model!.log, [(0x20, 0x1000), (0x02, 0x1004)]);
      expect(r.model!.read(0x1004), 0x11);
      expect(r.model!.read(0x1007), 0x44);
      await r.stop();
    });

    test('a write of the ctrl word without the go starts nothing', () async {
      final r = await _rig();
      await r.cpu.write(_addr, 0x1000);
      await r.cpu.write(_ctrl, _erase);
      await r.cpu.write(_ctrl, _go, sel: 0x6);
      expect(await r.cpu.read(_status), 0);
      expect(r.model!.log, isEmpty);
      await r.cpu.write(_ctrl, _go, sel: 0x8);
      expect(await r.cpu.read(_status), _busy);
      expect(await r.waitIdle(), _done);
      expect(r.model!.log, [(0x20, 0x1000)]);
      await r.stop();
    });

    test('the claim is taken by a 32-bit read and given back', () async {
      final r = await _rig();
      expect(await r.cpu.read(_claim), 1);
      expect(await r.cpu.read(_claim), 0);
      await r.cpu.write(_claim, 0);
      expect(await r.cpu.read(_claim), 0);
      await r.cpu.write(_claim, 1, sel: 0xe);
      expect(await r.cpu.read(_claim), 0);
      await r.cpu.write(_claim, 1);
      expect(await r.cpu.read(_claim), 1);
      expect(await r.cpu.read(_claim), 0);
      await r.stop();
    });

    test('a read with a wider or narrower select does not take it', () async {
      final r = await _rig(width: 64);
      expect(await r.cpu.read(0x18, sel: 0xff), 1 << 32);
      expect(await r.cpu.read(0x18, sel: 0x10), 1 << 32);
      expect(await r.cpu.read(0x18, sel: 0xf0), 1 << 32);
      expect(await r.cpu.read(0x18, sel: 0xf0), 0);
      await r.stop();
    });

    test('a write of 1 to status bit 2 clears err and locked', () async {
      final r = await _rig();
      await r.cpu.write(_lockMask, 1 << 1);
      expect(await r.run(_erase, 0x20000), _err | _locked);
      await r.cpu.write(_status, 0);
      await r.cpu.write(_status, _err, sel: 0x2);
      await r.cpu.write(_status, _done | _locked);
      expect(await r.cpu.read(_status), _err | _locked);
      await r.cpu.write(_status, _err);
      expect(await r.cpu.read(_status), 0);
      expect(await r.run(_program, 0x1000, len: 0), _err);
      await r.cpu.write(_status, _err);
      expect(await r.cpu.read(_status), 0);
      expect(r.model!.log, isEmpty);
      await r.stop();
    });

    test('the lock mask only gains bits and locks its partition', () async {
      final r = await _rig();
      await r.cpu.write(_lockMask, 1 << 1);
      await r.cpu.write(_lockMask, 0);
      await r.cpu.write(_lockMask, 0x1, sel: 0x8);
      expect(await r.cpu.read(_lockMask), 1 << 1);
      expect(await r.run(_erase, 0x20000), _err | _locked);
      expect(await r.run(_erase, 0x21000), _err | _locked);
      expect(r.model!.log, isEmpty);
      await r.cpu.write(_status, _err);
      expect(await r.run(_erase, 0x30000), _done);
      expect(r.model!.log, [(0x20, 0x30000)]);
      await r.stop();
    });

    test('the page window takes byte selects and reads 0 while busy', () async {
      final r = await _rig();
      await r.cpu.write(_page, 0x44332211);
      await r.cpu.write(_page, 0xaabbccdd, sel: 0x2);
      expect(await r.cpu.read(_page), 0x4433cc11);
      await r.cpu.write(_page + 0xfc, 0x01020304);
      expect(await r.cpu.read(_page + 0xfc), 0x01020304);
      expect(await r.cpu.read(_page + 0x100), 0);
      await r.cpu.write(_page + 0x100, 0xffffffff);
      expect(await r.cpu.read(_page + 0x100), 0);
      await r.start1(_program, 0x2000, len: 4);
      expect((await r.cpu.read(_status)) & _busy, _busy);
      expect(await r.cpu.read(_page), 0);
      await r.cpu.write(_page, 0x99999999);
      await r.waitIdle();
      expect(await r.cpu.read(_page), 0x4433cc11);
      expect(r.model!.read(0x2000), 0x11);
      expect(r.model!.read(0x2001), 0xcc);
      await r.stop();
    });

    test('a write while busy changes nothing and a go sets err', () async {
      final r = await _rig();
      await r.cpu.write(_page, 0x04030201);
      await r.start1(_program, 0x2000, len: 4);
      await r.cpu.write(_addr, 0x5000);
      await r.cpu.write(_len, 1);
      await r.cpu.write(_ctrl, _erase);
      await r.cpu.write(_ctrl, _erase | _go);
      expect((await r.cpu.read(_status)) & _err, _err);
      await r.waitIdle();
      expect(await r.cpu.read(_addr), 0x2000);
      expect(await r.cpu.read(_len), 4);
      expect(r.model!.log, [(0x02, 0x2000)]);
      expect(r.model!.read(0x2003), 0x04);
      await r.stop();
    });

    test('an engine error in the clock of a clearing write keeps err', () async {
      final r = await _rig(clockHz: 10000, eraseMs: 3, stuckWip: true);
      final done = r.flash.output('wr_done');
      final ack = r.flash.output('cpu_bus_ACK');
      var cycle = 0;
      var watching = false;
      var armed = false;
      var doneAt = -1;
      var ackAt = -1;
      var goAt = -1;
      r.clk.posedge.listen((_) => cycle++);
      r.clk.negedge.listen((_) {
        if (watching && doneAt < 0 && done.value.toInt() == 1) doneAt = cycle;
        if (armed && ackAt < 0 && ack.value.toInt() == 1) ackAt = cycle;
      });
      // One erase first gives the clocks from the go ack to the engine done.
      await r.cpu.write(_addr, 0x1000);
      armed = true;
      watching = true;
      await r.cpu.write(_ctrl, _erase | _go);
      armed = false;
      goAt = ackAt;
      await r.waitIdle();
      watching = false;
      expect(doneAt, greaterThan(goAt));
      final span = doneAt - goAt;
      final rows = <(int, int, int)>[];
      for (var n = span - 6; n < span + 6; n++) {
        await r.cpu.write(_status, _err);
        await r.cpu.write(_addr, 0x1000);
        await r.cpu.write(_ctrl, _erase | _go);
        doneAt = -1;
        ackAt = -1;
        watching = true;
        for (var i = 0; i < n; i++) {
          await r.clk.nextPosedge;
        }
        armed = true;
        await r.cpu.write(_status, _err);
        armed = false;
        final end = await r.waitIdle();
        watching = false;
        if (doneAt >= 0) rows.add((n, ackAt - doneAt, end & _err));
      }
      // The error sets in the clock after the pulse that the engine raises, so
      // an ack distance of 1 puts the clear and the set on one edge.
      printOnFailure('$rows');
      final same = rows.where((x) => x.$2 == 1).toList();
      expect(same.length, 1, reason: 'one row with both events on one edge');
      expect(same.single.$3, _err, reason: 'the set wins in the same clock');
      for (final (_, distance, err) in rows) {
        expect(err, distance <= 1 ? _err : 0, reason: 'distance $distance');
      }
      await r.stop();
    });

    test(
      'a refused go keeps err over a clear in the same 128-bit store',
      () async {
        final r = await _rig(width: 128, kind: HarborFabricKind.axi4);
        Future<void> put(int off, int value, {int bytes = 4}) =>
            r.cpu.accessWide(
              off - off % 16,
              data: BigInt.from(value) << (8 * (off % 16)),
              sel: ((1 << bytes) - 1) << (off % 16),
              write: true,
            );
        Future<int> status() async {
          final w = await r.cpu.accessWide(0, sel: 0xf000, write: false);
          return ((w.data >> 96) & BigInt.from(0xf)).toInt();
        }

        // One store carries the go in lane 3 and the err clear in lane 12.
        Future<void> both() => r.cpu.accessWide(
          0,
          data: BigInt.from(_go | _erase) | (BigInt.from(_err) << 96),
          sel: (1 << 3) | (1 << 12),
          write: true,
        );

        await put(_page, 0x04030201);
        await put(_addr, 0x2000);
        await put(_len, 4);
        await put(_ctrl, _program | _go);
        expect(await status() & _busy, _busy);
        await both();
        var s = await status();
        while (s & _busy != 0) {
          s = await status();
        }
        expect(s & _err, _err, reason: 'a go while busy');
        await put(_status, _err);
        expect(await status() & _err, 0);
        await put(_lockMask, 2);
        await put(_addr, 0x20000);
        await both();
        expect(await status(), _err | _locked | _done, reason: 'a refused go');
        await r.stop();
      },
    );
  });
}
