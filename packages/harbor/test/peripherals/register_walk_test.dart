import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';
import '../util/register_map_dut.dart';
import '../util/register_walk.dart';

const _map = HarborRegisterMap(
  name: 'walk',
  description: 'Walk test device.',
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
          'MARK',
          bit: 16,
          width: 8,
          access: HarborAccess.w1s,
          description: 'Marks.',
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
      'ARR',
      offset: 0x100,
      count: 3,
      stride: 8,
      description: 'Array.',
      fields: [HarborField('V', bit: 0, width: 12, description: 'Value.')],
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
);

Future<RegisterWalk> _walk(
  HarborRegisterMap built,
  HarborRegisterMap walked, {
  int width = 32,
  HarborFabricKind kind = HarborFabricKind.wishbone,
}) async {
  final dut = RegisterMapDut(built, dataWidth: width, kind: kind);
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  dut.input('clk').srcConnection! <= clk;
  dut.input('reset').srcConnection! <= reset;
  final lives = <Logic>[];
  for (final e in dut.inputs.entries) {
    if (!e.key.startsWith('live_')) continue;
    final l = Logic(name: 'drv_${e.key}', width: e.value.width);
    dut.input(e.key).srcConnection! <= l;
    lives.add(l);
  }
  final bus = RegBus.attach(dut, clk);
  await dut.build();
  for (final l in lives) {
    l.inject(l.width == 8 ? 0x3c : 0);
  }
  final walk = RegisterWalk(
    walked,
    bus,
    clk: clk,
    liveReset: {'STAT.LIVE': 0x3c},
  );
  await walk.start(reset);
  return walk;
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final (kind, width) in [
    (HarborFabricKind.wishbone, 32),
    (HarborFabricKind.wishbone, 64),
    (HarborFabricKind.axi4, 32),
    (HarborFabricKind.tilelink, 64),
  ]) {
    test(
      'a block passes the walk of its own map on ${kind.name} $width',
      () async {
        final walk = await _walk(_map, _map, width: width, kind: kind);
        await walk.run();
        expect(
          walk.readLatencies.values.expand((s) => s).toSet(),
          hasLength(1),
        );
        expect(
          walk.writeLatencies.values.expand((s) => s).toSet(),
          hasLength(1),
        );
        await Simulator.endSimulation();
      },
    );
  }

  test('the walk finds a wrong reset', () async {
    final wrong = HarborRegisterMap(
      name: 'walk',
      description: 'Walk test device.',
      size: 0x1000,
      banks: _map.banks,
      registers: [
        const HarborRegister(
          'CTRL',
          offset: 0x00,
          description: 'Control.',
          fields: [
            HarborField('EN', bit: 0, description: 'Enable.'),
            HarborField(
              'MODE',
              bit: 8,
              width: 4,
              reset: 6,
              description: 'Mode.',
            ),
            HarborField('BANK', bit: 31, description: 'Bank select.'),
          ],
        ),
        ..._map.registers.skip(1),
      ],
    );
    final walk = await _walk(_map, wrong);
    await expectLater(walk.checkReset(), throwsA(isA<TestFailure>()));
    await Simulator.endSimulation();
  });

  test('the walk finds a field the block does not store', () async {
    final wrong = HarborRegisterMap(
      name: 'walk',
      description: 'Walk test device.',
      size: 0x1000,
      banks: _map.banks,
      registers: [
        ..._map.registers,
        const HarborRegister(
          'EXTRA',
          offset: 0x40,
          description: 'Extra.',
          fields: [HarborField('V', bit: 0, width: 8, description: 'Value.')],
        ),
      ],
    );
    final walk = await _walk(_map, wrong);
    await expectLater(walk.checkAccess(), throwsA(isA<TestFailure>()));
    await Simulator.endSimulation();
  });

  test('read and write select the bank', () async {
    final walk = await _walk(_map, _map);
    expect(await walk.read('DIV'), BigInt.one);
    await walk.write('DIV', BigInt.from(0x1234));
    expect(await walk.read('DIV'), BigInt.from(0x1234));
    expect(await walk.read('CTRL') >> 31, BigInt.one);
    await Simulator.endSimulation();
  });

  group('the walk finds', () {
    HarborRegisterMap dev(List<HarborRegister> regs, {int size = 0x100}) =>
        HarborRegisterMap(
          name: 'walk',
          description: 'Walk test device.',
          size: size,
          registers: regs,
        );

    HarborRegister reg(String name, int offset, List<HarborField> fields) =>
        HarborRegister(
          name,
          offset: offset,
          description: 'Test.',
          fields: fields,
        );

    HarborField field(
      int bit,
      int width, {
      HarborAccess access = HarborAccess.rw,
      int reset = 0,
    }) => HarborField(
      'V',
      bit: bit,
      width: width,
      access: access,
      reset: reset,
      description: 'Value.',
    );

    Matcher failsWith(String text) => throwsA(
      isA<TestFailure>().having((e) => e.message, 'message', contains(text)),
    );

    test('two bytes that swap lanes', () async {
      HarborField byte(String name, int bit, HarborAccess access) =>
          HarborField(
            name,
            bit: bit,
            width: 8,
            access: access,
            description: 'Byte.',
          );
      final built = dev([
        reg('R', 0, [
          byte('A', 0, HarborAccess.rw),
          byte('B', 8, HarborAccess.ro),
        ]),
      ]);
      final walked = dev([
        reg('R', 0, [
          byte('A', 8, HarborAccess.rw),
          byte('B', 0, HarborAccess.ro),
        ]),
      ]);
      final walk = await _walk(built, walked);
      await expectLater(walk.checkAccess(), failsWith('R after a write'));
      await Simulator.endSimulation();
    });

    test('two registers that share storage', () async {
      final built = dev([
        reg('X', 0, [field(0, 32)]),
      ]);
      final walked = dev([
        reg('X', 0, [field(0, 32)]),
        reg('Y', 0x100, [field(0, 32)]),
      ], size: 0x200);
      final walk = await _walk(built, walked);
      await expectLater(
        walk.checkAccess(),
        failsWith('after a write to every register'),
      );
      await Simulator.endSimulation();
    });

    test('an ro field that is rw', () async {
      final built = dev([
        reg('R', 0, [field(0, 8)]),
      ]);
      final walked = dev([
        reg('R', 0, [field(0, 8, access: HarborAccess.ro)]),
      ]);
      final walk = await _walk(built, walked);
      await expectLater(walk.checkAccess(), failsWith('ro bits'));
      await Simulator.endSimulation();
    });

    test('a wo register that echoes the write', () async {
      final built = dev([
        reg('R', 0, [field(0, 32)]),
      ]);
      final walked = dev([
        reg('R', 0, [field(0, 32, access: HarborAccess.wo)]),
      ]);
      final walk = await _walk(built, walked);
      await expectLater(walk.checkAccess(), failsWith('reads after a write'));
      await Simulator.endSimulation();
    });

    test('an unused word that aliases a register', () async {
      final built = dev([
        reg('X', 0, [field(0, 32, reset: 5)]),
      ]);
      final walked = dev([
        reg('X', 0, [field(0, 32, reset: 5)]),
      ], size: 0x200);
      final walk = await _walk(built, walked);
      await expectLater(walk.checkHoles(), failsWith('unused word'));
      await Simulator.endSimulation();
    });

    test('a change of the read latency', () async {
      Future<Set<int>> latencies(HarborFabricKind kind) async {
        final walk = await _walk(_map, _map, kind: kind);
        await walk.checkReset();
        final out = walk.readLatencies.values.expand((s) => s).toSet();
        await Simulator.endSimulation();
        await Simulator.reset();
        return out;
      }

      final wishbone = await latencies(HarborFabricKind.wishbone);
      final axi4 = await latencies(HarborFabricKind.axi4);
      expect(axi4, isNot(wishbone));
    });
  });
}
