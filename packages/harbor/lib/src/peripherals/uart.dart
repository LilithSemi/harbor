import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../bus/port/reg_fifo.dart' show HarborFifoRam;
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import '../soc/target.dart';
import 'registers/uart_registers.dart';

/// 16550A-compatible UART peripheral.
///
/// Works with Linux `ns16550a` driver and U-Boot `ns16550` driver.
///
/// The UART follows the TI PC16550D data sheet. One bit lasts 16 times the
/// divisor in clocks, and the clock-frequency property gives the raw clock.
///
/// It has a 16-byte TX FIFO and
/// a 16-byte RX FIFO in distributed RAM. FCR bit 0 enables the FIFOs. With
/// the FIFOs off, each direction holds one byte, as in a 16450. A byte that
/// arrives when the RX FIFO is full is dropped and sets LSR OE. A THR write
/// when the TX FIFO is full is dropped. A frame with a low stop bit is
/// dropped, so LSR bits 7 and 4:2 always read 0. The UART has no modem pins.
/// Outside loopback, MSR reads CTS, DSR and DCD high. In loopback (MCR bit 4),
/// MSR follows MCR, the `tx` pin stays high and the transmitter output feeds
/// the receiver. The `rx` pin is ignored.
///
/// The 8-bit `debug` output comes from flops in the UART clock domain. The
/// sticky bits clear only on reset. The bits are:
/// - 0: the divisor is not zero
/// - 1: LCR bit 7 (DLAB)
/// - 2: sticky, a bus write in the window was accepted
/// - 3: sticky, a DLL or DLM write with DLAB set
/// - 4: sticky, a THR write
/// - 5: sticky, the transmitter started a frame
/// - 6: sticky, a bus read in the window was accepted
/// - 7: the `tx` pin
///
/// Register map (standard 16550), register index n:
/// - 0: RBR (read) / THR (write) / DLL (DLAB=1)
/// - 1: IER (DLAB=0) / DLM (DLAB=1)
/// - 2: IIR (read) / FCR (write)
/// - 3: LCR (bit 7 = DLAB)
/// - 4: MCR
/// - 5: LSR (read-only)
/// - 6: MSR (read-only)
/// - 7: SCR
///
/// The registers sit in a 0x1000 window. [regShift] sets their stride:
///
/// - 0: register n is the byte at offset n (8 bytes). On a bus wider than
///   8 bits the registers share words. A write selects its register through
///   one byte lane. A write whose lanes reach more than one writable register
///   changes nothing and ends with a bus error. A read returns the whole word
///   with each register in its lane, and the master takes the byte it wants.
///   A read whose lanes reach more than one of RBR, IIR and LSR in their
///   bank changes nothing and ends with a bus error.
/// - 2: register n is the 32-bit word at offset n * 4 (32 bytes). The value
///   is in bits 7:0 and bits 31:8 read 0. A write changes register n only
///   when byte lane 0 of that word is selected. The bus must be 32 bits or
///   wider, and 64 bits or less unless the fabric is AXI4, so a master that
///   does only word accesses reaches every register.
class HarborUart extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborSimModelProvider,
        HarborInputClockConsumer {
  final int? busDataWidth;
  final int baseAddress;
  int clockFrequency;

  /// Register stride as a power of two: 0 for byte registers, 2 for word
  /// registers.
  final int regShift;

  /// TX serial output.
  Logic get tx => output('tx');

  /// Interrupt output.
  Logic get interrupt => output('interrupt');

  /// Bus slave port.
  late final BusSlavePort bus;

  // A packed UART on a multi-byte bus fails multi-lane writes through ERR.
  static bool _useErr(int regShift, int dataWidth) =>
      regShift == 0 && dataWidth > 8;

  static String _definitionName({
    required HarborFabricKind kind,
    required int addressWidth,
    required int dataWidth,
    required bool cross,
    required int regShift,
  }) {
    if (regShift != 0 && regShift != 2) {
      throw ArgumentError.value(
        regShift,
        'regShift',
        'must be 0 (byte registers) or 2 (32-bit word registers)',
      );
    }
    // An AXI4-Lite read has no byte strobes, so it selects whole 32-bit
    // words. A read of one packed register would also read its neighbours,
    // and a read of IIR, LSR or RBR changes state.
    if (kind == HarborFabricKind.axi4 && regShift == 0 && dataWidth > 8) {
      throw ArgumentError.value(
        dataWidth,
        'busDataWidth',
        'must be 8 when regShift is 0 on AXI4, because an AXI4-Lite read '
            'selects every register in the word',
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
    return harborStableDefinitionName('HarborUart', [
      ...BusSlavePort.definitionNameParts(
        kind: kind,
        addressWidth: addressWidth,
        dataWidth: dataWidth,
        useErr: _useErr(regShift, dataWidth),
        cross: cross,
      ),
      if (regShift != 0) 's$regShift',
    ]);
  }

  HarborUart({
    required this.baseAddress,
    this.clockFrequency = 0,
    int? busAddressWidth,
    this.busDataWidth,
    this.regShift = 0,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : super(
         _definitionName(
           kind: fabricKind,
           addressWidth: busAddressWidth ?? 12,
           dataWidth: busDataWidth ?? 8,
           cross: crossFabricClock,
           regShift: regShift,
         ),
         name: name ?? 'uart',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('rx', PortDirection.input);
    addOutput('tx');
    addOutput('interrupt');
    addOutput('debug', width: 8);

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      // The full 0x1000 window, so no address in it aliases a register.
      addressWidth: busAddressWidth ?? 12,
      dataWidth: busDataWidth ?? 8,
      useErr: _useErr(regShift, busDataWidth ?? 8),
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );

    final clk = input('clk');
    final reset = bus.reset;
    final wide = regShift == 2;
    final regs = harborUartRegisters(
      regShift: regShift,
      dataWidth: busDataWidth ?? 8,
    ).build(bus, clk, reset);
    // The debug flops see every access in the register span. Address bits
    // above the window are ignored.
    final inWindow = bus.inSpan(wide ? 32 : 8, 0x1000).named('uart_in_window');
    final ack = bus.ack;
    final stb = bus.stb;
    final we = bus.we;

    // Registers
    final dll = regs.field('DLL.DIV');
    final dlm = regs.field('DLM.DIV');
    final dlab = regs.field('LCR.DLAB');
    final mcrLoop = regs.field('MCR.LOOP');

    // Status flops for the `debug` output.
    final dbgWrite = Logic(name: 'dbg_write');
    final dbgDivWrite = Logic(name: 'dbg_div_write');
    final dbgThrWrite = Logic(name: 'dbg_thr_write');
    final dbgTxStart = Logic(name: 'dbg_tx_start');
    final dbgRead = Logic(name: 'dbg_read');
    final fifoOn = regs.field('FCR.FIFOEN');

    // TX state. The TX FIFO holds 16 bytes in distributed RAM. A THR write
    // lands in THR DATA and enters the FIFO one cycle later.
    final txBusy = Logic(name: 'tx_busy');
    final txShift = Logic(name: 'tx_shift', width: 10);
    final txCount = Logic(name: 'tx_count', width: 4);
    final thrData = regs.field('THR.DATA');
    final thrValid = Logic(name: 'thr_valid');
    final txWr = Logic(name: 'tx_wr_ptr', width: 5);
    final txRd = Logic(name: 'tx_rd_ptr', width: 5);
    // The THRE interrupt is a latch: it sets when the TX FIFO empties and
    // clears on a THR write or on an IIR read that reports it.
    final threPend = Logic(name: 'thre_pend');
    final txEmptyQ = Logic(name: 'tx_empty_q');

    // RX state. The RX FIFO holds 16 bytes in distributed RAM. The pin is
    // asynchronous, so it passes through a two-flop synchronizer before the
    // sampler looks at it.
    final rxIn = input('rx');
    final rxSyncA = Logic(name: 'rx_sync_a');
    final rxSyncB = Logic(name: 'rx_sync_b');
    final txLine = Logic(name: 'tx_line');
    final rxBusy = Logic(name: 'rx_busy');
    final rxBits = Logic(name: 'rx_bits', width: 4);
    final rxPhase = Logic(name: 'rx_phase', width: 4);
    final rxSample = Logic(name: 'rx_sample');
    final rxShift = Logic(name: 'rx_shift', width: 8);
    final rxWr = Logic(name: 'rx_wr_ptr', width: 5);
    final rxRd = Logic(name: 'rx_rd_ptr', width: 5);
    final overrun = Logic(name: 'rx_overrun');
    final timeoutCount = Logic(name: 'rx_timeout_count', width: 6);
    final timeoutFlag = Logic(name: 'rx_timeout');

    // FIFO fill levels. Pointers carry one extra bit, so the difference is
    // the level. With FIFOs off the capacity is one byte.
    final txLevel = (txWr - txRd).named('tx_level');
    final rxLevel = (rxWr - rxRd).named('rx_level');
    Logic fullOf(Logic level) => level[4] | (~fifoOn & level.or());
    final txFull = fullOf(txLevel).named('tx_full');
    final rxFull = fullOf(rxLevel).named('rx_full');
    final rxHasData = rxLevel.or().named('rx_has_data');
    final txEmpty = (~txLevel.or() & ~thrValid).named('tx_empty');

    // A frame with a high stop bit ends in the RX FIFO. A frame that finds
    // the FIFO full is dropped and sets the overrun flag.
    final rxFrame =
        (rxBusy & rxSample & rxBits.gt(Const(8, width: 4)) & rxSyncB).named(
          'rx_frame',
        );
    // An RBR read in the same cycle frees the slot the frame needs.
    final rbrPop = Logic(name: 'rbr_pop');
    final rxPush = (rxFrame & (~rxFull | rbrPop)).named('rx_push');
    final txPush = (thrValid & ~txFull).named('tx_push');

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
      wrEn: rxPush,
      wrAddr: rxWr.getRange(0, 4),
      wrData: rxShift,
      rdAddr: rxRd.getRange(0, 4),
      depth: 16,
      zeroInit: true,
    );

    // Baud rate. As in a 16550, one bit lasts 16 divisor periods. The
    // baud tick runs at 16 times the bit rate, and txPhase counts it up to
    // the bit tick.
    final baudCount = Logic(name: 'baud_count', width: 16);
    final baudTick = Logic(name: 'baud_tick');
    final txPhase = Logic(name: 'tx_phase', width: 4);
    final divisor = [dlm, dll].concat();
    // A write of a divisor latch loads the counter, as in a PC16550D.
    Logic divisorLoad(Logic next) => mux<Logic>(
      next.eq(Const(0, width: 16)),
      Const(0, width: 16),
      next - Const(1, width: 16),
    );
    baudTick <=
        baudCount.eq(Const(0, width: 16)) & divisor.neq(Const(0, width: 16));
    final bitTick = (baudTick & txPhase.eq(Const(15, width: 4))).named(
      'bit_tick',
    );

    // LSR. Bit 7 stays 0 because a frame with a low stop bit is dropped, so
    // no byte in the FIFO carries an error. Bits 4:2 are 0 for the same
    // reason.
    regs.live('LSR.DR') <= rxHasData;
    regs.live('LSR.OE') <= overrun;
    regs.live('LSR.THRE') <= txEmpty;
    regs.live('LSR.TEMT') <= txEmpty & ~txBusy;

    // MSR. The UART has no modem pins, so CTS, DSR and DCD read high. In
    // loopback the upper nibble follows MCR. The delta bits stay 0.
    regs.live('MSR.CTS') <= mux(mcrLoop, regs.field('MCR.RTS'), Const(1));
    regs.live('MSR.DSR') <= mux(mcrLoop, regs.field('MCR.DTR'), Const(1));
    regs.live('MSR.RI') <= mux(mcrLoop, regs.field('MCR.OUT1'), Const(0));
    regs.live('MSR.DCD') <= mux(mcrLoop, regs.field('MCR.OUT2'), Const(1));

    // Interrupt sources, highest priority first.
    final rxTrigger = regs.field('FCR.TRIG').selectFrom(<Logic>[
      Const(1, width: 5),
      Const(4, width: 5),
      Const(8, width: 5),
      Const(14, width: 5),
    ]);
    final rxLevelHit = mux(fifoOn, rxLevel.gte(rxTrigger), rxHasData);
    final erbfi = regs.field('IER.ERBFI');
    final lineInt = regs.field('IER.ELSI') & overrun;
    final rxInt = erbfi & rxLevelHit;
    final timeoutInt = fifoOn & erbfi & timeoutFlag;
    final etbei = regs.field('IER.ETBEI');
    final threInt = etbei & threPend;
    final computedIir = Logic(name: 'computed_iir', width: 8);
    Combinational([
      If.block([
        Iff(lineInt, [computedIir < Const(0x06, width: 8)]),
        ElseIf(rxInt, [computedIir < Const(0x04, width: 8)]),
        ElseIf(timeoutInt, [computedIir < Const(0x0c, width: 8)]),
        ElseIf(threInt, [computedIir < Const(0x02, width: 8)]),
        Else([computedIir < Const(0x01, width: 8)]),
      ]),
    ]);
    final iid = computedIir.getRange(0, 4);
    regs.live('IIR.IID') <= iid;
    regs.live('IIR.FIFOS') <= fifoOn.replicate(2);
    regs.live('RBR.DATA') <= rxRam.rdData;
    regs.checkDriven();

    // The output comes from one flop, so it carries no glitch from the
    // interrupt logic.
    final irqQ = Logic(name: 'irq_q');
    interrupt <= irqQ;
    final irqNext = lineInt | rxInt | timeoutInt | threInt;

    // The middle of the start bit is 8 ticks after the edge, the middle of
    // every other bit 16 ticks after the one before.
    rxSample <=
        (rxBusy &
            baudTick &
            rxPhase.eq(
              mux<Logic>(
                rxBits.eq(Const(0, width: 4)),
                Const(7, width: 4),
                Const(15, width: 4),
              ),
            ));

    // Bus accesses that change state.
    final rbrRead = regs.readStrobe('RBR').named('rbr_read');
    rbrPop <= rbrRead & rxHasData;
    final thrWrite = regs.writeStrobe('THR');
    final dllWrite = regs.writeStrobe('DLL');
    final dlmWrite = regs.writeStrobe('DLM');
    final ierWrite = regs.writeStrobe('IER');
    final fcrWrite = regs.writeStrobe('FCR');
    final dllIn = regs.writeRaw('DLL').getRange(0, 8);
    final dlmIn = regs.writeRaw('DLM').getRange(0, 8);
    final ierIn = regs.writeRaw('IER');
    final fcrIn = regs.writeRaw('FCR');

    // Four character times in bit times: start, data, parity, stop.
    final timeoutLimit =
        ((Const(7, width: 6) +
                    regs.field('LCR.WLS').zeroExtend(6) +
                    regs.field('LCR.PEN').zeroExtend(6) +
                    regs.field('LCR.STB').zeroExtend(6)) <<
                Const(2, width: 6))
            .named('rx_timeout_limit');

    Sequential(clk, [
      If(
        reset,
        then: [
          dbgWrite < Const(0),
          dbgDivWrite < Const(0),
          dbgThrWrite < Const(0),
          dbgTxStart < Const(0),
          dbgRead < Const(0),
          txBusy < Const(0),
          txShift < Const(0x3FF, width: 10),
          txCount < Const(0, width: 4),
          thrValid < Const(0),
          txWr < Const(0, width: 5),
          txRd < Const(0, width: 5),
          threPend < Const(0),
          txEmptyQ < Const(1),
          irqQ < Const(0),
          rxWr < Const(0, width: 5),
          rxRd < Const(0, width: 5),
          overrun < Const(0),
          timeoutCount < Const(0, width: 6),
          timeoutFlag < Const(0),
          rxSyncA < Const(1), // idle-high line
          rxSyncB < Const(1),
          rxBusy < Const(0),
          rxBits < Const(0, width: 4),
          rxPhase < Const(0, width: 4),
          txPhase < Const(0, width: 4),
          rxShift < Const(0, width: 8),
          baudCount < Const(0, width: 16),
        ],
        orElse: [
          irqQ < irqNext,

          // Baud counter
          // The counter holds at 0 while the divisor is 0.
          If(
            baudCount.eq(Const(0, width: 16)),
            then: [
              If(
                divisor.neq(Const(0, width: 16)),
                then: [baudCount < (divisor - Const(1, width: 16))],
              ),
            ],
            orElse: [baudCount < (baudCount - Const(1, width: 16))],
          ),

          If(baudTick, then: [txPhase < (txPhase + Const(1, width: 4))]),

          // TX engine
          If(
            txBusy & bitTick,
            then: [
              txShift < (txShift >> Const(1, width: 10)),
              txCount < (txCount + Const(1, width: 4)),
              If(
                txCount.eq(Const(9, width: 4)),
                then: [txBusy < Const(0), txCount < Const(0, width: 4)],
              ),
            ],
          ),

          // THRE interrupt when the TX FIFO becomes empty.
          txEmptyQ < txEmpty,
          If(txEmpty & ~txEmptyQ, then: [threPend < Const(1)]),

          thrValid < Const(0),
          If(txPush, then: [txWr < (txWr + Const(1, width: 5))]),

          // Load from the TX FIFO when TX idle, on a baud tick. The baud
          // counter runs free, as in a 16550, so the start bit lasts exactly
          // 16 divisor periods and the receiver keeps its sample points.
          // Nothing loads while the divisor is 0.
          If(
            ~txBusy & txLevel.or() & baudTick,
            then: [
              txShift <
                  [
                    Const(1, width: 1),
                    txRam.rdData,
                    Const(0, width: 1),
                  ].concat(),
              txBusy < Const(1),
              txCount < Const(0, width: 4),
              txRd < (txRd + Const(1, width: 5)),
              txPhase < Const(0, width: 4),
            ],
          ),

          // RX engine: hunt for a start bit on the synchronized line, then
          // sample at the middle of each bit, 8 baud ticks after the start
          // edge and every 16 ticks after that (8N1, LSB first). The divisor
          // gate keeps the receiver idle until the UART is configured, the
          // same rule the transmitter follows.
          rxSyncA < mux(mcrLoop, txLine, rxIn),
          rxSyncB < rxSyncA,
          If(
            ~rxBusy,
            then: [
              If(
                ~rxSyncB & divisor.neq(Const(0, width: 16)),
                then: [
                  rxBusy < Const(1),
                  rxBits < Const(0, width: 4),
                  rxPhase < Const(0, width: 4),
                ],
              ),
            ],
            orElse: [
              If(
                rxSample,
                then: [
                  rxPhase < Const(0, width: 4),
                  If(
                    rxBits.eq(Const(0, width: 4)),
                    then: [
                      // Mid-start: still low means a real start bit, else a
                      // glitch, so re-arm the hunt.
                      If(
                        ~rxSyncB,
                        then: [rxBits < Const(1, width: 4)],
                        orElse: [rxBusy < Const(0)],
                      ),
                    ],
                    orElse: [
                      If(
                        rxBits.lte(Const(8, width: 4)),
                        then: [
                          // Data bits 1..8: insert at the top and shift down,
                          // so the first (LSB-first) bit ends at bit 0.
                          rxShift < [rxSyncB, rxShift.getRange(1, 8)].concat(),
                          rxBits < (rxBits + Const(1, width: 4)),
                        ],
                        orElse: [
                          // Stop position: a high line frames a valid byte,
                          // and rxFrame pushes it into the RX FIFO.
                          rxBusy < Const(0),
                        ],
                      ),
                    ],
                  ),
                ],
                orElse: [
                  If(
                    baudTick,
                    then: [rxPhase < (rxPhase + Const(1, width: 4))],
                  ),
                ],
              ),
            ],
          ),

          If(rxPush, then: [rxWr < (rxWr + Const(1, width: 5))]),
          If(rbrRead & rxHasData, then: [rxRd < (rxRd + Const(1, width: 5))]),

          // The timeout counts bit times from the last byte in or out of the
          // RX FIFO. It stops at four character times.
          If(
            rxPush | rbrRead | ~rxHasData,
            then: [timeoutCount < Const(0, width: 6), timeoutFlag < Const(0)],
            orElse: [
              If(
                bitTick & ~timeoutFlag,
                then: [
                  timeoutCount < (timeoutCount + Const(1, width: 6)),
                  If(
                    timeoutCount.eq(timeoutLimit - Const(1, width: 6)),
                    then: [timeoutFlag < Const(1)],
                  ),
                ],
              ),
            ],
          ),

          // Bus side effects. The block owns the ack, the read data and the
          // register flops.
          If(
            stb & ~ack,
            then: [
              If(inWindow & we, then: [dbgWrite < Const(1)]),
              If(inWindow & ~we, then: [dbgRead < Const(1)]),
            ],
          ),
          If(
            thrWrite,
            then: [
              dbgThrWrite < Const(1),
              thrValid < Const(1),
              threPend < Const(0),
            ],
          ),
          If(
            dllWrite,
            then: [
              dbgDivWrite < Const(1),
              baudCount < divisorLoad([dlm, dllIn].concat()),
            ],
          ),
          // Enabling THRE while the TX FIFO is empty raises the interrupt.
          If(
            ierWrite & ierIn[1] & ~etbei & txEmpty,
            then: [threPend < Const(1)],
          ),
          If(
            dlmWrite,
            then: [
              dbgDivWrite < Const(1),
              baudCount < divisorLoad([dlmIn, dll].concat()),
            ],
          ),
          // The reset bits do not stay set. A change of the enable bit clears
          // both FIFOs. The byte in the TX shift register still goes out.
          If(
            fcrWrite,
            then: [
              If(
                (fcrIn[0] & fcrIn[1]) | (fcrIn[0] ^ fifoOn),
                then: [
                  rxWr < Const(0, width: 5),
                  rxRd < Const(0, width: 5),
                  timeoutCount < Const(0, width: 6),
                  timeoutFlag < Const(0),
                ],
              ),
              If(
                (fcrIn[0] & fcrIn[2]) | (fcrIn[0] ^ fifoOn),
                then: [
                  txWr < Const(0, width: 5),
                  txRd < Const(0, width: 5),
                  thrValid < Const(0),
                ],
              ),
            ],
          ),
          // An IIR read that reports THRE clears it.
          If(
            regs.readStrobe('IIR') & iid.eq(Const(2, width: 4)),
            then: [threPend < Const(0)],
          ),
          // An LSR read clears the overrun flag.
          If(regs.readStrobe('LSR'), then: [overrun < Const(0)]),
          If(rxFrame & ~rxPush, then: [overrun < Const(1)]),
          If(txBusy, then: [dbgTxStart < Const(1)]),
        ],
      ),
    ]);

    // TX line: LSB of shift register when busy, else idle high. Loopback
    // holds the pin high and feeds the line to the receiver synchronizer.
    Combinational([
      If(txBusy, then: [txLine < txShift[0]], orElse: [txLine < Const(1)]),
    ]);
    tx <= txLine | mcrLoop;
    output('debug') <=
        [
          tx,
          dbgRead,
          dbgTxStart,
          dbgThrWrite,
          dbgDivWrite,
          dbgWrite,
          dlab,
          [dlm, dll].concat().or(),
        ].concat().named('debug_value');
  }

  /// A terminal on the TX line: decodes 8N1 serial and writes bytes to stdout.
  ///
  /// The divisor is a runtime register, so the bit period cannot be known when
  /// this is generated. The default assumes the firmware programs a divisor of
  /// `<this peripheral's clock>` / (16 * 115200) for 115200 baud; override with
  /// `--uart-cycles-per-bit=N`. A wrong value is reported as a framing error
  /// rather than printed as mojibake, so the failure names its own cause.
  ///
  /// The tick domain and the bit period BOTH come from
  /// [HarborSimModelContext.peripheralClockPort]. Taking them from different
  /// clocks is what made the first version print garbage: it ticked on the
  /// 100 MHz primary while sizing bits for a 50 MHz UART clock.
  @override
  List<HarborSimModel> simModels(HarborSimModelContext ctx) {
    final txPort = ctx.topPort('tx');
    // Not exposed at the top level, so nothing on the host can see it.
    if (txPort == null) return const [];
    // The harness level-gates every model on its clockPort, which only ticks
    // once per cycle for the FASTEST (primary) clock; a slower clockPort would
    // fire several times per cycle. So the sink ticks on the primary clock and
    // measures the bit period in PRIMARY ticks: it oversamples the tx line and
    // counts real time, which is correct whatever clock the UART sits on (the
    // firmware programs 115200 baud in real time regardless of its divisor).
    final cyclesPerBit = (ctx.clockHz / 115200).round().clamp(2, 1 << 30);
    final inst = '${name}_sink';
    return [
      HarborSimModel(
        className: 'UartSink',
        clockPort: ctx.primaryClockPort,
        header: _uartSinkHeader,
        declaration: 'static UartSink $inst($cyclesPerBit, "$name");',
        tick: '$inst.tick(top->$txPort);',
        cliOption:
            'else if (!strncmp(argv[a], "--uart-cycles-per-bit=", 22))\n'
            '      $inst.cycles_per_bit = atoi(argv[a] + 22);',
      ),
    ];
  }

  static const _uartSinkHeader = r"""
#pragma once
// Decodes 8N1 serial on a UART TX line and writes each byte to stdout.
//
// Samples at the middle of every bit: on the falling start edge it waits 1.5
// bit periods to land in the centre of bit 0, then one period per bit after
// that. The stop bit must read high; if it does not, the configured bit period
// disagrees with what the firmware programmed, which is reported rather than
// letting the output turn to garbage.
#include <cstdio>
#include <cstdint>

struct UartSink {
  const char* tag;
  int cycles_per_bit;
  int state = 0;   // 0 = idle, 1 = receiving
  int counter = 0;
  int bit_index = 0;
  uint8_t shifter = 0;
  int prev = 1;    // the line idles high
  long framing_errors = 0;

  UartSink(int cpb, const char* t) : tag(t), cycles_per_bit(cpb) {}

  void tick(int tx) {
    if (state == 0) {
      if (prev == 1 && tx == 0) {
        state = 1;
        // 1.5 bit periods lands in the middle of bit 0.
        counter = cycles_per_bit + cycles_per_bit / 2;
        bit_index = 0;
        shifter = 0;
      }
    } else if (--counter <= 0) {
      if (bit_index < 8) {
        shifter >>= 1;                       // LSB first
        if (tx) shifter |= 0x80;
        bit_index++;
        counter = cycles_per_bit;
      } else {
        if (tx) {
          fputc(shifter, stdout);
          fflush(stdout);
        } else if (++framing_errors <= 4) {
          fprintf(stderr,
                  "[%s] UART framing error: stop bit low. The bit period "
                  "(%d cycles) does not match the programmed divisor; set "
                  "--uart-cycles-per-bit=N\n",
                  tag, cycles_per_bit);
        }
        state = 0;
      }
    }
    prev = tx;
  }
};
""";

  @override
  int get inputClockHz => clockFrequency;

  @override
  void provideInputClockHz(int hz) {
    if (clockFrequency == 0) clockFrequency = hz;
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['ns16550a'],
    reg: BusAddressRange(baseAddress, 0x1000),
    properties: {
      'reg-shift': regShift,
      'reg-io-width': 1 << regShift,
      if (clockFrequency > 0) 'clock-frequency': clockFrequency,
    },
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'RSCV0003',
    uid: 0,
    memory: [BusAddressRange(baseAddress, 0x1000)],
    properties: {
      'compatible': ['ns16550a'],
      'reg-shift': regShift,
      'reg-io-width': 1 << regShift,
      if (clockFrequency > 0) 'clock-frequency': clockFrequency,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'UART',
    groupName: 'UART',
    description: '16550-compatible UART',
    baseAddress: baseAddress,
    size: 0x1000,
    registers: harborUartRegisters(
      regShift: regShift,
      dataWidth: busDataWidth ?? 8,
    ),
  );
}
