import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../clock/cdc.dart' show harborInterruptFlop;
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import 'i2c_arbiter.dart' show HarborI2cArbiter;
import 'pcie/device_table.dart';

/// I2C master controller (slave mode is not implemented: ADDR is reserved
/// for it and otherwise unused).
///
/// Register map (each register in its own 64-bit-aligned slot, so a 32-bit
/// access lands in the low word on both a 32-bit and a 64-bit fabric, and the
/// byte-address decode needs no high/low-half selection):
/// - 0x00: CTRL     (bit 0 enable, bit 1 interrupt enable). enable 0
///   stops the current command or abort, clears busy and releases SCL and
///   SDA. It does not set cmd_done or abort_done. A command does not
///   continue when enable goes back to 1.
/// - 0x08: STATUS   (bit 0 busy, bit 1 ack_received, bit 2 arb_lost,
///   bit 4 rx_ready, bit 5 cmd_done, bit 6 cmd_rejected, bit 7 abort_done,
///   bit 8 bus_stuck. Any write to the low byte clears cmd_done and
///   cmd_rejected. abort_done and bus_stuck are write-1-to-clear.
///   cmd_rejected is set when CMD is written while busy (ABORT excepted)
///   or while CTRL enable is 0, and that write is ignored. The interrupt
///   is interrupt enable and (cmd_done or abort_done).
///   ack_received is the 9th-bit ACK of the last byte sent, address byte
///   included, so a driver checks it right after a START|WRITE to tell an
///   address NACK from a real slave.
/// - 0x10: DATA     (write loads the TX byte, read returns the last RX byte)
/// - 0x18: ADDR     (reserved for slave mode, not used by the master)
/// - 0x20: PRESCALE (SCL timing. In input clock cycles, SCL low is
///   2 * (PRESCALE + 1) and SCL high is that plus 3, before any stretch.)
/// - 0x28: CMD      (write-only, write 1 to trigger). CMD bits are a
///   sequence run as one command, not independent triggers: START (or a
///   repeated START if a transaction is already open) runs first, then the
///   WRITE or READ byte, then STOP once the byte's ACK/NACK bit is done.
///   busy stays set for the whole sequence. A single-bit write (WRITE
///   alone, READ alone, STOP alone) still works the same, continuing a
///   transaction a previous command left open:
///   - bit 0: START
///   - bit 1: STOP
///   - bit 2: WRITE, send the byte in DATA
///   - bit 3: READ, receive a byte into DATA
///   - bit 4: NACK, read only. 0 sends ACK after the byte, 1 sends NACK
///   - bit 5: ABORT. Accepted while busy, and the other bits are ignored.
///     It stops the current command, drives SCL low and releases SDA.
///     Then it gives SCL pulses and reads SDA in each SCL high half. When
///     SDA reads high, it makes a STOP and reads both lines one quarter bit
///     later. A free bus ends the abort. A STOP that did not free SDA
///     counts as a pulse and the pulses continue. At the end busy clears
///     and abort_done sets. bus_stuck also sets if SDA reads low 9 times,
///     if SCL is low after the STOP, or if SCL stays low for 1024 quarter
///     bits (2.56 ms at 100 kHz, 640 us at 400 kHz, 256 us at 1 MHz). A
///     slave that stretches longer than that gives bus_stuck, and software
///     can abort again. The abort does not do arbitration. Do not use it
///     while a different master can use the bus.
///
/// With [arbitrated], the controller shares the bus through a
/// [HarborI2cArbiter]. It sets `i2c_request` from a START command until
/// its STOP ends, and while CTRL bit 2 (hold) is 1. A command does not
/// start until `i2c_grant` is high, and an ABORT also waits for it. Hold
/// keeps the bus between two transactions, for example a mux select and
/// the transfer after it.
/// STATUS bit 9 (grant_wait) is request without grant, and bit 10
/// (granted) is request with grant. 0x30 ARB_STATUS (read only) is the
/// `arb_status` input, the status word of the arbiter. Without
/// [arbitrated] these bits read 0 and the grant is always on.
///
/// Supports standard (100 kHz), fast (400 kHz), and fast-plus (1 MHz).
class HarborI2cController extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborInputClockConsumer,
        HarborDeviceTableProvider {
  /// Base address in the SoC memory map.
  final int baseAddress;

  /// Controller input clock in Hz (the system clock the PRESCALE register
  /// divides). Emitted as `harbor,input-clock-hz`, NOT `clock-frequency`: on an
  /// I2C node the standard binding gives `clock-frequency` the SCL bus rate, so
  /// overloading it would make a driver clock the bus at the system rate.
  /// 0 leaves the property out.
  int clockFrequency;

  /// Wishbone slave address width. Defaults to 12 (the 0x1000 window).
  final int busAddressWidth;

  /// Wishbone slave data width. Must match the SoC fabric (e.g. 64 on an RV64
  /// SoC). The register file itself is 32-bit; wider buses zero-extend reads.
  final int busDataWidth;

  /// Bus slave port.
  late final BusSlavePort bus;

  /// Interrupt output.
  Logic get interrupt => output('interrupt');

  /// The bus is shared through a [HarborI2cArbiter].
  final bool arbitrated;

  /// Device tree nodes on the bus, such as a mux and its channels.
  List<HarborDeviceTreeChild> children;

  /// SCL rate in Hz of the devices in [children]. ACPI writes it as the
  /// connection speed of each device.
  final int busFrequency;

  static const arbStatusOffset = 0x30;

  HarborI2cController({
    required this.baseAddress,
    this.clockFrequency = 0,
    this.busFrequency = 100000,
    this.busAddressWidth = 12,
    this.busDataWidth = 32,
    this.arbitrated = false,
    this.children = const [],
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborI2cController', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: busAddressWidth,
             dataWidth: busDataWidth,
             cross: crossFabricClock,
           ),
           if (arbitrated) 'arb',
         ]),
         name: name ?? 'i2c',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);

    // I2C pins (directly exposed, directly active or active-low variants)
    createPort('scl_in', PortDirection.input);
    addOutput('scl_out');
    addOutput('scl_oe'); // output enable (active high)
    createPort('sda_in', PortDirection.input);
    addOutput('sda_out');
    addOutput('sda_oe');
    addOutput('interrupt');
    if (arbitrated) {
      createPort('i2c_grant', PortDirection.input);
      createPort('arb_status', PortDirection.input, width: 16);
      addOutput('i2c_request');
    }

    // Bus read-data width. The register file is 32-bit; a wider fabric sees the
    // registers zero-extended into the low word.
    final dw = busDataWidth;

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: busAddressWidth,
      dataWidth: dw,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );

    final clk = input('clk');
    final reset = bus.reset;
    final sclOut = output('scl_out');
    final sclOe = output('scl_oe');
    final sdaOut = output('sda_out');
    final sdaOe = output('sda_oe');
    // Raw pad inputs. Asynchronous relative to clk (the RTC and the
    // monitor can both change the shared bus on their own clock), so
    // nothing but the synchronizer below reads these directly.
    final sclIn = input('scl_in');
    final sdaIn = input('sda_in');

    // Registers
    final enable = Logic(name: 'enable');
    final irqEn = Logic(name: 'irq_en');
    final prescale = Logic(name: 'prescale', width: 16);
    final txData = Logic(name: 'tx_data', width: 8);
    final rxData = Logic(name: 'rx_data', width: 8);
    final slaveAddr = Logic(name: 'slave_addr', width: 7);
    final shiftReg = Logic(name: 'shift_reg', width: 8);
    final bitCount = Logic(name: 'bit_count', width: 4);
    final divCount = Logic(name: 'div_count', width: 16);

    // Status
    final busy = Logic(name: 'busy');
    final ackReceived = Logic(name: 'ack_received');
    final arbLost = Logic(name: 'arb_lost');
    final rxReady = Logic(name: 'rx_ready');
    final cmdDone = Logic(name: 'cmd_done');

    // I2C state. i2cState picks the condition the engine is generating.
    // subPhase walks its four quarter-bit steps (set up SDA, release SCL
    // and wait for it to read high, sample, drive SCL low again).
    final i2cState = Logic(name: 'i2c_state', width: 4);
    final subPhase = Logic(name: 'sub_phase', width: 2);

    // Direction and per-byte options latched by the CMD write that starts
    // or continues the current byte, held for the whole byte.
    final readDir = Logic(name: 'read_dir');
    final nackBit = Logic(name: 'nack_bit');
    final stopPending = Logic(name: 'stop_pending');

    // Registered line drive. open-drain: asserted means drive SDA/SCL low,
    // deasserted means release it (an external pull-up reads it high).
    final sclOeReg = Logic(name: 'scl_oe_reg');
    final sdaOeReg = Logic(name: 'sda_oe_reg');

    // 2-flop synchronizers on the async pad inputs. sclInSync/sdaInSync,
    // not the raw pads, are what the bit engine reads everywhere below.
    final sclSync0 = Logic(name: 'scl_sync0');
    final sclInSync = Logic(name: 'scl_in_sync');
    final sdaSync0 = Logic(name: 'sda_sync0');
    final sdaInSync = Logic(name: 'sda_in_sync');

    // A CMD write while busy, or before enable, is rejected rather than
    // disturbing an in-flight sequence or sticking busy forever.
    final cmdRejected = Logic(name: 'cmd_rejected');

    final abortDone = Logic(name: 'abort_done');
    final busStuck = Logic(name: 'bus_stuck');
    final abortPulses = Logic(name: 'abort_pulses', width: 4);
    final abortStretch = Logic(name: 'abort_stretch', width: 10);
    final abortSclLow = Logic(name: 'abort_scl_low');
    final abortSettle = Logic(name: 'abort_settle', width: 2);

    // A transaction is open from its START command to the end of its STOP.
    final hold = Logic(name: 'hold');
    final txnOpen = Logic(name: 'txn_open');
    List<Conditional> arb(List<Conditional> c) => arbitrated ? c : const [];
    final request = arbitrated
        ? (busy | txnOpen | hold).named('request')
        : null;
    final grant = arbitrated ? input('i2c_grant') : null;
    if (request != null) output('i2c_request') <= request;

    const stIdle = 0;
    const stStart = 1;
    const stData = 2;
    const stAck = 3;
    const stStop = 4;
    const stAbort = 5;
    const stAbortStop = 6;
    const stAbortCheck = 7;

    sclOut <= Const(0);
    sdaOut <= Const(0);
    sclOe <= sclOeReg;
    sdaOe <= sdaOeReg;

    interrupt <=
        harborInterruptFlop(
          clk,
          reset,
          irqEn & (cmdDone | abortDone),
          cross: crossFabricClock,
        );

    // Runs on a quarter-bit tick (every PRESCALE cycles), running [actions]
    // and reloading the divider.
    Conditional onTick(List<Conditional> actions) => If(
      divCount.eq(Const(0, width: 16)),
      then: [...actions, divCount < prescale],
      orElse: [divCount < (divCount - Const(1, width: 16))],
    );

    // First of a bit's two low quarters: drives SCL low every cycle (so
    // it takes effect at once, even if the previous bit left SCL
    // released). SDA keeps its value for this quarter, which is the data
    // hold after the SCL fall. Low lasts 2 x (PRESCALE + 1) cycles, with no
    // dependence on the bus.
    List<Conditional> lowQuarter(int next) => [
      sclOeReg < Const(1),
      If(
        divCount.eq(Const(0, width: 16)),
        then: [subPhase < Const(next, width: 2), divCount < prescale],
        orElse: [divCount < (divCount - Const(1, width: 16))],
      ),
    ];

    // Second low quarter: applies [setup] (the next SDA value) on its first
    // cycle, PRESCALE + 1 cycles after SCL reads low on the pin.
    List<Conditional> setupQuarter(List<Conditional> setup, int next) => [
      If(divCount.eq(prescale), then: setup),
      onTick([subPhase < Const(next, width: 2)]),
    ];

    // Releases SCL and waits for it to read high before moving to
    // [next]. A slave holding SCL low (clock stretching) pins subPhase
    // here: the divider does not advance until sclInSync reads 1, so the
    // wait can take any number of cycles beyond the synchronizer's fixed
    // 2-cycle latency.
    List<Conditional> waitSclHigh(int next) => [
      sclOeReg < Const(0),
      If(
        sclInSync,
        then: [
          If(
            divCount.eq(Const(0, width: 16)),
            then: [subPhase < Const(next, width: 2), divCount < prescale],
            orElse: [divCount < (divCount - Const(1, width: 16))],
          ),
        ],
        orElse: [divCount < prescale],
      ),
    ];

    List<Conditional> abortEnd({required bool stuck}) => [
      busy < Const(0),
      abortDone < Const(1),
      busStuck < Const(stuck ? 1 : 0),
      i2cState < Const(stIdle, width: 4),
      subPhase < Const(0, width: 2),
      sclOeReg < Const(0),
      sdaOeReg < Const(0),
      ...arb([txnOpen < Const(0)]),
    ];

    // Same as [waitSclHigh], but a stretch longer than 1024 quarter bits
    // ends the abort with bus_stuck. The divider reloads on the first high
    // cycle so the high time stays a full quarter.
    List<Conditional> abortWaitSclHigh(int next) => [
      sclOeReg < Const(0),
      If(
        sclInSync,
        then: [
          If(
            abortSclLow,
            then: [
              abortSclLow < Const(0),
              abortStretch < Const(0, width: 10),
              divCount < prescale,
            ],
            orElse: [
              If(
                divCount.eq(Const(0, width: 16)),
                then: [subPhase < Const(next, width: 2), divCount < prescale],
                orElse: [divCount < (divCount - Const(1, width: 16))],
              ),
            ],
          ),
        ],
        orElse: [
          abortSclLow < Const(1),
          If(
            divCount.eq(Const(0, width: 16)),
            then: [
              divCount < prescale,
              abortStretch < (abortStretch + Const(1, width: 10)),
              If(
                abortStretch.eq(Const(1023, width: 10)),
                then: abortEnd(stuck: true),
              ),
            ],
            orElse: [divCount < (divCount - Const(1, width: 16))],
          ),
        ],
      ),
    ];

    // SDA read low during an abort. The 9th time ends it with bus_stuck,
    // otherwise [next] gives one more pulse.
    List<Conditional> abortLowSample(List<Conditional> next) => [
      If(
        abortPulses.eq(Const(8, width: 4)),
        then: abortEnd(stuck: true),
        orElse: [abortPulses < (abortPulses + Const(1, width: 4)), ...next],
      ),
    ];

    var status =
        busy.zeroExtend(dw) |
        (ackReceived.zeroExtend(dw) << Const(1, width: dw)) |
        (arbLost.zeroExtend(dw) << Const(2, width: dw)) |
        (rxReady.zeroExtend(dw) << Const(4, width: dw)) |
        (cmdDone.zeroExtend(dw) << Const(5, width: dw)) |
        (cmdRejected.zeroExtend(dw) << Const(6, width: dw)) |
        (abortDone.zeroExtend(dw) << Const(7, width: dw)) |
        (busStuck.zeroExtend(dw) << Const(8, width: dw));
    if (request != null && grant != null) {
      status =
          status |
          ((request & ~grant).zeroExtend(dw) << Const(9, width: dw)) |
          ((request & grant).zeroExtend(dw) << Const(10, width: dw));
    }

    Sequential(clk, [
      If(
        reset,
        then: [
          enable < Const(0),
          irqEn < Const(0),
          // Default ~104 kHz at a 10 MHz input clock: PRESCALE = 24 per
          // the class doc formula (SCL period = 4 x PRESCALE cycles).
          prescale < Const(24, width: 16),
          txData < Const(0, width: 8),
          rxData < Const(0, width: 8),
          slaveAddr < Const(0, width: 7),
          shiftReg < Const(0xFF, width: 8),
          bitCount < Const(0, width: 4),
          divCount < Const(0, width: 16),
          busy < Const(0),
          ackReceived < Const(0),
          arbLost < Const(0),
          rxReady < Const(0),
          cmdDone < Const(0),
          cmdRejected < Const(0),
          abortDone < Const(0),
          busStuck < Const(0),
          abortPulses < Const(0, width: 4),
          abortStretch < Const(0, width: 10),
          abortSclLow < Const(0),
          abortSettle < Const(0, width: 2),
          i2cState < Const(stIdle, width: 4),
          subPhase < Const(0, width: 2),
          readDir < Const(0),
          nackBit < Const(0),
          stopPending < Const(0),
          sclOeReg < Const(0),
          sdaOeReg < Const(0),
          sclSync0 < Const(1),
          sclInSync < Const(1),
          sdaSync0 < Const(1),
          sdaInSync < Const(1),
          ...arb([hold < Const(0), txnOpen < Const(0)]),
          bus.ack < Const(0),
          bus.dataOut < Const(0, width: dw),
        ],
        orElse: [
          bus.ack < Const(0),
          bus.dataOut < Const(0, width: dw),

          // 2-flop synchronizer on the async pad inputs, sampled every
          // cycle regardless of state. sclInSync/sdaInSync lag the pads
          // by exactly 2 clk cycles.
          sclSync0 < sclIn,
          sclInSync < sclSync0,
          sdaSync0 < sdaIn,
          sdaInSync < sdaSync0,

          // I2C bit engine: steps the current START/STOP condition or data
          // byte one quarter-bit at a time. A CMD write (below) picks the
          // state and loads shiftReg/readDir/nackBit/stopPending for it.
          If(
            grant == null ? busy & enable : busy & enable & grant,
            then: [
              Case(i2cState, [
                CaseItem(Const(stIdle, width: 4), []),

                // Drive (or repeated-drive) a START condition: release SDA
                // and SCL, wait for SCL to read high, pull SDA low while
                // SCL is high (the START edge), then drive SCL low to
                // begin the first bit. Works for an initial START (SCL and
                // SDA already released) and a repeated START (SCL was held
                // low by the previous byte's ACK) alike.
                CaseItem(Const(stStart, width: 4), [
                  Case(subPhase, [
                    CaseItem(Const(0, width: 2), [
                      onTick([
                        sdaOeReg < Const(0),
                        sclOeReg < Const(0),
                        subPhase < Const(1, width: 2),
                      ]),
                    ]),
                    CaseItem(Const(1, width: 2), waitSclHigh(2)),
                    CaseItem(Const(2, width: 2), [
                      onTick([
                        sdaOeReg < Const(1),
                        subPhase < Const(3, width: 2),
                      ]),
                    ]),
                    CaseItem(Const(3, width: 2), [
                      onTick([
                        sclOeReg < Const(1),
                        i2cState < Const(stData, width: 4),
                        subPhase < Const(0, width: 2),
                      ]),
                    ]),
                  ]),
                ]),

                // Shift one data byte, MSB first, as 4 quarter-bit steps:
                // two low (SDA changes only here, 2 x PRESCALE cycles of
                // low with no dependence on the bus), then release SCL
                // and wait for it to read high (where a slave stretching
                // the clock holds the master off), then a further
                // PRESCALE cycles of high before sampling. SCL period
                // works out to 4 x PRESCALE cycles, low = high = 2 x
                // PRESCALE, outside of a stretch. See the class doc.
                CaseItem(Const(stData, width: 4), [
                  Case(subPhase, [
                    CaseItem(Const(0, width: 2), lowQuarter(1)),
                    CaseItem(
                      Const(1, width: 2),
                      setupQuarter([
                        If(
                          readDir,
                          then: [sdaOeReg < Const(0)],
                          orElse: [sdaOeReg < ~shiftReg[7]],
                        ),
                      ], 2),
                    ),
                    CaseItem(Const(2, width: 2), waitSclHigh(3)),
                    CaseItem(Const(3, width: 2), [
                      onTick([
                        If(
                          readDir,
                          then: [
                            shiftReg <
                                (shiftReg << Const(1, width: 8)) |
                                    sdaInSync.zeroExtend(8),
                            bitCount < (bitCount + Const(1, width: 4)),
                            If(
                              bitCount.eq(Const(7, width: 4)),
                              then: [i2cState < Const(stAck, width: 4)],
                            ),
                            subPhase < Const(0, width: 2),
                          ],
                          // Arbitration loss: SDA was released expecting
                          // a 1 (another device, such as the RTC, may be
                          // driving the shared bus at the same time).
                          // Checked against the live sample, not a
                          // registered flag, so the abort below lands in
                          // the same cycle the mismatch is seen.
                          orElse: [
                            If(
                              shiftReg[7] & ~sdaInSync,
                              then: [
                                arbLost < Const(1),
                                ...arb([txnOpen < Const(0)]),
                                busy < Const(0),
                                cmdDone < Const(1),
                                i2cState < Const(stIdle, width: 4),
                                sclOeReg < Const(0),
                                sdaOeReg < Const(0),
                              ],
                              orElse: [
                                shiftReg < (shiftReg << Const(1, width: 8)),
                                bitCount < (bitCount + Const(1, width: 4)),
                                If(
                                  bitCount.eq(Const(7, width: 4)),
                                  then: [i2cState < Const(stAck, width: 4)],
                                ),
                                subPhase < Const(0, width: 2),
                              ],
                            ),
                          ],
                        ),
                      ]),
                    ]),
                  ]),
                ]),

                // The 9th bit: the master either reads the slave's ACK
                // (after a WRITE) or drives its own ACK/NACK (after a
                // READ, per nackBit, latched from CMD bit 4). Same 4
                // quarter-bit shape as a data bit.
                CaseItem(Const(stAck, width: 4), [
                  Case(subPhase, [
                    CaseItem(Const(0, width: 2), lowQuarter(1)),
                    CaseItem(
                      Const(1, width: 2),
                      setupQuarter([
                        If(
                          readDir,
                          then: [sdaOeReg < ~nackBit],
                          orElse: [sdaOeReg < Const(0)],
                        ),
                      ], 2),
                    ),
                    CaseItem(Const(2, width: 2), waitSclHigh(3)),
                    CaseItem(Const(3, width: 2), [
                      onTick([
                        If(~readDir, then: [ackReceived < ~sdaInSync]),
                        If(
                          readDir,
                          then: [rxData < shiftReg, rxReady < Const(1)],
                        ),
                        // Park SCL low between commands (not just at a
                        // STOP): leaves any later START/data/STOP driving
                        // SDA only after SCL is already low, never in
                        // the same cycle as releasing SCL.
                        sclOeReg < Const(1),
                        If(
                          stopPending,
                          then: [
                            i2cState < Const(stStop, width: 4),
                            subPhase < Const(0, width: 2),
                            stopPending < Const(0),
                          ],
                          orElse: [
                            busy < Const(0),
                            cmdDone < Const(1),
                            i2cState < Const(stIdle, width: 4),
                          ],
                        ),
                      ]),
                    ]),
                  ]),
                ]),

                // STOP: hold SDA for one low quarter, drive SDA low for the
                // next low quarter, release SCL and wait for it high, then
                // release SDA while SCL is still high (the STOP edge). Both
                // lines end up released, so the bus reads idle. A later
                // START waits two quarters before its SDA edge (tBUF).
                CaseItem(Const(stStop, width: 4), [
                  Case(subPhase, [
                    CaseItem(Const(0, width: 2), lowQuarter(1)),
                    CaseItem(
                      Const(1, width: 2),
                      setupQuarter([sdaOeReg < Const(1)], 2),
                    ),
                    CaseItem(Const(2, width: 2), waitSclHigh(3)),
                    CaseItem(Const(3, width: 2), [
                      onTick([
                        sdaOeReg < Const(0),
                        busy < Const(0),
                        cmdDone < Const(1),
                        i2cState < Const(stIdle, width: 4),
                        stopPending < Const(0),
                        ...arb([txnOpen < Const(0)]),
                      ]),
                    ]),
                  ]),
                ]),

                // Bus recovery. SCL goes low first, then SDA is released.
                // Each SCL pulse reads SDA in its high half, where a slave
                // keeps it stable. SDA high goes on to the STOP.
                CaseItem(Const(stAbort, width: 4), [
                  Case(subPhase, [
                    CaseItem(Const(0, width: 2), [
                      sclOeReg < Const(1),
                      onTick([
                        sdaOeReg < Const(0),
                        subPhase < Const(1, width: 2),
                      ]),
                    ]),
                    CaseItem(Const(1, width: 2), [
                      onTick([
                        abortSclLow < Const(1),
                        subPhase < Const(2, width: 2),
                      ]),
                    ]),
                    CaseItem(Const(2, width: 2), abortWaitSclHigh(3)),
                    CaseItem(Const(3, width: 2), [
                      onTick([
                        If(
                          sdaInSync,
                          then: [
                            i2cState < Const(stAbortStop, width: 4),
                            subPhase < Const(0, width: 2),
                          ],
                          orElse: abortLowSample([
                            subPhase < Const(0, width: 2),
                          ]),
                        ),
                      ]),
                    ]),
                  ]),
                ]),

                // The STOP of an abort. SCL is high on entry. SCL goes low,
                // then SDA goes low for a full quarter before SCL is
                // released, then SDA is released while SCL is high.
                CaseItem(Const(stAbortStop, width: 4), [
                  Case(subPhase, [
                    CaseItem(Const(0, width: 2), [
                      sclOeReg < Const(1),
                      onTick([subPhase < Const(1, width: 2)]),
                    ]),
                    CaseItem(Const(1, width: 2), [
                      sclOeReg < Const(1),
                      sdaOeReg < Const(1),
                      onTick([
                        abortSclLow < Const(1),
                        subPhase < Const(2, width: 2),
                      ]),
                    ]),
                    CaseItem(Const(2, width: 2), abortWaitSclHigh(3)),
                    CaseItem(Const(3, width: 2), [
                      onTick([
                        sdaOeReg < Const(0),
                        abortSettle < Const(2, width: 2),
                        i2cState < Const(stAbortCheck, width: 4),
                        subPhase < Const(0, width: 2),
                      ]),
                    ]),
                  ]),
                ]),

                // One quarter bit after the STOP, and never before the
                // released SDA has gone through the synchronizer, both
                // lines must read high.
                CaseItem(Const(stAbortCheck, width: 4), [
                  If(
                    abortSettle.neq(Const(0, width: 2)),
                    then: [abortSettle < (abortSettle - Const(1, width: 2))],
                  ),
                  If(
                    divCount.eq(Const(0, width: 16)) &
                        abortSettle.eq(Const(0, width: 2)),
                    then: [
                      divCount < prescale,
                      If(
                        sclInSync & sdaInSync,
                        then: abortEnd(stuck: false),
                        orElse: [
                          If(
                            ~sclInSync,
                            then: abortEnd(stuck: true),
                            orElse: abortLowSample([
                              i2cState < Const(stAbort, width: 4),
                              subPhase < Const(0, width: 2),
                            ]),
                          ),
                        ],
                      ),
                    ],
                    orElse: [
                      If(
                        divCount.neq(Const(0, width: 16)),
                        then: [divCount < (divCount - Const(1, width: 16))],
                      ),
                    ],
                  ),
                ]),
              ]),
            ],
            // Disabled: stop the command and release both lines.
            orElse: [
              If(
                ~enable,
                then: [
                  busy < Const(0),
                  i2cState < Const(stIdle, width: 4),
                  subPhase < Const(0, width: 2),
                  stopPending < Const(0),
                  sclOeReg < Const(0),
                  sdaOeReg < Const(0),
                  ...arb([txnOpen < Const(0)]),
                ],
              ),
            ],
          ),

          // Bus access
          If(
            bus.stb & ~bus.ack,
            then: [
              bus.ack < Const(1),

              // Registers sit 8 bytes apart (see the map above). Decode every
              // address bit of the 0x1000 window and ignore the bits above it,
              // so absolute and relative addresses both work. An unused offset
              // reads 0 and ignores writes.
              Case(bus.windowAddr(0x1000), [
                // 0x00: CTRL
                CaseItem(Const(0x00, width: 12), [
                  If(
                    bus.we & bus.selAny(0x00, 1),
                    then: [
                      enable < bus.dataIn[0],
                      irqEn < bus.dataIn[1],
                      ...arb([hold < bus.dataIn[2]]),
                    ],
                    orElse: [
                      if (arbitrated)
                        bus.dataOut <
                            enable.zeroExtend(dw) |
                                (irqEn.zeroExtend(dw) << Const(1, width: dw)) |
                                (hold.zeroExtend(dw) << Const(2, width: dw))
                      else
                        bus.dataOut <
                            enable.zeroExtend(dw) |
                                (irqEn.zeroExtend(dw) << Const(1, width: dw)),
                    ],
                  ),
                ]),
                if (arbitrated)
                  CaseItem(Const(arbStatusOffset, width: 12), [
                    If(
                      ~bus.we,
                      then: [bus.dataOut < input('arb_status').zeroExtend(dw)],
                    ),
                  ]),
                // 0x08: STATUS
                CaseItem(Const(0x08, width: 12), [
                  bus.dataOut < status,
                  // Any write that selects the low byte clears cmd_done and
                  // cmd_rejected, whatever the value. abort_done and
                  // bus_stuck are write-1-to-clear.
                  If(
                    bus.we,
                    then: [
                      If(
                        bus.selAny(0x08, 1),
                        then: [
                          cmdDone < Const(0),
                          cmdRejected < Const(0),
                          If(bus.dataIn[7], then: [abortDone < Const(0)]),
                        ],
                      ),
                      If(
                        bus.selAny(0x09, 1) & bus.dataIn[8],
                        then: [busStuck < Const(0)],
                      ),
                    ],
                  ),
                ]),
                // 0x10: DATA. A read pops the RX byte, so it only does that
                // when its own lane is selected.
                CaseItem(Const(0x10, width: 12), [
                  If(
                    bus.we,
                    then: [txData < bus.selMerge(txData, 0x10)],
                    orElse: [
                      bus.dataOut < rxData.zeroExtend(dw),
                      If(bus.selAny(0x10, 1), then: [rxReady < Const(0)]),
                    ],
                  ),
                ]),
                // 0x18: ADDR
                CaseItem(Const(0x18, width: 12), [
                  If(
                    bus.we,
                    then: [slaveAddr < bus.selMerge(slaveAddr, 0x18)],
                    orElse: [bus.dataOut < slaveAddr.zeroExtend(dw)],
                  ),
                ]),
                // 0x20: PRESCALE
                CaseItem(Const(0x20, width: 12), [
                  If(
                    bus.we,
                    then: [prescale < bus.selMerge(prescale, 0x20)],
                    orElse: [bus.dataOut < prescale.zeroExtend(dw)],
                  ),
                ]),
                // 0x28: CMD (write-only: trigger I2C operations). Bits
                // combine in one write, for example START with WRITE to
                // send an address byte. See the class doc for the map.
                CaseItem(Const(0x28, width: 12), [
                  If(
                    bus.we & bus.selAny(0x28, 1),
                    then: [
                      // A write while a sequence is in flight, or before
                      // the controller is enabled, is ignored outright
                      // rather than tearing a byte apart mid-flight or
                      // sticking busy forever with enable still 0. ABORT
                      // is the one command accepted while busy.
                      If(
                        ~enable | (busy & ~bus.dataIn[5]),
                        then: [cmdRejected < Const(1)],
                        orElse: [
                          If(
                            bus.dataIn[5],
                            then: [
                              busy < Const(1),
                              i2cState < Const(stAbort, width: 4),
                              subPhase < Const(0, width: 2),
                              divCount < prescale,
                              stopPending < Const(0),
                              abortDone < Const(0),
                              busStuck < Const(0),
                              abortPulses < Const(0, width: 4),
                              abortStretch < Const(0, width: 10),
                              abortSclLow < Const(0),
                            ],
                            orElse: [
                              If(
                                bus.dataIn[0],
                                then: [
                                  // START (or repeated START if already open).
                                  busy < Const(1),
                                  ...arb([txnOpen < Const(1)]),
                                  arbLost < Const(0),
                                  bitCount < Const(0, width: 4),
                                  subPhase < Const(0, width: 2),
                                  i2cState < Const(stStart, width: 4),
                                  readDir < bus.dataIn[3],
                                  nackBit < bus.dataIn[4],
                                  stopPending < bus.dataIn[1],
                                  If(
                                    bus.dataIn[3],
                                    then: [shiftReg < Const(0xFF, width: 8)],
                                    orElse: [shiftReg < txData],
                                  ),
                                ],
                                orElse: [
                                  If(
                                    bus.dataIn[3],
                                    then: [
                                      // READ byte, continuing an open
                                      // transaction.
                                      busy < Const(1),
                                      arbLost < Const(0),
                                      bitCount < Const(0, width: 4),
                                      subPhase < Const(0, width: 2),
                                      i2cState < Const(stData, width: 4),
                                      readDir < Const(1),
                                      nackBit < bus.dataIn[4],
                                      stopPending < bus.dataIn[1],
                                      shiftReg < Const(0xFF, width: 8),
                                    ],
                                    orElse: [
                                      If(
                                        bus.dataIn[2],
                                        then: [
                                          // WRITE byte, continuing an open
                                          // transaction.
                                          busy < Const(1),
                                          arbLost < Const(0),
                                          bitCount < Const(0, width: 4),
                                          subPhase < Const(0, width: 2),
                                          i2cState < Const(stData, width: 4),
                                          readDir < Const(0),
                                          shiftReg < txData,
                                          stopPending < bus.dataIn[1],
                                        ],
                                        orElse: [
                                          If(
                                            bus.dataIn[1],
                                            then: [
                                              // STOP alone, closing an open
                                              // transaction.
                                              busy < Const(1),
                                              subPhase < Const(0, width: 2),
                                              i2cState <
                                                  Const(stStop, width: 4),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                ]),
              ]),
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
  int get deviceTableType => HarborDeviceTable.fourccI2c;

  @override
  int get deviceTableParam => clockFrequency;

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['harbor,i2c', 'opencores,i2c-ocores'],
    reg: BusAddressRange(baseAddress, 0x1000),
    properties: {
      '#address-cells': 1,
      '#size-cells': 0,
      if (clockFrequency > 0) 'harbor,input-clock-hz': clockFrequency,
    },
    children: children,
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, 0x1000)],
    properties: {
      'compatible': ['harbor,i2c', 'opencores,i2c-ocores'],
      '#address-cells': 1,
      '#size-cells': 0,
      if (clockFrequency > 0) 'harbor,input-clock-hz': clockFrequency,
    },
    children: _acpiClients(children, const []),
  );

  /// The ACPI devices for the device tree [nodes] on the bus at [bus], a
  /// path from this controller. The children of a device are mux channels.
  /// Each channel gets `_ADR` set to its number, because the Linux mux core
  /// finds the channel device by `_ADR` under the mux device.
  List<HarborAcpiChild> _acpiClients(
    List<HarborDeviceTreeChild> nodes,
    List<String> bus,
  ) => [for (final node in nodes) _acpiClient(node, bus)];

  HarborAcpiChild _acpiClient(HarborDeviceTreeChild node, List<String> bus) {
    final reg = _acpiReg(node);
    final address = reg & 0x3ff;
    final name = 'I${_acpiHex(address, 3)}';
    return HarborAcpiChild(
      name: name,
      hid: 'PRP0001',
      i2c: HarborAcpiI2cSerialBus(
        address: address,
        speed: busFrequency,
        tenBit: reg & 0x80000000 != 0,
        source: bus,
      ),
      properties: _acpiProperties(node),
      children: [
        for (final channel in node.children)
          _acpiChannel(channel, [...bus, name]),
      ],
    );
  }

  HarborAcpiChild _acpiChannel(
    HarborDeviceTreeChild channel,
    List<String> mux,
  ) {
    final ch = _acpiReg(channel);
    if (ch > 0xff) throw ArgumentError.value(ch, channel.name, 'channel');
    final name = 'CH${_acpiHex(ch, 2)}';
    return HarborAcpiChild(
      name: name,
      adr: ch,
      properties: _acpiProperties(channel),
      children: _acpiClients(channel.children, [...mux, name]),
    );
  }

  static String _acpiHex(int v, int digits) =>
      v.toRadixString(16).toUpperCase().padLeft(digits, '0');

  static int _acpiReg(HarborDeviceTreeChild node) {
    final reg = node.properties['reg'];
    if (reg is List<int> && reg.isNotEmpty) return reg.first;
    throw ArgumentError.value(node.name, 'node', 'has no reg for ACPI');
  }

  /// The `_DSD` form of the properties of [node]. ACPI has no `reg` and
  /// no cell counts, and a property that is present reads as true.
  static Map<String, Object> _acpiProperties(HarborDeviceTreeChild node) => {
    for (final MapEntry(:key, :value) in node.properties.entries)
      if (key != 'reg' && !key.startsWith('#') && value != false)
        key: switch (value) {
          HarborDeviceTreeRef() || HarborDeviceTreeCells() =>
            throw ArgumentError.value(key, node.name, 'has no ACPI form'),
          _ => value,
        },
  };

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'I2C',
    groupName: 'I2C',
    description: 'I2C master/slave controller',
    baseAddress: baseAddress,
    size: 0x1000,
  );
}
