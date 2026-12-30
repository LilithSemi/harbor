// A KC705 SoC from the device set with a CLINT, an IMSIC and an APLIC in MSI
// mode, and no PLIC. The device tree and the MADT must describe the AIA.

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

/// A hart master with idle outputs.
class _Hart extends BridgeModule {
  _Hart() : super('AiaSocHart', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final i = addInterface(
      Axi4LiteInterface(addressWidth: 32, dataWidth: 64),
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final p in i.getPorts([PairDirection.fromProvider]).values) {
      p <= Const(0, width: p.width);
    }
  }
}

/// The device tree and the MADT text of the SoC.
(String, String) _build({String aplic = 'aplic=aplic:0x0c000000'}) {
  final board = HarborBoard.get('kc705');
  final target = board.fpgaTarget(
    pins: const ['clk', 'clk_n', 'uart_tx', 'uart_rx'],
  );
  const kind = HarborFabricKind.axi4;
  final soc = HarborSoC(
    name: 'AiaSoc',
    compatible: 'test,aia',
    target: target,
    fabricKind: kind,
    clocks: const [
      HarborClockConfig(
        name: 'sys',
        rate: HarborFixedClockRate(100000000),
        sourceFrequency: 200000000,
      ),
    ],
    cpus: const [HarborCpu(hartId: 0, isa: 'rv64imac')],
  );
  final ctx = HarborDeviceContext.fromValues(
    board: board,
    target: target,
    fabricHz: 100000000,
    fabric: kind,
    busAddressWidth: 32,
    busDataWidth: 64,
  );
  final set = HarborDeviceSet.standard();
  final issues = <HarborDeviceIssue>[];
  final specs = set.parseAll(
    [
      'clint=clint:0x02000000',
      'imsic=imsic:0x28000000:mbase=0x24000000,ports=internal,'
          'same-clock=true',
      aplic,
      'uart=uart:0x10000000',
      'sram=sram:0x80000000:64K',
    ],
    ctx,
    issues,
  );
  expect(issues, isEmpty);
  expect(set.check(specs, ctx), isEmpty);
  // The hart is outside the device set, so it joins the SoC first.
  soc.addMaster(_Hart());
  set.apply(soc, specs, ctx);
  for (final h in soc.imsicHarts) {
    h.tieOff();
  }
  final routing = HarborInterruptRouting.forSoC(soc)!;
  expect(routing.plic, isNull);
  expect(routing.imsic!.hasMachine, isTrue);
  soc.buildFabric();
  routing.connectSoCSources(soc);
  return (soc.generateDts(), soc.generateAcpiTables()['APIC']!.text);
}

String _body(String dts, String header) {
  final at = dts.indexOf(header);
  expect(at, isNonNegative, reason: header);
  final node = dts.substring(at);
  return node.substring(0, node.indexOf('};'));
}

void main() {
  tearDown(() async => Simulator.reset());

  late String dts;
  late String madt;

  setUpAll(() => (dts, madt) = _build());

  String body(String header) => _body(dts, header);

  test('the hart has its cpu intc', () {
    final cpu = body('cpu0_intc: interrupt-controller {');
    expect(cpu, contains('compatible = "riscv,cpu-intc";'));
    expect(cpu, contains('#interrupt-cells = <1>;'));
    expect(cpu, contains('interrupt-controller;'));
  });

  test('the imsic has a supervisor and a machine node', () {
    for (final (header, reg, cause) in [
      ('imsic_s: interrupt-controller@28000000', '0x28000000', '0x9'),
      ('imsic_m: interrupt-controller@24000000', '0x24000000', '0xb'),
    ]) {
      final n = body(header);
      expect(n, contains('compatible = "harbor,imsics", "riscv,imsics";'));
      expect(n, contains('reg = <$reg 0x1000>;'));
      expect(n, contains('interrupt-controller;'));
      expect(n, contains('#interrupt-cells = <0>;'));
      expect(n, contains('msi-controller;'));
      expect(n, contains('#msi-cells = <0>;'));
      expect(n, contains('riscv,num-ids = <63>;'));
      expect(n, contains('interrupts-extended = <&cpu0_intc $cause>;'));
    }
  });

  test('the aplic has a machine root and a supervisor child', () {
    final s = body('aplic_s: interrupt-controller@c004000');
    expect(s, contains('compatible = "harbor,aplic", "riscv,aplic";'));
    expect(s, contains('reg = <0xc004000 0x4000>;'));
    expect(s, contains('msi-parent = <&imsic_s>;'));
    expect(s, contains('interrupt-controller;'));
    expect(s, contains('#interrupt-cells = <2>;'));
    expect(s, contains('riscv,num-sources = <1>;'));
    expect(s, isNot(contains('riscv,children')));
    expect(s, isNot(contains('interrupts-extended')));
    final m = body('aplic_m: interrupt-controller@c000000');
    expect(m, contains('reg = <0xc000000 0x4000>;'));
    expect(m, contains('msi-parent = <&imsic_m>;'));
    expect(m, contains('riscv,num-sources = <1>;'));
    expect(m, contains('riscv,children = <&aplic_s>;'));
    expect(m, contains('riscv,delegation = <&aplic_s 1 1>;'));
    expect(m, isNot(contains('interrupts-extended')));
  });

  test('the devices take the aplic supervisor domain as parent', () {
    expect(
      RegExp('interrupt-parent = <&(\\w+)>;').allMatches(dts).map((m) => m[1]),
      ['aplic_s'],
    );
    expect(body('ns16550a@10000000'), contains('interrupts = <0x1 '));
    expect(
      body('clint0@2000000'),
      contains('interrupts-extended = <&cpu0_intc 0x3 &cpu0_intc 0x7>;'),
    );
    expect(dts.toLowerCase(), isNot(contains('plic,')));
    expect(dts, isNot(contains('riscv,plic0')));
  });

  test('every phandle reference resolves', () {
    final labels = {
      for (final m in RegExp(r'(\w+): [\w-]+(@[0-9a-f]+)? \{').allMatches(dts))
        m[1]!,
    };
    final refs = {for (final m in RegExp(r'&(\w+)').allMatches(dts)) m[1]!};
    expect(refs, containsAll(['cpu0_intc', 'imsic_s', 'imsic_m', 'aplic_s']));
    expect(labels, containsAll(refs));
  });

  test('the MADT has a RINTC, an IMSIC and an APLIC entry', () {
    expect(madt, contains('[RISC-V Interrupt Controller]'));
    expect(madt, contains('[RISC-V Incoming MSI Controller]'));
    expect(madt, contains('[RISC-V APLIC Interrupt Controller]'));
    expect(madt, isNot(contains('[RISC-V PLIC Interrupt Controller]')));
    expect(madt, contains('ImsicAddr : 0000000028000000'));
    expect(madt, contains('BaseAddr : 000000000C004000'));
    expect(madt, contains('NumIdcs : 0000'));
    expect(madt, contains('NumSources : 0001'));
    expect(madt, contains('GsiBase : 00000000'));
  });

  // Firmware writes the D bits from riscv,delegation, so the list stays when
  // the RTL reset value of the D bits is 0.
  test('without reset delegation the device tree still delegates', () {
    final (other, _) = _build(aplic: 'aplic=aplic:0x0c000000:delegate=false');
    final m = _body(other, 'aplic_m: interrupt-controller@c000000');
    expect(m, contains('riscv,children = <&aplic_s>;'));
    expect(m, contains('riscv,delegation = <&aplic_s 1 1>;'));
  });
}
