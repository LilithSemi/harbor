import 'package:rohd/rohd.dart';

import '../../blackbox/xilinx/xilinx.dart';

/// Converts the 7-series PCIe TRN interface to 64-bit AXI streams.
///
/// The open flow does not time the paths to and from the hard block. Thus a
/// TRN input comes directly from an FDRE flop and a TRN output goes directly
/// into an FDRE flop. [placedFlops] gives their instance names, so that a
/// placement constraint can put them next to the hard block.
///
/// TRNTDSTRDY is the one exception. A TX beat moves on the clock edge where
/// TRNTSRCRDY and TRNTDSTRDY are both high, so the TX pin flops and the TX
/// FIFO read pointer must see TRNTDSTRDY on that edge. These flops are also
/// in [placedFlops].
///
/// Each direction has a [fifoDepth] entry FIFO. A TX beat gets to the pins
/// two cycles after `tx_ready` and `tx_valid`, one cycle more than a single
/// register. An RX beat gets to `rx_valid` two cycles after the hard block
/// sends it, also one cycle more. `tx_ready` and `trn_rx_ready` come from
/// flops.
class HarborPcieTrnAxi extends Module {
  /// Entries of the TX FIFO and of the RX FIFO.
  static const fifoDepth = 4;

  /// PCIE_2_1 pin name (e.g. `TRNTD5`) to the instance name of the FDRE that
  /// drives or samples it. The TX FIFO read pointer flops are `TXRDPTR0` to
  /// `TXRDPTR2`.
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
  }) : super(definitionName: 'HarborPcieTrnAxi') {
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

    Logic pinFlop(String pin, Logic d) {
      final instance = '${pin.toLowerCase()}_ff';
      placedFlops[pin] = instance;
      return XilinxFdre(c: clk, d: d, reserveName: true, name: instance).q;
    }

    Logic pinFlops(String pin, Logic d) =>
        [for (var i = 0; i < d.width; i++) pinFlop('$pin$i', d[i])].rconcat();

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
    final rxDstNext = Logic(name: 'rx_dst_ready_next');
    final rxDst = pinFlop('TRNRDSTRDY', rxDstNext);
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
    // The FIFO must hold every beat that can still come: the beat that can
    // move on this edge, and one beat on the next edge.
    final rxUsed = (rxWrNext - rxRdNext + rxDst.zeroExtend(ptrBits)).named(
      'rx_used',
    );
    rxDstNext <= ~clear & rxUsed.lt(fifoDepth);

    Sequential(clk, [
      rxDstD < rxDst,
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
    addOutput('trn_rx_ready') <= rxDst;
    addOutput('link_up_q') <= linkQ;

    // TX. The pin flops hold a beat until an edge with TRNTDSTRDY high, and
    // then load the head of the FIFO. The FIFO takes a beat while tx_ready_q
    // is high. tx_ready_q looks at the read pointer one edge late, so it
    // keeps one entry free for that edge.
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
    final txRdNext = Logic(name: 'tx_rd_next', width: ptrBits);
    final txRd = pinFlops('TXRDPTR', txRdNext);
    final txHead = txMem.selectIndex(txRd.slice(1, 0)).named('tx_head');
    final txHas = txWr.neq(txRd).named('tx_has');

    final pinNext = <String, Logic>{
      for (final pin in [
        'TRNTSRCRDY',
        'TRNTREM0',
        'TRNTSOF',
        'TRNTEOF',
        'TRNTSRCDSC',
        'TRNTERRFWD',
        'TRNTSTR',
        'TRNTECRCGEN',
        'TRNTCFGGNT',
      ])
        pin: Logic(name: '${pin.toLowerCase()}_next'),
    };
    final tdNext = Logic(name: 'trntd_next', width: 64);
    final pins = {
      for (final MapEntry(:key, :value) in pinNext.entries)
        key: pinFlop(key, value),
    };
    final td = pinFlops('TRNTD', tdNext);
    final srcReady = pins['TRNTSRCRDY']!;
    final pinFree = (~srcReady | trnTxDstReady[0]).named('tx_pin_free');
    final load = (pinFree & txHas).named('tx_load');
    Logic hold(Logic head, Logic current) => mux<Logic>(pinFree, head, current);
    Logic beatBit(int bit, String pin) => hold(txHead[bit] & txHas, pins[pin]!);

    txRdNext <=
        mux<Logic>(
          clear,
          Const(0, width: ptrBits),
          txRd + load.zeroExtend(ptrBits),
        );
    tdNext <= hold(txHead.slice(63, 0), td);
    pinNext['TRNTSRCRDY']! <= ~clear & (txHas | ~pinFree);
    pinNext['TRNTREM0']! <= hold(txHead[64], pins['TRNTREM0']!);
    pinNext['TRNTEOF']! <= beatBit(65, 'TRNTEOF');
    pinNext['TRNTSOF']! <= beatBit(66, 'TRNTSOF');
    pinNext['TRNTECRCGEN']! <= beatBit(67, 'TRNTECRCGEN');
    pinNext['TRNTERRFWD']! <= beatBit(68, 'TRNTERRFWD');
    pinNext['TRNTSTR']! <= beatBit(69, 'TRNTSTR');
    pinNext['TRNTSRCDSC']! <= beatBit(70, 'TRNTSRCDSC');

    final txWrNext = (txWr + txPush.zeroExtend(ptrBits)).named('tx_wr_next');
    final txInPacketNext = mux<Logic>(
      txPush,
      ~txLast,
      txInPacket,
    ).named('tx_in_packet_next');
    // Finish the active packet before granting the configuration request.
    // Blocking its remaining data would prevent the grant. The grant comes
    // only when the FIFO and the pins are empty and no beat can come.
    final packetOpen = txInPacketNext.named('tx_packet_open');
    pinNext['TRNTCFGGNT']! <=
        ~clear & cfgReqQ & ~packetOpen & ~srcReady & txWrNext.eq(txRd);

    Sequential(clk, [
      If(
        clear,
        then: [
          txWr < Const(0, width: ptrBits),
          txInPacket < Const(0),
          txReadyQ < Const(0),
        ],
        orElse: [
          txWr < txWrNext,
          txInPacket < txInPacketNext,
          txReadyQ < (txWrNext - txRd).lt(fifoDepth) & (~cfgReqQ | packetOpen),
        ],
      ),
      for (var i = 0; i < fifoDepth; i++)
        If(txPush & txWr.slice(1, 0).eq(i), then: [txMem[i] < txEntry]),
    ]);

    addOutput('tx_ready') <= txReadyQ;
    addOutput('tx_idle') <= ~srcReady & ~txHas & ~txInPacket;
    addOutput('trn_tx_data', width: 128) <= td.zeroExtend(128);
    addOutput('trn_tx_rem', width: 2) <= pins['TRNTREM0']!.zeroExtend(2);
    addOutput('trn_tx_sof') <= pins['TRNTSOF']!;
    addOutput('trn_tx_eof') <= pins['TRNTEOF']!;
    addOutput('trn_tx_src_ready') <= srcReady;
    addOutput('trn_tx_src_dsc') <= pins['TRNTSRCDSC']!;
    addOutput('trn_tx_err_fwd') <= pins['TRNTERRFWD']!;
    addOutput('trn_tx_str') <= pins['TRNTSTR']!;
    addOutput('trn_tx_ecrc_gen') <= pins['TRNTECRCGEN']!;
    addOutput('trn_tx_cfg_grant') <= pins['TRNTCFGGNT']!;
  }
}
