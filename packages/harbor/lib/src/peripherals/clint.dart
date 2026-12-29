import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import 'registers/clint_registers.dart';

/// RISC-V Core Local Interruptor (CLINT), SiFive-compatible.
///
/// Provides per-hart timer and software interrupt functionality.
/// Compatible with Linux `riscv,clint0` driver.
///
/// Register map (per SiFive CLINT spec):
/// - `msip[hart]`:     0x0000 + hart*4  (4 bytes, software interrupt pending)
/// - `mtimecmp[hart]`: 0x4000 + hart*8  (8 bytes, timer compare)
/// - `mtime`:          0xBFF8           (8 bytes, machine timer)
///
/// Address space: 64 KB (0x10000).
class HarborClint extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider {
  final int? busDataWidth;

  /// Number of harts this CLINT serves.
  final int hartCount;

  /// Base address in the SoC memory map.
  final int baseAddress;

  /// Timer interrupt output per hart, from a flop. It rises one cycle after
  /// mtime reaches mtimecmp.
  late final List<Logic> timerInterrupt;

  /// Software interrupt output per hart, the msip flop.
  late final List<Logic> softwareInterrupt;

  /// Bus slave port.
  late final BusSlavePort bus;

  HarborClint({
    required this.baseAddress,
    this.hartCount = 1,
    int? busAddressWidth,
    this.busDataWidth,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborClint', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: busAddressWidth ?? 16,
             dataWidth: busDataWidth ?? 32,
             cross: crossFabricClock,
           ),
           'h$hartCount',
         ]),
         name: name ?? 'clint',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: busAddressWidth ?? 16,
      dataWidth: busDataWidth ?? 32,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );

    final clk = input('clk');
    final reset = bus.reset;

    timerInterrupt = List.generate(hartCount, (i) => addOutput('timer_irq_$i'));
    softwareInterrupt = List.generate(hartCount, (i) => addOutput('sw_irq_$i'));

    final mtime = Logic(name: 'mtime', width: 64);
    final regs = harborClintRegisters(
      hartCount: hartCount,
    ).build(bus, clk, reset);
    regs.live('MTIME.MTIME') <= mtime;
    regs.checkDriven();

    for (var i = 0; i < hartCount; i++) {
      final mtip = Logic(name: 'timer_irq_q_$i');
      Sequential(clk, reset: reset, [
        mtip < mtime.gte(regs.field('MTIMECMP.MTIMECMP', index: i)),
      ]);
      timerInterrupt[i] <= mtip;
      softwareInterrupt[i] <= regs.field('MSIP.MSIP', index: i);
    }

    // Expose the raw machine timer so a core can serve the `time` CSR (rdtime)
    // natively from the SAME counter its timer interrupts compare against, so
    // the OS clocksource and its timer events never diverge. Single clock domain
    // (mtime ticks on the bus clock), so it reads combinationally.
    final mtimeOut = addOutput('mtime_val', width: 64);
    mtimeOut <= mtime;

    Sequential(clk, [
      If(
        reset,
        then: [mtime < Const(0, width: 64)],
        orElse: [mtime < mtime + Const(1, width: 64)],
      ),
    ]);
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['riscv,clint0'],
    reg: BusAddressRange(baseAddress, 0x10000),
    properties: {'reg-names': 'control'},
    // Each hart takes the machine software (3) and timer (7) interrupts.
    hartInterrupts: [
      for (var h = 0; h < hartCount; h++) ...[
        HarborInterruptContext(hartId: h, cause: 3),
        HarborInterruptContext(hartId: h, cause: 7),
      ],
    ],
  );

  @override
  // The CLINT has NO ACPI representation, deliberately. Under ACPI the RISC-V
  // timer is initialised from the RHCT table
  // (`TIMER_ACPI_DECLARE(aclint_mtimer, ACPI_SIG_RHCT, riscv_timer_acpi_init)`,
  // drivers/clocksource/timer-riscv.c) using `sbi_set_timer()` and the `time`
  // CSR, and IPIs come from the SBI IPI extension. Linux never touches CLINT
  // MMIO in that path, which is why there is no RSCV* _HID for it, unlike the
  // PLIC (RSCV0001) and APLIC (RSCV0002).
  //
  // A PRP0001 device-tree shim would not work either: drivers/clocksource/
  // timer-clint.c registers via `TIMER_OF_DECLARE(clint_timer, "riscv,clint0",
  // ...)`, and TIMER_OF_DECLARE is matched only by timer_probe() walking a real
  // device tree at early boot, never through the platform bus that PRP0001
  // feeds. So the old PRP0001 entry could never bind to anything and was just a
  // bogus namespace object.
  //
  // The device-tree description in [dtNode] is unaffected and still complete.
  HarborAcpiDevice? get acpiDevice => null;

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'CLINT',
    groupName: 'CLINT',
    description: 'RISC-V Core Local Interruptor',
    baseAddress: baseAddress,
    size: 0x10000,
    registers: harborClintRegisters(hartCount: hartCount),
  );
}
