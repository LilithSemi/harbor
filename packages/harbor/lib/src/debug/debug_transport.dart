import 'package:rohd/rohd.dart';

/// Encoding of the 16 IEEE 1149.1 TAP states. Test-Logic-Reset is 0.
const jtagTapTlr = 0;
const jtagTapIdle = 1;
const jtagTapSelDr = 2;
const jtagTapCapDr = 3;
const jtagTapShDr = 4;
const jtagTapEx1Dr = 5;
const jtagTapPauseDr = 6;
const jtagTapEx2Dr = 7;
const jtagTapUpdDr = 8;
const jtagTapSelIr = 9;
const jtagTapCapIr = 10;
const jtagTapShIr = 11;
const jtagTapEx1Ir = 12;
const jtagTapPauseIr = 13;
const jtagTapEx2Ir = 14;
const jtagTapUpdIr = 15;

/// The TAP state that follows [state] when [tms] is sampled.
Logic jtagTapNext(Logic state, Logic tms) {
  final next = Logic(name: 'tap_next', width: 4);
  CaseItem fsm(int from, int hi, int lo) => CaseItem(Const(from, width: 4), [
    If(
      tms,
      then: [next < Const(hi, width: 4)],
      orElse: [next < Const(lo, width: 4)],
    ),
  ]);
  Combinational([
    next < Const(0, width: 4),
    Case(state, [
      fsm(jtagTapTlr, jtagTapTlr, jtagTapIdle),
      fsm(jtagTapIdle, jtagTapSelDr, jtagTapIdle),
      fsm(jtagTapSelDr, jtagTapSelIr, jtagTapCapDr),
      fsm(jtagTapCapDr, jtagTapEx1Dr, jtagTapShDr),
      fsm(jtagTapShDr, jtagTapEx1Dr, jtagTapShDr),
      fsm(jtagTapEx1Dr, jtagTapUpdDr, jtagTapPauseDr),
      fsm(jtagTapPauseDr, jtagTapEx2Dr, jtagTapPauseDr),
      fsm(jtagTapEx2Dr, jtagTapUpdDr, jtagTapShDr),
      fsm(jtagTapUpdDr, jtagTapSelDr, jtagTapIdle),
      fsm(jtagTapSelIr, jtagTapTlr, jtagTapCapIr),
      fsm(jtagTapCapIr, jtagTapEx1Ir, jtagTapShIr),
      fsm(jtagTapShIr, jtagTapEx1Ir, jtagTapShIr),
      fsm(jtagTapEx1Ir, jtagTapUpdIr, jtagTapPauseIr),
      fsm(jtagTapPauseIr, jtagTapEx2Ir, jtagTapPauseIr),
      fsm(jtagTapEx2Ir, jtagTapUpdIr, jtagTapShIr),
      fsm(jtagTapUpdIr, jtagTapSelDr, jtagTapIdle),
    ]),
  ]);
  return next;
}

/// RISC-V Debug Module Interface (DMI) - the bus between the
/// Debug Transport Module and the Debug Module.
///
/// Provider = DTM (drives request).
/// Consumer = DM (drives response).
class DmiInterface extends PairInterface {
  /// DMI address width.
  final int addressWidth;

  /// DMI data width (always 32 for RISC-V).
  final int dataWidth;

  /// Request valid.
  Logic get reqValid => port('REQ_VALID');

  /// Request ready.
  Logic get reqReady => port('REQ_READY');

  /// Request address.
  Logic get reqAddr => port('REQ_ADDR');

  /// Request data.
  Logic get reqData => port('REQ_DATA');

  /// Request operation (0=nop, 1=read, 2=write).
  Logic get reqOp => port('REQ_OP');

  /// Response valid.
  Logic get rspValid => port('RSP_VALID');

  /// Response ready.
  Logic get rspReady => port('RSP_READY');

  /// Response data.
  Logic get rspData => port('RSP_DATA');

  /// Response status (0=success, 2=failed, 3=busy).
  Logic get rspOp => port('RSP_OP');

  DmiInterface({this.addressWidth = 7, this.dataWidth = 32})
    : super(
        portsFromProvider: [
          Logic.port('REQ_VALID'),
          Logic.port('REQ_ADDR', addressWidth),
          Logic.port('REQ_DATA', dataWidth),
          Logic.port('REQ_OP', 2),
          Logic.port('RSP_READY'),
        ],
        portsFromConsumer: [
          Logic.port('REQ_READY'),
          Logic.port('RSP_VALID'),
          Logic.port('RSP_DATA', dataWidth),
          Logic.port('RSP_OP', 2),
        ],
      );

  @override
  DmiInterface clone() =>
      DmiInterface(addressWidth: addressWidth, dataWidth: dataWidth);
}

/// DMI operation codes.
enum DmiOp {
  nop(0),
  read(1),
  write(2);

  final int value;
  const DmiOp(this.value);
}

/// DMI response status codes.
enum DmiStatus {
  success(0),
  failed(2),
  busy(3);

  final int value;
  const DmiStatus(this.value);
}

/// RISC-V Debug Transport Module (DTM) - bridges JTAG to DMI.
///
/// Runs on the system clock. `tck_en` is high for one clock cycle at each
/// TCK rising edge, and `tms` and `tdi` are valid in that cycle. The TAP
/// resets to Run-Test/Idle, because the BSCAN tunnel walks the TAP from there
/// at the start of each frame.
///
/// JTAG IR assignments (IR width 5):
/// - 0x01: IDCODE
/// - 0x10: dtmcs (DTM Control and Status)
/// - 0x11: dmi (Debug Module Interface Access)
/// - 0x1F: BYPASS
///
/// A dmi scan is 41 bits: `{addr[6:0], data[31:0], op[1:0]}`. The request
/// goes to the DM for one cycle at Update-DR. The DM must answer in the next
/// cycle, because the DTM does not wait for a response valid. The next dmi
/// scan captures that answer. The op status is sticky until a dmireset or
/// dmihardreset write to dtmcs, and a request with op 0 or 3 is ignored.
class JtagDtm extends Module {
  /// DMI address width.
  final int dmiAddressWidth;

  /// DMI output interface (connect to Debug Module).
  Logic get dmiReqValid => output('dmi_req_valid');
  Logic get dmiReqAddr => output('dmi_req_addr');
  Logic get dmiReqData => output('dmi_req_data');
  Logic get dmiReqOp => output('dmi_req_op');

  /// JTAG data out to the debugger.
  Logic get tdo => output('tdo');

  JtagDtm({
    this.idcode = 0x20001FFF,
    this.dmiAddressWidth = 7,
    super.name = 'jtag_dtm',
  }) : super(definitionName: 'JtagDtm') {
    final clk = addInput('clk', Logic());
    final reset = addInput('reset', Logic());
    final tckEn = addInput('tck_en', Logic());
    final tms = addInput('tms', Logic());
    final tdi = addInput('tdi', Logic());
    final trstN = addInput('trst_n', Logic());
    final rspData = addInput('dmi_rsp_data', Logic(width: 32), width: 32);
    final rspOp = addInput('dmi_rsp_op', Logic(width: 2), width: 2);
    final tdo = addOutput('tdo');
    final reqValid = addOutput('dmi_req_valid');
    final reqAddr = addOutput('dmi_req_addr', width: dmiAddressWidth);
    final reqData = addOutput('dmi_req_data', width: 32);
    final reqOp = addOutput('dmi_req_op', width: 2);

    const irW = 5;
    final dmiW = dmiAddressWidth + 34;
    const sIdle = jtagTapIdle;
    const sCapDr = jtagTapCapDr;
    const sShDr = jtagTapShDr;
    const sUpdDr = jtagTapUpdDr;
    const sCapIr = jtagTapCapIr;
    const sShIr = jtagTapShIr;
    const sUpdIr = jtagTapUpdIr;

    final state = Logic(name: 'tap_state', width: 4);
    final irReg = Logic(name: 'ir_reg', width: irW);
    final irShift = Logic(name: 'ir_shift', width: irW);
    final dr = Logic(name: 'dr', width: dmiW);
    final drLen = Logic(name: 'dr_len', width: 7);
    final lastAddr = Logic(name: 'last_addr', width: dmiAddressWidth);
    final lastData = Logic(name: 'last_data', width: 32);
    final lastOp = Logic(name: 'last_op', width: 2);
    final awaiting = Logic(name: 'awaiting');

    Logic st(int s) => state.eq(Const(s, width: 4));
    final next = jtagTapNext(state, tms);

    final isIdcode = irReg.eq(Const(0x01, width: irW));
    final isDtmcs = irReg.eq(Const(0x10, width: irW));
    final isDmi = irReg.eq(Const(0x11, width: irW));
    final dtmcsValue = [
      Const(0, width: 20),
      lastOp,
      Const((dmiAddressWidth << 4) | 1, width: 10),
    ].concat();
    final capture = mux<Logic>(
      isIdcode,
      Const(idcode, width: 32).zeroExtend(dmiW),
      mux<Logic>(
        isDtmcs,
        dtmcsValue.zeroExtend(dmiW),
        mux<Logic>(
          isDmi,
          [lastAddr, lastData, lastOp].concat(),
          Const(0, width: dmiW),
        ),
      ),
    );
    final captureLen = mux<Logic>(
      isDmi,
      Const(dmiW, width: 7),
      mux<Logic>(isIdcode | isDtmcs, Const(32, width: 7), Const(1, width: 7)),
    );
    final shifted = mux<Logic>(
      drLen.eq(Const(dmiW, width: 7)),
      [tdi, dr.getRange(1)].concat(),
      mux<Logic>(
        drLen.eq(Const(32, width: 7)),
        [Const(0, width: dmiW - 32), tdi, dr.getRange(1, 32)].concat(),
        tdi.zeroExtend(dmiW),
      ),
    );

    tdo <=
        mux<Logic>(
          st(sShIr),
          irShift[0],
          mux<Logic>(st(sShDr), dr[0], Const(0)),
        );

    final opIsRead = dr[0] & ~dr[1];
    final opIsWrite = ~dr[0] & dr[1];
    final updateDmi =
        st(sUpdDr) &
        isDmi &
        (opIsRead | opIsWrite) &
        lastOp.eq(Const(0, width: 2));
    final dmiReset = st(sUpdDr) & isDtmcs & (dr[16] | dr[17]);
    Sequential(clk, [
      If(
        reset | (tckEn & ~trstN),
        then: [
          state < Const(sIdle, width: 4),
          irReg < Const(0x01, width: irW),
          irShift < Const(0, width: irW),
          dr < Const(0, width: dmiW),
          drLen < Const(1, width: 7),
          lastAddr < Const(0, width: dmiAddressWidth),
          lastData < Const(0, width: 32),
          lastOp < Const(0, width: 2),
          awaiting < Const(0),
        ],
        orElse: [
          If(
            awaiting,
            then: [
              lastData < rspData,
              If(lastOp.eq(Const(0, width: 2)), then: [lastOp < rspOp]),
              awaiting < Const(0),
            ],
          ),
          If(
            tckEn,
            then: [
              state < next,
              If(st(sCapIr), then: [irShift < Const(0x01, width: irW)]),
              If(
                st(sShIr),
                then: [
                  irShift < [tdi, irShift.getRange(1)].concat(),
                ],
              ),
              If(st(sUpdIr), then: [irReg < irShift]),
              If(
                next.eq(Const(jtagTapTlr, width: 4)),
                then: [irReg < Const(0x01, width: irW)],
              ),
              If(dmiReset, then: [lastOp < Const(0, width: 2)]),
              If(st(sCapDr), then: [dr < capture, drLen < captureLen]),
              If(st(sShDr), then: [dr < shifted]),
              If(
                updateDmi,
                then: [lastAddr < dr.getRange(34, dmiW), awaiting < Const(1)],
              ),
            ],
          ),
        ],
      ),
    ]);

    final fire = Logic(name: 'dmi_fire');
    fire <= tckEn & updateDmi;
    reqValid <= fire;
    reqAddr <= dr.getRange(34, dmiW);
    reqData <= dr.getRange(2, 34);
    reqOp <= dr.getRange(0, 2);
  }

  /// JTAG IDCODE presented over the IDCODE instruction.
  final int idcode;
}
