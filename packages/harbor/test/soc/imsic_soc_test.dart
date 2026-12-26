// An IMSIC in a HarborSoC: the two port modes of addImsic, an MSI to a hart
// in group 1, and a core inside the SoC on its own clock through an SoC reset.

import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

class _Cpu extends BridgeModule {
  _Cpu() : super('ImsicSocCpu', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final i = addInterface(
      WishboneInterface(
        WishboneConfig(addressWidth: 32, dataWidth: 32, useErr: true),
      ),
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final e in i.getPorts([PairDirection.fromProvider]).entries) {
      final w = e.value.width;
      e.value <= addInput('p_${e.key}', Logic(width: w), width: w);
    }
    for (final e in i.getPorts([PairDirection.fromConsumer]).entries) {
      addOutput('p_${e.key}', width: e.value.width) <= e.value;
    }
  }

  void pullUp(HarborSoC soc) {
    for (final n in [...inputs.keys, ...outputs.keys]) {
      if (!n.startsWith('p_')) continue;
      soc.pullUpPort(port(n), newPortName: 'cpu_${n.substring(2)}');
    }
  }
}

// A stand-in for a core inside the SoC. It passes the `t_` ports, which the
// test drives from SoC top ports, to the CSR port of one hart, and gives the
// seip of the interrupt routing back.
class _StubCore extends BridgeModule {
  static const _toImsic = {
    'req_valid': 1,
    'req_level': 1,
    'req_op': 3,
    'req_isel': 8,
    'req_wdata': 64,
    'resp_ready': 1,
    'core_reset': 1,
  };
  static const _fromImsic = {
    'req_ready': 1,
    'resp_valid': 1,
    'resp_rdata': 64,
    'resp_illegal': 1,
    'seip': 1,
  };

  _StubCore() : super('ImsicStubCore', name: 'core') {
    for (final MapEntry(key: n, value: w) in _toImsic.entries) {
      addOutput(n, width: w) <= addInput('t_$n', Logic(width: w), width: w);
    }
    for (final MapEntry(key: n, value: w) in _fromImsic.entries) {
      addOutput('t_$n', width: w) <= addInput(n, Logic(width: w), width: w);
    }
  }

  void attach(HarborSoC soc, HarborImsicHart hart, Logic seip) {
    for (final (n, net) in [
      ('req_valid', hart.reqValid),
      ('req_level', hart.reqLevel),
      ('req_op', hart.reqOp),
      ('req_isel', hart.reqIsel),
      ('req_wdata', hart.reqWdata),
      ('resp_ready', hart.respReady),
      ('core_reset', hart.coreReset),
    ]) {
      net <= output(n);
    }
    for (final (n, net) in [
      ('req_ready', hart.reqReady),
      ('resp_valid', hart.respValid),
      ('resp_rdata', hart.respRdata),
      ('resp_illegal', hart.respIllegal),
      ('seip', seip),
    ]) {
      input(n).srcConnection! <= net;
    }
    for (final n in [..._toImsic.keys, ..._fromImsic.keys]) {
      soc.pullUpPort(port('t_$n'), newPortName: 'core_$n');
    }
  }
}

HarborSoC _soc({List<HarborCpu> cpus = const []}) => HarborSoC(
  name: 'imsic_soc',
  compatible: 'test,imsic',
  target: const HarborSimTarget(frequency: 50000000),
  cpus: cpus,
  clocks: [
    HarborClockConfig.fixed(
      name: 'sys',
      frequency: 50000000,
      sourceFrequency: 50000000,
      isPrimary: true,
    ),
  ],
);

void main() {
  tearDown(() async => Simulator.reset());

  group('the ports', () {
    test('the CSR port of each hart is a set of top ports', () {
      final soc = _soc();
      soc.addMaster(_Cpu()).pullUp(soc);
      final hookup = soc.addImsic(
        harts: 2,
        sBase: 0x28000000,
        mBase: 0x24000000,
        levels: HarborImsicLevels.supervisorAndMachine,
      );
      expect(hookup.harts, isEmpty);
      for (var h = 0; h < 2; h++) {
        for (final n in [
          'core_reset',
          'req_valid',
          'req_level',
          'req_op',
          'req_isel',
          'req_wdata',
          'resp_ready',
        ]) {
          expect(soc.inputs, contains('csr${h}_$n'));
        }
        for (final n in [
          'req_ready',
          'resp_valid',
          'resp_rdata',
          'resp_illegal',
          'seip',
          'meip',
        ]) {
          expect(soc.outputs, contains('csr${h}_$n'));
        }
        expect(soc.outputs, contains('imsic_csr${h}_dropped_count'));
      }
      expect(soc.inputs, contains('imsic_core_clk'));
      expect(soc.input('csr1_req_wdata').width, 64);
      for (final n in [
        'ignored_msi_count',
        'illegal_csr_count',
        'aborted_csr_count',
        'put_back_count',
      ]) {
        expect(soc.outputs, contains('imsic_$n'));
      }
    });

    test('internal ports make no top port but keep the counts', () {
      final soc = _soc();
      soc.addMaster(_Cpu()).pullUp(soc);
      final clk = soc.addInput('core_clk', Logic());
      final hookup = soc.addImsic(
        harts: 2,
        sBase: 0x28000000,
        xlen: 32,
        ports: HarborImsicPorts.internal,
        coreClock: clk,
      );
      expect(hookup.harts.map((h) => h.hart), [0, 1]);
      expect(hookup.harts[1].reqWdata.width, 32);
      expect(hookup.harts[1].seip, isNotNull);
      expect(hookup.harts[1].meip, isNull);
      expect(soc.inputs.keys.where((n) => n.startsWith('csr')), isEmpty);
      expect(soc.outputs.keys.where((n) => n.startsWith('csr')), isEmpty);
      expect(soc.inputs, isNot(contains('imsic_core_clk')));
      expect(soc.outputs, contains('imsic_csr1_dropped_count'));
      expect(soc.outputs, contains('imsic_aborted_csr_count'));
    });

    test('a build fails when nothing drives an internal hart', () async {
      final soc = _soc();
      soc.addMaster(_Cpu()).pullUp(soc);
      soc.addImsic(
        harts: 1,
        sBase: 0x28000000,
        ports: HarborImsicPorts.internal,
        sameClock: true,
      );
      soc.buildFabric();
      await expectLater(
        soc.build(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('imsic_csr0_req_valid'), contains('tieOff')),
          ),
        ),
      );
    });

    test('the port clock arguments are checked', () {
      HarborSoC soc() => _soc()..addMaster(_Cpu());
      final clk = Logic();
      expect(
        () => soc().addImsic(harts: 1, sBase: 0x28000000, coreClock: clk),
        throwsArgumentError,
      );
      expect(
        () => soc().addImsic(
          harts: 1,
          sBase: 0x28000000,
          ports: HarborImsicPorts.internal,
        ),
        throwsArgumentError,
      );
      expect(
        () => soc().addImsic(
          harts: 1,
          sBase: 0x28000000,
          ports: HarborImsicPorts.internal,
          sameClock: true,
          coreClock: clk,
        ),
        throwsArgumentError,
      );
    });

    test('a plain addPeripheral of an IMSIC fails', () {
      final soc = _soc()..addMaster(_Cpu());
      expect(
        () => soc.addPeripheral(HarborImsic(harts: 1, sBase: 0x28000000)),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('addImsic'),
          ),
        ),
      );
    });

    test('the fabric address width comes from a master or the argument', () {
      expect(
        () => _soc().addImsic(harts: 1, sBase: 0x28000000),
        throwsStateError,
      );
      final soc = _soc();
      final imsic = soc
          .addImsic(harts: 1, sBase: 0x28000000, fabricAddressWidth: 40)
          .imsic;
      expect(imsic.fabricAddressWidth, 40);
      soc.addMaster(_Cpu()).pullUp(soc);
      expect(
        soc.buildFabric,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('fabricAddressWidth 32'),
          ),
        ),
      );
    });
  });

  test('an MSI reaches the files of a hart in group 1', () async {
    final soc = _soc();
    final cpu = soc.addMaster(_Cpu());
    final imsic = soc
        .addImsic(
          harts: 4,
          levels: HarborImsicLevels.supervisorAndMachine,
          sBase: 0x28000000,
          mBase: 0x24000000,
          hartIndexBits: 1,
          groupIndexBits: 1,
          groupIndexShift: 16,
          sameClock: true,
        )
        .imsic;
    cpu.pullUp(soc);
    soc.buildFabric();

    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset')..inject(1);
    soc.input('clk').srcConnection! <= clk;
    soc.input('reset').srcConnection! <= reset;
    for (final e in soc.inputs.entries) {
      if (!e.key.startsWith('csr')) continue;
      final l = Logic(name: 'drv_${e.key}', width: e.value.width);
      e.value.srcConnection! <= l;
      l.inject(e.key.endsWith('resp_ready') ? 1 : 0);
    }
    final bus = RegBus.attach(soc, clk, name: 'cpu', kind: soc.fabricKind);
    await soc.build();

    bus.idle();
    Simulator.setMaxSimTime(1000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 8; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    for (var i = 0; i < 8; i++) {
      await clk.nextPosedge;
    }

    int eip(int hart, String level) => imsic.signals
        .singleWhere((s) => s.name == 'h${hart}_${level}_eip_0')
        .value
        .toInt();

    // Group 1 starts at 1 << 16 from the base, and hart 2 is its first hart.
    expect((await bus.access(0x28010000, write: true, data: 5)).err, isFalse);
    expect((await bus.access(0x24011000, write: true, data: 7)).err, isFalse);
    // A page in the gap between the groups reads zero.
    expect(await bus.read(0x28008000), 0);
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
    }
    expect(eip(2, 's'), 1 << 5);
    expect(eip(3, 'm'), 1 << 7);
    for (final (h, l) in [(0, 's'), (1, 's'), (3, 's'), (0, 'm'), (2, 'm')]) {
      expect(eip(h, l), 0, reason: 'hart $h level $l');
    }
    expect(soc.output('imsic_ignored_msi_count').value.toInt(), 0);
    await Simulator.endSimulation();
  });

  test(
    'a core in the SoC on its own clock gets through an SoC reset',
    () async {
      final soc = _soc(cpus: const [HarborCpu(hartId: 0, isa: 'rv64imac')]);
      final cpu = soc.addMaster(_Cpu());
      final coreClk = soc.addInput('stub_clk', Logic());
      final hookup = soc.addImsic(
        harts: 1,
        sBase: 0x28000000,
        mBase: 0x24000000,
        levels: HarborImsicLevels.supervisorAndMachine,
        ports: HarborImsicPorts.internal,
        coreClock: coreClk,
      );
      soc.addPeripheral(
        HarborAplic(
          baseAddress: 0x0C000000,
          delivery: HarborAplicDelivery.msi,
          msi: HarborAplicMsiConfig.forImsic(hookup.imsic),
        ),
      );
      final routing = HarborInterruptRouting.forSoC(soc)!;
      expect(routing.imsic, same(hookup.imsic));
      routing.addMsiMaster(soc);
      final core = soc.addSubModule(_StubCore());
      core.attach(soc, hookup.harts.single, routing.hartInterrupt(0));
      cpu.pullUp(soc);
      soc.buildFabric();
      routing.connectSoCSources(soc);

      final clk = SimpleClockGenerator(10).clk;
      final stubClk = SimpleClockGenerator(14).clk;
      final reset = Logic(name: 'reset')..inject(1);
      soc.input('clk').srcConnection! <= clk;
      soc.input('reset').srcConnection! <= reset;
      coreClk.srcConnection! <= stubClk;
      final drive = <String, Logic>{};
      for (final MapEntry(key: n, value: w) in _StubCore._toImsic.entries) {
        final l = Logic(name: 'drv_$n', width: w);
        soc.input('core_$n').srcConnection! <= l;
        drive[n] = l..inject(n == 'resp_ready' ? 1 : 0);
      }
      bool high(String n) {
        final v = soc.output('core_$n').value;
        return v.isValid && v.toInt() == 1;
      }

      final bus = RegBus.attach(soc, clk, name: 'cpu', kind: soc.fabricKind);
      await soc.build();
      bus.idle();
      Simulator.setMaxSimTime(10000000);
      unawaited(Simulator.run());

      var responses = 0;
      var lastIllegal = false;
      var watching = true;
      unawaited(() async {
        while (watching) {
          await stubClk.nextPosedge;
          if (high('resp_valid')) {
            responses++;
            lastIllegal = high('resp_illegal');
          }
        }
      }());

      Future<void> take(HarborImsicCsrOp op, int isel, [int wdata = 0]) async {
        drive['req_op']!.inject(op.code);
        drive['req_isel']!.inject(isel);
        drive['req_wdata']!.inject(wdata);
        drive['req_valid']!.inject(1);
        for (var i = 0; ; i++) {
          if (i > 200) fail('the request is not taken');
          await stubClk.nextNegedge;
          final ready = high('req_ready');
          await stubClk.nextPosedge;
          if (ready) break;
        }
        drive['req_valid']!.inject(0);
      }

      Future<int> op(HarborImsicCsrOp op, int isel, [int wdata = 0]) async {
        final before = responses;
        await take(op, isel, wdata);
        for (var i = 0; responses == before; i++) {
          if (i > 200) fail('no response');
          await stubClk.nextPosedge;
        }
        expect(lastIllegal, isFalse, reason: 'isel $isel');
        return soc.output('core_resp_rdata').value.toInt();
      }

      Future<void> cycles(int n) async {
        for (var i = 0; i < n; i++) {
          await clk.nextPosedge;
        }
      }

      // At power up both sides start idle: no response before a request.
      await cycles(8);
      expect(high('req_ready'), isFalse);
      reset.inject(0);
      await cycles(12);
      expect(high('resp_valid'), isFalse);
      expect(responses, 0);

      await op(HarborImsicCsrOp.write, 0x70, 1);
      await op(HarborImsicCsrOp.write, 0xc0, 1 << 5);
      expect((await bus.access(0x28000000, write: true, data: 5)).err, isFalse);
      for (var i = 0; !high('seip'); i++) {
        if (i > 100) fail('seip');
        await clk.nextPosedge;
      }

      // An SoC reset while a claim is open. The core side gets no response
      // for it, and the port takes requests again after the reset.
      final before = responses;
      await take(HarborImsicCsrOp.topeiClaim, 0);
      reset.inject(1);
      await cycles(8);
      expect(high('req_ready'), isFalse);
      reset.inject(0);
      await cycles(12);
      expect(responses, before);
      expect(high('resp_valid'), isFalse);
      expect(high('seip'), isFalse);
      expect(await op(HarborImsicCsrOp.read, 0x70), 0);
      expect(await op(HarborImsicCsrOp.read, 0x80), 0);
      expect(soc.output('imsic_csr0_dropped_count').value.toInt(), 0);
      expect(soc.output('imsic_illegal_csr_count').value.toInt(), 0);
      watching = false;
      await Simulator.endSimulation();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
