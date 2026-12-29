import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../clock/cdc.dart' show harborInterruptFlop;
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import 'pcie/device_table.dart';
import 'registers/watchdog_registers.dart';

/// HarborWatchdog timer peripheral.
///
/// If not kicked within the timeout period, asserts a system reset
/// or interrupt. Supports windowed mode where kicking too early
/// is also a fault.
///
/// Register map (each register in its own 64-bit-aligned slot, so a 32-bit
/// access lands in the low word on both a 32-bit and a 64-bit fabric, and the
/// byte-address decode needs no high/low-half selection):
/// - 0x00: CTRL    (enable, reset_en, irq_en, window_en)
/// - 0x08: STATUS  (running, expired)
/// - 0x10: TIMEOUT (timeout value in clock cycles)
/// - 0x18: WINDOW  (minimum kick interval, windowed mode)
/// - 0x20: KICK    (write magic value 0x4B494B to kick)
/// - 0x28: COUNT   (current counter value, read-only)
///
/// Magic kick value prevents accidental kicks from stray writes.
class HarborWatchdog extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborNarrowSlaveOk,
        HarborInputClockConsumer,
        HarborDeviceTableProvider {
  /// Base address in the SoC memory map.
  final int baseAddress;

  /// Rate in Hz of the clock the counter runs on. Emitted as
  /// `clock-frequency`, because the driver turns a timeout in seconds into
  /// cycles with it. The SoC fills it in from the clock domain when it is 0.
  int clockFrequency;

  /// Counter width in bits.
  final int counterWidth;

  /// Bus slave port.
  late final BusSlavePort bus;

  /// Reset output (directly exposed, directly active).
  Logic get resetOut => output('wdt_reset');

  /// Interrupt output.
  Logic get interrupt => output('interrupt');

  /// Magic value to write to KICK register.
  static const kickMagic = 0x4B494B; // "KIK"

  HarborWatchdog({
    required this.baseAddress,
    this.counterWidth = 32,
    this.clockFrequency = 0,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborWatchdog', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: 12,
             dataWidth: 32,
             cross: crossFabricClock,
           ),
           'w$counterWidth',
         ]),
         name: name ?? 'watchdog',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    addOutput('wdt_reset');
    addOutput('interrupt');

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: 12,
      dataWidth: 32,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );

    final clk = input('clk');
    final reset = bus.reset;

    final count = Logic(name: 'count', width: counterWidth);
    final expired = Logic(name: 'expired');
    final kicked = Logic(name: 'kicked');

    final regs = harborWatchdogRegisters(
      counterWidth: counterWidth,
    ).build(bus, clk, reset);
    final enable = regs.field('CTRL.EN');
    final resetEn = regs.field('CTRL.RESET_EN');
    final irqEn = regs.field('CTRL.IRQ_EN');
    final windowEn = regs.field('CTRL.WINDOW_EN');
    final timeout = regs.field('TIMEOUT.VALUE');
    final window = regs.field('WINDOW.VALUE');
    regs.live('STATUS.RUNNING') <= enable;
    regs.live('STATUS.EXPIRED') <= expired;
    regs.live('COUNT.VALUE') <= count;
    regs.checkDriven();
    final kick =
        regs.writeLane('KICK', 0) &
        regs.writeLane('KICK', 1) &
        regs.writeLane('KICK', 2) &
        regs.writeRaw('KICK').getRange(0, 24).eq(Const(kickMagic, width: 24));

    // Outputs
    output('wdt_reset') <= expired & resetEn;
    interrupt <=
        harborInterruptFlop(
          clk,
          reset,
          expired & irqEn,
          cross: crossFabricClock,
        );

    Sequential(clk, [
      If(
        reset,
        then: [
          count < Const(0, width: counterWidth),
          expired < Const(0),
          kicked < Const(0),
        ],
        orElse: [
          kicked < Const(0),

          // Counter
          If(
            enable & ~expired,
            then: [
              count < (count + Const(1, width: counterWidth)),
              If(count.gte(timeout), then: [expired < Const(1)]),
            ],
          ),

          If(
            kick,
            then: [
              // Window check: fault if kicked too early
              If(
                windowEn & count.lt(window),
                then: [
                  expired < Const(1), // early kick = fault
                ],
                orElse: [
                  count < Const(0, width: counterWidth),
                  expired < Const(0),
                  kicked < Const(1),
                ],
              ),
            ],
          ),
        ],
      ),
    ]);
  }

  @override
  int get inputClockHz => clockFrequency;

  @override
  void provideInputClockHz(int hz) {
    if (clockFrequency == 0) clockFrequency = hz;
  }

  @override
  int get deviceTableType => HarborDeviceTable.fourccWdt;

  @override
  int get deviceTableParam => clockFrequency;

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['harbor,watchdog'],
    reg: BusAddressRange(baseAddress, 0x1000),
    properties: {
      if (clockFrequency > 0) 'clock-frequency': clockFrequency,
      'harbor,counter-width': counterWidth,
    },
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, 0x1000)],
    properties: {
      'compatible': ['harbor,watchdog'],
      if (clockFrequency > 0) 'clock-frequency': clockFrequency,
      'harbor,counter-width': counterWidth,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'WDT',
    groupName: 'WDT',
    description: 'Watchdog timer',
    baseAddress: baseAddress,
    size: 0x1000,
    registers: harborWatchdogRegisters(counterWidth: counterWidth),
  );
}
