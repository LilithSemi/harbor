import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'harbor_ddr3_bench.dart';

const _spartan = HarborFpgaTarget.spartan7(
  device: 'xc7s50',
  package: 'csga324',
);
const _ecp5 = HarborFpgaTarget.ecp5(device: 'LFE5U-25F', package: 'CSFBGA285');

HarborDdr3 _ddr({
  HarborDdr3Board? board,
  HarborDeviceTarget? target = _spartan,
  bool sameClock = false,
  bool fastSim = false,
  bool phyStandIn = false,
  int? clockHz,
  int? cdcDepth,
  HarborFabricKind protocol = HarborFabricKind.axi4,
  int readChannels = 1,
}) {
  final b = board ?? HarborDdr3Board.artyS7();
  return HarborDdr3(
    board: b,
    baseAddress: 0x80000000,
    clockHz: clockHz ?? 1000000000000 ~/ (4 * b.tCkPs),
    protocol: protocol,
    readChannels: readChannels,
    target: target,
    sameClock: sameClock,
    fastSim: fastSim,
    phyStandIn: phyStandIn,
    cdcDepth: cdcDepth,
    useSpd: false,
  );
}

String _sv(Module m) => SynthBuilder(
  m,
  SystemVerilogSynthesizer(),
).getSynthFileContents().map((f) => f.contents).join('\n');

/// The KC705 tree at 333.33 MHz. [busSource] is the source of the `bus`
/// domain, [fabric] the fabric domain, and the DDR3 sits on `bus`.
HarborSoC _soc({
  required HarborClockSource busSource,
  required String fabric,
  bool tree = true,
}) {
  final board = HarborBoard.get('kc705');
  final soc = HarborSoC(
    name: 'SameClockSoc',
    compatible: 'test,same-clock',
    target: board.fpgaTarget(pins: ['clk', 'clk_n']),
    fabricKind: HarborFabricKind.axi4,
    fabricClockDomain: fabric,
    clocks: [
      if (tree)
        const HarborClockConfig(
          name: 'core',
          rate: HarborFixedClockRate(50000000),
          sourceFrequency: 200000000,
          source: HarborClockSource.ddr3Core,
          isPrimary: true,
        ),
      if (tree)
        HarborClockConfig(
          name: 'bus',
          rate: const HarborFixedClockRate(83333333),
          sourceFrequency: 200000000,
          source: busSource,
        )
      else
        HarborClockConfig.fixed(
          name: 'bus',
          frequency: 50000000,
          sourceFrequency: 200000000,
        ),
    ],
    xilinxDdr3Tree: tree
        ? const XilinxDdr3TreeSpec.kc705(coreClkHz: 50000000)
        : null,
  );
  soc.addMaster(
    MemtestMaster(HarborFabricKind.axi4),
    busInterfaceName: 'bus',
    memory: true,
    outstanding: 1,
  );
  final shape = soc.memoryBusShape();
  soc.addPeripheral(
    HarborDdr3(
      board: HarborDdr3Board.kc705(tCkPs: 3000),
      baseAddress: 0x80000000,
      clockHz: 83333333,
      protocol: HarborFabricKind.axi4,
      idWidth: shape.idWidth,
      exclusive: shape.exclusive,
      target: board.fpgaTarget(pins: ['clk', 'clk_n']),
      ddrCkMhz: soc.xilinxDdr3Clocks?.ddrCkMhz,
      sameClock: true,
      fastSim: true,
      useSpd: false,
    ),
    clockDomainName: 'bus',
  );
  return soc;
}

void main() {
  tearDown(Simulator.reset);

  group('ports', () {
    test('7-series: no ddr_clk and no ddr_reset with sameClock', () {
      final split = _ddr();
      final same = _ddr(sameClock: true);
      for (final n in ['ddr_clk', 'ddr_reset']) {
        expect(split.tryInput(n), isNotNull, reason: n);
        expect(same.tryInput(n), isNull, reason: n);
      }
      for (final n in [
        'clk',
        'reset',
        'ddr_ck_fast',
        'ddr_ck90_fast',
        'ddr_idelay_ref',
      ]) {
        expect(same.tryInput(n), isNotNull, reason: n);
      }
      expect(same.sameClock, isTrue);
      expect(split.sameClock, isFalse);
    });

    test('ECP5: ddr_ck_fast and ddr_locked stay with sameClock', () {
      final same = _ddr(
        board: HarborDdr3Board.orangeCrab(),
        target: _ecp5,
        sameClock: true,
      );
      expect(same.tryInput('ddr_clk'), isNull);
      expect(same.tryInput('ddr_reset'), isNull);
      expect(same.tryInput('ddr_ck_fast'), isNotNull);
      expect(same.tryInput('ddr_locked'), isNotNull);
    });

    test('every status port keeps its width', () {
      final split = _ddr(board: HarborDdr3Board.artyS7(runtimeTrain: true));
      final same = _ddr(
        board: HarborDdr3Board.artyS7(runtimeTrain: true),
        sameClock: true,
      );
      final a = {for (final o in split.outputs.values) o.name: o.width};
      final b = {for (final o in same.outputs.values) o.name: o.width};
      expect(b, a);
    });

    test('a sim target ignores the flag', () {
      const sim = HarborSimTarget();
      final a = _ddr(target: sim);
      final b = _ddr(target: sim, sameClock: true);
      expect(b.definitionName, a.definitionName);
      expect(b.inputs.keys.toSet(), a.inputs.keys.toSet());
      expect(b.outputs.keys.toSet(), a.outputs.keys.toSet());
    });
  });

  test('definitionName differs with the flag on hardware', () {
    expect(_ddr(sameClock: true).definitionName, isNot(_ddr().definitionName));
    expect(
      _ddr(sameClock: true, fastSim: true).definitionName,
      isNot(_ddr(fastSim: true).definitionName),
    );
  });

  test('no crossing with sameClock, a crossing without', () async {
    final board = HarborDdr3Board.artyS7(runtimeTrain: true);
    final split = _ddr(board: board, readChannels: 2);
    await split.build();
    final splitSv = _sv(split);
    expect(splitSv, contains('HarborMemoryWaistCdc'));
    expect(splitSv, contains('Cdc'));
    // The PHY port ddr_clkdiv90_fast is in both builds.
    final ddrClk = RegExp(r'\bddr_clk\b');
    expect(splitSv, contains(ddrClk));
    await Simulator.reset();
    final same = _ddr(board: board, readChannels: 2, sameClock: true);
    await same.build();
    final sameSv = _sv(same);
    expect(sameSv, isNot(contains('Cdc')));
    expect(sameSv, isNot(contains(ddrClk)));
    expect(same.tryInput('ddr_clk'), isNull);
  });

  group('refused', () {
    test('a clk rate that is not CK / 4', () {
      expect(
        () => _ddr(sameClock: true, clockHz: 100000000),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'text',
            contains('sameClock'),
          ),
        ),
      );
    });

    test('a crossing depth', () {
      expect(
        () => _ddr(sameClock: true, cdcDepth: 8),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'text',
            contains('sameClock'),
          ),
        ),
      );
    });
  });

  group('SoC checks', () {
    test('a pll domain throws and names the device and the domain', () {
      final soc = _soc(
        busSource: HarborClockSource.pll,
        fabric: 'bus',
        tree: false,
      );
      expect(
        soc.buildFabric,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('ddr3'), contains('"bus"')),
          ),
        ),
      );
    });

    test('a ddr3Controller domain that is not the fabric throws', () {
      final soc = _soc(
        busSource: HarborClockSource.ddr3Controller,
        fabric: 'core',
      );
      expect(soc.buildFabric, throwsStateError);
    });

    test('the ddr3Controller fabric domain passes', () {
      final soc = _soc(
        busSource: HarborClockSource.ddr3Controller,
        fabric: 'bus',
      );
      expect(soc.buildFabric, returnsNormally);
    });
  });

  test('fast sim: writes read back with the device side on clk', () async {
    final ddr = _ddr(fastSim: true, sameClock: true);
    final top = Ddr3MemtestTop(ddr, bursts: 8);
    final run = await Ddr3TopRun.start(top, drive: {'start': 1});
    final done = await run.waitFabric(() => run.high('memtest_done'));
    final mism = run.out('memtest_mismatches');
    final errs = run.out('memtest_bus_errors');
    await run.stop();
    expect(done, isTrue);
    expect(mism, 0);
    expect(errs, 0);
  });
}
