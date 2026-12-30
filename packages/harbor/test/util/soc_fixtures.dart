import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

class _Ram extends HarborSram with HarborSystemMemoryProvider {
  _Ram(int base, int bytes)
    : super(baseAddress: base, size: bytes, busAddressWidth: 32, name: 'ram');

  @override
  List<BusAddressRange> get systemMemory => [
    BusAddressRange(baseAddress, size),
  ];

  @override
  HarborMemoryInfo get memoryInfo => HarborMemoryInfo(
    kind: HarborMemoryKind.psram,
    sizeBytes: size,
    widthBits: 32,
  );
}

/// A Wishbone bus master with its ports on plain ports of the SoC.
class DocCpu extends BridgeModule {
  DocCpu() : super('DocCpu', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final i = addInterface(
      WishboneInterface(WishboneConfig(addressWidth: 32, dataWidth: 32)),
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

/// A UART on its own clock, to get the interrupt crossing of such a module.
class DocOwnClockUart extends HarborUart with HarborOwnClockModule {
  DocOwnClockUart({required super.baseAddress, super.name})
    : super(busAddressWidth: 32, busDataWidth: 32);

  @override
  bool get ownClock => true;
}

HarborClockConfig _clock(String name, int hz, {bool primary = false}) =>
    HarborClockConfig.fixed(
      name: name,
      frequency: hz,
      sourceFrequency: 50000000,
      isPrimary: primary,
    );

/// A SoC with one hart and a bus master, a CLINT, a PLIC, a UART, a RAM on
/// the sys clock and a 32 pin GPIO on the periph clock with a clock crossing.
/// The fabric is built. [extra] adds more parts before the fabric is built.
Future<HarborSoC> buildDocSoc({
  List<HarborInterruptContext> contexts = const [
    HarborInterruptContext.machine(0),
  ],
  void Function(HarborSoC soc)? extra,
}) async {
  final soc = HarborSoC(
    name: 'DocSoc',
    compatible: 'test,doc',
    target: const HarborSimTarget(frequency: 50000000),
    cpus: [HarborCpu(hartId: 0, isa: 'rv64imac')],
    interruptContexts: contexts,
    clocks: [
      _clock('sys', 50000000, primary: true),
      _clock('periph', 25000000),
    ],
  );
  final cpu = soc.addMaster(DocCpu());
  soc.addPeripheral(
    HarborClint(baseAddress: 0x02000000, busAddressWidth: 32, name: 'clint'),
  );
  soc.addPeripheral(
    HarborPlic(
      baseAddress: 0x0C000000,
      sources: 32,
      busAddressWidth: 32,
      name: 'plic',
    ),
  );
  soc.addPeripheral(
    HarborUart(
      baseAddress: 0x10000000,
      busAddressWidth: 32,
      busDataWidth: 32,
      name: 'uart0',
    ),
  );
  soc.addPeripheral(
    HarborGpio(
      baseAddress: 0x10001000,
      pinCount: 32,
      busAddressWidth: 32,
      crossFabricClock: true,
      name: 'gpio0',
    ),
    clockDomainName: 'periph',
  );
  soc.addPeripheral(_Ram(0x80000000, 0x1000));
  cpu.pullUp(soc);
  extra?.call(soc);
  soc.buildFabric();
  return soc;
}

/// A KC705 SoC with a GPIO on the board pins. Bit 16 (led[0]) has a pinmux
/// function. The fabric is built.
HarborSoC buildDocBoardSoc() {
  final board = HarborBoard.get('kc705');
  final soc = HarborSoC(
    name: 'DocBoardSoc',
    compatible: 'test,doc-board',
    target: board.fpgaTarget(
      pins: [for (final g in board.gpioGroups.values) ...g.pins],
    ),
  );
  final cpu = soc.addMaster(DocCpu());
  final gpio = soc.addPeripheral(
    HarborGpio(
      baseAddress: 0x10002000,
      pinCount: 32,
      busAddressWidth: 32,
      banks: const [
        HarborPinmuxBank(
          32,
          functions: [HarborPinFunction.output(16, 'geyser.out[0]')],
        ),
      ],
      name: 'gpio0',
    ),
  );
  soc.bindBoardGpio(gpio, board);
  cpu.pullUp(soc);
  soc.buildFabric();
  return soc;
}

/// A SoC with an own clock UART and a PLIC on the sys clock, fabric built.
HarborSoC buildDocOwnClockSoc() {
  final soc = HarborSoC(
    name: 'DocOwnSoc',
    compatible: 'test,doc-own',
    target: const HarborSimTarget(frequency: 50000000),
    clocks: [_clock('sys', 50000000, primary: true)],
  );
  final cpu = soc.addMaster(DocCpu());
  soc.addPeripheral(
    HarborPlic(
      baseAddress: 0x0C000000,
      sources: 32,
      busAddressWidth: 32,
      name: 'plic',
    ),
  );
  final uart = soc.addPeripheral(
    DocOwnClockUart(baseAddress: 0x10000000, name: 'uart_own'),
  );
  final (clk, reset) = soc.defaultClock;
  uart.input('clk').srcConnection! <= clk;
  uart.input('reset').srcConnection! <= reset;
  cpu.pullUp(soc);
  soc.buildFabric();
  return soc;
}

class _DocAsicPorts extends Module {
  _DocAsicPorts() : super(name: 'doc_asic') {
    addInput('clk', Logic());
    addInput('reset', Logic());
    addInput('uart0_rx', Logic());
    addOutput('uart0_tx');
  }
}

/// A GF180 SoC with a pad ring, one hart, a CLINT and a UART. The sys and
/// periph clocks are 12 MHz from the clock pad, since an ASIC has no PLL.
/// The fabric is built.
HarborSoC buildDocAsicSoc({List<HarborPadOption> padOptions = const []}) {
  final pdk = Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD');
  final soc = HarborSoC(
    name: 'DocAsicSoc',
    displayName: 'Doc ASIC',
    compatible: 'test,doc-asic',
    target: HarborAsicTarget(
      provider: pdk,
      topCell: 'DocAsicSoc',
      frequency: 12000000,
      padPlan: HarborPadPlan.build(
        ports: HarborPadPort.fromModule(_DocAsicPorts(), clocks: {'clk'}),
        library: pdk.padLibrary,
        options: padOptions,
      ),
    ),
    cpus: [HarborCpu(hartId: 0, isa: 'rv32imac')],
    clocks: [
      HarborClockConfig.fixed(
        name: 'sys',
        frequency: 12000000,
        sourceFrequency: 12000000,
      ),
      HarborClockConfig.fixed(
        name: 'periph',
        frequency: 12000000,
        sourceFrequency: 12000000,
      ),
    ],
  );
  final cpu = soc.addMaster(DocCpu());
  soc.addPeripheral(
    HarborClint(baseAddress: 0x02000000, busAddressWidth: 32, name: 'clint'),
  );
  final uart = soc.addPeripheral(
    HarborUart(
      baseAddress: 0x10000000,
      busAddressWidth: 32,
      busDataWidth: 32,
      name: 'uart0',
    ),
  );
  soc.exposePin(uart, 'tx', externalName: 'uart0_tx');
  soc.exposePin(uart, 'rx', externalName: 'uart0_rx');
  cpu.pullUp(soc);
  soc.buildFabric();
  return soc;
}

/// A KC705 SoC with two harts, a CLINT for both, a PLIC, a UART, a quad SPI
/// flash with a write port and a GPIO on the board pins. The sys clock is
/// 100 MHz from a PLL on the 200 MHz board clock. The fabric is built.
HarborSoC buildDocTwoHartSoc() {
  final board = HarborBoard.get('kc705');
  final soc = HarborSoC(
    name: 'DocTwoHartSoc',
    compatible: 'test,doc-two-hart',
    target: board.fpgaTarget(
      pins: [for (final g in board.gpioGroups.values) ...g.pins],
    ),
    cpus: [
      HarborCpu(hartId: 0, isa: 'rv64imac'),
      HarborCpu(hartId: 1, isa: 'rv64imac'),
    ],
    interruptContexts: const [
      HarborInterruptContext.machine(0),
      HarborInterruptContext.machine(1),
    ],
    clocks: [
      HarborClockConfig.fixed(
        name: 'sys',
        frequency: 100000000,
        sourceFrequency: board.oscillatorHz,
      ),
    ],
  );
  final cpu = soc.addMaster(DocCpu());
  soc.addPeripheral(
    HarborClint(
      baseAddress: 0x02000000,
      hartCount: 2,
      busAddressWidth: 32,
      name: 'clint',
    ),
  );
  soc.addPeripheral(
    HarborPlic(
      baseAddress: 0x0C000000,
      sources: 32,
      busAddressWidth: 32,
      name: 'plic',
    ),
  );
  soc.addPeripheral(
    HarborUart(
      baseAddress: 0x10000000,
      busAddressWidth: 32,
      busDataWidth: 32,
      name: 'uart0',
    ),
  );
  soc.addPeripheral(
    HarborSpiFlashController(
      clockHz: 100000000,
      config: const HarborSpiFlashConfig.w25q128(
        readAheadWords: 4,
        partitions: [
          HarborFlashPartition(label: 'river-fsbl', offset: 0, size: 0x10000),
        ],
      ),
      baseAddress: 0x20000000,
      busAddressWidth: 32,
      cpuPortBase: 0x10004000,
      name: 'flash',
    ),
  );
  final gpio = soc.addPeripheral(
    HarborGpio(
      baseAddress: 0x10002000,
      pinCount: 32,
      busAddressWidth: 32,
      name: 'gpio0',
    ),
  );
  soc.bindBoardGpio(gpio, board);
  cpu.pullUp(soc);
  soc.buildFabric();
  return soc;
}

/// A UART with a second clock input `ddr_clk`, like a memory controller.
class DocDdrUart extends HarborUart {
  DocDdrUart({required super.baseAddress, super.name})
    : super(busAddressWidth: 32, busDataWidth: 32) {
    createPort('ddr_clk', PortDirection.input);
  }
}

/// A SoC with two River harts on the master `cpu` in the `core` domain, a
/// copy of `sys`. A UART, a CLINT, a PLIC and a RAM are on `sys`, a crossed
/// GPIO is on `periph` and the UART `mc0` also takes the `ddr` clock. The
/// fabric is built.
HarborSoC buildDocClockSoc() {
  final soc = HarborSoC(
    name: 'DocClockSoc',
    compatible: 'test,doc-clock',
    target: const HarborSimTarget(frequency: 50000000),
    cpus: [
      for (final id in [0, 1])
        HarborCpu(
          hartId: id,
          isa: 'rv64imac',
          model: 'River RC1.f',
          master: 'cpu',
        ),
    ],
    interruptContexts: const [
      HarborInterruptContext.machine(0),
      HarborInterruptContext.machine(1),
    ],
    clocks: [
      _clock('sys', 50000000, primary: true),
      _clock('periph', 25000000),
      _clock('ddr', 75000000),
    ],
  );
  soc.addClockDomainFromNet(
    _clock('core', 50000000),
    soc.clockDomain('sys')!.clk.named('core_copy'),
    phaseAlignedWith: 'sys',
  );
  final cpu = soc.addMaster(DocCpu(), clockDomainName: 'core');
  soc.addPeripheral(
    HarborClint(
      baseAddress: 0x02000000,
      hartCount: 2,
      busAddressWidth: 32,
      name: 'clint',
    ),
  );
  soc.addPeripheral(
    HarborPlic(
      baseAddress: 0x0C000000,
      sources: 32,
      busAddressWidth: 32,
      name: 'plic',
    ),
  );
  soc.addPeripheral(
    HarborUart(
      baseAddress: 0x10000000,
      busAddressWidth: 32,
      busDataWidth: 32,
      name: 'uart0',
    ),
  );
  final mc = soc.addPeripheral(
    DocDdrUart(baseAddress: 0x10002000, name: 'mc0'),
  );
  mc.input('ddr_clk').srcConnection! <= soc.clockDomain('ddr')!.clk;
  soc.addPeripheral(
    HarborGpio(
      baseAddress: 0x10001000,
      pinCount: 32,
      busAddressWidth: 32,
      crossFabricClock: true,
      name: 'gpio0',
    ),
    clockDomainName: 'periph',
  );
  soc.addPeripheral(_Ram(0x80000000, 0x1000));
  cpu.pullUp(soc);
  soc.buildFabric();
  return soc;
}
