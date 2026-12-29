import 'package:rohd/rohd.dart';

import '../../blackbox/xilinx/xilinx.dart';
import '../../clock/cdc.dart';
import '../../soc/idelay_ctrl.dart';
import '../../soc/target.dart';
import '../../video/ddr_output.dart';
import 'eth_byte_stream.dart';
import 'eth_config.dart';
import 'eth_constraint.dart';
import 'eth_phy_rx_stage.dart';

/// GMII front end for the Ethernet MAC cores, for 10, 100 and 1000 Mbps.
///
/// The MAC TX runs on [clk125] at all speeds. TXD, TX_EN and TX_ER come
/// from output registers in the I/O cells on [clk125]. At 1000 Mbps the MAC
/// sends one byte on each clock straight to these registers, and
/// `gmii_gtx_clk` is [clk125] inverted by a DDR output register, so its
/// rising edge is half a clock after the data changes.
///
/// At 10 and 100 Mbps the PHY drives `gmii_tx_clk` at 2.5 or 25 MHz. An
/// asynchronous FIFO of [txFifoDepth] bytes moves the MAC bytes from
/// [clk125] to that clock. The MAC strobe is high only when the FIFO has
/// space, so the write side keeps the FIFO almost full, also with idle
/// bytes. On `gmii_tx_clk` the nibble path takes one byte for each 2
/// clocks and sends the low nibble first on TXD[3:0]. TXD[7:4] and
/// `gmii_tx_clk` stay low. The I/O registers on [clk125] sample the nibble
/// path, so a change gets to the pins in at most one [clk125] period.
///
/// A new [speed] takes effect between frames. On the [clk125] side the
/// change waits until the MAC is idle, and at 10 and 100 Mbps also until
/// the FIFO holds only idle bytes. When no FIFO space comes for 255 clocks,
/// for example because `gmii_tx_clk` stopped, the change does not wait. The
/// value in use is on `tx_speed`, and `tx_sel` is high at 1000 Mbps. The
/// front end does not use `gmii_tx_clk` at 1000 Mbps, so the PHY can stop it.
/// While that wait is active at 10 or 100 Mbps, `tx_stall` is high. A frame
/// in the MAC cannot end then, and a new [speed] ends the stall. Both FIFO
/// sides stay in reset while TX uses 1000 Mbps.
///
/// Receive uses the RGMII structure. On Xilinx a BUFIO on `gmii_rx_clk`
/// clocks the input registers in the I/O cells, and a BUFR clocks the
/// receive domain, so the RX pins must be in the clock region of
/// `gmii_rx_clk`. [HarborEthernetConfig.gmiiRxDelayTaps] above 0 puts a
/// fixed IDELAYE2 on RXD, RX_DV and RX_ER. With [idelayCtrl] true the front
/// end builds an IDELAYCTRL on [clk200], which must be 200 MHz. With
/// [idelayCtrl] false it gives the RST that it needs on
/// [HarborIdelayCtrlUser.rstPort], takes RDY on [idelayCtrlRdy], and its
/// delay lines are in the group [HarborIdelayCtrlUser.group]. At 1000
/// Mbps one byte comes in on each clock. At 10 and 100 Mbps the nibbles on
/// RXD[3:0] become bytes, the low nibble first, and the first `0xD` nibble
/// of the SFD sets the alignment.
///
/// [speed] is 2 for 1000 Mbps, 1 for 100 Mbps and 0 for 10 Mbps. CRS and
/// COL are only for half duplex, which this front end does not support, so
/// it ignores them. The PHY must not advertise half duplex.
///
/// The IDELAYCTRL reset is set by `reset` and ends after 16 [clk200] edges,
/// so it always covers running reference clock edges. `idelay_rdy` is the
/// RDY output on [clk200], [idelayCtrlRdy], or high with no delay taps.
class HarborEthPhyGmii extends Module {
  /// Configuration of the MAC that contains this front end.
  final HarborEthernetConfig config;

  /// Device the front end is built for.
  final HarborDeviceTarget target;

  /// Bytes in the TX FIFO to `gmii_tx_clk`.
  static const txFifoDepth = 8;

  /// Free FIFO entries below which the MAC strobe stops. The strobe is a
  /// flop, so 2 pushes can follow the last look at the FIFO level.
  static const txFifoMargin = 2;

  /// Idle bytes that the FIFO side pushes after a frame before a speed
  /// change. With the margin, the last frame byte has then left the FIFO
  /// and the nibble path.
  static const _idleBytes = txFifoDepth + 2;

  /// Transmit clock pin.
  Logic get gtxClk => output('gmii_gtx_clk');

  /// Transmit data pins.
  Logic get txd => output('gmii_txd');

  /// Transmit enable pin.
  Logic get txEn => output('gmii_tx_en');

  /// Transmit error pin.
  Logic get txEr => output('gmii_tx_er');

  /// High while TX uses the 1000 Mbps path, on the [clk125] domain.
  Logic get txSel => output('tx_sel');

  /// The speed that TX uses, on the [clk125] domain.
  Logic get txSpeed => output('tx_speed');

  /// High while TX waits 255 clocks for FIFO space at 10 or 100 Mbps, on the
  /// [clk125] domain. A MAC frame cannot end then, and a speed change ends
  /// the wait.
  Logic get txStall => output('tx_stall');

  /// IDELAYCTRL RDY, or high with no delay taps.
  Logic get idelayRdy => output('idelay_rdy');

  static const _gtxOddrName = 'gtx_clk_oddr';
  static const _rxBufrName = 'rx_bufr';

  HarborEthPhyGmii(
    HarborEthByteStream stream, {
    required this.config,
    required this.target,
    required Logic reset,
    required Logic speed,
    required Logic clk125,
    required Logic gmiiTxClk,
    required Logic gmiiRxClk,
    required Logic gmiiRxd,
    required Logic gmiiRxDv,
    required Logic gmiiRxEr,
    required Logic gmiiCrs,
    required Logic gmiiCol,
    Logic? clk200,
    Logic? idelayCtrlRdy,
    bool idelayCtrl = true,
    super.name = 'eth_phy_gmii',
  }) : super(definitionName: _definitionName(config, target, idelayCtrl)) {
    final xilinx = _xilinxOf(target);
    final taps = xilinx ? config.gmiiRxDelayTaps : 0;
    if (taps > 0 && idelayCtrl && clk200 == null) {
      throw ArgumentError.notNull('clk200');
    }
    if (taps > 0 && !idelayCtrl && idelayCtrlRdy == null) {
      throw ArgumentError.notNull('idelayCtrlRdy');
    }
    final s = HarborEthByteStream()
      ..pairConnectIO(this, stream, PairRole.provider);
    reset = addInput('reset', reset);
    speed = addInput('speed', speed, width: 2);
    final c125 = addInput('clk125', clk125);
    final txClkPin = addInput('gmii_tx_clk', gmiiTxClk);
    final rxClkPin = addInput('gmii_rx_clk', gmiiRxClk);
    final rxdPin = addInput('gmii_rxd', gmiiRxd, width: 8);
    final rxDvPin = addInput('gmii_rx_dv', gmiiRxDv);
    final rxErPin = addInput('gmii_rx_er', gmiiRxEr);
    addInput('gmii_crs', gmiiCrs);
    addInput('gmii_col', gmiiCol);
    final refClk = taps > 0 && idelayCtrl ? addInput('clk200', clk200!) : null;

    final gtxOut = addOutput('gmii_gtx_clk');
    final txdOut = addOutput('gmii_txd', width: 8);
    final txEnOut = addOutput('gmii_tx_en');
    final txErOut = addOutput('gmii_tx_er');

    // Transmit on clk125.
    final tRst = harborCdcJoinReset(c125, reset, Const(0), name: 'tx_rst');
    s.txClk <= c125;
    s.txReset <= tRst;
    final tSpeed = harborEthPhySpeedSync(speed, c125, tRst, 0, 'tx');

    final Logic sclk;
    if (xilinx) {
      final buf = XilinxBufg(name: 'tx_bufg');
      buf.input('I').srcConnection! <= txClkPin;
      sclk = buf.output('O').named('tx_clk_buf');
    } else {
      sclk = txClkPin.named('tx_clk_buf');
    }
    // gmii_tx_clk can be stopped from power up, so the reset starts high.
    final fast = Logic(name: 'tx_fast');
    final sRst = harborCdcJoinReset(
      sclk,
      reset,
      fast,
      name: 'txs_rst',
      powerUpValue: 1,
    );

    final fifo = HarborCdcFifo(
      dataWidth: 10,
      depth: txFifoDepth,
      almostFullMargin: txFifoMargin,
      simReadPowerUp: true,
      name: 'tx_slow_fifo',
    );
    final mode = Logic(name: 'tx_mode', width: 2);
    final push = Logic(name: 'tx_push');
    final idleCnt = Logic(name: 'tx_idle_cnt', width: 4);
    final stallCnt = Logic(name: 'tx_stall_cnt', width: 8);
    final idleSat = idleCnt.eq(_idleBytes).named('tx_idle_sat');
    final stalled = stallCnt.eq(255).named('tx_stalled');
    final wrIdle = (fast | ~s.txEn).named('tx_w_idle');
    final txIdle = mux(
      fast,
      ~s.txEn,
      (idleSat & ~s.txEn) | stalled,
    ).named('tx_idle');
    Sequential(
      c125,
      [
        push < ~fifo.output('wr_almost_full'),
        If(
          push,
          then: [
            stallCnt < 0,
            If(
              wrIdle,
              then: [
                If(~idleSat, then: [idleCnt < idleCnt + 1]),
              ],
              orElse: [idleCnt < 0],
            ),
          ],
          orElse: [
            If(~stalled, then: [stallCnt < stallCnt + 1]),
          ],
        ),
        If(
          txIdle & tSpeed.neq(mode),
          then: [mode < tSpeed, fast < tSpeed.eq(2)],
        ),
      ],
      reset: tRst,
      resetValues: {idleCnt: Const(_idleBytes, width: 4)},
    );
    s.txStrobe <= fast | push;
    final stallR = Logic(name: 'tx_stall_r');
    Sequential(c125, [stallR < stalled & ~fast], reset: tRst);
    addOutput('tx_stall') <= stallR;
    addOutput('tx_sel') <= fast;
    addOutput('tx_speed', width: 2) <= mode;

    fifo.input('wr_clk').srcConnection! <= c125;
    fifo.input('wr_reset').srcConnection! <=
        (tRst | fast).named('tx_fifo_wr_rst');
    fifo.input('wr_en').srcConnection! <= push;
    fifo.input('wr_data').srcConnection! <=
        mux(
          fast,
          Const(0, width: 10),
          [s.txEr, s.txEn, s.txData].concat(),
        ).named('tx_fifo_w');

    // The nibble path on gmii_tx_clk. An empty FIFO at a byte start gives
    // idle nibbles.
    final rdData = fifo.output('rd_data');
    final rdEmpty = fifo.output('rd_empty');
    final phase = Logic(name: 'txs_phase');
    final hi = Logic(name: 'txs_hi', width: 4);
    final sD = Logic(name: 'txs_d', width: 4);
    final sEn = Logic(name: 'txs_en');
    final sEr = Logic(name: 'txs_er');
    fifo.input('rd_clk').srcConnection! <= sclk;
    fifo.input('rd_reset').srcConnection! <= sRst;
    fifo.input('rd_en').srcConnection! <= ~phase;
    Sequential(sclk, [
      If.block([
        Iff(phase, [sD < hi, phase < 0]),
        Iff(rdEmpty, [sD < 0, sEn < 0, sEr < 0]),
        Else([
          sD < rdData.slice(3, 0),
          hi < rdData.slice(7, 4),
          sEn < rdData[8],
          sEr < rdData[9],
          phase < 1,
        ]),
      ]),
    ], reset: sRst);

    Logic outReg(Logic d, String n) {
      if (xilinx) return XilinxOddr(c: c125, d1: d, d2: d, name: n).q;
      final r = Logic(name: '${n}_r');
      Sequential(c125, [r < d], reset: tRst);
      return r;
    }

    final dNext = mux(fast, s.txData, sD.zeroExtend(8)).named('txd_next');
    final enNext = mux(fast, s.txEn, sEn).named('tx_en_next');
    final erNext = mux(fast, s.txEr, sEr).named('tx_er_next');
    txdOut <=
        [for (var i = 0; i < 8; i++) outReg(dNext[i], 'txd_oddr_$i')].rconcat();
    txEnOut <= outReg(enNext, 'tx_en_oddr');
    txErOut <= outReg(erNext, 'tx_er_oddr');
    gtxOut <=
        (xilinx
            ? XilinxOddr(c: c125, d1: Const(0), d2: fast, name: _gtxOddrName).q
            : HarborDdrOutput(
                clk: c125,
                reset: tRst,
                d0: Const(0),
                d1: fast,
                name: _gtxOddrName,
              ).q);

    // Receive. On Xilinx the input registers take the BUFIO clock and the
    // rest of the receive domain the BUFR clock.
    final rclk =
        (xilinx ? XilinxBufr(i: rxClkPin, name: _rxBufrName).o : rxClkPin)
            .named('rx_clk_buf');
    final ioClk = (xilinx ? XilinxBufio(i: rxClkPin, name: 'rx_bufio').o : rclk)
        .named('rx_io_clk');
    final rRst = harborCdcJoinReset(rclk, reset, Const(0), name: 'rx_rst');
    s.rxClk <= rclk;
    s.rxReset <= rRst;

    final rdyOut = addOutput('idelay_rdy');
    if (refClk != null) {
      final ctrlRst = harborCdcJoinReset(
        refClk,
        reset,
        Const(0),
        stages: 16,
        name: 'idelay_rst',
      );
      final rdy = XilinxIdelayctrl(
        refclk: refClk,
        rst: ctrlRst,
        name: 'rx_idelayctrl',
      ).rdy;
      final rdyR = Logic(name: 'idelay_rdy_r');
      Sequential(refClk, [rdyR < rdy]);
      rdyOut <= rdyR;
    } else if (taps > 0) {
      rdyOut <= addInput(HarborIdelayCtrlUser.rdyPort, idelayCtrlRdy!);
      addOutput(HarborIdelayCtrlUser.rstPort) <= reset;
    } else {
      rdyOut <= Const(1);
    }

    Logic inReg(Logic pin, String n) {
      if (!xilinx) {
        final r = Logic(name: '${n}_r');
        Sequential(rclk, [r < pin]);
        return r;
      }
      final d = taps == 0
          ? pin
          : XilinxIdelaye2(
              idatain: pin,
              idelayValue: taps,
              iodelayGroup: idelayCtrl ? null : HarborIdelayCtrlUser.group,
              name: '${n}_idelay',
            ).dataout;
      return XilinxIddr(c: ioClk, d: d, name: '${n}_iddr').q1;
    }

    final rxd = [
      for (var i = 0; i < 8; i++) inReg(rxdPin[i], 'rxd_$i'),
    ].rconcat().named('rx_d');
    final dv = inReg(rxDvPin, 'rx_dv').named('rx_dv_pin');
    final er = inReg(rxErPin, 'rx_er').named('rx_er_pin');

    final rFast = Logic(name: 'rx_fast');
    Sequential(rclk, [
      rFast < harborEthPhySpeedSync(speed, rclk, rRst, 0, 'rx').eq(2),
    ], reset: rRst);

    final gData = Logic(name: 'rx_g_data', width: 8);
    final gDv = Logic(name: 'rx_g_dv');
    final gEr = Logic(name: 'rx_g_er');
    Sequential(rclk, [
      gData < rxd,
      gDv < dv & rFast,
      gEr < er & rFast,
    ], reset: rRst);

    final slow = harborEthPhyNibbleRx(
      rclk,
      rRst,
      rxd: rxd.slice(3, 0),
      rxDv: dv,
      rxEr: er,
      enable: ~rFast,
    );
    s.rxData <= mux(rFast, gData, slow.data);
    s.rxDv <= mux(rFast, gDv, slow.dv);
    s.rxEr <= mux(rFast, gEr, slow.er);
    s.rxStrobe <= mux(rFast, Const(1), slow.strobe);
  }

  /// Timing constraints of the GMII pins at 1000 Mbps.
  ///
  /// [topPort] gives the top-level name of a front end pin, and the clock
  /// names come from it. [instance] is a name in the hierarchical path of
  /// this front end, such as the MAC instance. The values come from IEEE
  /// 802.3 clause 35.4.2.3, which the 88E1111 also gives:
  ///
  /// - RX: the PHY drives RXD, RX_DV and RX_ER with 2.5 ns setup and 0.5 ns
  ///   hold to the RX_CLK rise, so the input delay is 8.0 - 2.5 = 5.5 ns max
  ///   and 0.5 ns min.
  /// - TX: the PHY needs 2.0 ns setup and 0.0 ns hold to the GTX_CLK rise,
  ///   so the output delay is 2.0 ns max and 0.0 ns min. GTX_CLK is the
  ///   inverse of [clk125], so the data has half a clock on each side.
  ///
  /// `gmii_tx_clk` gets a 40 ns clock for 100 Mbps. On Xilinx the list has
  /// a generated clock `<rx_clk>_bufr` on the BUFR output that clocks the
  /// receive domain. The SoC must time the [clk125] net, and the
  /// [clk200] net when the front end builds its own IDELAYCTRL.
  List<HarborEthClockConstraint> constraints({
    String Function(String pin)? topPort,
    String? instance,
  }) {
    final p = topPort ?? (String n) => n;
    String at(String pin) => instance == null ? '*/$pin' : '*$instance/*/$pin';
    final rxClk = p('gmii_rx_clk');
    final txClk = p('gmii_tx_clk');
    final gtx = p('gmii_gtx_clk');
    return [
      HarborEthClockConstraint(
        kind: HarborEthClockConstraintKind.clock,
        clock: rxClk,
        ports: [rxClk],
        periodNs: 8.0,
      ),
      if (_xilinxOf(target))
        HarborEthClockConstraint(
          kind: HarborEthClockConstraintKind.generatedClock,
          clock: '${rxClk}_bufr',
          ports: [rxClk],
          targetPin: at('$_rxBufrName/O'),
        ),
      HarborEthClockConstraint(
        kind: HarborEthClockConstraintKind.clock,
        clock: txClk,
        ports: [txClk],
        periodNs: 40.0,
      ),
      HarborEthClockConstraint(
        kind: HarborEthClockConstraintKind.generatedClock,
        clock: gtx,
        ports: [gtx],
        sourcePin: at('$_gtxOddrName/C'),
        invert: true,
      ),
      HarborEthClockConstraint(
        kind: HarborEthClockConstraintKind.inputDelay,
        clock: rxClk,
        ports: ['${p('gmii_rxd')}[*]', p('gmii_rx_dv'), p('gmii_rx_er')],
        maxNs: 5.5,
        minNs: 0.5,
      ),
      if (target case HarborFpgaTarget(vendor: HarborFpgaVendor.vivado))
        HarborEthClockConstraint(
          kind: HarborEthClockConstraintKind.riseFallFalsePath,
          clock: rxClk,
          ports: [rxClk],
        ),
      HarborEthClockConstraint(
        kind: HarborEthClockConstraintKind.outputDelay,
        clock: gtx,
        ports: ['${p('gmii_txd')}[*]', p('gmii_tx_en'), p('gmii_tx_er')],
        maxNs: 2.0,
        minNs: 0.0,
      ),
      if (target case HarborFpgaTarget(vendor: HarborFpgaVendor.vivado))
        HarborEthClockConstraint(
          kind: HarborEthClockConstraintKind.fallLaunchHoldFalsePath,
          clock: gtx,
          ports: ['${p('gmii_txd')}[*]', p('gmii_tx_en'), p('gmii_tx_er')],
          fromCells: [
            at('txd_oddr_*/C'),
            at('tx_en_oddr/C'),
            at('tx_er_oddr/C'),
          ],
        ),
      if (target case HarborFpgaTarget(vendor: HarborFpgaVendor.vivado)) ...[
        HarborEthClockConstraint(
          kind: HarborEthClockConstraintKind.cdcWaiver,
          clock: txClk,
          ports: const [],
          waiverIds: const ['CDC-13'],
          description:
              'The nibble register and the output register run at the same '
              'rate from one source clock, and the path is bound.',
          fromCells: [at('txs_d*/C'), at('txs_en*/C'), at('txs_er*/C')],
          toPins: [
            for (final n in ['txd_oddr_*', 'tx_en_oddr*', 'tx_er_oddr*'])
              for (final d in ['D1', 'D2']) at('$n/$d'),
          ],
        ),
        HarborEthClockConstraint(
          kind: HarborEthClockConstraintKind.cdcWaiver,
          clock: txClk,
          ports: const [],
          waiverIds: const ['CDC-1'],
          description:
              'The FIFO entry is read after its write pointer crossed, and '
              'the path is bound.',
          fromCells: [at('tx_slow_fifo/mem_*/C')],
          toPins: [
            for (final n in ['txs_d*', 'txs_en*', 'txs_er*']) at('$n/D'),
          ],
        ),
      ],
    ];
  }

  static String _definitionName(
    HarborEthernetConfig config,
    HarborDeviceTarget target,
    bool idelayCtrl,
  ) {
    if (!_xilinxOf(target)) return 'HarborEthPhyGmii_sim';
    final taps = config.gmiiRxDelayTaps;
    return 'HarborEthPhyGmii_xilinx_d$taps'
        '${taps == 0
            ? ''
            : idelayCtrl
            ? '_c'
            : '_s'}';
  }

  static bool _xilinxOf(HarborDeviceTarget target) => switch (target) {
    HarborSimTarget() => false,
    HarborFpgaTarget(vendor: HarborFpgaVendor.vivado) ||
    HarborFpgaTarget(vendor: HarborFpgaVendor.openXc7) => true,
    HarborFpgaTarget(:final vendor) => throw UnsupportedError(
      'HarborEthPhyGmii needs I/O registers and regional clock buffers. It '
      'has them for Xilinx 7-series only, not for ${vendor.name}.',
    ),
    HarborAsicTarget() => throw UnsupportedError(
      'HarborEthPhyGmii has no I/O registers for an ASIC target.',
    ),
  };
}
