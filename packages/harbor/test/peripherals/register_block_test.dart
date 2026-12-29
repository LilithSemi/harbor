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
    HarborRegister(
      'RC2',
      offset: 0x20,
      description: 'Two read clears.',
      fields: [
        HarborField(
          'LO',
          bit: 0,
          width: 8,
          access: HarborAccess.rc,
          description: 'Low.',
        ),
        HarborField(
          'HI',
          bit: 8,
          width: 8,
          access: HarborAccess.rc,
          description: 'High.',
        ),
      ],
    ),
    HarborRegister(
      'RS',
      offset: 0x24,
      description: 'Read set.',
      fields: [
        HarborField(
          'V',
          bit: 0,
          width: 8,
          access: HarborAccess.rs,
          description: 'Sets on read.',
        ),
      ],
    ),
    HarborRegister(
      'RC64',
      offset: 0x208,
      width: 64,
      description: 'Wide read clear.',
      fields: [
        HarborField(
          'V',
          bit: 0,
          width: 64,
          access: HarborAccess.rc,
          description: 'Clears on read.',
        ),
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

// A 16550-style word: RBR, THR and the banked DLL share byte 0, IIR is a
// popping register in byte 2.
const _uart = HarborRegisterMap(
  name: 'ua',
  description: 'Packed UART word.',
  size: 0x1000,
  splitWriteError: true,
  banks: [
    HarborRegisterBank(
      'RX',
      select: 'LCR.DLAB',
      value: 0,
      description: 'DLAB is 0.',
    ),
    HarborRegisterBank(
      'DL',
      select: 'LCR.DLAB',
      value: 1,
      description: 'DLAB is 1.',
    ),
  ],
  registers: [
    HarborRegister(
      'RBR',
      offset: 0,
      width: 8,
      bank: 'RX',
      description: 'Receive.',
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
      'THR',
      offset: 0,
      width: 8,
      bank: 'RX',
      description: 'Transmit.',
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
      'DLL',
      offset: 0,
      width: 8,
      bank: 'DL',
      description: 'Divisor low.',
      fields: [
        HarborField('V', bit: 0, width: 8, description: 'Divisor low byte.'),
      ],
    ),
    HarborRegister(
      'IER',
      offset: 1,
      width: 8,
      description: 'Interrupt enable.',
      fields: [HarborField('V', bit: 0, width: 4, description: 'Enables.')],
    ),
    HarborRegister(
      'IIR',
      offset: 2,
      width: 8,
      description: 'Interrupt identity.',
      fields: [
        HarborField(
          'ID',
          bit: 0,
          width: 4,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          hook: HarborHook.read,
          description: 'Pops.',
        ),
      ],
    ),
    HarborRegister(
      'LCR',
      offset: 3,
      width: 8,
      description: 'Line control.',
      fields: [HarborField('DLAB', bit: 7, description: 'Divisor access.')],
    ),
  ],
  windows: [
    HarborRegisterWindow(
      'BUF',
      offset: 0x100,
      size: 0x100,
      description: 'Buffer.',
    ),
  ],
);

// Two popping registers in one word, with no bus error output.
const _pops = HarborRegisterMap(
  name: 'pp',
  description: 'Two pops in one word.',
  size: 0x100,
  registers: [
    HarborRegister(
      'P0',
      offset: 0,
      width: 8,
      description: 'Pop 0.',
      fields: [
        HarborField(
          'V',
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
      'P1',
      offset: 1,
      width: 8,
      description: 'Pop 1.',
      fields: [
        HarborField(
          'V',
          bit: 0,
          width: 8,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          hook: HarborHook.read,
          description: 'Pops.',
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
  List<String> clears = const [],
}) async {
  final dut = RegisterMapDut(
    map,
    dataWidth: dataWidth,
    kind: kind,
    sets: sets,
    clears: clears,
  );
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  dut.input('clk').srcConnection! <= clk;
  dut.input('reset').srcConnection! <= reset;
  _drivers.clear();
  for (final e in dut.inputs.entries) {
    if (e.key.startsWith('live_') ||
        e.key.startsWith('set_') ||
        e.key.startsWith('clr_') ||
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

  test('a hardware set on a w1c field wins over a bus clear', () async {
    final (dut, bus, clk) = await _start(_map, sets: ['STAT.DONE']);
    final set = _drv(dut, 'set_stat_done');
    await clk.nextPosedge;
    // The write starts now and takes effect at the next rising edge.
    final write = bus.write(0x08, 0x100);
    set.inject(1);
    await clk.nextPosedge;
    set.inject(0);
    await write;
    expect(await bus.read(0x08) & 0x100, 0x100);
    await bus.write(0x08, 0x100);
    expect(await bus.read(0x08) & 0x100, 0);
    await Simulator.endSimulation();
  });

  test('rc and rs act only on the selected lanes', () async {
    final (dut, bus, clk) = await _start(
      _map,
      sets: ['RC2.LO', 'RC2.HI', 'RC64.V'],
    );
    _drv(dut, 'set_rc2_lo').inject(0x11);
    _drv(dut, 'set_rc2_hi').inject(0x22);
    _drv(dut, 'set_rc64_v').inject(0x1122334455667788);
    await clk.nextPosedge;
    _drv(dut, 'set_rc2_lo').inject(0);
    _drv(dut, 'set_rc2_hi').inject(0);
    _drv(dut, 'set_rc64_v').inject(0);
    await clk.nextPosedge;
    expect(await bus.read(0x20, sel: 0x1) & 0xff, 0x11);
    expect(await bus.read(0x20), 0x2200, reason: 'byte 1 was not read');
    expect(await bus.read(0x20), 0);
    expect(await bus.read(0x208), 0x55667788);
    expect(await bus.read(0x20c), 0x11223344, reason: 'high word not read');
    expect(await bus.read(0x208), 0);
    expect(await bus.read(0x20c), 0);
    expect(await bus.read(0x24, sel: 0x2), 0);
    expect(await bus.read(0x24), 0, reason: 'lane 0 was not read');
    expect(await bus.read(0x24), 0xff);
    await Simulator.endSimulation();
  });

  test('exact read, write data, write lanes and a hardware clear', () async {
    final (dut, bus, clk) = await _start(_map, clears: ['STAT.MARK']);
    var exact = 0;
    _onHigh(clk, dut.output('rx_fifo'), () => exact++);
    await bus.read(0x10);
    await bus.read(0x10, sel: 0x1);
    expect(exact, 1, reason: 'only the full word is exact');
    final seen = <(int, int)>[];
    clk.negedge.listen((_) {
      final lanes = dut.output('wl_push').value;
      if (lanes.isValid && lanes.toInt() != 0) {
        seen.add((lanes.toInt(), dut.output('wd_push').value.toInt()));
      }
    });
    await bus.write(0x10, 0xaabbccdd, sel: 0x6);
    expect(seen, [(0x6, 0x00bbcc00)]);
    await bus.write(0x08, 0x0f0000);
    _drv(dut, 'clr_stat_mark').inject(0x3);
    await clk.nextPosedge;
    _drv(dut, 'clr_stat_mark').inject(0);
    await clk.nextPosedge;
    expect(await bus.read(0x08) >> 16 & 0xff, 0x0c);
    await Simulator.endSimulation();
  });

  test('hardware bits of an array register need an index', () async {
    expect(() => RegisterMapDut(_map, sets: ['ARR.V']), throwsArgumentError);
    final (dut, bus, clk) = await _start(_map, sets: ['ARR[2].V']);
    _drv(dut, 'set_arr_2_v').inject(0x81);
    await clk.nextPosedge;
    _drv(dut, 'set_arr_2_v').inject(0);
    await clk.nextPosedge;
    expect(await bus.read(0x108), 0x81);
    expect(await bus.read(0x100), 0);
    await Simulator.endSimulation();
  });

  test(
    'a packed UART word: one register per access with a side effect',
    () async {
      final (dut, bus, clk) = await _start(_uart);
      _drv(dut, 'live_rbr_data').inject(0x41);
      _drv(dut, 'live_iir_id').inject(0x2);
      var thr = 0, rbr = 0, iir = 0, anyWr = 0, win = 0;
      _onHigh(clk, dut.output('wr_thr'), () => thr++);
      _onHigh(clk, dut.output('rd_rbr'), () => rbr++);
      _onHigh(clk, dut.output('rd_iir'), () => iir++);
      _onHigh(clk, dut.output('any_wr'), () => anyWr++);
      _onHigh(clk, dut.output('win_buf_wr'), () => win++);

      var r = await bus.access(0, data: 0x55, sel: 0x1, write: true);
      expect(r.err, isFalse, reason: 'THR alone, RBR is read only');
      expect((thr, anyWr), (1, 1));
      r = await bus.access(0, data: 0x0355, sel: 0x3, write: true);
      expect(r.err, isTrue, reason: 'THR and IER in one write');
      expect((thr, anyWr), (1, 1));
      await bus.write(0x100, 0x1234);
      expect((anyWr, win), (2, 1), reason: 'a window write has no split');
      expect(await bus.read(0, sel: 0x2) >> 8 & 0xf, 0, reason: 'IER kept');

      r = await bus.access(0, sel: 0xf, write: false);
      expect(r.err, isTrue, reason: 'RBR and IIR in one read');
      expect((rbr, iir), (0, 0));
      r = await bus.access(0, sel: 0x3, write: false);
      expect(r.err, isFalse, reason: 'IER has no read side effect');
      expect((r.data & 0xff, rbr), (0x41, 1));
      r = await bus.access(0, sel: 0xa, write: false);
      expect(r.err, isFalse);

      await bus.write(0, 0x80000000, sel: 0x8);
      r = await bus.access(0, data: 0x07, sel: 0x1, write: true);
      expect(r.err, isFalse, reason: 'DLL alone in bank DL');
      expect(thr, 1);
      r = await bus.access(0, sel: 0xf, write: false);
      expect(r.err, isFalse, reason: 'RBR is not in bank DL');
      expect((r.data, iir), (0x80020007, 1));
      await Simulator.endSimulation();
    },
  );

  test('build refuses a window off the bus word and an index past the end', () {
    const win = HarborRegisterMap(
      name: 'wn',
      description: 'Window off the word.',
      size: 0x100,
      registers: [
        HarborRegister(
          'R',
          offset: 0,
          description: 'R.',
          fields: [HarborField('V', bit: 0, description: 'V.')],
        ),
      ],
      windows: [
        HarborRegisterWindow(
          'BUF',
          offset: 0x84,
          size: 0x8,
          description: 'Buffer.',
        ),
      ],
    );
    expect(
      () => RegisterMapDut(win, dataWidth: 64),
      throwsA(
        isA<ArgumentError>().having((e) => '$e', 'text', contains('BUF')),
      ),
    );
    final dut = RegisterMapDut(_map);
    expect(() => dut.block.readStrobe('FIFO', index: 1), throwsArgumentError);
    expect(() => dut.block.field('ARR.V', index: 4), throwsArgumentError);
  });

  test('a hardware set on an rc field wins over a clearing read', () async {
    final (dut, bus, clk) = await _start(_map, sets: ['ONCE.V']);
    final set = _drv(dut, 'set_once_v');
    await clk.nextPosedge;
    // The read starts now and takes effect at the next rising edge.
    final read = bus.read(0x18);
    set.inject(0x5);
    await clk.nextPosedge;
    set.inject(0);
    expect(await read, 0, reason: 'the read gives the old value');
    expect(await bus.read(0x18), 0x5);
    expect(await bus.read(0x18), 0);
    await Simulator.endSimulation();
  });

  test('a read split with no bus error fires no strobe', () async {
    final (dut, bus, clk) = await _start(_pops);
    var pops = 0;
    _onHigh(clk, dut.output('rd_p0'), () => pops++);
    _onHigh(clk, dut.output('rd_p1'), () => pops++);
    final r = await bus.access(0, sel: 0x3, write: false);
    expect(r.err, isFalse, reason: 'the port has no error output');
    expect(pops, 0);
    await bus.read(0, sel: 0x1);
    expect(pops, 1);
    await Simulator.endSimulation();
  });
}
