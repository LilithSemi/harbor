import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../bus/port/memory_port.dart';
import '../bus/port/memory_waist.dart';
import '../bus/port/waist_arbiter.dart';
import '../bus/port/waist_upsizer.dart';
import '../clock/cdc.dart';
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/idelay_ctrl.dart';
import '../soc/svd.dart';
import '../soc/target.dart';
import 'ethernet/eth_byte_stream.dart';
import 'ethernet/eth_config.dart';
import 'ethernet/eth_constraint.dart';
import 'ethernet/eth_dma_rx.dart';
import 'ethernet/eth_dma_tx.dart';
import 'ethernet/eth_frame_fifo.dart';
import 'ethernet/eth_mac_rx.dart';
import 'ethernet/eth_mac_tx.dart';
import 'ethernet/eth_mdio.dart';
import 'ethernet/eth_phy_gmii.dart';
import 'ethernet/eth_phy_mii.dart';
import 'ethernet/eth_phy_rgmii.dart';
import 'ethernet/eth_phy_rmii.dart';
import 'ethernet/eth_phy_rx_stage.dart';
import 'ethernet/eth_regs.dart';
import 'registers/ethernet_registers.dart';

/// Ethernet MAC with descriptor DMA.
///
/// The MAC has a 32-bit register port `bus` with the map in [HarborEthReg],
/// a memory master port `dma` of [dmaDataWidth] bits, the MDIO pins, an
/// `interrupt` output, the PHY reset `phy_rst_n` and the pins of the PHY
/// front end that [HarborEthernetConfig.phy] selects:
///
/// - MII: inputs `mii_tx_clk`, `mii_rx_clk`, `mii_rxd`, `mii_rx_dv`,
///   `mii_rx_er`, `mii_crs`, `mii_col`. Outputs `mii_txd`, `mii_tx_en`,
///   `mii_tx_er`.
/// - RMII: inputs `rmii_ref_clk`, `rmii_rxd`, `rmii_crs_dv`, `rmii_rx_er`.
///   Outputs `rmii_txd`, `rmii_tx_en`.
/// - RGMII: inputs `clk125`, `clk125_90`, `rgmii_rxc`, `rgmii_rxd`,
///   `rgmii_rx_ctl`, and `clk200` when the front end builds an IDELAYCTRL.
///   Outputs `rgmii_txc`, `rgmii_txd`, `rgmii_tx_ctl`.
/// - GMII: inputs `clk125`, `gmii_tx_clk`, `gmii_rx_clk`, `gmii_rxd`,
///   `gmii_rx_dv`, `gmii_rx_er`, `gmii_crs`, `gmii_col`, and `clk200` when
///   the front end builds an IDELAYCTRL. Outputs `gmii_gtx_clk`,
///   `gmii_txd`, `gmii_tx_en`, `gmii_tx_er`, and `gmii_tx_sel`, which is
///   high while TX uses the 1000 Mbps path, `gmii_tx_stall` and
///   `gmii_idelay_rdy`, both on the sys clock. STATUS [9:8] shows the TX
///   speed in use, bit 10 `gmii_tx_stall` and bit 11 `gmii_idelay_rdy`.
///   See [HarborEthPhyGmii].
///
/// With [idelayCtrl] false a Xilinx front end with delay taps builds no
/// IDELAYCTRL and has no `clk200`. The MAC then gives
/// [HarborIdelayCtrlUser.rstPort], and a GMII MAC takes
/// [HarborIdelayCtrlUser.rdyPort] for `gmii_idelay_rdy`.
///
/// MDIO uses `mdc`, `mdio_out`, `mdio_oe` and `mdio_in`, and the board
/// makes the pad from them. With `mdioPad` true the MAC has one inout pad
/// `mdio` with a tristate buffer in their place.
///
/// The timing constraints of the PHY pins go into the SoC constraint file
/// when the SoC exposes the PHY pins. See [constraints]. The constraints of
/// the clock domain crossings go into it on Xilinx. See [cdcConstraints].
///
/// The TX and RX DMAs share `dma`. TX requests use ID 0 and RX requests use
/// ID 2, so the responses of the two never mix. The DMAs work on 32-bit
/// words. On a wider port each DMA has a [HarborWaistUpsizer], which puts
/// the words into full beats with the strobes of the bytes in the burst.
/// The outputs `arb_err_bad_id`
/// and `arb_err_w_last` are the sticky diagnostics of the DMA arbiter (see
/// [HarborWaistArbiter]). STATUS bits 6 and 7 show them too. A frame that
/// the TX FIFO drops because the TX clock is lost comes back with TX error
/// code 4.
///
/// `phy_rst_n` is low in reset and for [phyResetHoldMs] after reset, counted
/// on `clk` at [clockFrequency]. CTRL phy_reset starts a new hold, and STATUS
/// phy_reset is 1 while `phy_rst_n` is low. See [HarborEthRegs].
///
/// The MAC cores and the front end reset only with `reset`. CTRL soft_reset
/// resets the FIFOs and the DMAs after the DMAs are idle. It also restarts
/// the FIFO clock watches, so STATUS tx_clk_lost and rx_clk_lost read 0 and
/// a clock that is still lost is found again after the watch time. See
/// [HarborEthRegs].
///
/// The counters count at the MACs. TX_FRAMES counts each frame the TX MAC
/// ended, bad frames too. RX_FRAMES, RX_FCS_ERR, RX_RUNT and RX_OVERSIZE
/// count frames after the address filter, also frames that the RX FIFO
/// drops later (RX_OVERFLOW) or the RX DMA misses (RX_MISSED). Frames in the
/// TX FIFO when the TX clock is lost have a done write-back with no error
/// and are lost. TX_FRAMES shows how many went out.
///
/// Each MAC event crosses to the sys clock as a toggle, so events must be 3
/// sys cycles apart. Frame ends are at least 26 byte times apart, so the
/// sys clock must be at least 15 MHz at 1000 Mbps, 1.5 MHz at 100 Mbps and
/// 0.15 MHz at 10 Mbps. The DMA bandwidth usually asks for more.
class HarborEthernetMac extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborPinConstraintProvider,
        HarborClockRateProvider,
        HarborInputClockConsumer,
        HarborNarrowSlaveOk
    implements HarborIdelayCtrlUser {
  /// MAC configuration.
  final HarborEthernetConfig config;

  /// Base address in the SoC memory map.
  final int baseAddress;

  /// Fabric kind of both ports.
  final HarborFabricKind fabricKind;

  /// Device the MAC is built for.
  final HarborDeviceTarget target;

  /// Register port address width. Decode uses the low 12 bits.
  final int busAddressWidth;

  /// Address width of the DMA master port, 12 to 64.
  final int dmaAddressWidth;

  /// Data width of the DMA master port, 32, 64 or 128. Use the data width
  /// of the fabric, since a fabric does not adapt a master.
  final int dmaDataWidth;

  /// Time in ms that `phy_rst_n` stays low after reset and after a CTRL
  /// phy_reset write. With 0, `phy_rst_n` is low only in reset and CTRL
  /// phy_reset has no effect.
  final int phyResetHoldMs;

  /// True when MDIO is one inout pad `mdio`.
  final bool mdioPad;

  /// A Xilinx front end with delay taps builds its own IDELAYCTRL.
  final bool idelayCtrl;

  /// Rate of `clk` in Hz, or 0 when it is not known. The SoC gives it when
  /// it is 0. The device tree has it as `clock-frequency`, so the driver
  /// can set the MDC divider, and it sets the clock domain crossing
  /// constraints.
  int clockFrequency;

  /// Size of the register window.
  static const windowBytes = HarborEthReg.windowBytes;

  /// Register slave port.
  late final BusSlavePort bus;

  /// DMA memory master port.
  late final HarborMemoryMasterPort dma;

  HarborEthPhyRgmii? _rgmii;
  HarborEthPhyGmii? _gmii;

  /// Interrupt output.
  Logic get interrupt => output('interrupt');

  /// Interrupt output, the same as [interrupt].
  Logic get irq => interrupt;

  // The front end has Xilinx delay lines.
  bool get _delayLines =>
      target is HarborFpgaTarget &&
      switch (config.phy) {
        HarborEthPhy.rgmii =>
          config.rgmiiRxDelayTaps > 0 &&
              (target as HarborFpgaTarget).vendor != HarborFpgaVendor.ecp5,
        HarborEthPhy.gmii => config.gmiiRxDelayTaps > 0,
        _ => false,
      };

  @override
  int? get idelayRefMhz => _delayLines && !idelayCtrl ? 200 : null;

  @override
  bool get ownIdelayCtrl => _delayLines && idelayCtrl;

  @override
  String? get idelayLoc => null;

  HarborEthernetMac({
    required this.baseAddress,
    required this.config,
    required this.fabricKind,
    required this.target,
    this.busAddressWidth = 12,
    this.dmaAddressWidth = 32,
    this.dmaDataWidth = 32,
    this.phyResetHoldMs = 20,
    this.mdioPad = false,
    this.clockFrequency = 0,
    bool crossFabricClock = false,
    this.idelayCtrl = true,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborEthernetMac', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: busAddressWidth,
             dataWidth: 32,
             cross: crossFabricClock,
           ),
           'm$dmaAddressWidth',
           if (dmaDataWidth != 32) 'md$dmaDataWidth',
           if (phyResetHoldMs == 0) 'nr',
           config.phy.name,
           'c${config.hwCaps.toRadixString(16)}',
           'o${config.outstanding}',
           'b${config.burstBeats}',
           if (config.phy == HarborEthPhy.rgmii) ...[
             target.name.replaceAll(RegExp('[^A-Za-z0-9]'), '_'),
             's${config.txClockShift ? 1 : 0}',
             'd${config.rgmiiRxDelayTaps}',
             'p${config.rgmiiPhyRxDelay ? 1 : 0}',
             if (!idelayCtrl) 'nc',
           ],
           if (config.phy == HarborEthPhy.gmii) ...[
             target.name.replaceAll(RegExp('[^A-Za-z0-9]'), '_'),
             'd${config.gmiiRxDelayTaps}',
             if (!idelayCtrl) 'nc',
           ],
           if (!config.phy.gigabit && target.blockRam != null)
             target.blockRam!.name,
           if (mdioPad) 'pad',
         ]),
         name: name ?? 'ethernet',
       ) {
    if (dmaAddressWidth < 12 || dmaAddressWidth > 64) {
      throw ArgumentError.value(
        dmaAddressWidth,
        'dmaAddressWidth',
        'must be 12 to 64',
      );
    }
    if (![32, 64, 128].contains(dmaDataWidth)) {
      throw ArgumentError.value(
        dmaDataWidth,
        'dmaDataWidth',
        'must be 32, 64 or 128',
      );
    }
    if (phyResetHoldMs < 0) {
      throw ArgumentError.value(
        phyResetHoldMs,
        'phyResetHoldMs',
        'must be 0 or more',
      );
    }
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final irqOut = addOutput('interrupt');
    final mdcOut = addOutput('mdc');
    final Logic mdioIn;
    final Logic mdioOut;
    final Logic mdioOe;
    if (mdioPad) {
      createPort('mdio', PortDirection.inOut);
      mdioIn = inOut('mdio');
      mdioOut = Logic(name: 'mdio_o');
      mdioOe = Logic(name: 'mdio_t');
      inOut('mdio') <= TriStateBuffer(mdioOut, enable: mdioOe).out;
    } else {
      createPort('mdio_in', PortDirection.input);
      mdioIn = input('mdio_in');
      mdioOut = addOutput('mdio_out');
      mdioOe = addOutput('mdio_oe');
    }

    final fabricClock = BusSlavePort.fabricClockInputs(
      this,
      cross: crossFabricClock,
    );
    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: busAddressWidth,
      dataWidth: 32,
      fabricClock: fabricClock,
    );
    final waistConfig = HarborMemoryWaistConfig(
      addressWidth: dmaAddressWidth,
      dataWidth: 32,
      idWidth: 1,
      outstanding: config.outstanding,
    );
    dma = HarborMemoryMasterPort.create(
      module: this,
      name: 'dma',
      kind: fabricKind,
      config: HarborMemoryWaistConfig(
        addressWidth: dmaAddressWidth,
        dataWidth: dmaDataWidth,
        idWidth: HarborWaistArbiter.indexBits(2) + waistConfig.idWidth,
        outstanding: config.outstanding,
      ),
      clk: input('clk'),
      reset: input('reset'),
      fabricClock: fabricClock,
    );

    final clk = input('clk');
    final resetIn = crossFabricClock
        ? (bus.reset | dma.reset).named('core_reset')
        : bus.reset;
    // A registered copy of the reset, so the long reset net ends at one flop.
    final reset = Logic(name: 'sys_reset_r');
    Sequential(clk, [reset < resetIn]);
    _clk = clk;
    _reset = reset;
    addOutput('phy_rst_n') <= _phyRstN;

    // Values from blocks that are built after the register file.
    Logic fwd(String n, [int w = 1]) => Logic(name: n, width: w);
    const iw = HarborEthDmaTx.indexWidth;
    final txHead = fwd('tx_head', iw);
    final rxHead = fwd('rx_head', iw);
    final txBusy = fwd('tx_busy');
    final rxBusy = fwd('rx_busy');
    final busIdle = fwd('bus_idle');
    final txRingErr = fwd('tx_ring_err');
    final rxRingErr = fwd('rx_ring_err');
    final txDone = fwd('tx_done');
    final txErr = fwd('tx_err');
    final rxDone = fwd('rx_done');
    final rxErr = fwd('rx_err');
    final rxMissed = fwd('rx_missed');
    final txClkLost = fwd('tx_clk_lost');
    final rxClkLost = fwd('rx_clk_lost');
    final rxOverflow = fwd('rx_overflow');
    final busBadId = fwd('bus_bad_id');
    final busWLast = fwd('bus_w_last');
    final evTx = fwd('ev_tx_frame');
    final evRx = fwd('ev_rx_frame');
    final evFcs = fwd('ev_rx_fcs');
    final evRunt = fwd('ev_rx_runt');
    final evOver = fwd('ev_rx_oversize');
    final mdioBusy = fwd('mdio_busy');
    final mdioRdone = fwd('mdio_rdone');
    final mdioRdata = fwd('mdio_rdata', 16);
    final txPathBusy = fwd('tx_path_busy');
    final rxPathBusy = fwd('rx_path_busy');
    final txSpeedAck = config.phy == HarborEthPhy.gmii
        ? fwd('tx_speed_ack', 2)
        : null;
    final txStall = config.phy == HarborEthPhy.gmii ? fwd('tx_stall') : null;
    final idelayRdy = config.phy == HarborEthPhy.gmii
        ? fwd('idelay_rdy')
        : null;

    final regs = HarborEthRegs(
      clk,
      reset,
      config: config,
      dmaAddressWidth: dmaAddressWidth,
      bus: bus,
      txHead: txHead,
      rxHead: rxHead,
      txBusy: txBusy,
      rxBusy: rxBusy,
      busIdle: busIdle,
      txRingErr: txRingErr,
      rxRingErr: rxRingErr,
      txDone: txDone,
      txErr: txErr,
      rxDone: rxDone,
      rxErr: rxErr,
      rxMissed: rxMissed,
      txClkLost: txClkLost,
      rxClkLost: rxClkLost,
      rxOverflow: rxOverflow,
      busBadId: busBadId,
      busWLast: busWLast,
      evTxFrame: evTx,
      evRxFrame: evRx,
      evRxFcs: evFcs,
      evRxRunt: evRunt,
      evRxOversize: evOver,
      mdioBusy: mdioBusy,
      mdioRdone: mdioRdone,
      mdioRdata: mdioRdata,
      txPathBusy: txPathBusy,
      rxPathBusy: rxPathBusy,
      txSpeedAck: txSpeedAck,
      txStall: txStall,
      idelayRdy: idelayRdy,
      phyHold: ~_phyRstN,
      phyResetHold: phyResetHoldMs != 0,
      idelayCalibrates: _delayLines,
    );
    _phyResetStart = regs.phyResetStart;
    // The register file resets one cycle after the port, so its ack stays
    // low in that cycle.
    bus.ack <= regs.ack & ~reset;
    bus.dataOut <= regs.rdata;
    irqOut <= regs.irq;

    final mdio = HarborEthMdio(
      clk,
      reset,
      config: config,
      start: regs.mdioStart,
      write: regs.mdioWrite,
      phy: regs.mdioPhy,
      reg: regs.mdioReg,
      wdata: regs.mdioWdata,
      div: regs.mdioDiv,
      mdioIn: mdioIn,
      c45: config.mdioC45 ? regs.mdioC45 : null,
      devad: config.mdioC45 ? regs.mdioDevad : null,
      addr: config.mdioC45 ? regs.mdioAddr : null,
    );
    mdioBusy <= mdio.busy;
    mdioRdone <= mdio.rdone;
    mdioRdata <= mdio.rdata;
    mdcOut <= mdio.mdc;
    mdioOut <= mdio.mdioOut;
    mdioOe <= mdio.mdioOe;

    final stream = HarborEthByteStream();
    _frontEnd(stream, reset, regs.speed);
    if (txSpeedAck != null) {
      txSpeedAck <=
          harborEthPhySpeedSync(_gmii!.txSpeed, clk, reset, 0, 'tx_ack');
      txStall! <= _sync('tx_stall', _gmii!.txStall, clk, reset);
      idelayRdy! <= _sync('idelay_rdy', _gmii!.idelayRdy, clk, reset);
      addOutput('gmii_tx_stall') <= txStall;
      addOutput('gmii_idelay_rdy') <= idelayRdy;
    }

    // Soft reset reaches the FIFOs, the DMAs and the bus arbiter.
    final dpReset = Logic(name: 'datapath_reset');
    Sequential(clk, [dpReset < resetIn | regs.softReset]);

    // TX path.
    final macInReady = fwd('mac_in_ready');
    final txW = HarborMemoryWaist(waistConfig);
    final fifoWReady = fwd('tx_fifo_w_ready');
    final fifoWDrop = fwd('tx_fifo_w_drop');
    final fifoWFree = fwd(
      'tx_fifo_w_free',
      (config.txFifoBytes ~/ 4).bitLength,
    );
    final dmaTx = HarborEthDmaTx(
      clk,
      dpReset,
      waist: txW,
      config: config,
      ringBase: regs.txRingBase,
      ringSize: regs.txRingSize,
      tail: regs.txTail,
      txEn: regs.txEn,
      ringReset: regs.txRingReset,
      wReady: fifoWReady,
      wFree: fifoWFree,
      txClkLost: fifoWDrop,
    );
    final txFifo = HarborEthTxFrameFifo(
      clk,
      dpReset,
      stream.txClk,
      stream.txReset,
      bytes: config.txFifoBytes,
      wValid: dmaTx.wValid,
      wData: dmaTx.wData,
      wBytes: dmaTx.wBytes,
      wLast: dmaTx.wLast,
      wErr: dmaTx.wErr,
      inReady: macInReady,
      clkLostClear: regs.txClkLostClear,
      target: target,
    );
    fifoWReady <= txFifo.wReady;
    fifoWDrop <= txFifo.wDrop;
    fifoWFree <= txFifo.wFree;
    // The MAC cores take registered copies of the PHY side resets, so they
    // can be far from the front end.
    final txCoreReset = Logic(name: 'tx_core_reset');
    Sequential(stream.txClk, [txCoreReset < stream.txReset]);
    final rxCoreReset = Logic(name: 'rx_core_reset');
    Sequential(stream.rxClk, [rxCoreReset < stream.rxReset]);
    final macTx = HarborEthMacTx(
      stream.txClk,
      txCoreReset,
      config: config,
      txStrobe: stream.txStrobe,
      inValid: txFifo.inValid,
      inData: txFifo.inData,
      inLast: txFifo.inLast,
      inErr: txFifo.inErr,
    );
    macInReady <= macTx.inReady;
    stream.txData <= macTx.txData;
    stream.txEn <= macTx.txEn;
    stream.txEr <= macTx.txEr;

    // RX path.
    final macRx = HarborEthMacRx(
      stream.rxClk,
      rxCoreReset,
      config: config,
      rxStrobe: stream.rxStrobe,
      rxData: stream.rxData,
      rxDv: stream.rxDv,
      rxEr: stream.rxEr,
      rxEn: regs.rxEn,
      macAddr: regs.macAddr,
      mcHash: config.multicastHash ? regs.mcHash : null,
      promisc: config.promiscuous ? regs.promisc : null,
      name: _macRxName,
    );
    final dmaRReady = fwd('rx_dma_r_ready');
    final rxFifo = HarborEthRxFrameFifo(
      stream.rxClk,
      stream.rxReset,
      clk,
      dpReset,
      bytes: config.rxFifoBytes,
      inValid: macRx.outValid,
      inData: macRx.outData,
      inLast: macRx.outLast,
      inStatus: macRx.outStatus,
      rReady: dmaRReady,
      clkLostClear: regs.rxClkLostClear,
      headPad: config.rxHeadPad
          ? _sync('rx_pad', regs.rxPad, stream.rxClk, stream.rxReset)
          : null,
      target: target,
    );
    final rxW = HarborMemoryWaist(waistConfig);
    final dmaRx = HarborEthDmaRx(
      clk,
      dpReset,
      waist: rxW,
      config: config,
      ringBase: regs.rxRingBase,
      ringSize: regs.rxRingSize,
      tail: regs.rxTail,
      rxEn: regs.rxEn,
      keepBad: regs.keepBad,
      ringReset: regs.rxRingReset,
      rValid: rxFifo.rValid,
      rData: rxFifo.rData,
      rBytes: rxFifo.rBytes,
      rLast: rxFifo.rLast,
      rStatus: rxFifo.rStatus,
    );
    dmaRReady <= dmaRx.rReady;

    var sources = [txW, rxW];
    if (dmaDataWidth != 32) {
      final wideConfig = HarborMemoryWaistConfig(
        addressWidth: dmaAddressWidth,
        dataWidth: dmaDataWidth,
        idWidth: waistConfig.idWidth,
        outstanding: config.outstanding,
      );
      sources = [
        for (final (w, n) in [(txW, 'tx'), (rxW, 'rx')])
          HarborWaistUpsizer(
            clk,
            dpReset,
            narrow: w,
            wide: HarborMemoryWaist(wideConfig),
            name: '${n}_upsizer',
          ).wide,
      ];
    }
    final arb = HarborWaistArbiter(
      clk,
      dpReset,
      sources: sources,
      out: dma.waist,
    );

    txHead <= dmaTx.head;
    rxHead <= dmaRx.head;
    txBusy <= dmaTx.busy;
    rxBusy <= dmaRx.busy;
    busIdle <= arb.idle;
    busBadId <= arb.errBadId;
    busWLast <= arb.errWLast;
    addOutput('arb_err_bad_id') <= arb.errBadId;
    addOutput('arb_err_w_last') <= arb.errWLast;
    txRingErr <= dmaTx.ringErr;
    rxRingErr <= dmaRx.ringErr;
    txDone <= dmaTx.txDone;
    txErr <= dmaTx.txErr;
    rxDone <= dmaRx.rxDone;
    rxErr <= dmaRx.rxErr;
    rxMissed <= dmaRx.rxMissed;
    txClkLost <= txFifo.clkLost;
    rxClkLost <= rxFifo.clkLost;
    rxOverflow <= rxFifo.rxOverflow;

    // Each MAC event crosses to the sys clock as its own toggle.
    Logic sysPulse(String n, Logic phyClk, Logic phyReset, Logic ev) =>
        _toggleSync(n, phyClk, phyReset, ev, clk, reset);
    evTx <=
        sysPulse('tx_frame', stream.txClk, stream.txReset, macTx.txFrameDone);
    final rxEnd = (macRx.outValid & macRx.outLast).named('rx_frame_end');
    final st = macRx.outStatus;
    final bad = (st.getRange(0, 4).or()).named('rx_frame_bad');
    for (final (ev, n, cond) in [
      (evRx, 'rx_good', ~bad),
      (evFcs, 'rx_fcs', st[0]),
      (evRunt, 'rx_runt', st[1]),
      (evOver, 'rx_oversize', st[2]),
    ]) {
      ev <= sysPulse(n, stream.rxClk, stream.rxReset, rxEnd & cond);
    }

    // Path busy bits for STATUS running. The TX FIFO sys side counts its
    // words, the PHY sides come through synchronizers. The sys side holds
    // its bit 3 cycles longer, so that a word that moves to the TX side is
    // seen on one of the two at all times. The RX side also stays busy while
    // the RX MAC sees rx_en, since it can start a frame until then.
    final txPhyBusy = Logic(name: 'tx_phy_busy');
    Sequential(stream.txClk, reset: stream.txReset, [
      txPhyBusy < txFifo.outBusy | macTx.busy,
    ]);
    final rxPhyBusy = Logic(name: 'rx_phy_busy');
    Sequential(stream.rxClk, reset: stream.rxReset, [
      rxPhyBusy < macRx.busy | macRx.enabled,
    ]);
    final words = config.txFifoBytes ~/ 4;
    final notEmpty = txFifo.wFree
        .neq(Const(words - 1, width: txFifo.wFree.width))
        .named('tx_fifo_not_empty');
    final hold = Logic(name: 'tx_fifo_hold', width: 3);
    Sequential(clk, reset: reset, [
      hold < [hold.getRange(0, 2), notEmpty].concat(),
    ]);
    txPathBusy <=
        notEmpty | hold.or() | _sync('tx_phy_busy', txPhyBusy, clk, reset);
    rxPathBusy <= _sync('rx_phy_busy', rxPhyBusy, clk, reset);
  }

  /// The hold time and the clock rate make the hold counter, so both are in
  /// the name.
  @override
  String get definitionName => phyResetHoldMs == 0
      ? super.definitionName
      : '${super.definitionName}_h${phyResetHoldMs}_f$clockFrequency';

  late final Logic _clk;
  late final Logic _reset;
  late final Logic _phyResetStart;
  final _phyRstN = Logic(name: 'phy_rst_n_r');

  /// Cycles of `clk` in the PHY reset hold, 0 with no hold. Throws when the
  /// hold is on and [clockFrequency] is 0.
  int get phyResetHoldCycles {
    if (phyResetHoldMs == 0) return 0;
    if (clockFrequency <= 0) {
      throw StateError(
        '$name: phyResetHoldMs $phyResetHoldMs needs the clk frequency. Give '
        'clockFrequency, add the MAC to a SoC clock domain with a known rate, '
        'or set phyResetHoldMs to 0.',
      );
    }
    return (clockFrequency * phyResetHoldMs + 999) ~/ 1000;
  }

  // The SoC gives the clock frequency after the constructor, so the hold
  // counter is made at build time.
  void _buildPhyReset() {
    final cycles = phyResetHoldCycles;
    if (cycles == 0) {
      Sequential(_clk, reset: _reset, [_phyRstN < Const(1)]);
      return;
    }
    final count = Logic(name: 'phy_hold_count', width: cycles.bitLength);
    final load = Const(cycles, width: count.width);
    Sequential(
      _clk,
      reset: _reset,
      resetValues: {count: load},
      [
        If.block([
          Iff(_phyResetStart, [count < load]),
          ElseIf(count.neq(0), [count < count - 1]),
        ]),
        _phyRstN < count.eq(0) & ~_phyResetStart,
      ],
    );
  }

  static Logic _sync(String name, Logic src, Logic clk, Logic reset) {
    final s = HarborCdcSync(name: '${name}_sync');
    s.input('async_in').srcConnection! <= src;
    s.input('dst_clk').srcConnection! <= clk;
    s.input('dst_reset').srcConnection! <= reset;
    return s.syncOut;
  }

  void _frontEnd(HarborEthByteStream stream, Logic reset, Logic speed) {
    Logic inPort(String n, [int w = 1]) {
      createPort(n, PortDirection.input, width: w);
      return input(n);
    }

    switch (config.phy) {
      case HarborEthPhy.mii:
        final phy = HarborEthPhyMii(
          stream,
          reset: reset,
          speed: speed,
          miiTxClk: inPort('mii_tx_clk'),
          miiRxClk: inPort('mii_rx_clk'),
          miiRxd: inPort('mii_rxd', 4),
          miiRxDv: inPort('mii_rx_dv'),
          miiRxEr: inPort('mii_rx_er'),
          miiCrs: inPort('mii_crs'),
          miiCol: inPort('mii_col'),
        );
        addOutput('mii_txd', width: 4) <= phy.txd;
        addOutput('mii_tx_en') <= phy.txEn;
        addOutput('mii_tx_er') <= phy.txEr;
      case HarborEthPhy.rmii:
        final phy = HarborEthPhyRmii(
          stream,
          reset: reset,
          speed: speed,
          rmiiRefClk: inPort('rmii_ref_clk'),
          rmiiRxd: inPort('rmii_rxd', 2),
          rmiiCrsDv: inPort('rmii_crs_dv'),
          rmiiRxEr: inPort('rmii_rx_er'),
        );
        addOutput('rmii_txd', width: 2) <= phy.txd;
        addOutput('rmii_tx_en') <= phy.txEn;
      case HarborEthPhy.rgmii:
        final phy = HarborEthPhyRgmii(
          stream,
          config: config,
          target: target,
          reset: reset,
          speed: speed,
          clk125: inPort('clk125'),
          clk125_90: config.txClockShift ? inPort('clk125_90') : null,
          rgmiiRxc: inPort('rgmii_rxc'),
          rgmiiRxd: inPort('rgmii_rxd', 4),
          rgmiiRxCtl: inPort('rgmii_rx_ctl'),
          clk200: ownIdelayCtrl ? inPort('clk200') : null,
          idelayCtrl: idelayCtrl,
        );
        _rgmii = phy;
        if (idelayRefMhz != null) {
          addOutput(HarborIdelayCtrlUser.rstPort) <=
              phy.output(HarborIdelayCtrlUser.rstPort);
        }
        addOutput('rgmii_txc') <= phy.txc;
        addOutput('rgmii_txd', width: 4) <= phy.txd;
        addOutput('rgmii_tx_ctl') <= phy.txCtl;
      case HarborEthPhy.gmii:
        final phy = HarborEthPhyGmii(
          stream,
          config: config,
          target: target,
          reset: reset,
          speed: speed,
          clk125: inPort('clk125'),
          gmiiTxClk: inPort('gmii_tx_clk'),
          gmiiRxClk: inPort('gmii_rx_clk'),
          gmiiRxd: inPort('gmii_rxd', 8),
          gmiiRxDv: inPort('gmii_rx_dv'),
          gmiiRxEr: inPort('gmii_rx_er'),
          gmiiCrs: inPort('gmii_crs'),
          gmiiCol: inPort('gmii_col'),
          clk200: ownIdelayCtrl ? inPort('clk200') : null,
          idelayCtrlRdy: idelayRefMhz == null
              ? null
              : inPort(HarborIdelayCtrlUser.rdyPort),
          idelayCtrl: idelayCtrl,
        );
        _gmii = phy;
        if (idelayRefMhz != null) {
          addOutput(HarborIdelayCtrlUser.rstPort) <=
              phy.output(HarborIdelayCtrlUser.rstPort);
        }
        addOutput('gmii_gtx_clk') <= phy.gtxClk;
        addOutput('gmii_txd', width: 8) <= phy.txd;
        addOutput('gmii_tx_en') <= phy.txEn;
        addOutput('gmii_tx_er') <= phy.txEr;
        addOutput('gmii_tx_sel') <= phy.txSel;
    }
  }

  /// One sys cycle pulse for each cycle of [event] high on [srcClk]. Events
  /// must be at least 3 sys cycles apart.
  static Logic _toggleSync(
    String name,
    Logic srcClk,
    Logic srcReset,
    Logic event,
    Logic dstClk,
    Logic dstReset,
  ) {
    final tog = Logic(name: '${name}_tog');
    Sequential(srcClk, reset: srcReset, [
      If(event, then: [tog < ~tog]),
    ]);
    final synced = _sync(name, tog, dstClk, dstReset);
    final prev = Logic(name: '${name}_prev');
    Sequential(dstClk, reset: dstReset, [prev < synced]);
    return (synced ^ prev).named('${name}_pulse');
  }

  /// Timing constraints of the PHY pins. See [HarborEthPhyMii.constraints],
  /// [HarborEthPhyRmii.constraints], [HarborEthPhyRgmii.constraints] and
  /// [HarborEthPhyGmii.constraints].
  List<HarborEthClockConstraint> constraints({
    String Function(String pin)? topPort,
    String? instance,
  }) => switch (config.phy) {
    HarborEthPhy.mii => HarborEthPhyMii.constraints(topPort: topPort),
    HarborEthPhy.rmii => HarborEthPhyRmii.constraints(topPort: topPort),
    HarborEthPhy.rgmii => _rgmii!.constraints(
      topPort: topPort,
      instance: instance,
    ),
    HarborEthPhy.gmii => _gmii!.constraints(
      topPort: topPort,
      instance: instance,
    ),
  };

  /// Constraints of the clock domain crossings between `clk` and the PHY
  /// clocks.
  ///
  /// Each synchronizer first stage gets a data path delay of at most one
  /// period of the source clock, and each gray code bus also a skew of at
  /// most the smaller of the two periods. [sysPeriodNs] is the period of
  /// `clk`. The PHY periods are 40 ns for MII, 20 ns for RMII and 8 ns for
  /// RGMII and GMII. The asynchronous presets of the reset synchronizers get
  /// no timing check. The patterns use the register names that synthesis
  /// keeps, below the MAC instance [instance].
  List<HarborEthClockConstraint> cdcConstraints({
    required double sysPeriodNs,
    String? instance,
    bool vivado = false,
  }) {
    final phyNs = switch (config.phy) {
      HarborEthPhy.mii => 40.0,
      HarborEthPhy.rmii => 20.0,
      HarborEthPhy.rgmii || HarborEthPhy.gmii => 8.0,
    };
    String at(String path) => instance == null ? '*$path' : '*$instance/*$path';
    const regs = 'eth_regs/';
    const txFifo = 'eth_tx_frame_fifo/';
    const rxFifo = 'eth_rx_frame_fifo/';
    final list = <HarborEthClockConstraint>[];
    void cross(
      List<String> from,
      List<String> to,
      double ns, {
      bool gray = false,
    }) {
      final f = [for (final c in from) at(c)];
      final t = [for (final c in to) at(c)];
      list.add(
        HarborEthClockConstraint(
          kind: HarborEthClockConstraintKind.maxDelay,
          clock: '',
          ports: const [],
          fromCells: f,
          toCells: t,
          maxNs: ns,
        ),
      );
      if (gray) {
        list.add(
          HarborEthClockConstraint(
            kind: HarborEthClockConstraintKind.busSkew,
            clock: '',
            ports: const [],
            fromCells: f,
            toCells: t,
            maxNs: sysPeriodNs < phyNs ? sysPeriodNs : phyNs,
          ),
        );
      }
    }

    // From clk to the PHY clocks.
    cross(['${regs}rx_en_r*'], ['rx_en_sync/sync_stage_0*'], sysPeriodNs);
    cross(
      ['${regs}mac_lo*', '${regs}mac_hi*'],
      ['mac_addr_sync/sync_stage_0*'],
      sysPeriodNs,
    );
    if (config.multicastHash) {
      cross(
        ['${regs}hash_lo*', '${regs}hash_hi*'],
        ['mc_hash_sync/sync_stage_0*'],
        sysPeriodNs,
      );
    }
    if (config.promiscuous) {
      cross(
        ['${regs}ctrl_promisc*'],
        ['promisc_sync/sync_stage_0*'],
        sysPeriodNs,
      );
    }
    if (config.rxHeadPad) {
      cross(
        ['${regs}ctrl_rx_pad*'],
        ['rx_pad_sync/sync_stage_0*'],
        sysPeriodNs,
      );
    }
    final speedSyncs = switch (config.phy) {
      HarborEthPhy.mii => const <String>[],
      HarborEthPhy.rmii => const ['eth_phy_rmii/speed'],
      HarborEthPhy.rgmii => const ['tx_speed', 'rx_speed'],
      HarborEthPhy.gmii => const ['tx_speed', 'rx_speed'],
    };
    if (speedSyncs.isNotEmpty) {
      cross(
        ['${regs}ctrl_speed*'],
        [for (final n in speedSyncs) '${n}_sync/sync_stage_0*'],
        sysPeriodNs,
      );
    }
    cross(
      ['${txFifo}w_frames_gray*'],
      ['${txFifo}frames_s0*'],
      sysPeriodNs,
      gray: true,
    );
    cross(
      ['${rxFifo}r_ptr_gray*'],
      ['${rxFifo}r_gray_s0*'],
      sysPeriodNs,
      gray: true,
    );

    // From the PHY clocks to clk.
    cross(['${txFifo}f_ptr_gray*'], ['${txFifo}f_gray_s0*'], phyNs, gray: true);
    cross(
      ['${rxFifo}w_frames_gray*'],
      ['${rxFifo}frames_s0*'],
      phyNs,
      gray: true,
    );
    cross(['${rxFifo}ovf_tog*'], ['${rxFifo}ovf_s0*'], phyNs);
    for (final f in [txFifo, rxFifo]) {
      cross(['${f}phy_div*'], ['${f}phy_tog_s0*'], phyNs);
    }
    for (final n in [
      'tx_frame',
      'rx_good',
      'rx_fcs',
      'rx_runt',
      'rx_oversize',
    ]) {
      cross(['${n}_tog*'], ['${n}_sync/sync_stage_0*'], phyNs);
    }
    for (final n in ['tx_phy_busy', 'rx_phy_busy']) {
      cross(['$n*'], ['${n}_sync/sync_stage_0*'], phyNs);
    }
    if (config.phy == HarborEthPhy.gmii) {
      const gmii = 'eth_phy_gmii/';
      const f = '${gmii}tx_slow_fifo/';
      cross(['${gmii}tx_mode*'], ['tx_ack_speed_sync/sync_stage_0*'], phyNs);
      cross(['${gmii}tx_stall_r*'], ['tx_stall_sync/sync_stage_0*'], phyNs);
      if (idelayRefMhz != null) {
        // The RDY flop of the SoC IDELAYCTRL is in the SoC top.
        list.add(
          HarborEthClockConstraint(
            kind: HarborEthClockConstraintKind.maxDelay,
            clock: '',
            ports: const [],
            fromCells: const ['${HarborIdelayCtrlUser.rdyFlop}*'],
            toCells: [at('idelay_rdy_sync/sync_stage_0*')],
            maxNs: 5.0,
          ),
        );
      } else if (ownIdelayCtrl) {
        cross(['${gmii}idelay_rdy_r*'], ['idelay_rdy_sync/sync_stage_0*'], 5.0);
      }
      // Between clk125 and gmii_tx_clk. The I/O registers on clk125 sample
      // the nibble path, and a short path keeps the pins in the MII output
      // window of 25 ns after the gmii_tx_clk rise.
      for (final (from, to) in [
        ('${f}wr_ptr_gray*', '${f}wr_gray_sync0*'),
        ('${f}rd_ptr_gray*', '${f}rd_gray_sync0*'),
      ]) {
        list.add(
          HarborEthClockConstraint(
            kind: HarborEthClockConstraintKind.maxDelay,
            clock: '',
            ports: const [],
            fromCells: [at(from)],
            toCells: [at(to)],
            maxNs: 8.0,
          ),
        );
        list.add(
          HarborEthClockConstraint(
            kind: HarborEthClockConstraintKind.busSkew,
            clock: '',
            ports: const [],
            fromCells: [at(from)],
            toCells: [at(to)],
            maxNs: 8.0,
          ),
        );
      }
      if (vivado) {
        list.add(
          HarborEthClockConstraint(
            kind: HarborEthClockConstraintKind.maxDelay,
            clock: '',
            ports: const [],
            fromCells: [at('${f}mem_*')],
            toCells: [
              at('${gmii}txs_d*'),
              at('${gmii}txs_hi*'),
              at('${gmii}txs_en*'),
              at('${gmii}txs_er*'),
            ],
            maxNs: phyNs,
          ),
        );
      }
      list.add(
        HarborEthClockConstraint(
          kind: HarborEthClockConstraintKind.maxDelay,
          clock: '',
          ports: const [],
          fromCells: [
            at('${gmii}txs_d*'),
            at('${gmii}txs_en*'),
            at('${gmii}txs_er*'),
          ],
          toCells: [
            at('${gmii}txd_oddr_*'),
            at('${gmii}tx_en_oddr*'),
            at('${gmii}tx_er_oddr*'),
          ],
          maxNs: 6.0,
        ),
      );
    }
    list.add(
      HarborEthClockConstraint(
        kind: HarborEthClockConstraintKind.falsePath,
        clock: '',
        ports: const [],
        toPins: [at('_rst_sync_*/PRE'), at('join_reset_sync_*/PRE')],
      ),
    );
    return list;
  }

  static const _phyPins = {
    HarborEthPhy.mii: [
      'mii_tx_clk',
      'mii_rx_clk',
      'mii_txd',
      'mii_tx_en',
      'mii_tx_er',
      'mii_rxd',
      'mii_rx_dv',
      'mii_rx_er',
    ],
    HarborEthPhy.rmii: [
      'rmii_ref_clk',
      'rmii_txd',
      'rmii_tx_en',
      'rmii_rxd',
      'rmii_crs_dv',
      'rmii_rx_er',
    ],
    HarborEthPhy.rgmii: [
      'rgmii_txc',
      'rgmii_txd',
      'rgmii_tx_ctl',
      'rgmii_rxc',
      'rgmii_rxd',
      'rgmii_rx_ctl',
    ],
    HarborEthPhy.gmii: [
      'gmii_gtx_clk',
      'gmii_tx_clk',
      'gmii_txd',
      'gmii_tx_en',
      'gmii_tx_er',
      'gmii_rx_clk',
      'gmii_rxd',
      'gmii_rx_dv',
      'gmii_rx_er',
    ],
  };

  /// On openXC7 the RGMII and GMII receive domain runs on a BUFR, and
  /// nextpnr does not carry the pin clock through it. This gives the rate
  /// of that net at 1000 Mbps. Yosys keeps the RX core clock port name after
  /// flatten, and drops the names inside the front end.
  @override
  Map<String, double> clockRates(String instance) =>
      switch ((target, config.phy)) {
        (
          HarborFpgaTarget(vendor: HarborFpgaVendor.openXc7),
          HarborEthPhy.rgmii || HarborEthPhy.gmii,
        ) =>
          {'$instance.$_macRxName.clk': 125.0},
        _ => const {},
      };

  static const _macRxName = 'eth_mac_rx';

  /// The PHY pin constraints when every PHY pin is on the top level, and
  /// the clock domain crossing constraints. They are XDC lines on Xilinx
  /// and LPF lines on ECP5. LPF has only the clock periods.
  ///
  /// The period of `clk` is [clockFrequency], or the target frequency when
  /// it is 0.
  @override
  List<String> pinConstraints(
    HarborFpgaTarget target,
    String? Function(String port) topPort,
    String instance,
  ) {
    final hz = clockFrequency > 0 ? clockFrequency : target.frequency;
    final pinsOn = _phyPins[config.phy]!.every((p) => topPort(p) != null);
    final list = [
      if (pinsOn)
        ...constraints(topPort: (p) => topPort(p)!, instance: instance),
      if (hz > 0)
        ...cdcConstraints(
          sysPeriodNs: 1e9 / hz,
          instance: instance,
          vivado: target.vendor == HarborFpgaVendor.vivado,
        ),
    ];
    return switch (target.vendor) {
      HarborFpgaVendor.vivado => [
        for (final c in list) ...c.toXdc(flopsOnly: true),
      ],
      HarborFpgaVendor.openXc7 => [for (final c in list) ...c.toXdc()],
      HarborFpgaVendor.ecp5 => [
        for (final c in list)
          if (c.toLpf() case final l?) l,
      ],
      HarborFpgaVendor.ice40 => const [],
      HarborFpgaVendor.cyclone4 => throw UnsupportedError(
        'HarborEthernet has no Cyclone IV pin constraints yet.',
      ),
    };
  }

  /// Throws when the TX DMA cannot keep 1000 Mbps at the sys clock [hz].
  ///
  /// The TX DMA sends at most one buffer read of [HarborEthernetConfig.burstBeats]
  /// words each 4 sys cycles. 1000 Mbps needs 31.25 M words each second.
  static void checkDmaRate(HarborEthernetConfig config, int hz) {
    if (config.maxSpeed != HarborEthSpeed.mbps1000 || hz <= 0) return;
    final wordsPerSecond = config.burstBeats * hz / 4;
    if (wordsPerSecond < 31.25e6) {
      final minHz = (31.25e6 * 4 / config.burstBeats).ceil();
      throw StateError(
        'HarborEthernetMac: burstBeats ${config.burstBeats} at a sys clock '
        'of ${hz / 1e6} MHz gives ${wordsPerSecond / 1e6} M words/s, '
        'less than the 31.25 M words/s of 1000 Mbps. Use more burstBeats '
        'or a sys clock of at least ${minHz / 1e6} MHz.',
      );
    }
  }

  /// Checks the DMA rate against the sys clock, see [checkDmaRate], and
  /// makes the PHY reset hold, see [phyResetHoldCycles].
  @override
  Future<void> build() async {
    final t = target;
    final targetHz = switch (t) {
      HarborFpgaTarget() => t.frequency,
      HarborSimTarget() => t.frequency,
      _ => 0,
    };
    checkDmaRate(config, clockFrequency > 0 ? clockFrequency : targetHz);
    _buildPhyReset();
    await super.build();
  }

  @override
  int get inputClockHz => clockFrequency;

  @override
  void provideInputClockHz(int hz) {
    if (clockFrequency == 0) clockFrequency = hz;
  }

  String get _phyMode => switch (config.phy) {
    HarborEthPhy.mii => 'mii',
    HarborEthPhy.rmii => 'rmii',
    // The names say which delays the PHY adds.
    HarborEthPhy.rgmii =>
      config.txClockShift
          ? (config.rgmiiPhyRxDelay ? 'rgmii-rxid' : 'rgmii')
          : (config.rgmiiPhyRxDelay ? 'rgmii-id' : 'rgmii-txid'),
    HarborEthPhy.gmii => 'gmii',
  };

  Map<String, Object> get _properties => {
    'phy-mode': _phyMode,
    'max-speed': config.maxSpeed.mbps,
    if (clockFrequency > 0) 'clock-frequency': clockFrequency,
  };

  /// Label of the PHY node, unique for each MAC instance.
  String get _phyLabel =>
      '${name.replaceAll(RegExp('[^A-Za-z0-9_]'), '_')}_phy';

  @override
  HarborDeviceTreeNode get dtNode {
    final addr = config.phyAddress;
    return HarborDeviceTreeNode(
      name: 'ethernet',
      compatible: ['harbor,ethernet-1'],
      reg: BusAddressRange(baseAddress, windowBytes),
      properties: {
        ..._properties,
        if (addr != null) 'phy-handle': HarborDeviceTreeRef(_phyLabel),
      },
      children: [
        HarborDeviceTreeChild(
          name: 'mdio',
          properties: const {'#address-cells': 1, '#size-cells': 0},
          children: [
            if (addr != null)
              HarborDeviceTreeChild(
                name: 'ethernet-phy@${addr.toRadixString(16)}',
                label: _phyLabel,
                properties: {'reg': addr, ...config.phyDtProperties},
              ),
          ],
        ),
      ],
    );
  }

  /// Name of the PHY device under the MDIO device, such as `PH01`.
  String get _acpiPhyName {
    final hex = config.phyAddress!.toRadixString(16).toUpperCase();
    return 'PH${hex.padLeft(2, '0')}';
  }

  @override
  HarborAcpiDevice get acpiDevice {
    final addr = config.phyAddress;
    return HarborAcpiDevice(
      hid: 'PRP0001',
      uid: 0,
      memory: [BusAddressRange(baseAddress, windowBytes)],
      properties: {
        'compatible': ['harbor,ethernet-1'],
        ..._properties,
        if (addr != null)
          'phy-handle': HarborAcpiReference(['MDIO', _acpiPhyName]),
      },
      children: [
        HarborAcpiChild(
          name: 'MDIO',
          children: [
            if (addr != null)
              HarborAcpiChild(
                name: _acpiPhyName,
                adr: addr,
                properties: config.phyDtProperties,
              ),
          ],
        ),
      ],
    );
  }

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'ETH',
    groupName: 'ETH',
    description: 'Ethernet MAC controller',
    baseAddress: baseAddress,
    size: windowBytes,
    registers: harborEthernetRegisters(
      config: config,
      dmaAddressWidth: dmaAddressWidth,
      phyResetHold: phyResetHoldMs != 0,
      idelayCalibrates: _delayLines,
    ),
  );
}
