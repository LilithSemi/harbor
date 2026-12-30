import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../bus/port/reg_fifo.dart' show HarborFifoRam;
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import '../video/adv7511_initializer.dart' show HarborOpenDrainPad;
import 'registers/ps2_registers.dart';

/// PS/2 host for one keyboard or mouse port, compatible `harbor,ps2`.
///
/// The design follows the PS/2 wire protocol: the device makes the clock at
/// 10 kHz to 16.7 kHz, a frame has 11 bits with odd parity, and the host
/// starts a send with the request-to-send sequence. [harborPs2Registers]
/// gives the register map.
///
/// The CLK and DATA lines go through a 2-flop synchronizer and a glitch
/// filter of [filterNs]. A falling CLK edge reaches the frame engines
/// 3 + [filterCycles] clocks after the pin changes. The line drives come
/// from flops one clock after the engine state.
///
/// With [pads], the lines are the open drain inouts `ps2_clk` and
/// `ps2_data`. Without, each line has the ports `_in`, `_out` and `_oe`.
/// The line is 0 while `_oe` is 1, and `_out` is always 0.
///
/// The error counts are 16-bit outputs that stop at 0xffff. They clear only
/// on reset.
class HarborPs2 extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider {
  static const holdNs = 100000;
  static const requestDataNs = 5000;
  static const clockStartNs = 15000000;
  static const frameNs = 2000000;

  /// The shortest CLK half period of a device is 30 us. The cap keeps the
  /// filter delay far below it.
  static const maxFilterNs = 5000;
  static const minClockHz = 1000000;

  /// The error count outputs.
  static const countPorts = [
    'rx_overflows',
    'rx_parity_errors',
    'rx_frame_errors',
    'tx_naks',
    'tx_timeouts',
    'tx_rejects',
  ];

  final int baseAddress;
  final int clockFrequency;
  final int fifoDepth;
  final int filterNs;
  final bool pads;
  final int busDataWidth;

  late final BusSlavePort bus;

  Logic get interrupt => output('interrupt');

  /// Clocks of [ns] at [hz], rounded up.
  static int cyclesOf(int ns, int hz) => (ns * hz + 999999999) ~/ 1000000000;

  /// The glitch filter length in clocks, at least 1.
  int get filterCycles => _filterCycles(filterNs, clockFrequency);

  static int _filterCycles(int ns, int hz) {
    final c = cyclesOf(ns, hz);
    return c < 1 ? 1 : c;
  }

  /// The problems of a configuration, empty when it is good.
  static List<String> issues({
    required int clockHz,
    int fifoDepth = 16,
    int filterNs = 1000,
    int busDataWidth = 32,
  }) => [
    if (clockHz <= 0)
      'the clock rate is not known, and the timeouts need it'
    else if (clockHz < minClockHz)
      'the clock is $clockHz Hz, it must be $minClockHz Hz or more',
    if (fifoDepth < 2 || fifoDepth > 256 || fifoDepth & (fifoDepth - 1) != 0)
      'the FIFO depth is $fifoDepth, it must be a power of two from 2 to 256',
    if (filterNs < 0)
      'the filter is $filterNs ns, it must be 0 or more'
    else if (filterNs > maxFilterNs)
      'the filter is $filterNs ns, it must be $maxFilterNs ns or less, '
          'because the shortest CLK half period is 30 us',
    if (busDataWidth != 32 && busDataWidth != 64)
      'the bus is $busDataWidth bits, it must be 32 or 64',
  ];

  HarborPs2({
    required this.baseAddress,
    required this.clockFrequency,
    this.fifoDepth = 16,
    this.filterNs = 1000,
    this.pads = false,
    int busAddressWidth = 12,
    this.busDataWidth = 32,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborPs2', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: busAddressWidth,
             dataWidth: busDataWidth,
             cross: crossFabricClock,
           ),
           'q$fifoDepth',
           'f${_filterCycles(filterNs, clockFrequency)}',
           'hz$clockFrequency',
           if (pads) 'pads',
         ]),
         name: name ?? 'ps2',
       ) {
    final bad = issues(
      clockHz: clockFrequency,
      fifoDepth: fifoDepth,
      filterNs: filterNs,
      busDataWidth: busDataWidth,
    );
    if (bad.isNotEmpty) throw ArgumentError(bad.join('; '));

    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    if (pads) {
      createPort('ps2_clk', PortDirection.inOut);
      createPort('ps2_data', PortDirection.inOut);
    } else {
      for (final l in ['ps2_clk', 'ps2_data']) {
        createPort('${l}_in', PortDirection.input);
        addOutput('${l}_out');
        addOutput('${l}_oe');
      }
    }
    addOutput('interrupt');
    for (final p in countPorts) {
      addOutput(p, width: 16);
    }

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: busAddressWidth,
      dataWidth: busDataWidth,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );
    final clk = input('clk');
    final reset = bus.reset;
    Const k(int v, int w) => Const(v, width: w);

    final holdCycles = cyclesOf(holdNs, clockFrequency);
    final requestCycles = cyclesOf(requestDataNs, clockFrequency);
    final startCycles = cyclesOf(clockStartNs, clockFrequency);
    final frameCycles = cyclesOf(frameNs, clockFrequency);
    final tw = startCycles.bitLength;
    final rw = frameCycles.bitLength;

    // Events that set the w1c bits. The block gives a hardware set priority
    // over a clearing write in the same clock.
    final rxOvf = Logic(name: 'rx_ovf');
    final rxParErr = Logic(name: 'rx_par_err');
    final rxFrmErr = Logic(name: 'rx_frm_err');
    final txNak = Logic(name: 'tx_nak');
    final txTimeout = Logic(name: 'tx_timeout');
    final txReject = Logic(name: 'tx_reject');
    final txDone = Logic(name: 'tx_done');
    final regs = harborPs2Registers().build(
      bus,
      clk,
      reset,
      hwSet: {
        'STATUS.RXOVF': rxOvf,
        'STATUS.PARERR': rxParErr,
        'STATUS.FRMERR': rxFrmErr,
        'STATUS.TXNAK': txNak,
        'STATUS.TXTIMEOUT': txTimeout,
        'STATUS.TXREJECT': txReject,
        'IRQ.TX': txDone,
      },
    );
    final en = regs.field('CTRL.EN');
    final inhibit = regs.field('CTRL.INHIBIT');

    // Line inputs: synchronizer, then a filter that takes a new level only
    // after it stays for filterCycles clocks.
    final clkRaw = pads ? inOut('ps2_clk') : input('ps2_clk_in');
    final dataRaw = pads ? inOut('ps2_data') : input('ps2_data_in');
    final fc = filterCycles;
    final fw = fc.bitLength;
    Logic filtered(Logic raw, String n) {
      final s0 = Logic(name: '${n}_sync0');
      final s1 = Logic(name: '${n}_sync1');
      final f = Logic(name: '${n}_filt');
      final count = Logic(name: '${n}_filt_count', width: fw);
      Sequential(clk, [
        If(
          reset,
          then: [s0 < 1, s1 < 1, f < 1, count < k(0, fw)],
          orElse: [
            s0 < raw,
            s1 < s0,
            If(
              s1.eq(f),
              then: [count < k(0, fw)],
              orElse: [
                If(
                  count.eq(k(fc - 1, fw)),
                  then: [f < s1, count < k(0, fw)],
                  orElse: [count < count + k(1, fw)],
                ),
              ],
            ),
          ],
        ),
      ]);
      return f;
    }

    final clkLine = filtered(clkRaw, 'clk_line');
    final dataLine = filtered(dataRaw, 'data_line');
    final clkPrev = Logic(name: 'clk_prev');
    final clkFall = (clkPrev & ~clkLine).named('clk_fall');

    // Send engine.
    const stIdle = 0;
    const stHold = 1;
    const stRequest = 2;
    const stWait = 3;
    const stShift = 4;
    const stFinish = 5;
    final txState = Logic(name: 'tx_state', width: 3);
    final txTimer = Logic(name: 'tx_timer', width: tw);
    final txShift = Logic(name: 'tx_shift', width: 11);
    final txFalls = Logic(name: 'tx_falls', width: 4);
    final txAck = Logic(name: 'tx_ack');
    final txIdle = txState.eq(k(stIdle, 3)).named('tx_idle');
    final txTimerZero = txTimer.eq(k(0, tw)).named('tx_timer_zero');
    final txWrite = regs.writeStrobe('TXDATA');
    final txByte = regs.writeRaw('TXDATA').getRange(0, 8);
    final txStart = (txWrite & en & txIdle).named('tx_start');
    txReject <= txWrite & ~(en & txIdle);
    Logic inState(int s) => txState.eq(k(s, 3));
    final txEnd = Logic(name: 'tx_end');
    final txEndTimeout = Logic(name: 'tx_end_timeout');
    final txEndNak = Logic(name: 'tx_end_nak');
    Combinational([
      txEnd < 0,
      txEndTimeout < 0,
      txEndNak < 0,
      If(
        en,
        then: [
          If.block([
            Iff(inState(stWait), [
              If(~clkFall & txTimerZero, then: [txEnd < 1, txEndTimeout < 1]),
            ]),
            ElseIf(inState(stShift), [
              If(~clkFall & txTimerZero, then: [txEnd < 1, txEndTimeout < 1]),
            ]),
            ElseIf(inState(stFinish), [
              If(
                clkLine & dataLine,
                then: [txEnd < 1, txEndNak < ~txAck],
                orElse: [
                  If(txTimerZero, then: [txEnd < 1, txEndTimeout < 1]),
                ],
              ),
            ]),
          ]),
        ],
      ),
    ]);
    txDone <= txEnd;
    txNak <= txEndNak;
    txTimeout <= txEndTimeout;

    Sequential(clk, [
      If(
        reset | ~en,
        then: [
          txState < k(stIdle, 3),
          txTimer < k(0, tw),
          txShift < k(0x7ff, 11),
          txFalls < k(0, 4),
          txAck < 0,
        ],
        orElse: [
          If(~txTimerZero, then: [txTimer < txTimer - k(1, tw)]),
          If(txEnd, then: [txState < k(stIdle, 3), txShift < k(0x7ff, 11)]),
          If.block([
            Iff(txStart, [
              txState < k(stHold, 3),
              txTimer < k(holdCycles - 1, tw),
              // Stop bit, odd parity, data, start bit. Bit 0 is on DATA.
              txShift < [Const(1), ~txByte.xor(), txByte, Const(0)].concat(),
              txFalls < k(0, 4),
              txAck < 0,
            ]),
            ElseIf(inState(stHold) & txTimerZero, [
              txState < k(stRequest, 3),
              txTimer < k(requestCycles - 1, tw),
            ]),
            ElseIf(inState(stRequest) & txTimerZero, [
              txState < k(stWait, 3),
              txTimer < k(startCycles - 1, tw),
            ]),
            ElseIf((inState(stWait) | inState(stShift)) & clkFall, [
              txFalls < txFalls + k(1, 4),
              txShift < [Const(1), txShift.getRange(1, 11)].concat(),
              If(
                inState(stWait),
                then: [
                  txState < k(stShift, 3),
                  txTimer < k(frameCycles - 1, tw),
                ],
              ),
              If(
                txFalls.eq(k(10, 4)),
                then: [txState < k(stFinish, 3), txAck < ~dataLine],
              ),
            ]),
          ]),
        ],
      ),
    ]);

    // Line drives, from flops so the pins have no glitch.
    final clkOe = Logic(name: 'clk_oe');
    final dataOe = Logic(name: 'data_oe');
    final txOnLine = inState(stRequest) | inState(stWait) | inState(stShift);
    Sequential(clk, [
      If(
        reset,
        then: [clkOe < 0, dataOe < 0, clkPrev < 1],
        orElse: [
          clkOe < (inState(stHold) | inState(stRequest) | (inhibit & txIdle)),
          dataOe < (txOnLine & ~txShift[0]),
          clkPrev < clkLine,
        ],
      ),
    ]);
    if (pads) {
      HarborOpenDrainPad(oe: clkOe, pad: inOut('ps2_clk'), name: 'clk_pad');
      HarborOpenDrainPad(oe: dataOe, pad: inOut('ps2_data'), name: 'data_pad');
    } else {
      output('ps2_clk_oe') <= clkOe;
      output('ps2_data_oe') <= dataOe;
      output('ps2_clk_out') <= Const(0);
      output('ps2_data_out') <= Const(0);
    }

    // Receive engine. Bit 0 of the frame ends in rxFrame bit 0. After EN
    // goes to 1, a frame error or a timeout, a falling edge counts only
    // after CLK stays high for 100 us, so the engine does not start in a
    // frame. A send or INHIBIT ends between frames, so the engine is ready
    // at once after them.
    final rxBlock = (~en | ~txIdle | inhibit).named('rx_block');
    final rxBits = Logic(name: 'rx_bits', width: 4);
    final rxFrame = Logic(name: 'rx_frame', width: 11);
    final rxTimer = Logic(name: 'rx_timer', width: rw);
    final rxJudge = Logic(name: 'rx_judge');
    final rxSynced = Logic(name: 'rx_synced');
    final hw = holdCycles.bitLength;
    final rxIdle = Logic(name: 'rx_idle_count', width: hw);
    final rxFall = (clkFall & rxSynced).named('rx_fall');
    final rxTimedOut =
        (~rxBlock & ~rxFall & rxBits.neq(k(0, 4)) & rxTimer.eq(k(0, rw))).named(
          'rx_timed_out',
        );
    final rxByte = rxFrame.getRange(1, 9);
    final frameBad = (rxFrame[0] | ~rxFrame[10]).named('rx_frame_bad');
    final parityBad = ~(rxByte.xor() ^ rxFrame[9]);
    final rxLoseSync = ((rxJudge & frameBad) | rxTimedOut).named(
      'rx_lose_sync',
    );
    Sequential(clk, [
      If(
        reset | rxBlock,
        then: [
          rxBits < k(0, 4),
          rxTimer < k(0, rw),
          rxJudge < 0,
          rxSynced < ~reset & en,
          rxIdle < k(0, hw),
          If(reset, then: [rxFrame < k(0, 11)]),
        ],
        orElse: [
          rxJudge < 0,
          If(rxTimer.neq(k(0, rw)), then: [rxTimer < rxTimer - k(1, rw)]),
          If(
            rxLoseSync,
            then: [rxSynced < 0, rxIdle < k(0, hw)],
            orElse: [
              If(
                ~rxSynced,
                then: [
                  If(
                    clkLine,
                    then: [
                      rxIdle < rxIdle + k(1, hw),
                      If(
                        rxIdle.eq(k(holdCycles - 1, hw)),
                        then: [rxSynced < 1],
                      ),
                    ],
                    orElse: [rxIdle < k(0, hw)],
                  ),
                ],
              ),
            ],
          ),
          If.block([
            Iff(rxFall, [
              rxFrame < [dataLine, rxFrame.getRange(1, 11)].concat(),
              rxBits < rxBits + k(1, 4),
              If(rxBits.eq(k(0, 4)), then: [rxTimer < k(frameCycles - 1, rw)]),
              If(rxBits.eq(k(10, 4)), then: [rxJudge < 1, rxBits < k(0, 4)]),
            ]),
            ElseIf(rxTimedOut, [rxBits < k(0, 4)]),
          ]),
        ],
      ),
    ]);
    rxFrmErr <= rxLoseSync;
    rxParErr <= rxJudge & ~frameBad & parityBad;

    // A judged frame goes into the FIFO with its error flags. A cut frame
    // goes in as 0x00 with the frame error flag.
    final rxEntry = mux(
      rxTimedOut,
      k(0x200, 10),
      [frameBad, ~frameBad & parityBad, rxByte].concat(),
    ).named('rx_entry');
    final rxReq = (rxJudge | rxTimedOut).named('rx_req');

    // RX FIFO. The pointers have one extra bit, so the difference is the
    // level.
    final aw = (fifoDepth - 1).bitLength;
    final rxWr = Logic(name: 'rx_wr_ptr', width: aw + 1);
    final rxRd = Logic(name: 'rx_rd_ptr', width: aw + 1);
    final rxLevel = (rxWr - rxRd).named('rx_level');
    final rxEmpty = rxLevel.eq(k(0, aw + 1)).named('rx_empty');
    final rxFull = rxLevel[aw].named('rx_full');
    final rxPop = (regs.readStrobe('RXDATA') & ~rxEmpty).named('rx_pop');
    final rxPush = (rxReq & (~rxFull | rxPop)).named('rx_push');
    rxOvf <= rxReq & rxFull & ~rxPop;
    final ram = HarborFifoRam(
      name: 'rx_fifo_ram',
      clk: clk,
      wrEn: rxPush,
      wrAddr: rxWr.getRange(0, aw),
      wrData: rxEntry,
      rdAddr: rxRd.getRange(0, aw),
      depth: fifoDepth,
      zeroInit: true,
    );
    Sequential(clk, [
      If(
        reset,
        then: [rxWr < k(0, aw + 1), rxRd < k(0, aw + 1)],
        orElse: [
          If(rxPush, then: [rxWr < rxWr + k(1, aw + 1)]),
          If(rxPop, then: [rxRd < rxRd + k(1, aw + 1)]),
        ],
      ),
    ]);

    // Registers the device gives.
    regs.live('ID.VERSION') <= k(harborPs2Version, 8);
    regs.live('ID.BLOCK') <= k(harborPs2BlockId, 24);
    regs.live('STATUS.RXCOUNT') <= rxLevel.zeroExtend(9);
    regs.live('STATUS.TXBUSY') <= ~txIdle;
    regs.live('STATUS.CLK') <= clkLine;
    regs.live('STATUS.DATA') <= dataLine;
    final head = mux(rxEmpty, k(0, 10), ram.rdData);
    regs.live('RXDATA.DATA') <= head.getRange(0, 8);
    regs.live('RXDATA.PARERR') <= head[8];
    regs.live('RXDATA.FRMERR') <= head[9];
    regs.live('RXDATA.VALID') <= ~rxEmpty;
    final anyErr = [
      for (final f in [
        'RXOVF',
        'PARERR',
        'FRMERR',
        'TXNAK',
        'TXTIMEOUT',
        'TXREJECT',
      ])
        regs.field('STATUS.$f'),
    ].reduce((a, b) => a | b).named('any_err');
    regs.live('IRQ.RX') <= ~rxEmpty;
    regs.live('IRQ.ERR') <= anyErr;
    regs.checkDriven();

    final irqNext =
        (regs.field('CTRL.RXIE') & ~rxEmpty) |
        (regs.field('CTRL.TXIE') & regs.field('IRQ.TX')) |
        (regs.field('CTRL.ERRIE') & anyErr);
    final irqQ = Logic(name: 'irq_q');
    Sequential(clk, reset: reset, [irqQ < irqNext]);
    interrupt <= irqQ;

    // Error counts that stop at the top.
    for (final (port, event) in [
      ('rx_overflows', rxOvf),
      ('rx_parity_errors', rxParErr),
      ('rx_frame_errors', rxFrmErr),
      ('tx_naks', txNak),
      ('tx_timeouts', txTimeout),
      ('tx_rejects', txReject),
    ]) {
      final count = Logic(name: '${port}_q', width: 16);
      Sequential(clk, reset: reset, [
        If(event & ~count.and(), then: [count < count + k(1, 16)]),
      ]);
      output(port) <= count;
    }
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['harbor,ps2'],
    reg: BusAddressRange(baseAddress, 0x1000),
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, 0x1000)],
    properties: const {
      'compatible': ['harbor,ps2'],
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'PS2',
    groupName: 'PS2',
    description: 'PS/2 host',
    baseAddress: baseAddress,
    size: 0x1000,
    registers: harborPs2Registers(),
  );
}
