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
  final live = Logic(name: 'live', width: 8);
  dut.input('live_stat_live').srcConnection! <= live;
  final bus = RegBus.attach(dut, clk);
  await dut.build();
  live.inject(0x3c);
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
        expect(walk.readLatencies, hasLength(1));
        expect(walk.writeLatencies, hasLength(1));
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
}
