/// Open drain I2C master for the SPD reader (NXP UM10204 standard mode).
library;

import 'package:rohd/rohd.dart';

/// Commands on the `cmd` input.
enum Ddr3I2cCmd {
  /// START, or a repeated START when the bus is mid transfer.
  start,

  /// STOP.
  stop,

  /// Sends `tx_data` and reads the ACK into `sampled`, 0 for an ACK.
  write,

  /// Reads a byte into `rx_data`, and sends a NACK when `nack` is high.
  read,

  /// Clocks SCL up to 9 times until SDA is free, then sends a STOP. A free
  /// SDA at the start ends the command with no clock. `sampled` is 1 when
  /// SDA is free at the end.
  clear,
}

enum _St {
  idle,
  startA,
  startB,
  startC,
  lead,
  bitC,
  bitA,
  bitB,
  stopP,
  stopA,
  stopB,
  stopC,
  clrA,
  clrB,
  fin,
}

/// Runs one [Ddr3I2cCmd] at a time. A command is taken in a cycle with
/// `cmd_valid` and `ready` high. `done` is high for one cycle when the
/// command ends, with `rx_data`, `sampled` and `err` valid. `err` is high
/// when a clock stretch lasted longer than [stretchTimeoutUs] or SDA stayed
/// low after 9 clocks. The lines are released then.
///
/// Every bus phase lasts half a bus period, rounded up to whole cycles, so
/// the bus runs at [busHz] or slower. SCL and SDA are open drain: `scl_oe`
/// and `sda_oe` high pull the line low. The inputs go through two
/// flip-flops. SCL changes before SDA. After the master pulls SCL low it
/// waits until the synchronized SCL is low, and for a quarter phase, before
/// it changes SDA, so a slave sees at least 300 ns of data hold at any clock
/// rate (UM10204 Table 10 note).
class Ddr3I2cMaster extends Module {
  final int clockHz;
  final int busHz;
  final int stretchTimeoutUs;

  /// Cycles of one bus phase.
  int get halfCycles => (clockHz + 2 * busHz - 1) ~/ (2 * busHz);

  Logic get ready => output('ready');
  Logic get done => output('done');
  Logic get rxData => output('rx_data');
  Logic get sampled => output('sampled');
  Logic get err => output('err');
  Logic get sclOe => output('scl_oe');
  Logic get sdaOe => output('sda_oe');

  Ddr3I2cMaster(
    Logic clk,
    Logic reset, {
    required Logic sclIn,
    required Logic sdaIn,
    required Logic cmdValid,
    required Logic cmd,
    required Logic txData,
    required Logic nack,
    required this.clockHz,
    this.busHz = 100000,
    this.stretchTimeoutUs = 1000,
    super.name = 'ddr3_i2c_master',
  }) : super(
         definitionName:
             'Ddr3I2cMaster_c${clockHz}_b${busHz}_s$stretchTimeoutUs',
       ) {
    if (clockHz < 1 || busHz < 1 || stretchTimeoutUs < 1) {
      throw ArgumentError('clockHz, busHz and stretchTimeoutUs must be > 0');
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    sclIn = addInput('scl_in', sclIn);
    sdaIn = addInput('sda_in', sdaIn);
    cmdValid = addInput('cmd_valid', cmdValid);
    cmd = addInput('cmd', cmd, width: 3);
    txData = addInput('tx_data', txData, width: 8);
    nack = addInput('nack', nack);

    final half = halfCycles;
    final tw = (half - 1).bitLength < 1 ? 1 : (half - 1).bitLength;
    final limit = (stretchTimeoutUs * clockHz + 999999) ~/ 1000000;
    final sw = limit.bitLength;

    final st = Logic(name: 'state_q', width: 4);
    final tmr = Logic(name: 'timer', width: tw);
    final str = Logic(name: 'stretch', width: sw);
    final cnt = Logic(name: 'bit_count', width: 4);
    final clrN = Logic(name: 'clear_count', width: 4);
    final sh = Logic(name: 'shift', width: 8);
    final isRead = Logic(name: 'is_read');
    final opQ = Logic(name: 'op_q', width: 3);
    final nackQ = Logic(name: 'nack_q');
    final sclOeQ = Logic(name: 'scl_oe_q');
    final sdaOeQ = Logic(name: 'sda_oe_q');
    final doneQ = Logic(name: 'done_q');
    final errQ = Logic(name: 'err_q');
    final sampQ = Logic(name: 'sampled_q');
    final rxQ = Logic(name: 'rx_q', width: 8);
    final sclS1 = Logic(name: 'scl_s1');
    final sclS = Logic(name: 'scl_s');
    final sdaS1 = Logic(name: 'sda_s1');
    final sdaS = Logic(name: 'sda_s');

    Const s(_St x) => Const(x.index, width: 4);
    Logic inSt(_St x) => st.eq(s(x));
    Const c(Ddr3I2cCmd x) => Const(x.index, width: 3);
    final halfLoad = Const(half - 1, width: tw);
    final quarterLoad = Const((half ~/ 4 < 1 ? 1 : half ~/ 4) - 1, width: tw);

    // A phase counts while SCL is driven low, or while it is released and
    // the bus shows it high, so a stretch does not count.
    final counts = (sclOeQ | sclS).named('counts');
    final atEnd = (tmr.eq(0) & counts).named('phase_end');
    final waiting =
        ~(inSt(_St.idle) |
            inSt(_St.fin) |
            inSt(_St.lead) |
            inSt(_St.bitC) |
            inSt(_St.stopP));
    // A stretch also counts when SCL is driven low and the bus still shows it
    // high, so a line stuck high ends the command with an error.
    final stretching =
        ((waiting & ~sclOeQ & ~sclS) | (inSt(_St.lead) & sclOeQ & sclS)).named(
          'stretching',
        );
    final timeout = (stretching & str.gte(Const(limit, width: sw))).named(
      'stretch_timeout',
    );

    // Data bit on SDA while SCL is low, for the bit number [cnt].
    final writeBit = ~sh[7];
    final lastBit = cnt.eq(8);
    final bitPull = mux<Logic>(
      isRead,
      mux<Logic>(lastBit, ~nackQ, Const(0)),
      mux<Logic>(lastBit, Const(0), writeBit),
    ).named('bit_pull');

    List<Conditional> next(_St to, [List<Conditional> more = const []]) => [
      st < s(to),
      tmr < halfLoad,
      ...more,
    ];

    final accept = (cmdValid & inSt(_St.idle)).named('accept');
    List<Conditional> lead() => [st < s(_St.lead), tmr < quarterLoad];
    CaseItem wait(_St from, List<Conditional> then) =>
        CaseItem(s(from), [If(atEnd, then: then)]);

    Sequential(clk, [
      If(
        reset,
        then: [
          st < s(_St.idle),
          tmr < 0,
          str < 0,
          cnt < 0,
          clrN < 0,
          sh < 0,
          isRead < 0,
          opQ < 0,
          nackQ < 0,
          sclOeQ < 0,
          sdaOeQ < 0,
          doneQ < 0,
          errQ < 0,
          sampQ < 1,
          rxQ < 0,
          sclS1 < 1,
          sclS < 1,
          sdaS1 < 1,
          sdaS < 1,
        ],
        orElse: [
          sclS1 < sclIn,
          sclS < sclS1,
          sdaS1 < sdaIn,
          sdaS < sdaS1,
          doneQ < 0,
          If(stretching, then: [str < str + 1], orElse: [str < 0]),
          If(waiting & ~tmr.eq(0) & counts, then: [tmr < tmr - 1]),
          Case(st, [
            CaseItem(s(_St.idle), [
              If(
                accept,
                then: [
                  errQ < 0,
                  nackQ < nack,
                  isRead < cmd.eq(c(Ddr3I2cCmd.read)),
                  sh < txData,
                  cnt < 0,
                  opQ < cmd,
                  Case(cmd, [
                    CaseItem(c(Ddr3I2cCmd.start), lead()),
                    CaseItem(c(Ddr3I2cCmd.stop), [sclOeQ < 1, ...lead()]),
                    CaseItem(c(Ddr3I2cCmd.write), lead()),
                    CaseItem(c(Ddr3I2cCmd.read), lead()),
                    CaseItem(c(Ddr3I2cCmd.clear), [
                      clrN < 0,
                      If(
                        sdaS,
                        then: [sampQ < 1, st < s(_St.fin)],
                        orElse: next(_St.clrA, [sclOeQ < 1]),
                      ),
                    ]),
                  ]),
                ],
              ),
            ]),
            wait(_St.startA, next(_St.startB, [sclOeQ < 0])),
            wait(_St.startB, next(_St.startC, [sdaOeQ < 1])),
            wait(_St.startC, [sclOeQ < 1, st < s(_St.fin)]),
            CaseItem(s(_St.lead), [
              If(
                tmr.eq(0) & (~sclOeQ | ~sclS),
                then: [
                  Case(opQ, [
                    CaseItem(
                      c(Ddr3I2cCmd.start),
                      next(_St.startA, [sdaOeQ < 0]),
                    ),
                    CaseItem(c(Ddr3I2cCmd.stop), [st < s(_St.stopP)]),
                    CaseItem(c(Ddr3I2cCmd.write), [st < s(_St.bitC)]),
                    CaseItem(c(Ddr3I2cCmd.read), [st < s(_St.bitC)]),
                  ]),
                ],
                orElse: [
                  If(~tmr.eq(0), then: [tmr < tmr - 1]),
                ],
              ),
            ]),
            CaseItem(s(_St.bitC), next(_St.bitA, [sdaOeQ < bitPull])),
            wait(_St.bitA, next(_St.bitB, [sclOeQ < 0])),
            wait(_St.bitB, [
              sampQ < sdaS,
              sclOeQ < 1,
              If(
                lastBit,
                then: [rxQ < sh, st < s(_St.fin)],
                orElse: [
                  sh <
                      [
                        sh.getRange(0, 7),
                        mux<Logic>(isRead, sdaS, Const(0)),
                      ].concat(),
                  cnt < cnt + 1,
                  ...lead(),
                ],
              ),
            ]),
            CaseItem(s(_St.stopP), next(_St.stopA, [sdaOeQ < 1])),
            wait(_St.stopA, next(_St.stopB, [sclOeQ < 0])),
            wait(_St.stopB, next(_St.stopC, [sdaOeQ < 0])),
            wait(_St.stopC, [st < s(_St.fin)]),
            wait(_St.clrA, next(_St.clrB, [sclOeQ < 0])),
            wait(_St.clrB, [
              If(
                sdaS,
                then: [
                  sclOeQ < 1,
                  sampQ < 1,
                  opQ < c(Ddr3I2cCmd.stop),
                  ...lead(),
                ],
                orElse: [
                  If(
                    clrN.eq(8),
                    then: [
                      errQ < 1,
                      sampQ < 0,
                      sclOeQ < 0,
                      sdaOeQ < 0,
                      st < s(_St.fin),
                    ],
                    orElse: [clrN < clrN + 1, sclOeQ < 1, ...next(_St.clrA)],
                  ),
                ],
              ),
            ]),
            CaseItem(s(_St.fin), [doneQ < 1, st < s(_St.idle)]),
          ]),
          If(
            timeout,
            then: [errQ < 1, sclOeQ < 0, sdaOeQ < 0, st < s(_St.fin)],
          ),
        ],
      ),
    ]);

    addOutput('ready') <= inSt(_St.idle);
    addOutput('done') <= doneQ;
    addOutput('rx_data', width: 8) <= rxQ;
    addOutput('sampled') <= sampQ;
    addOutput('err') <= errQ;
    addOutput('scl_oe') <= sclOeQ;
    addOutput('sda_oe') <= sdaOeQ;
  }
}
