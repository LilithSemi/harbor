import 'dart:async';
import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:harbor/src/bus/port/port_cdc.dart' show harborMarkCrossed;
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

class _Cpu extends BridgeModule {
  _Cpu() : super('PhaseCpu', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final port = addInterface(
      WishboneInterface(WishboneConfig(addressWidth: 32, dataWidth: 32)),
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final signal in port.getPorts([PairDirection.fromProvider]).values) {
      signal <= Const(0, width: signal.width);
    }
  }
}

HarborClockConfig _clock(String name, [int hz = 60000000]) =>
    HarborClockConfig.fixed(
      name: name,
      frequency: hz,
      sourceFrequency: 60000000,
    );

HarborSoC _soc() => HarborSoC(
  name: 'phase_test',
  compatible: 'test,phase',
  target: const HarborSimTarget(frequency: 60000000),
  clocks: [_clock('source')],
  fabricClockDomain: 'bus',
);

HarborUart _uart() =>
    HarborUart(baseAddress: 0x10000000, busAddressWidth: 32, busDataWidth: 32);

// The fabric runs on `bus`, and `core` is a second copy of the same clock.
HarborSoC _aligned() {
  final s = _soc();
  final source = s.clockDomain('source')!;
  s.addClockDomainFromNet(
    _clock('bus'),
    source.clk.named('bus_copy'),
    phaseAlignedWith: 'source',
  );
  s.addClockDomainFromNet(
    _clock('core'),
    source.clk.named('core_copy'),
    phaseAlignedWith: 'source',
  );
  return s;
}

void main() {
  tearDown(Simulator.reset);

  test('two copies of one clock share the fabric with no crossing', () {
    final s = _aligned();
    expect(
      identical(s.clockDomain('core')!.clk, s.clockDomain('bus')!.clk),
      isFalse,
    );
    s.addPeripheral(_uart(), clockDomainName: 'core');
    s.addMaster(_Cpu(), clockDomainName: 'core');
    expect(s.buildFabric, returnsNormally);
  });

  test('an aligned group follows the root of its source', () {
    final s = _aligned();
    final core = s.clockDomain('core')!;
    s.addClockDomainFromNet(
      _clock('late'),
      core.clk.named('late_copy'),
      phaseAlignedWith: 'core',
    );
    s.addPeripheral(_uart(), clockDomainName: 'late');
    s.addMaster(_Cpu());
    expect(s.buildFabric, returnsNormally);
  });

  test('an asynchronous crossing between aligned clocks is refused', () {
    final s = _aligned();
    s.addPeripheral(
      HarborWatchdog(baseAddress: 0x10001000, crossFabricClock: true),
      clockDomainName: 'core',
    );
    s.addMaster(_Cpu());
    expect(
      s.buildFabric,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('"core"'), contains('phase aligned')),
        ),
      ),
    );
  });

  test('an equal rate with no phase relation still needs a crossing', () {
    final s = _soc();
    final source = s.clockDomain('source')!;
    s.addClockDomainFromNet(_clock('bus'), source.clk.named('bus_copy'));
    s.addClockDomainFromNet(_clock('other'), Logic(name: 'other_clock'));
    s.addPeripheral(_uart(), clockDomainName: 'other');
    s.addMaster(_Cpu());
    expect(s.buildFabric, throwsStateError);
  });

  test('a missing source or another rate cannot be aligned', () {
    final s = _soc();
    final clk = s.clockDomain('source')!.clk;
    expect(
      () => s.addClockDomainFromNet(
        _clock('bad'),
        clk,
        phaseAlignedWith: 'missing',
      ),
      throwsArgumentError,
    );
    expect(
      () => s.addClockDomainFromNet(
        _clock('slow', 30000000),
        clk,
        phaseAlignedWith: 'source',
      ),
      throwsArgumentError,
    );
  });

  test('a master port crossing between aligned clocks is refused', () {
    final s = _aligned();
    s.addPeripheral(_uart());
    final cpu = s.addMaster(_Cpu(), clockDomainName: 'core');
    harborMarkCrossed(cpu, 'dataBus', Logic(name: 'some_fabric_clk'));
    expect(
      s.buildFabric,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('master cpu'), contains('dataBus')),
        ),
      ),
    );
  });

  test('a same-rate clock from another oscillator is refused', () {
    final s = _soc();
    expect(
      () => s.addClockDomainFromNet(
        _clock('bus'),
        Logic(name: 'other_osc'),
        phaseAlignedWith: 'source',
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          allOf(contains('"bus"'), contains('"source"')),
        ),
      ),
    );
  });

  test('one clock buffer is aligned and two are not', () {
    final s = _soc();
    final source = s.clockDomain('source')!;
    final one = s.addSubModule(XilinxBufgce(name: 'one'));
    one.input('I').srcConnection! <= source.clk;
    one.input('CE').srcConnection! <= Const(1);
    expect(
      () => s.addClockDomainFromNet(
        _clock('bus'),
        one.output('O'),
        phaseAlignedWith: 'source',
      ),
      returnsNormally,
    );
    final two = s.addSubModule(XilinxBufg(name: 'two'));
    two.input('I').srcConnection! <= one.output('O');
    expect(
      () => s.addClockDomainFromNet(
        _clock('late'),
        two.output('O'),
        phaseAlignedWith: 'source',
      ),
      throwsArgumentError,
    );
  });

  test('a gated target clock buffer in sim is aligned', () {
    final s = _soc();
    final source = s.clockDomain('source')!;
    final buffer = HarborTargetClockBuffer(
      source.clk,
      target: s.target,
      enable: Logic(name: 'bus_enable'),
    );
    s.addClockDomainFromNet(
      _clock('bus'),
      buffer.clockBufferOutput,
      phaseAlignedWith: 'source',
    );
    s.addPeripheral(_uart(), clockDomainName: 'bus');
    s.addMaster(_Cpu(), clockDomainName: 'source');
    expect(s.buildFabric, returnsNormally);
  });

  group('on the KC705', () {
    HarborSoC kc705({bool tree = false}) {
      final board = HarborBoard.get('kc705');
      return HarborSoC(
        name: 'AlignedSoc',
        compatible: 'test,aligned',
        target: board.fpgaTarget(
          pins: ['clk', 'clk_n', 'uart_tx', 'uart_rx'],
          useHimbaechel: true,
        ),
        clocks: tree
            ? const [
                HarborClockConfig(
                  name: 'core',
                  rate: HarborFixedClockRate(50000000),
                  sourceFrequency: 200000000,
                  source: HarborClockSource.ddr3Core,
                ),
                HarborClockConfig(
                  name: 'ctrl',
                  rate: HarborFixedClockRate(83333333),
                  sourceFrequency: 200000000,
                  source: HarborClockSource.ddr3Controller,
                ),
              ]
            : [
                HarborClockConfig.fixed(
                  name: 'sys',
                  frequency: 100000000,
                  sourceFrequency: 200000000,
                ),
              ],
        xilinxDdr3Tree: tree
            ? const XilinxDdr3TreeSpec.kc705(coreClkHz: 50000000)
            : null,
      );
    }

    HarborClockConfig fixed(String name, [int hz = 100000000]) =>
        HarborClockConfig.fixed(
          name: name,
          frequency: hz,
          sourceFrequency: 200000000,
        );

    XilinxBufgce gate(HarborSoC soc, String name, Logic input) {
      final g = soc.addSubModule(XilinxBufgce(name: name));
      g.input('I').srcConnection! <= input;
      g.input('CE').srcConnection! <= Const(1);
      return g;
    }

    test('a BUFGCE on the MMCM output is aligned and its net is constrained '
        'and kept', () async {
      final soc = kc705();
      final sys = soc.clockDomain('sys')!;
      final g = gate(soc, 'bus_gate', sys.bufferInput!);
      final bus = soc.addClockDomainFromNet(
        fixed('bus'),
        g.output('O'),
        phaseAlignedWith: 'sys',
      );
      expect(bus.clk.name, 'bus_aligned_clk');
      expect(bus.bufferInput, same(sys.bufferInput));
      final uart = soc.addPeripheral(
        HarborUart(baseAddress: 0x10000000),
        clockDomainName: 'bus',
      );
      soc.exposePin(uart, 'tx', externalName: 'uart_tx');
      soc.exposePin(uart, 'rx', externalName: 'uart_rx');
      final dir = Directory.systemTemp.createTempSync('harbor_aligned_');
      addTearDown(() => dir.deleteSync(recursive: true));
      await soc.generateAll(dir, docs: false);
      expect(
        File('${dir.path}/AlignedSoc.xdc').readAsStringSync(),
        contains('create_clock -period 10.000 [get_nets bus_aligned_clk]'),
      );
      final sv = File('${dir.path}/rtl/AlignedSoc.sv').readAsStringSync();
      expect(sv, contains('(* keep = 1 *) logic bus_aligned_clk;'));
      expect(sv, isNot(contains('bus_gate.O')));
    });

    test('a target clock buffer with an enable is aligned and emits a '
        'BUFGCE', () async {
      final soc = kc705();
      final sys = soc.clockDomain('sys')!;
      final buffer = HarborTargetClockBuffer(
        sys.bufferInput!,
        target: soc.target,
        enable: Const(1),
        name: 'bus_buffer',
      );
      final bus = soc.addClockDomainFromNet(
        fixed('bus'),
        buffer.clockBufferOutput,
        phaseAlignedWith: 'sys',
      );
      expect(bus.clk.name, 'bus_aligned_clk');
      expect(bus.bufferInput, same(sys.bufferInput));
      final uart = soc.addPeripheral(
        HarborUart(baseAddress: 0x10000000),
        clockDomainName: 'bus',
      );
      soc.exposePin(uart, 'tx', externalName: 'uart_tx');
      soc.exposePin(uart, 'rx', externalName: 'uart_rx');
      final dir = Directory.systemTemp.createTempSync('harbor_aligned_ce_');
      addTearDown(() => dir.deleteSync(recursive: true));
      await soc.generateAll(dir, docs: false);
      expect(
        File('${dir.path}/AlignedSoc.xdc').readAsStringSync(),
        contains('create_clock -period 10.000 [get_nets bus_aligned_clk]'),
      );
      final rtl = Directory('${dir.path}/rtl')
          .listSync()
          .whereType<File>()
          .map((f) => f.readAsStringSync())
          .join('\n');
      expect(rtl, contains('BUFGCE buffer (.I(clk), .CE(enable)'));
      expect(rtl, contains('(* keep = 1 *) logic bus_aligned_clk;'));
    });

    test('a target clock buffer after the BUFG of the domain is refused', () {
      final soc = kc705();
      final sys = soc.clockDomain('sys')!;
      final buffer = HarborTargetClockBuffer(
        sys.clk,
        target: soc.target,
        enable: Const(1),
      );
      expect(
        () => soc.addClockDomainFromNet(
          fixed('bus'),
          buffer.clockBufferOutput,
          phaseAlignedWith: 'sys',
        ),
        throwsArgumentError,
      );
    });

    test('a BUFGCE on the input of a passthrough BUFG is aligned', () {
      final soc = HarborSoC(
        name: 'PassSoc',
        compatible: 'test,pass',
        target: HarborBoard.get(
          'kc705',
        ).fpgaTarget(pins: ['clk', 'clk_n'], useHimbaechel: true),
        clocks: [fixed('sys', 200000000)],
      );
      final sys = soc.clockDomain('sys')!;
      expect(sys.clk.name, 'sysosc_clk');
      expect(sys.bufferInput, same(soc.boardClk));
      final bus = soc.addClockDomainFromNet(
        fixed('bus', 200000000),
        gate(soc, 'bus_gate', sys.bufferInput!).output('O'),
        phaseAlignedWith: 'sys',
      );
      expect(bus.bufferInput, same(sys.bufferInput));
    });

    test('a BUFGCE after the BUFG of the domain is refused', () {
      final soc = kc705();
      final sys = soc.clockDomain('sys')!;
      expect(
        () => soc.addClockDomainFromNet(
          fixed('bus'),
          gate(soc, 'bus_gate', sys.clk).output('O'),
          phaseAlignedWith: 'sys',
        ),
        throwsArgumentError,
      );
    });

    test('a buffer on the clock of an aligned domain is a second buffer', () {
      final soc = kc705();
      final sys = soc.clockDomain('sys')!;
      final core = soc.addClockDomainFromNet(
        fixed('core'),
        gate(soc, 'core_gate', sys.bufferInput!).output('O'),
        phaseAlignedWith: 'sys',
      );
      expect(
        () => soc.addClockDomainFromNet(
          fixed('late'),
          gate(soc, 'late_gate', core.clk).output('O'),
          phaseAlignedWith: 'core',
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('"late"'), contains('"core"')),
          ),
        ),
      );
      expect(
        () => soc.addClockDomainFromNet(
          fixed('side'),
          gate(soc, 'side_gate', core.bufferInput!).output('O'),
          phaseAlignedWith: 'core',
        ),
        returnsNormally,
      );
    });

    test('a buffer on the ddr3 controller clock is refused', () {
      final soc = kc705(tree: true);
      final ctrl = soc.clockDomain('ctrl')!;
      expect(ctrl.bufferInput, isNull);
      expect(
        () => soc.addClockDomainFromNet(
          fixed('bus', 83333333),
          gate(soc, 'bus_gate', ctrl.clk).output('O'),
          phaseAlignedWith: 'ctrl',
        ),
        throwsArgumentError,
      );
      expect(
        () => soc.addClockDomainFromNet(
          fixed('copy', 83333333),
          ctrl.clk.named('ctrl_copy'),
          phaseAlignedWith: 'ctrl',
        ),
        returnsNormally,
      );
    });
  });

  test(
    'a BUFGCE enable from a flop on its clock starts at the next edge',
    () async {
      final clk = SimpleClockGenerator(10).clk;
      final go = Logic(name: 'go');
      final top = _GateTop(clk, go);
      await top.build();
      final rises = <int>[];
      top.output('o').posedge.listen((_) => rises.add(Simulator.time));
      final clkRises = <int>[];
      clk.posedge.listen((_) => clkRises.add(Simulator.time));
      go.inject(0);
      Simulator.setMaxSimTime(200);
      unawaited(Simulator.run());
      await clk.nextPosedge;
      await clk.nextPosedge;
      await clk.nextNegedge;
      go.inject(1);
      // The flop takes go at this edge. The gate must not pass this edge.
      await clk.nextPosedge;
      final enableEdge = Simulator.time;
      await clk.nextNegedge;
      go.inject(0);
      // The flop drops the enable at this edge, which the gate still passes.
      await clk.nextPosedge;
      final stopEdge = Simulator.time;
      await clk.nextPosedge;
      await clk.nextPosedge;
      await Simulator.endSimulation();
      expect(rises, [stopEdge]);
      expect(clkRises, contains(enableEdge));
    },
  );
}

class _GateTop extends BridgeModule {
  _GateTop(Logic clk, Logic go) : super('GateTop') {
    createPort('clk', PortDirection.input);
    createPort('go', PortDirection.input);
    input('clk').srcConnection! <= clk;
    input('go').srcConnection! <= go;
    final ce = Logic(name: 'ce');
    Sequential(input('clk'), [ce < input('go')]);
    final g = addSubModule(XilinxBufgce());
    g.input('I').srcConnection! <= input('clk');
    g.input('CE').srcConnection! <= ce;
    addOutput('o') <= g.output('O');
  }
}
