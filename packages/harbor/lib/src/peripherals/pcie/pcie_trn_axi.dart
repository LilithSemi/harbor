import 'package:rohd/rohd.dart';

import '../../blackbox/xilinx/xilinx.dart';
import '../../soc/target.dart';

/// Converts the 7-series PCIe TRN interface to 64-bit AXI streams.
///
/// The open flow does not time the paths to and from the hard block. Thus a
/// TRN input comes directly from an FDRE flop and a TRN output goes directly
/// into an FDRE flop. [placedFlops] gives their instance names, so that a
/// placement constraint can put them next to the hard block. The synthesis
/// script keeps each FDRE, see [HarborKeepFdre].
///
/// The D input of a pin flop comes from a flop or from the hard block, never
/// from a LUT. nextpnr-himbaechel packs a flop with the LUT that drives its D
/// input into one cluster, and a LOC on a flop in a cluster is not safe.
/// Enables and resets of the pin flops can come from LUTs.
///
/// TRNTDSTRDY is the one input that goes into logic. A TX beat moves on the
/// clock edge where TRNTSRCRDY and TRNTDSTRDY are both high. Thus the clock
/// enable of the TX pin flops, of the TX head register and of the TX FIFO
/// read pointer see TRNTDSTRDY on that edge.
///
/// Each direction has a [fifoDepth] entry FIFO. A TX beat gets to the pins
/// three cycles after `tx_ready` and `tx_valid`, two cycles more than a single
/// register. An RX beat gets to `rx_valid` two cycles after the hard block
/// sends it, one cycle more. `tx_ready` and `trn_rx_ready` come from flops.
class HarborPcieTrnAxi extends Module implements HarborKeepFdre {
  /// Entries of the TX FIFO and of the RX FIFO.
  static const fifoDepth = 4;

  /// PCIE_2_1 pin name (e.g. `TRNTD5`) to the instance name of the FDRE that
  /// drives or samples it.
  final Map<String, String> placedFlops = {};

  Logic get rxData => output('rx_data');
  Logic get rxKeep => output('rx_keep');
  Logic get rxLast => output('rx_last');
  Logic get rxValid => output('rx_valid');
  Logic get rxUser => output('rx_user');
  Logic get txReady => output('tx_ready');

  /// High when the TX FIFO and the TX pins hold no beat and no TX packet is
  /// in progress.
  Logic get txIdle => output('tx_idle');

  /// TRNLNKUP, one cycle late.
  Logic get linkUpQ => output('link_up_q');

  Logic get trnRxReady => output('trn_rx_ready');
  Logic get trnTxData => output('trn_tx_data');
  Logic get trnTxRem => output('trn_tx_rem');
  Logic get trnTxSof => output('trn_tx_sof');
  Logic get trnTxEof => output('trn_tx_eof');
  Logic get trnTxSrcReady => output('trn_tx_src_ready');
  Logic get trnTxSrcDsc => output('trn_tx_src_dsc');
  Logic get trnTxErrFwd => output('trn_tx_err_fwd');
  Logic get trnTxStr => output('trn_tx_str');
  Logic get trnTxEcrcGen => output('trn_tx_ecrc_gen');
  Logic get trnTxCfgGrant => output('trn_tx_cfg_grant');

  HarborPcieTrnAxi({
    required Logic clk,
    required Logic reset,
    required Logic linkUp,
    required Logic rxReady,
    required Logic txData,
    required Logic txKeep,
    required Logic txLast,
    required Logic txValid,
    Logic? txUser,
    required Logic trnRxData,
    required Logic trnRxRem,
    required Logic trnRxSof,
    required Logic trnRxEof,
    required Logic trnRxSrcReady,
    required Logic trnRxSrcDsc,
    required Logic trnRxErrFwd,
    required Logic trnRxBarHit,
    required Logic trnRxEcrcErr,
    required Logic trnTxDstReady,
    required Logic trnTxCfgReq,
    super.name = 'pcie_trn_axi',
  }) : super(definitionName: 'HarborPcieTrnAxi', reserveDefinitionName: true) {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    linkUp = addInput('link_up', linkUp);
    rxReady = addInput('rx_ready', rxReady);
    txData = addInput('tx_data', txData, width: 64);
    txKeep = addInput('tx_keep', txKeep, width: 8);
    txLast = addInput('tx_last', txLast);
    txValid = addInput('tx_valid', txValid);
    final txUserPort = addInput(
      'tx_user',
      txUser ?? Const(0, width: 4),
      width: 4,
    );
    trnRxData = addInput('trn_rx_data', trnRxData, width: 128);
    trnRxRem = addInput('trn_rx_rem', trnRxRem, width: 2);
    trnRxSof = addInput('trn_rx_sof', trnRxSof);
    trnRxEof = addInput('trn_rx_eof', trnRxEof);
    trnRxSrcReady = addInput('trn_rx_src_ready', trnRxSrcReady);
    trnRxSrcDsc = addInput('trn_rx_src_dsc', trnRxSrcDsc);
    trnRxErrFwd = addInput('trn_rx_err_fwd', trnRxErrFwd);
    trnRxBarHit = addInput('trn_rx_bar_hit', trnRxBarHit, width: 8);
    trnRxEcrcErr = addInput('trn_rx_ecrc_err', trnRxEcrcErr);
    trnTxDstReady = addInput('trn_tx_dst_ready', trnTxDstReady, width: 4);
    trnTxCfgReq = addInput('trn_tx_cfg_req', trnTxCfgReq);

    Logic pinFlop(String pin, Logic d, {Logic? ce, Logic? r}) {
      final instance = '${pin.toLowerCase()}_ff';
      placedFlops[pin] = instance;
      return XilinxFdre(
        c: clk,
        d: d,
        ce: ce,
        r: r,
        reserveName: true,
        name: instance,
      ).q;
    }

    Logic pinFlops(String pin, Logic d, {Logic? ce}) => [
      for (var i = 0; i < d.width; i++) pinFlop('$pin$i', d[i], ce: ce),
    ].rconcat();

    // The hard block samples its inputs later than a fabric flop on the same
    // clock buffer changes them, and the open flow does not time that path.
    // A falling-edge flop after the pin flop gives the pin about half a cycle
    // of hold margin. The block sees the same value at each rising edge.
    (Logic, Logic) drivePin(String pin, Logic d, {Logic? ce, Logic? r}) {
      final name = pin.toLowerCase();
      final q = XilinxFdre(
        c: clk,
        d: d,
        ce: ce,
        r: r,
        reserveName: true,
        name: '${name}_ff',
      ).q;
      placedFlops[pin] = '${name}_nff';
      final pinQ = XilinxFdre(
        c: clk,
        d: q,
        invertClock: true,
        reserveName: true,
        name: '${name}_nff',
      ).q;
      return (q, pinQ);
    }

    Logic drivePins(String pin, Logic d, {Logic? ce}) => [
      for (var i = 0; i < d.width; i++) drivePin('$pin$i', d[i], ce: ce).$2,
    ].rconcat();

    final linkQ = pinFlop('TRNLNKUP', linkUp);
    final cfgReqQ = pinFlop('TRNTCFGREQ', trnTxCfgReq);
    final clear = (reset | ~linkQ).named('trn_clear');
    const ptrBits = 3;

    // RX. The capture flops sample the hard block on each edge. A beat moved
    // on that edge when TRNRDSTRDY was high, which rx_ready_d holds.
    final rxCapData = pinFlops('TRNRD', trnRxData.slice(63, 0));
    final rxCapRem = pinFlop('TRNRREM0', trnRxRem[0]);
    final rxCapSof = pinFlop('TRNRSOF', trnRxSof);
    final rxCapEof = pinFlop('TRNREOF', trnRxEof);
    final rxCapSrc = pinFlop('TRNRSRCRDY', trnRxSrcReady);
    final rxCapDsc = pinFlop('TRNRSRCDSC', trnRxSrcDsc);
    final rxCapErrFwd = pinFlop('TRNRERRFWD', trnRxErrFwd);
    final rxCapBarHit = pinFlops('TRNRBARHIT', trnRxBarHit.slice(6, 0));
    final rxCapEcrcErr = pinFlop('TRNRECRCERR', trnRxEcrcErr);
    final rxDstPre = Logic(name: 'rx_dst_ready_pre');
    final (rxDst, rxDstPin) = drivePin('TRNRDSTRDY', rxDstPre, r: clear);
    final rxDstD = Logic(name: 'rx_dst_ready_d');
    final rxInPacket = Logic(name: 'rx_in_packet');
    final rxMoved = (rxCapSrc & rxDstD).named('rx_moved');
    final rxPush = (rxMoved & (rxInPacket | (rxCapSof & ~rxCapDsc))).named(
      'rx_push',
    );
    final rxEntry = [
      rxCapEcrcErr,
      rxCapErrFwd,
      rxCapBarHit,
      rxCapEof,
      rxCapSof,
      rxCapRem,
      rxCapData.slice(31, 0),
      rxCapData.slice(63, 32),
    ].concat().named('rx_entry');
    final rxMem = [
      for (var i = 0; i < fifoDepth; i++)
        Logic(name: 'rx_mem$i', width: rxEntry.width),
    ];
    final rxWr = Logic(name: 'rx_wr', width: ptrBits);
    final rxRd = Logic(name: 'rx_rd', width: ptrBits);
    final rxHead = rxMem.selectIndex(rxRd.slice(1, 0)).named('rx_head');
    final rxHas = rxWr.neq(rxRd).named('rx_has');
    final rxPop = (rxHas & rxReady).named('rx_pop');
    final rxWrNext = (rxWr + rxPush.zeroExtend(ptrBits)).named('rx_wr_next');
    final rxRdNext = (rxRd + rxPop.zeroExtend(ptrBits)).named('rx_rd_next');
    // The FIFO must hold every beat that can still come: the beats that can
    // move on this edge and on the next edge, and one beat after them.
    final rxUsed =
        (rxWrNext -
                rxRdNext +
                rxDst.zeroExtend(ptrBits) +
                rxDstPre.zeroExtend(ptrBits))
            .named('rx_used');

    Sequential(clk, [
      rxDstD < rxDst,
      rxDstPre < ~clear & rxUsed.lt(fifoDepth),
      If(
        clear,
        then: [
          rxWr < Const(0, width: ptrBits),
          rxRd < Const(0, width: ptrBits),
          rxInPacket < Const(0),
        ],
        orElse: [
          rxWr < rxWrNext,
          rxRd < rxRdNext,
          If(
            rxMoved,
            then: [
              If(
                rxCapEof | rxCapDsc,
                then: [rxInPacket < Const(0)],
                orElse: [
                  If(rxCapSof, then: [rxInPacket < Const(1)]),
                ],
              ),
            ],
          ),
        ],
      ),
      for (var i = 0; i < fifoDepth; i++)
        If(rxPush & rxWr.slice(1, 0).eq(i), then: [rxMem[i] < rxEntry]),
    ]);

    final headData = rxHead.slice(63, 0);
    final headRem = rxHead[64];
    final headSof = rxHead[65];
    final headEof = rxHead[66];
    final headBarHit = rxHead.slice(73, 67);
    final headErrFwd = rxHead[74];
    final headEcrcErr = rxHead[75];
    final eofLocation =
        (headEof.zeroExtend(5) << Const(4, width: 5)) |
        (headRem.zeroExtend(5) << Const(2, width: 5)) |
        Const(3, width: 5);
    final sofLocation = headSof.zeroExtend(5) << Const(4, width: 5);
    addOutput('rx_data', width: 64) <= headData;
    addOutput('rx_keep', width: 8) <=
        mux<Logic>(
          ~headEof | headRem,
          Const(0xff, width: 8),
          Const(0x0f, width: 8),
        );
    addOutput('rx_last') <= headEof;
    addOutput('rx_valid') <= rxHas;
    addOutput('rx_user', width: 22) <=
        (eofLocation.zeroExtend(22) << Const(17, width: 22)) |
            (sofLocation.zeroExtend(22) << Const(10, width: 22)) |
            (headBarHit.zeroExtend(22) << Const(2, width: 22)) |
            (headErrFwd.zeroExtend(22) << Const(1, width: 22)) |
            headEcrcErr.zeroExtend(22);
    addOutput('trn_rx_ready') <= rxDstPin;
    addOutput('link_up_q') <= linkQ;

    // TX. The FIFO takes a beat while tx_ready_q is high. tx_ready_q looks
    // at the read pointer one edge late, so it keeps one entry free for that
    // edge. The head register holds the next beat for the pin flops. The pin
    // flops load the head register on an edge with TRNTDSTRDY high or with
    // TRNTSRCRDY low, and the head register then loads the FIFO head.
    final txReadyQ = Logic(name: 'tx_ready_q');
    final txInPacket = Logic(name: 'tx_in_packet');
    final txPush = (txValid & txReadyQ).named('tx_push');
    final txEntry = [
      txUserPort,
      ~txInPacket,
      txLast,
      txKeep[7],
      txData.slice(31, 0),
      txData.slice(63, 32),
    ].concat().named('tx_entry');
    final txMem = [
      for (var i = 0; i < fifoDepth; i++)
        Logic(name: 'tx_mem$i', width: txEntry.width),
    ];
    final txWr = Logic(name: 'tx_wr', width: ptrBits);
    final txRd = Logic(name: 'tx_rd', width: ptrBits);
    final txHead = txMem.selectIndex(txRd.slice(1, 0)).named('tx_head');
    final txHas = txWr.neq(txRd).named('tx_has');
    // The head register. The SOF, EOF and user bits are low with no beat.
    final headValid = Logic(name: 'tx_head_valid');
    final headBeat = Logic(name: 'tx_head_beat', width: txEntry.width);
    final headNext = [
      txHead.slice(70, 65) & txHas.replicate(6),
      txHead.slice(64, 0),
    ].concat().named('tx_head_next');

    final pinLoad = Logic(name: 'tx_pin_load');
    final (srcReady, srcReadyPin) = drivePin(
      'TRNTSRCRDY',
      headValid,
      ce: pinLoad,
      r: clear,
    );
    pinLoad <= ~srcReady | trnTxDstReady[0];
    final td = drivePins('TRNTD', headBeat.slice(63, 0), ce: pinLoad);
    Logic beatPin(String pin, int bit) =>
        drivePin(pin, headBeat[bit], ce: pinLoad).$2;
    final rem = beatPin('TRNTREM0', 64);
    final eof = beatPin('TRNTEOF', 65);
    final sof = beatPin('TRNTSOF', 66);
    final ecrcGen = beatPin('TRNTECRCGEN', 67);
    final errFwd = beatPin('TRNTERRFWD', 68);
    final str = beatPin('TRNTSTR', 69);
    final srcDsc = beatPin('TRNTSRCDSC', 70);
    final headLoad = (~headValid | pinLoad).named('tx_head_load');

    final txWrNext = (txWr + txPush.zeroExtend(ptrBits)).named('tx_wr_next');
    final txInPacketNext = mux<Logic>(
      txPush,
      ~txLast,
      txInPacket,
    ).named('tx_in_packet_next');
    // Finish the active packet before granting the configuration request.
    // Blocking its remaining data would prevent the grant. The grant comes
    // only when the FIFO, the head register and the pins are empty and no
    // beat can come. The grant flop is one edge after this condition, and
    // tx_ready_q stays low in that time.
    final packetOpen = txInPacketNext.named('tx_packet_open');
    final grantPre = Logic(name: 'tx_cfg_grant_pre');
    final grant = drivePin('TRNTCFGGNT', grantPre, r: clear).$2;

    Sequential(clk, [
      If(
        clear,
        then: [
          txWr < Const(0, width: ptrBits),
          txRd < Const(0, width: ptrBits),
          txInPacket < Const(0),
          txReadyQ < Const(0),
          headValid < Const(0),
          grantPre < Const(0),
        ],
        orElse: [
          txWr < txWrNext,
          txInPacket < txInPacketNext,
          txReadyQ < (txWrNext - txRd).lt(fifoDepth) & (~cfgReqQ | packetOpen),
          If(
            headLoad,
            then: [
              headValid < txHas,
              headBeat < headNext,
              txRd < txRd + txHas.zeroExtend(ptrBits),
            ],
          ),
          grantPre <
              cfgReqQ &
                  ~packetOpen &
                  ~srcReady &
                  ~headValid &
                  txWrNext.eq(txRd),
        ],
      ),
      for (var i = 0; i < fifoDepth; i++)
        If(txPush & txWr.slice(1, 0).eq(i), then: [txMem[i] < txEntry]),
    ]);

    addOutput('tx_ready') <= txReadyQ;
    addOutput('tx_idle') <= ~srcReady & ~headValid & ~txHas & ~txInPacket;
    addOutput('trn_tx_data', width: 128) <= td.zeroExtend(128);
    addOutput('trn_tx_rem', width: 2) <= rem.zeroExtend(2);
    addOutput('trn_tx_sof') <= sof;
    addOutput('trn_tx_eof') <= eof;
    addOutput('trn_tx_src_ready') <= srcReadyPin;
    addOutput('trn_tx_src_dsc') <= srcDsc;
    addOutput('trn_tx_err_fwd') <= errFwd;
    addOutput('trn_tx_str') <= str;
    addOutput('trn_tx_ecrc_gen') <= ecrcGen;
    addOutput('trn_tx_cfg_grant') <= grant;
  }
}
