import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../bus/port/reg_fifo.dart' show HarborFifoRam;
import '../debug/debug_transport.dart';
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import '../soc/target.dart';
import 'registers/jtag_uart_registers.dart';

/// A console on the USER0 register of the Cyclone IV config JTAG.
///
/// The bus side is a 16550 register subset, so the Linux `ns16550a` driver
/// and a 16550 console routine work. The registers are RBR/THR, IER, IIR, FCR,
/// LCR, MCR, LSR, MSR and SCR, as in [HarborUart]. The divisor latch reads
/// and writes but sets no baud rate. LSR has DR, THRE and TEMT. FCR is
/// accepted, and only its enable bit shows in IIR. Each direction has a
/// 16 entry FIFO in the system clock domain. The registers sit in a 0x1000
/// window, and [regShift] is 0 with an 8-bit bus or 2 with a bus of 32 bits or
/// more, as for [HarborUart].
///
/// The USER0 data register has 10 bits, LSB first. The device loads it at the
/// rising TCK edge in Capture-DR. The load sets bit 0
/// with 1 when the device has a byte, bits 1 to 8 with that byte and bit 9
/// with 1 when the device can accept a byte. Update-DR takes the byte out of
/// the device FIFO if captured bit 0 was 1. It puts the shifted bits 1 to 8
/// in the receive FIFO if shifted bit 0 is 1 and captured bit 9 was 1. One
/// 10-bit scan thus moves one byte each way, and no byte is lost or doubled.
/// A scan with another length changes nothing.
///
/// With no USER0 scan for [hostTimeoutCycles] system clock cycles, the host
/// counts as absent. The device then drops TX bytes as the bus writes them, so
/// THRE and TEMT stay set and a console never stalls. The next scan that
/// commits marks the host present. MSR bit 5 (DSR) reads 1 while the host is
/// present.
///
/// The JTAG side takes the events of a shared `JtagCycloneFrontEnd` on the
/// `fe_*` ports, and `jtag_tdo` goes to the atom through
/// `connectCycloneJtag`. The system clock must be at least
/// 48 MHz. Only Cyclone IV has the atom, so other vendors refuse when the SoC
/// writes the constraints.
class HarborJtagUart extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborInputClockConsumer,
        HarborPinConstraintProvider {
  final int? busDataWidth;
  final int baseAddress;
  int clockFrequency;

  /// Register stride as a power of two: 0 for byte registers, 2 for word
  /// registers.
  final int regShift;

  /// Cycles without a USER0 scan after which the host counts as absent.
  final int hostTimeoutCycles;

  /// The clock rate that the device tree reports when no rate is known. A
  /// driver divides by it, and the rate has no other use.
  static const nominalClockHz = 1843200;

  /// Interrupt output.
  Logic get interrupt => output('interrupt');

  /// Serial data for the USER0 register.
  Logic get tdo => output('jtag_tdo');

  /// Bus slave port.
  late final BusSlavePort bus;

  static int _timeoutCycles(int? cycles, int clockHz) {
    final n = cycles ?? (clockHz > 0 ? clockHz ~/ 10 : 0);
    if (n < 1) {
      throw ArgumentError('Give hostTimeoutCycles or a clockFrequency.');
    }
    return n;
  }

  static String _definitionName({
    required HarborFabricKind kind,
    required int addressWidth,
    required int dataWidth,
    required bool cross,
    required int regShift,
    required int hostTimeout,
  }) {
    if (regShift != 0 && regShift != 2) {
      throw ArgumentError.value(
        regShift,
        'regShift',
        'must be 0 (byte registers) or 2 (32-bit word registers)',
      );
    }
    if (regShift == 0 && dataWidth != 8) {
      throw ArgumentError.value(
        dataWidth,
        'busDataWidth',
        'must be 8 when regShift is 0, use regShift 2 on a wider bus',
      );
    }
    if (regShift == 2 && dataWidth < 32) {
      throw ArgumentError.value(
        dataWidth,
        'busDataWidth',
        'must be 32 or more when regShift is 2',
      );
    }
    // Without byte strobes on a read, only AXI4 keeps RBR and IIR apart.
    if (regShift == 2 && dataWidth > 64 && kind != HarborFabricKind.axi4) {
      throw ArgumentError.value(
        dataWidth,
        'busDataWidth',
        'must be 64 or less when regShift is 2, except on AXI4',
      );
    }
    return harborStableDefinitionName('HarborJtagUart', [
      ...BusSlavePort.definitionNameParts(
        kind: kind,
        addressWidth: addressWidth,
        dataWidth: dataWidth,
        cross: cross,
      ),
      if (regShift != 0) 's$regShift',
      'h$hostTimeout',
    ]);
  }

  HarborJtagUart({
    required this.baseAddress,
    this.clockFrequency = 0,
    int? busAddressWidth,
    this.busDataWidth,
    this.regShift = 0,
    int? hostTimeoutCycles,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : hostTimeoutCycles = _timeoutCycles(hostTimeoutCycles, clockFrequency),
       super(
         _definitionName(
           kind: fabricKind,
           addressWidth: busAddressWidth ?? 12,
           dataWidth: busDataWidth ?? 8,
           cross: crossFabricClock,
           regShift: regShift,
           hostTimeout: _timeoutCycles(hostTimeoutCycles, clockFrequency),
         ),
         name: name ?? 'jtag_uart',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('fe_rise', PortDirection.input);
    createPort('fe_state', PortDirection.input, width: 4);
    createPort('fe_tms', PortDirection.input);
    createPort('fe_tdi', PortDirection.input);
    createPort('fe_shift', PortDirection.input);
    createPort('fe_usr1', PortDirection.input);
    addOutput('jtag_tdo');
    addOutput('interrupt');

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: busAddressWidth ?? 12,
      dataWidth: busDataWidth ?? 8,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );

    final clk = input('clk');
    final reset = bus.reset;
    final regs = harborJtagUartRegisters(
      regShift: regShift,
    ).build(bus, clk, reset);
    final fifoOn = regs.field('FCR.FIFOEN');

    // Pointers carry one extra bit, so the difference is the level. A THR
    // write lands in THR DATA and enters the FIFO one cycle later.
    final txWr = Logic(name: 'tx_wr_ptr', width: 5);
    final txRd = Logic(name: 'tx_rd_ptr', width: 5);
    final rxWr = Logic(name: 'rx_wr_ptr', width: 5);
    final rxRd = Logic(name: 'rx_rd_ptr', width: 5);
    final thrData = regs.field('THR.DATA');
    final thrValid = Logic(name: 'thr_valid');
    final threPend = Logic(name: 'thre_pend');
    final txEmptyQ = Logic(name: 'tx_empty_q');
    final irqQ = Logic(name: 'irq_q');

    // Counts system clock cycles since the last commit and stops at the
    // timeout, which means that the host is absent.
    final timeoutW = this.hostTimeoutCycles.bitLength;
    final hostTimer = Logic(name: 'host_timer', width: timeoutW);
    final hostPresent = hostTimer
        .neq(Const(this.hostTimeoutCycles, width: timeoutW))
        .named('host_present');

    final txLevel = (txWr - txRd).named('tx_level');
    final rxLevel = (rxWr - rxRd).named('rx_level');
    final txHasByte = txLevel.or().named('tx_has_byte');
    final rxHasData = rxLevel.or().named('rx_has_data');
    final rxFull = rxLevel[4].named('rx_full');
    final txEmpty = (~txHasByte & ~thrValid).named('tx_empty');
    final txPush = (thrValid & ~txLevel[4] & hostPresent).named('tx_push');

    // JTAG side. A pulse of `fe_rise` is one TCK rising edge, and `fe_state`
    // is the TAP state at that edge.
    final feRise = input('fe_rise');
    final feState = input('fe_state');
    final feUsr1 = input('fe_usr1');
    final sr = Logic(name: 'jtag_sr', width: 10);
    final shCount = Logic(name: 'jtag_sh_count', width: 4);
    final shiftSeen = Logic(name: 'jtag_shift_seen');
    final capHas = Logic(name: 'jtag_cap_has');
    final capCan = Logic(name: 'jtag_cap_can');
    Logic at(int s) => feState.eq(Const(s, width: 4));
    final inCapture = (feRise & at(jtagTapCapDr)).named('jtag_capture');
    final inShift = (feRise & at(jtagTapShDr)).named('jtag_shift');
    final inUpdate =
        (feRise & (at(jtagTapEx1Dr) | at(jtagTapEx2Dr)) & input('fe_tms'))
            .named('jtag_update');
    // A scan counts when it shifted 10 bits in a user register that is not
    // USER1. The shift level is read over the whole scan, because it can
    // change at the TCK edge that ends the scan.
    final commit =
        (inUpdate & shCount.eq(Const(10, width: 4)) & shiftSeen & ~feUsr1)
            .named('jtag_commit');
    final popTx = (commit & capHas).named('jtag_pop_tx');
    final dropTx = (~hostPresent & txHasByte & ~commit).named('jtag_drop_tx');
    final pushRx = (commit & sr[0] & capCan & ~rxFull).named('jtag_push_rx');

    final txRam = HarborFifoRam(
      name: 'tx_fifo_ram',
      clk: clk,
      wrEn: txPush,
      wrAddr: txWr.getRange(0, 4),
      wrData: thrData,
      rdAddr: txRd.getRange(0, 4),
      depth: 16,
      zeroInit: true,
    );
    final rxRam = HarborFifoRam(
      name: 'rx_fifo_ram',
      clk: clk,
      wrEn: pushRx,
      wrAddr: rxWr.getRange(0, 4),
      wrData: sr.getRange(1, 9),
      rdAddr: rxRd.getRange(0, 4),
      depth: 16,
      zeroInit: true,
    );

    regs.live('LSR.DR') <= rxHasData;
    regs.live('LSR.THRE') <= txEmpty;
    regs.live('LSR.TEMT') <= txEmpty;

    final lineIir = Logic(name: 'computed_iir', width: 8);
    final rxInt = regs.field('IER.ERBFI') & rxHasData;
    final etbei = regs.field('IER.ETBEI');
    final threInt = etbei & threPend;
    Combinational([
      If.block([
        Iff(rxInt, [lineIir < Const(0x04, width: 8)]),
        ElseIf(threInt, [lineIir < Const(0x02, width: 8)]),
        Else([lineIir < Const(0x01, width: 8)]),
      ]),
    ]);
    final iid = lineIir.getRange(0, 4);
    regs.live('IIR.IID') <= iid;
    regs.live('IIR.FIFOS') <= fifoOn.replicate(2);
    regs.live('RBR.DATA') <= rxRam.rdData;
    regs.live('MSR.CTS') <= Const(1);
    regs.live('MSR.DSR') <= hostPresent;
    regs.live('MSR.DCD') <= Const(1);
    regs.checkDriven();
    interrupt <= irqQ;

    final rbrRead = regs.readStrobe('RBR').named('rbr_read');
    final ierIn = regs.writeRaw('IER');

    Sequential(
      clk,
      reset: reset,
      resetValues: {
        txEmptyQ: Const(1),
        hostTimer: Const(this.hostTimeoutCycles, width: timeoutW),
      },
      [
        irqQ < (rxInt | threInt),

        thrValid < Const(0),
        If(txPush, then: [txWr < (txWr + Const(1, width: 5))]),
        If(popTx | dropTx, then: [txRd < (txRd + Const(1, width: 5))]),
        If(pushRx, then: [rxWr < (rxWr + Const(1, width: 5))]),
        If(rbrRead & rxHasData, then: [rxRd < (rxRd + Const(1, width: 5))]),

        txEmptyQ < txEmpty,
        If(txEmpty & ~txEmptyQ, then: [threPend < Const(1)]),

        If(
          inCapture,
          then: [
            sr < [~rxFull, txRam.rdData, txHasByte].concat(),
            capHas < txHasByte,
            capCan < ~rxFull,
            shCount < Const(0, width: 4),
            shiftSeen < Const(0),
          ],
        ),
        If(
          inShift,
          then: [
            sr < [input('fe_tdi'), sr.getRange(1, 10)].concat(),
            If(
              shCount.neq(Const(15, width: 4)),
              then: [shCount < (shCount + Const(1, width: 4))],
            ),
            If(input('fe_shift'), then: [shiftSeen < Const(1)]),
          ],
        ),
        If(commit, then: [shCount < Const(0, width: 4)]),
        If(
          commit,
          then: [hostTimer < Const(0, width: timeoutW)],
          orElse: [
            If(
              hostPresent,
              then: [hostTimer < (hostTimer + Const(1, width: timeoutW))],
            ),
          ],
        ),

        If(
          regs.writeStrobe('THR'),
          then: [thrValid < Const(1), threPend < Const(0)],
        ),
        // Enabling THRE while the TX FIFO is empty raises the interrupt.
        If(
          regs.writeStrobe('IER') & ierIn[1] & ~etbei & txEmpty,
          then: [threPend < Const(1)],
        ),
        // An IIR read that reports THRE clears it.
        If(
          regs.readStrobe('IIR') & iid.eq(Const(2, width: 4)),
          then: [threPend < Const(0)],
        ),
      ],
    );

    output('jtag_tdo') <= sr[0];
  }

  /// Throws when a `fe_*` port has no driver, or when its only source is a
  /// port of [top]. A SoC makes such a port for an input that nothing drives.
  /// The device tree announces the UART, but it gets no bytes without the
  /// front end events.
  void checkFrontEnd({Module? top}) {
    for (final p in inputs.keys.where((k) => k.startsWith('fe_'))) {
      final src = input(p).srcConnection;
      if (src == null || (top != null && src.parentModule == top)) {
        throw StateError(
          '$name has no driver on $p. Connect the front end with '
          'connectCycloneJtag.',
        );
      }
    }
  }

  @override
  int get inputClockHz => clockFrequency;

  @override
  void provideInputClockHz(int hz) {
    if (clockFrequency == 0) clockFrequency = hz;
  }

  int get _reportedClockHz =>
      clockFrequency > 0 ? clockFrequency : nominalClockHz;

  @override
  List<String> pinConstraints(
    HarborFpgaTarget target,
    String? Function(String port) topPort,
    String instance,
  ) {
    if (target.vendor != HarborFpgaVendor.cyclone4) {
      throw UnsupportedError(
        'HarborJtagUart is Cyclone IV only for now. It needs the '
        'cycloneive_jtag atom.',
      );
    }
    return const [];
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['harbor,jtag-uart', 'ns16550a'],
    reg: BusAddressRange(baseAddress, 0x1000),
    properties: {
      'reg-shift': regShift,
      'reg-io-width': 1 << regShift,
      'clock-frequency': _reportedClockHz,
    },
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'RSCV0003',
    uid: 0,
    memory: [BusAddressRange(baseAddress, 0x1000)],
    properties: {
      'compatible': ['harbor,jtag-uart', 'ns16550a'],
      'reg-shift': regShift,
      'reg-io-width': 1 << regShift,
      'clock-frequency': _reportedClockHz,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'JTAGUART',
    groupName: 'UART',
    description: '16550-compatible console on the config JTAG',
    baseAddress: baseAddress,
    size: 0x1000,
    registers: harborJtagUartRegisters(regShift: regShift),
  );
}
