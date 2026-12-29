import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_map_dut.dart';

const _map = HarborRegisterMap(
  name: 'blk',
  description: 'Block test device.',
  size: 0x1000,
  banks: [
    HarborRegisterBank(
      'LOW',
      select: 'CTRL.BANK',
      value: 0,
      description: 'BANK is 0.',
    ),
    HarborRegisterBank(
      'HIGH',
      select: 'CTRL.BANK',
      value: 1,
      description: 'BANK is 1.',
    ),
  ],
  registers: [
    HarborRegister(
      'CTRL',
      offset: 0x00,
      description: 'Control.',
      fields: [
        HarborField('EN', bit: 0, description: 'Enable.'),
        HarborField('MODE', bit: 8, width: 4, reset: 5, description: 'Mode.'),
        HarborField('BANK', bit: 31, description: 'Bank select.'),
      ],
    ),
    HarborRegister(
      'STAT',
      offset: 0x08,
      description: 'Status.',
      fields: [
        HarborField(
          'LIVE',
          bit: 0,
          width: 8,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          description: 'Live value.',
        ),
        HarborField(
          'DONE',
          bit: 8,
          access: HarborAccess.w1c,
          description: 'Done.',
        ),
        HarborField(
          'ERR',
          bit: 9,
          access: HarborAccess.wc,
          description: 'Error.',
        ),
        HarborField(
          'MARK',
          bit: 16,
          width: 8,
          access: HarborAccess.w1s,
          description: 'Marks.',
        ),
      ],
    ),
    HarborRegister(
      'FIFO',
      offset: 0x10,
      bank: 'LOW',
      description: 'Read FIFO.',
      fields: [
        HarborField(
          'DATA',
          bit: 0,
          width: 8,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          hook: HarborHook.read,
          description: 'Pops.',
        ),
      ],
    ),
    HarborRegister(
      'PUSH',
      offset: 0x10,
      bank: 'LOW',
      description: 'Write FIFO.',
      fields: [
        HarborField(
          'DATA',
          bit: 0,
          width: 8,
          access: HarborAccess.wo,
          source: HarborFieldSource.hooked,
          hook: HarborHook.write,
          description: 'Pushes.',
        ),
      ],
    ),
    HarborRegister(
      'DIV',
      offset: 0x10,
      bank: 'HIGH',
      description: 'Divisor.',
      fields: [
        HarborField(
          'VALUE',
          bit: 0,
          width: 16,
          reset: 1,
          description: 'Divisor.',
        ),
      ],
    ),
    HarborRegister(
      'ONCE',
      offset: 0x18,
      description: 'Read once.',
      fields: [
        HarborField(
          'V',
          bit: 0,
          width: 4,
          access: HarborAccess.rc,
          description: 'Clears on read.',
        ),
      ],
    ),
    HarborRegister(
      'ARR',
      offset: 0x100,
      count: 4,
      stride: 4,
      description: 'Array.',
      fields: [HarborField('V', bit: 0, width: 8, description: 'Value.')],
    ),
    HarborRegister(
      'WIDE',
      offset: 0x200,
      width: 64,
      description: 'Wide.',
      fields: [
        HarborField('V', bit: 0, width: 64, reset: -1, description: 'Value.'),
      ],
    ),
  ],
  windows: [
    HarborRegisterWindow(
      'BUF',
      offset: 0x400,
      size: 0x100,
      description: 'Buffer.',
    ),
  ],
);

const _packed = HarborRegisterMap(
  name: 'pk',
  description: 'Packed byte registers.',
  size: 0x1000,
  splitWriteError: true,
  registers: [
    HarborRegister(
      'A',
      offset: 0,
      width: 8,
      description: 'A.',
      fields: [HarborField('V', bit: 0, width: 8, description: 'A value.')],
    ),
    HarborRegister(
      'B',
      offset: 1,
      width: 8,
      description: 'B.',
      fields: [HarborField('V', bit: 0, width: 8, description: 'B value.')],
    ),
    HarborRegister(
      'C',
      offset: 2,
      width: 8,
      description: 'C.',
      fields: [
        HarborField(
          'V',
          bit: 0,
          width: 8,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          hook: HarborHook.read,
          description: 'C pops.',
        ),
      ],
    ),
  ],
);

Future<(RegisterMapDut, RegBus, Logic)> _start(
  HarborRegisterMap map, {
  int dataWidth = 32,
  HarborFabricKind kind = HarborFabricKind.wishbone,
  List<String> sets = const [],
}) async {
  final dut = RegisterMapDut(map, dataWidth: dataWidth, kind: kind, sets: sets);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  dut.input('clk').srcConnection! <= clk;
  dut.input('reset').srcConnection! <= reset;
  _drivers.clear();
  for (final e in dut.inputs.entries) {
    if (e.key.startsWith('live_') ||
        e.key.startsWith('set_') ||
        e.key.startsWith('win_')) {
      final l = Logic(name: 'drv_${e.key}', width: e.value.width);
      dut.input(e.key).srcConnection! <= l;
      _drivers[e.key] = l;
    }
  }
  final bus = RegBus.attach(dut, clk);
  await dut.build();
  reset.inject(1);
  bus.idle();
  for (final d in _drivers.values) {
    d.inject(0);
  }
  Simulator.setMaxSimTime(2000000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  await clk.nextPosedge;
  reset.inject(0);
  await clk.nextPosedge;
  return (dut, bus, clk);
}

// The test inputs of the last DUT, by port name.
final _drivers = <String, Logic>{};

Logic _drv(RegisterMapDut dut, String port) => _drivers[port]!;

// Calls [f] for each clock in which [s] is high at the falling edge. A pulse
// of zero width at a rising edge is not an access.
void _onHigh(Logic clk, Logic s, void Function() f) => clk.negedge.listen((_) {
  if (s.value == LogicValue.one) f();
});

// A 32-bit access at byte address [addr], in its lane of the bus word.
Future<void> _w32(RegBus bus, int addr, int data, {int sel = 0xf}) {
  final lane = addr % (bus.dataWidth ~/ 8);
  return bus.write(addr - lane, data << (lane * 8), sel: sel << lane);
}

Future<int> _r32(RegBus bus, int addr) async {
  final lane = addr % (bus.dataWidth ~/ 8);
  return (await bus.read(addr - lane, sel: 0xf << lane) >> (lane * 8)) &
      0xffffffff;
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final width in [32, 64]) {
    test(
      'reset, rw, reserved bits and byte lanes on a $width-bit bus',
      () async {
        final (_, bus, _) = await _start(_map, dataWidth: width);
        expect(await _r32(bus, 0x00), 0x500);
        await _w32(bus, 0x00, 0xffffffff);
        expect(await _r32(bus, 0x00), 0x80000f01);
        await _w32(bus, 0x00, 0, sel: 0x2);
        expect(await _r32(bus, 0x00), 0x80000001);
        await _w32(bus, 0x00, 0);
        expect(await _r32(bus, 0x10), 0, reason: 'FIFO live is 0');
        expect(await _r32(bus, 0x104), 0);
        await _w32(bus, 0x104, 0x1ff);
        expect(await _r32(bus, 0x104), 0xff);
        expect(await _r32(bus, 0x100), 0);
        expect(await _r32(bus, 0x40), 0, reason: 'hole');
        await Simulator.endSimulation();
      },
    );
  }

  test('w1c with a hardware set, wc, w1s and rc', () async {
    final (dut, bus, clk) = await _start(
      _map,
      sets: ['STAT.DONE', 'STAT.ERR', 'ONCE.V'],
    );
    _drv(dut, 'set_stat_done').inject(1);
    _drv(dut, 'set_stat_err').inject(1);
    _drv(dut, 'set_once_v').inject(0xa);
    await clk.nextPosedge;
    _drv(dut, 'set_stat_done').inject(0);
    _drv(dut, 'set_stat_err').inject(0);
    _drv(dut, 'set_once_v').inject(0);
    await clk.nextPosedge;
    expect(await bus.read(0x08) & 0x300, 0x300);
    await bus.write(0x08, 0x000, sel: 0x2);
    expect(
      await bus.read(0x08) & 0x300,
      0x100,
      reason: 'wc clears on any write',
    );
    await bus.write(0x08, 0x100);
    expect(await bus.read(0x08) & 0x300, 0);
    await bus.write(0x08, 0x030000);
    await bus.write(0x08, 0x400000);
    expect(await bus.read(0x08) >> 16, 0x43);
    expect(await bus.read(0x18), 0xa);
    expect(await bus.read(0x18), 0);
    await Simulator.endSimulation();
  });

  test('live value, read strobe, write strobe and banks', () async {
    final (dut, bus, clk) = await _start(_map);
    _drv(dut, 'live_stat_live').inject(0x5a);
    _drv(dut, 'live_fifo_data').inject(0x33);
    expect(await bus.read(0x08) & 0xff, 0x5a);
    var reads = 0;
    var writes = 0;
    _onHigh(clk, dut.output('rd_fifo'), () => reads++);
    _onHigh(clk, dut.output('wr_push'), () => writes++);
    expect(await bus.read(0x10), 0x33);
    await bus.read(0x10, sel: 0x2);
    await bus.write(0x10, 0x44);
    await bus.write(0x10, 0x4400, sel: 0x2);
    expect((reads, writes), (1, 1), reason: 'only lane 0 holds a field');
    await bus.write(0x00, 0x80000000);
    expect(await bus.read(0x10), 1, reason: 'DIV in bank HIGH');
    await bus.write(0x10, 0x1234);
    expect(await bus.read(0x10), 0x1234);
    expect(writes, 1, reason: 'PUSH is not in bank HIGH');
    await bus.write(0x00, 0);
    expect(await bus.read(0x10), 0x33);
    await Simulator.endSimulation();
  });

  test('a 64-bit register on a 32-bit bus takes each half alone', () async {
    final (_, bus, _) = await _start(_map);
    expect(await bus.read(0x200), 0xffffffff);
    expect(await bus.read(0x204), 0xffffffff);
    await bus.write(0x204, 0x12345678);
    expect(await bus.read(0x204), 0x12345678);
    expect(await bus.read(0x200), 0xffffffff);
    await Simulator.endSimulation();
  });

  test('window read and write', () async {
    final (dut, bus, clk) = await _start(_map);
    _drv(dut, 'win_buf_data').inject(0xcafe);
    expect(await bus.read(0x480), 0xcafe);
    var writes = 0;
    _onHigh(clk, dut.output('win_buf_wr'), () => writes++);
    await bus.write(0x4fc, 1);
    expect(writes, 1);
    await Simulator.endSimulation();
  });

  for (final width in [8, 32, 64]) {
    test('packed byte registers on a $width-bit bus', () async {
      final (dut, bus, clk) = await _start(_packed, dataWidth: width);
      _drv(dut, 'live_c_v').inject(0x77);
      if (width == 8) {
        await bus.write(0, 0x11);
        await bus.write(1, 0x22);
        expect(await bus.read(1), 0x22);
        expect(await bus.read(2), 0x77);
      } else {
        await bus.write(0, 0x11, sel: 0x1);
        await bus.write(0, 0x2200, sel: 0x2);
        expect(await bus.read(0) & 0xffffff, 0x772211);
        final r = await bus.access(0, data: 0x3333, sel: 0x3, write: true);
        expect(r.err, isTrue, reason: 'two registers in one write');
        expect(await bus.read(0) & 0xffff, 0x2211, reason: 'nothing changed');
        var pops = 0;
        _onHigh(clk, dut.output('rd_c'), () => pops++);
        await bus.read(0, sel: 0x3);
        expect(pops, 0, reason: 'C lane not selected');
        await bus.read(0, sel: 0x4);
        expect(pops, 1);
      }
      await Simulator.endSimulation();
    });
  }

  test('build refuses a map with issues and unknown keys', () {
    const bad = HarborRegisterMap(
      name: 'bad',
      description: '',
      size: 0x100,
      registers: [],
    );
    expect(() => RegisterMapDut(bad), throwsArgumentError);
    expect(
      () => RegisterMapDut(_map, sets: ['CTRL.NOPE']),
      throwsArgumentError,
    );
  });

  for (final kind in HarborFabricKind.values) {
    test('reads and writes on ${kind.name}', () async {
      final (_, bus, _) = await _start(_map, kind: kind);
      await bus.write(0x104, 0x5a);
      expect(await bus.read(0x104), 0x5a);
      await Simulator.endSimulation();
    });
  }
}
