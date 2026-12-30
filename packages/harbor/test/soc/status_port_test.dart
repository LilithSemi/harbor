import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

const _status = [
  'imsic_csr0_dropped_count',
  'imsic_ignored_msi_count',
  'imsic_illegal_csr_count',
  'imsic_aborted_csr_count',
  'imsic_put_back_count',
  'aplic_msi_error_count',
];

/// A master with idle outputs, so that the fabric has a master to build.
class _StubMaster extends BridgeModule {
  _StubMaster() : super('StatusStubMaster', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final i = addInterface(
      Axi4LiteInterface(addressWidth: 32, dataWidth: 32),
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final p in i.getPorts([PairDirection.fromProvider]).values) {
      p <= Const(0, width: p.width);
    }
  }
}

/// A SoC with a UART, an IMSIC and an APLIC that sends MSIs.
HarborSoC _soc(HarborDeviceTarget target, {String txName = 'uart_tx'}) {
  final soc = HarborSoC(
    name: 'StatusSoc',
    compatible: 'test,status',
    target: target,
    fabricKind: HarborFabricKind.axi4,
    cpus: const [HarborCpu(hartId: 0, isa: 'rv64imac')],
    // An FPGA SoC with a clock domain has a power-on reset and no reset pin.
    clocks: [
      if (target is HarborFpgaTarget)
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: target.frequency,
          sourceFrequency: target.frequency,
        ),
    ],
  );
  soc.addMaster(_StubMaster());
  final uart = soc.addPeripheral(
    HarborUart(
      baseAddress: 0x10000000,
      busAddressWidth: 32,
      busDataWidth: 32,
      regShift: 2,
      fabricKind: HarborFabricKind.axi4,
    ),
  );
  soc.exposePin(uart, 'tx', externalName: txName);
  soc.exposePin(uart, 'rx', externalName: 'uart_rx');
  final hookup = soc.addImsic(
    harts: 1,
    sBase: 0x28000000,
    mBase: 0x24000000,
    levels: HarborImsicLevels.supervisorAndMachine,
    ports: HarborImsicPorts.internal,
    sameClock: true,
    fabricAddressWidth: 32,
  );
  for (final h in hookup.harts) {
    h.tieOff();
  }
  soc.addPeripheral(
    HarborAplic(
      baseAddress: 0x0C000000,
      delivery: HarborAplicDelivery.msi,
      msi: HarborAplicMsiConfig.forImsic(hookup.imsic, dataWidth: 32),
      fabricKind: HarborFabricKind.axi4,
    ),
  );
  HarborInterruptRouting.forSoC(soc)!.addMsiMaster(soc);
  return soc;
}

final _countOutput = RegExp(r'^output .*_count,?$', multiLine: true);

void main() {
  tearDown(Simulator.reset);

  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('harbor_status_'));
  tearDown(() => dir.deleteSync(recursive: true));

  for (final board in ['kc705', 'kc705:toolchain=vivado', 'bladerf-x40']) {
    test('$board keeps the status ports off the pins', () async {
      final soc = _soc(HarborBoard.get(board).fpgaTarget());
      soc.buildFabric();
      await soc.generateAll(dir);
      expect(soc.statusPorts, unorderedEquals(_status));
      for (final s in _status) {
        expect(soc.outputs, contains(s));
      }
      final files = dir.listSync().whereType<File>().where(
        (f) => f.path.endsWith('.xdc'),
      );
      expect(files, isNotEmpty);
      for (final f in files) {
        expect(f.readAsStringSync(), isNot(contains('_count')));
      }
      expect(
        File('${dir.path}/Makefile').readAsStringSync(),
        isNot(contains('_count')),
      );
      final top = File('${dir.path}/rtl/StatusSoc.sv').readAsStringSync();
      expect(top, isNot(matches(_countOutput)));
      expect(top, contains('output logic uart_tx'));
      for (final s in _status) {
        expect(
          top,
          matches(RegExp('^logic \\[15:0\\] $s;\$', multiLine: true)),
        );
      }
      final pinout = File('${dir.path}/doc/pinout.typ').readAsStringSync();
      expect(pinout, contains('"Status ports"'));
      expect(pinout, contains('raw("aplic_msi_error_count")'));
    });
  }

  for (final board in ['ulx3s-85f', 'kc705']) {
    test('$board refuses a status port with pins on some bits', () async {
      final b = HarborBoard.get(board);
      final led = b.pins.keys.firstWhere((k) => k.startsWith('led'));
      final soc = _soc(
        b.fpgaTarget(extraPins: {'imsic_put_back_count[0]': b.pins[led]!}),
      );
      soc.buildFabric();
      await expectLater(
        soc.generateAll(dir, docs: false),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('imsic_put_back_count'),
              contains('imsic_put_back_count[1]'),
              contains('imsic_put_back_count[15]'),
              isNot(contains('imsic_put_back_count[0],')),
            ),
          ),
        ),
      );
    });
  }

  test('exposeStatus refuses an input', () {
    final soc = HarborSoC(
      name: 'StatusSoc',
      compatible: 'test,status',
      target: const HarborSimTarget(frequency: 50000000),
    );
    final uart = soc.addPeripheral(HarborUart(baseAddress: 0x10000000));
    expect(
      () => soc.exposeStatus(uart, 'rx'),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.toString(),
          'text',
          allOf(contains('rx'), contains('not an output')),
        ),
      ),
    );
  });

  test('a port with no pin still stops the build', () async {
    final soc = _soc(
      HarborBoard.get('kc705').fpgaTarget(),
      txName: 'no_such_pin',
    );
    soc.buildFabric();
    await expectLater(
      soc.generateAll(dir, docs: false),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('no_such_pin'), isNot(contains('_count'))),
        ),
      ),
    );
  });

  test('a sim target keeps the status ports on the top', () async {
    final soc = _soc(const HarborSimTarget(frequency: 50000000));
    soc.buildFabric();
    await soc.generateAll(dir, docs: false);
    final top = File('${dir.path}/rtl/StatusSoc.sv').readAsStringSync();
    expect(_countOutput.allMatches(top), hasLength(_status.length));
  });

  test('an asic pad plan has no pads for the status ports', () async {
    final gf180 = Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD');
    HarborAsicTarget asic(HarborPadPlan? plan) => HarborAsicTarget(
      provider: gf180,
      topCell: 'StatusSoc',
      frequency: 12000000,
      padPlan: plan,
    );
    final probe = _soc(asic(null));
    probe.buildFabric();
    await probe.build();
    final ports = HarborPadPort.fromModule(probe, clocks: {'clk'});
    for (final s in _status) {
      expect(ports.map((p) => p.name), isNot(contains(s)));
    }
    final plan = HarborPadPlan.build(ports: ports, library: gf180.padLibrary);
    await Simulator.reset();

    final soc = _soc(asic(plan));
    soc.buildFabric();
    await soc.generateAll(dir, docs: false);
    expect(soc.outputs.keys, containsAll(_status));
    final chip = File('${dir.path}/chip_top.v').readAsStringSync();
    expect(chip, isNot(contains('_count')));
  });
}
