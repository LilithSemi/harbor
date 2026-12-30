import 'package:rohd/rohd.dart';

import '../../bus/bus_slave_port.dart';
import '../registers/ethernet_registers.dart';
import 'eth_config.dart';
import 'eth_dma_rx.dart' show HarborEthDmaRx;
import 'eth_dma_tx.dart';
import 'eth_mdio.dart';
import 'eth_rx_csum.dart' show HarborEthRxCsum;

/// Register offsets of the Ethernet MAC.
abstract final class HarborEthReg {
  static const id = 0x000;
  static const hwCaps = 0x004;
  static const ctrl = 0x008;
  static const status = 0x00C;
  static const intStatus = 0x010;
  static const intEnable = 0x014;
  static const macLo = 0x018;
  static const macHi = 0x01C;
  static const mcHashLo = 0x020;
  static const mcHashHi = 0x024;
  static const txRingLo = 0x030;
  static const txRingHi = 0x034;
  static const txRingSize = 0x038;
  static const txTail = 0x03C;
  static const txHead = 0x040;
  static const rxRingLo = 0x050;
  static const rxRingHi = 0x054;
  static const rxRingSize = 0x058;
  static const rxTail = 0x05C;
  static const rxHead = 0x060;
  static const mdioCtrl = 0x070;
  static const mdioData = 0x074;
  static const mdioDiv = 0x078;
  static const txFrames = 0x080;
  static const rxFrames = 0x084;
  static const rxFcsErr = 0x088;
  static const rxMissed = 0x08C;
  static const rxOverflow = 0x090;
  static const rxRunt = 0x094;
  static const rxOversize = 0x098;
  static const txPause = 0x09C;
  static const rxPause = 0x0A0;

  /// Value of the ID register, "ETH1".
  static const idValue = 0x45544831;

  /// Reset value of MDIO_DIV.
  static const mdioDivReset = 63;

  /// Size of the register window.
  static const windowBytes = 0x1000;
}

/// Register file of the Ethernet MAC on the sys clock.
///
/// It builds the decode of [harborEthernetRegisters], at the offsets of
/// [HarborEthReg], from the requests of `bus`. The request goes into flops
/// first, so `ack` comes 2 cycles after `stb`, with the read data on
/// `rdata`. An offset with no register reads 0 and ignores writes. A write
/// changes only the bytes that `sel` selects.
///
/// The interrupt and counter events are one cycle pulses on the sys clock.
/// INT_STATUS and the sticky STATUS bits are write 1 to clear. An event in
/// the same cycle as a clear wins.
///
/// STATUS bits: 0 tx_running, 1 rx_running, 2 tx_ring_err, 3 rx_ring_err,
/// 4 rx_clk_lost, 5 tx_clk_lost, 6 bus_bad_id, 7 bus_w_last. With
/// `tx_speed_ack` (GMII), bits [9:8] are tx_speed, read only: the speed
/// that the TX side uses, with the CTRL speed codes. A GMII MAC applies a
/// CTRL speed write only while tx_running and rx_running are 0, or the
/// matching clk_lost bit is 1, or for TX the tx_stall bit is 1. Until then the MAC keeps the written value,
/// and CTRL reads it back. After a speed change, the driver reads STATUS
/// until tx_speed is the new speed.
///
/// Also with `tx_speed_ack`, bit 10 is tx_stall and bit 11 is idelay_rdy,
/// both read only. tx_stall is 1 while the GMII TX side waits at 10 or 100
/// Mbps for its PHY clock, and a frame in the MAC cannot end. Then the
/// driver clears tx_en and rx_en and writes the speed 1000 Mbps. The MAC
/// applies it, the frame ends, tx_running falls and tx_stall reads 0.
/// idelay_rdy is 0 until the IDELAYCTRL of the RX inputs is calibrated, and
/// 1 when the front end builds none.
///
/// STATUS bit 12 is phy_reset, read only: 1 while `phy_rst_n` of the MAC is
/// low. A write of 1 to CTRL bit 8 (phy_reset) pulses `phy_reset_start`,
/// and the MAC holds `phy_rst_n` low again for its hold time. CTRL bit 8
/// reads the same value as STATUS phy_reset. After the write, the driver
/// reads STATUS until phy_reset is 0. A MAC with no hold ignores the write,
/// and both bits read 0.
///
/// STATUS tx_ring_err and rx_ring_err set on the rising edge of the DMA
/// `ring_err`. STATUS tx_clk_lost and rx_clk_lost show the FIFO `clk_lost`,
/// and a write 1 pulses `*_clk_lost_clear`. STATUS bus_bad_id and bus_w_last
/// show the sticky `err_bad_id` and `err_w_last` of the DMA arbiter. They
/// are read only, and the datapath reset (reset or soft_reset) clears them.
/// Both read 0 while the fabric and the DMAs work correctly.
///
/// CTRL soft_reset makes `tx_en` and `rx_en` low, so the DMAs end their
/// frames. When both DMAs are idle and `bus_idle` is high, `soft_reset`
/// pulses for one cycle and the bit reads 0 again. The pulse also clears
/// TX_TAIL, RX_TAIL, INT_STATUS and the STATUS ring errors. The counters
/// and the other registers keep their values.
///
/// A write to a ring LO, HI or SIZE register that selects a byte of its
/// field pulses that `*_ring_reset` and sets TAIL to 0, so the driver
/// writes TAIL after the ring. The DMA gets the new base and size only
/// when it is idle, the same time it applies the ring reset, so a frame in
/// flight finishes in its old ring. The ring base drops the bits below the
/// descriptor size and the bits at or above the DMA address width, which
/// read 0. SIZE is clamped to 1 to 12. TAIL reads and drives the stored
/// value masked to the ring size.
///
/// STATUS tx_running is high while the TX DMA is busy, TX is enabled with no
/// ring error, the TX FIFO holds a word, or the TX MAC is in a frame or its
/// gap. rx_running is high while the RX DMA is busy, RX is enabled with no ring
/// error, or the RX MAC is in a frame or still sees rx_en. Change the CTRL
/// speed only when both read 0. While a PHY clock is lost, the bits of that
/// side keep their last value. Then the matching STATUS clk_lost bit counts as
/// stopped. Change MAC_LO and MAC_HI only while rx_en is low, as the RX MAC
/// reads them bit by bit.
///
/// MDIO_CTRL start pulses `mdio_start` when the MDIO master is not busy.
/// With [HarborEthernetConfig.mdioC45], MDIO_CTRL c45 and devad are stored
/// and MDIO_DATA [31:16] holds the clause 45 register address. After a
/// read, MDIO_DATA [15:0] takes the result.
///
/// CTRL bit 9 is rx_pad, with [HarborEthernetConfig.rxHeadPad] (HW_CAPS bit
/// 11). When it is 1, the MAC writes 2 bytes of 0 at the start of each RX
/// buffer and the frame after them. Then frame byte n is at buffer byte
/// n + 2, and the IP header starts on a 4-byte boundary. The written back
/// length counts the 2 pad bytes, and RX word 3 bit 28 is 1 for that frame.
/// The buffer size must hold the pad too. The MAC reads the bit between
/// frames, so a change applies from the next frame. Bit 8 is in the same
/// byte, so do not read-modify-write CTRL while phy_reset reads 1.
///
/// With [HarborEthernetConfig.rxChecksum] (HW_CAPS bit 7), RX word 3 bits
/// [27:26] are ip_csum for the IPv4 header and bits [21:20] are l4_csum for
/// TCP or UDP: 0 not checked, 1 ok, 2 bad. See [HarborEthDmaRx] and
/// [HarborEthRxCsum].
///
/// Options that are off store nothing and read 0: promisc, MC_HASH, c45,
/// devad, rx_pad and the pause counters.
class HarborEthRegs extends Module {
  /// Configuration of the MAC that contains this register file.
  final HarborEthernetConfig config;

  /// Address width of the DMA master.
  final int dmaAddressWidth;

  /// The MAC holds the PHY reset after reset, so PHY_RESET reads 1 at first.
  final bool phyResetHold;

  /// The RX inputs have an IDELAYCTRL, so IDELAY_RDY reads 0 until it is
  /// calibrated.
  final bool idelayCalibrates;

  Logic get ack => output('ack');
  Logic get rdata => output('rdata');
  Logic get irq => output('irq');
  Logic get txEn => output('tx_en');
  Logic get rxEn => output('rx_en');
  Logic get promisc => output('promisc');
  Logic get keepBad => output('keep_bad');

  /// CTRL rx_pad, 0 without [HarborEthernetConfig.rxHeadPad].
  Logic get rxPad => output('rx_pad');
  Logic get speed => output('speed');
  Logic get macAddr => output('mac_addr');
  Logic get mcHash => output('mc_hash');
  Logic get softReset => output('soft_reset');
  Logic get txRingBase => output('tx_ring_base');
  Logic get txRingSize => output('tx_ring_size');
  Logic get txTail => output('tx_tail');
  Logic get txRingReset => output('tx_ring_reset');
  Logic get rxRingBase => output('rx_ring_base');
  Logic get rxRingSize => output('rx_ring_size');
  Logic get rxTail => output('rx_tail');
  Logic get rxRingReset => output('rx_ring_reset');
  Logic get txClkLostClear => output('tx_clk_lost_clear');
  Logic get rxClkLostClear => output('rx_clk_lost_clear');
  Logic get mdioStart => output('mdio_start');
  Logic get mdioWrite => output('mdio_write');
  Logic get mdioC45 => output('mdio_c45');
  Logic get mdioPhy => output('mdio_phy');
  Logic get mdioReg => output('mdio_reg');
  Logic get mdioDevad => output('mdio_devad');
  Logic get mdioWdata => output('mdio_wdata');
  Logic get mdioAddr => output('mdio_addr');
  Logic get mdioDiv => output('mdio_div');
  Logic get phyResetStart => output('phy_reset_start');

  HarborEthRegs(
    Logic clk,
    Logic reset, {
    required this.config,
    required this.dmaAddressWidth,
    required BusSlavePort bus,
    required Logic txHead,
    required Logic rxHead,
    required Logic txBusy,
    required Logic rxBusy,
    required Logic busIdle,
    required Logic txRingErr,
    required Logic rxRingErr,
    required Logic txDone,
    required Logic txErr,
    required Logic rxDone,
    required Logic rxErr,
    required Logic rxMissed,
    required Logic txClkLost,
    required Logic rxClkLost,
    required Logic rxOverflow,
    required Logic busBadId,
    required Logic busWLast,
    required Logic evTxFrame,
    required Logic evRxFrame,
    required Logic evRxFcs,
    required Logic evRxRunt,
    required Logic evRxOversize,
    required Logic mdioBusy,
    required Logic mdioRdone,
    required Logic mdioRdata,
    required Logic txPathBusy,
    required Logic rxPathBusy,
    required Logic phyHold,
    Logic? txSpeedAck,
    Logic? txStall,
    Logic? idelayRdy,
    required this.phyResetHold,
    required this.idelayCalibrates,
    super.name = 'eth_regs',
  }) : super(
         definitionName:
             'HarborEthRegs_a${dmaAddressWidth}'
             '_c${config.hwCaps.toRadixString(16)}',
       ) {
    final aw = dmaAddressWidth;
    if (aw < 12 || aw > 64) {
      throw ArgumentError.value(aw, 'dmaAddressWidth', 'must be 12 to 64');
    }
    if (bus.dataIn.width != 32) {
      throw ArgumentError.value(
        bus.dataIn.width,
        'bus',
        'must have 32-bit data',
      );
    }
    const iw = HarborEthDmaTx.indexWidth;

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    final stb = addInput('stb', bus.stb);
    final addr = addInput(
      'addr',
      bus.windowAddr(HarborEthReg.windowBytes),
      width: HarborEthReg.windowBytes.bitLength - 1,
    );
    final we = addInput('we', bus.we);
    final wdata = addInput('wdata', bus.dataIn, width: 32);
    final sel = addInput('sel', bus.sel, width: 4);
    txHead = addInput('tx_head', txHead, width: iw);
    rxHead = addInput('rx_head', rxHead, width: iw);
    txBusy = addInput('tx_busy', txBusy);
    rxBusy = addInput('rx_busy', rxBusy);
    busIdle = addInput('bus_idle', busIdle);
    txRingErr = addInput('tx_ring_err', txRingErr);
    rxRingErr = addInput('rx_ring_err', rxRingErr);
    txDone = addInput('tx_done', txDone);
    txErr = addInput('tx_err', txErr);
    rxDone = addInput('rx_done', rxDone);
    rxErr = addInput('rx_err', rxErr);
    rxMissed = addInput('rx_missed', rxMissed);
    txClkLost = addInput('tx_clk_lost', txClkLost);
    rxClkLost = addInput('rx_clk_lost', rxClkLost);
    rxOverflow = addInput('rx_overflow', rxOverflow);
    busBadId = addInput('bus_bad_id', busBadId);
    busWLast = addInput('bus_w_last', busWLast);
    evTxFrame = addInput('ev_tx_frame', evTxFrame);
    evRxFrame = addInput('ev_rx_frame', evRxFrame);
    evRxFcs = addInput('ev_rx_fcs', evRxFcs);
    evRxRunt = addInput('ev_rx_runt', evRxRunt);
    evRxOversize = addInput('ev_rx_oversize', evRxOversize);
    mdioBusy = addInput('mdio_busy', mdioBusy);
    mdioRdone = addInput('mdio_rdone', mdioRdone);
    mdioRdata = addInput('mdio_rdata', mdioRdata, width: 16);
    txPathBusy = addInput('tx_path_busy', txPathBusy);
    rxPathBusy = addInput('rx_path_busy', rxPathBusy);
    phyHold = addInput('phy_hold', phyHold);
    if (txSpeedAck != null) {
      txSpeedAck = addInput('tx_speed_ack', txSpeedAck, width: 2);
      txStall = addInput('tx_stall', txStall!);
      idelayRdy = addInput('idelay_rdy', idelayRdy!);
    }

    // The bus request goes into registers first, and the register block
    // does the access one cycle later from them. So the decode and the read
    // mux have a full cycle after a flop, and `ack` comes 2 cycles after
    // `stb`.
    final act = Logic(name: 'req_act');
    final addrR = Logic(name: 'req_addr', width: 12);
    final weR = Logic(name: 'req_we');
    final wdataR = Logic(name: 'req_wdata', width: 32);
    final selR = Logic(name: 'req_sel', width: 4);
    final port = harborInnerSlavePort(
      bus,
      name: 'req',
      addr: addrR,
      dataIn: wdataR,
      stb: act,
      we: weR,
      sel: selR,
    );
    Sequential(clk, reset: reset, [act < stb & ~port.ack & ~act]);
    Sequential(clk, [
      If(~act, then: [addrR < addr, weR < we, wdataR < wdata, selR < sel]),
    ]);
    addOutput('ack') <= port.ack;
    addOutput('rdata', width: 32) <= port.dataOut;

    Logic c(int v, int w) => Const(v, width: w);

    final softR = Logic(name: 'soft_reset_r');
    final txRingErrD = Logic(name: 'tx_ring_err_d');
    final rxRingErrD = Logic(name: 'rx_ring_err_d');
    final txRingRise = (txRingErr & ~txRingErrD).named('tx_ring_rise');
    final rxRingRise = (rxRingErr & ~rxRingErrD).named('rx_ring_rise');
    final map = harborEthernetRegisters(
      config: config,
      dmaAddressWidth: aw,
      phyResetHold: phyResetHold,
      idelayCalibrates: idelayCalibrates,
    );
    final intNames = [
      for (final f in map.register('INT_STATUS').fields) 'INT_STATUS.${f.name}',
    ];
    final regs = map.build(
      port,
      clk,
      reset,
      hwSet: {
        'STATUS.TX_RING_ERR': txRingRise,
        'STATUS.RX_RING_ERR': rxRingRise,
        intNames[0]: txDone,
        intNames[1]: rxDone,
        intNames[2]: txErr,
        intNames[3]: rxErr,
        intNames[4]: rxMissed,
      },
      hwClear: {
        'STATUS.TX_RING_ERR': softR,
        'STATUS.RX_RING_ERR': softR,
        for (final n in intNames) n: softR,
      },
    );
    for (final name in ['ID', 'HW_CAPS']) {
      for (final f in map.register(name).fields) {
        regs.live('$name.${f.name}') <= c(f.reset, f.width);
      }
    }

    // CTRL.
    final txEnR = regs.field('CTRL.TX_EN');
    final rxEnR = regs.field('CTRL.RX_EN');
    final keepBadR = regs.field('CTRL.KEEP_BAD');
    final ctrlLo = regs.writeLane('CTRL', 0);
    final ctrlHi = regs.writeLane('CTRL', 1);
    final ctrlData = regs.writeRaw('CTRL');
    final gig = config.maxSpeed == HarborEthSpeed.mbps1000;
    // A GMII MAC keeps the written speed in speed_req and applies it only
    // while TX and RX are stopped.
    final gate = txSpeedAck != null;
    final speedR = Logic(
      name: gate ? 'speed_req' : 'ctrl_speed',
      width: gig ? 2 : 1,
    );
    final speedA = gate
        ? Logic(name: 'ctrl_speed', width: speedR.width)
        : speedR;
    final promiscR = config.promiscuous ? Logic(name: 'ctrl_promisc') : null;
    final padR = config.rxHeadPad ? Logic(name: 'ctrl_rx_pad') : null;
    final softPend = Logic(name: 'soft_pend');
    final speedOut = gig ? speedA : speedA.zeroExtend(2);
    if (promiscR != null) regs.live('CTRL.PROMISC') <= promiscR;
    regs.live('CTRL.SPEED') <= speedR;
    regs.live('CTRL.DUPLEX') <= c(1, 1);
    regs.live('CTRL.SOFT_RESET') <= softPend;
    regs.live('CTRL.PHY_RESET') <= phyHold;
    if (padR != null) regs.live('CTRL.RX_PAD') <= padR;

    // `tx_en` and `rx_en` are flops, one cycle after CTRL. They are low
    // while `soft_pend` or `soft_reset` was high in the cycle before. The
    // pulse waits until both are low, so no DMA starts a frame in the
    // cycles before the DMAs reset.
    final txEnFlop = Logic(name: 'tx_en_r');
    final rxEnFlop = Logic(name: 'rx_en_r');
    Sequential(clk, [
      txEnFlop < txEnR & ~softPend & ~softR,
      rxEnFlop < rxEnR & ~softPend & ~softR,
    ], reset: reset);
    final softFire =
        (softPend & ~txBusy & ~rxBusy & busIdle & ~txEnFlop & ~rxEnFlop).named(
          'soft_fire',
        );
    addOutput('tx_en') <= txEnFlop;
    addOutput('rx_en') <= rxEnFlop;
    addOutput('keep_bad') <= keepBadR;
    addOutput('speed', width: 2) <= speedOut;
    addOutput('promisc') <= (promiscR ?? c(0, 1));
    addOutput('rx_pad') <= (padR ?? c(0, 1));
    addOutput('soft_reset') <= softR;
    final phyStartR = Logic(name: 'phy_reset_start_r');
    addOutput('phy_reset_start') <= phyStartR;

    // STATUS.
    final txRunning = (txBusy | txPathBusy | (txEnR & ~txRingErr)).named(
      'tx_running',
    );
    final rxRunning = (rxBusy | rxPathBusy | (rxEnR & ~rxRingErr)).named(
      'rx_running',
    );
    regs.live('STATUS.TX_RUNNING') <= txRunning;
    regs.live('STATUS.RX_RUNNING') <= rxRunning;
    regs.live('STATUS.RX_CLK_LOST') <= rxClkLost;
    regs.live('STATUS.TX_CLK_LOST') <= txClkLost;
    regs.live('STATUS.BUS_BAD_ID') <= busBadId;
    regs.live('STATUS.BUS_W_LAST') <= busWLast;
    if (txSpeedAck != null) {
      regs.live('STATUS.TX_SPEED') <= txSpeedAck;
      regs.live('STATUS.TX_STALL') <= txStall!;
      regs.live('STATUS.IDELAY_RDY') <= idelayRdy!;
    }
    regs.live('STATUS.PHY_RESET') <= phyHold;
    final statusLo = regs.writeLane('STATUS', 0);
    final statusData = regs.writeRaw('STATUS');

    final txClkClear = Logic(name: 'tx_clk_lost_clear_r');
    final rxClkClear = Logic(name: 'rx_clk_lost_clear_r');
    addOutput('tx_clk_lost_clear') <= txClkClear;
    addOutput('rx_clk_lost_clear') <= rxClkClear;

    // Interrupts.
    final intStatus = [
      for (final n in intNames) regs.field(n),
    ].rconcat().named('int_status');
    final intEnable = [
      for (final f in map.register('INT_ENABLE').fields)
        regs.field('INT_ENABLE.${f.name}'),
    ].rconcat().named('int_enable');
    final irqR = Logic(name: 'irq_r');
    addOutput('irq') <= irqR;

    // MAC address and multicast hash.
    final macLo = Logic(name: 'mac_lo', width: 32);
    final macHi = Logic(name: 'mac_hi', width: 16);
    regs.live('MAC_LO.ADDR') <= macLo;
    regs.live('MAC_HI.ADDR') <= macHi;
    addOutput('mac_addr', width: 48) <= [macHi, macLo].concat();
    final hashLo = config.multicastHash
        ? Logic(name: 'hash_lo', width: 32)
        : null;
    final hashHi = config.multicastHash
        ? Logic(name: 'hash_hi', width: 32)
        : null;
    if (hashLo != null && hashHi != null) {
      regs.live('MC_HASH_LO.HASH') <= hashLo;
      regs.live('MC_HASH_HI.HASH') <= hashHi;
    }
    addOutput('mc_hash', width: 64) <=
        (config.multicastHash ? [hashHi!, hashLo!].concat() : c(0, 64));

    // Rings.
    final lowBits = config.descBytes.bitLength - 1;
    final loW = (aw < 32 ? aw : 32) - lowBits;
    final hiW = aw > 32 ? aw - 32 : 0;
    final rings = [
      for (final (n, head, busy) in [
        ('tx', txHead, txBusy),
        ('rx', rxHead, rxBusy),
      ])
        _Ring(n, head, busy, loW, hiW, aw),
    ];
    for (final r in rings) {
      final up = r.name.toUpperCase();
      regs.live('${up}_RING_LO.BASE') <= r.lo;
      if (r.hi != null) regs.live('${up}_RING_HI.BASE') <= r.hi!;
      regs.live('${up}_RING_SIZE.SIZE') <= r.size;
      regs.live('${up}_TAIL.TAIL') <= r.tailMasked;
      regs.live('${up}_HEAD.HEAD') <= r.head;
      addOutput('${r.name}_ring_base', width: aw) <= r.appBase;
      addOutput('${r.name}_ring_size', width: 4) <= r.appSize;
      addOutput('${r.name}_tail', width: iw) <= r.tailOut;
      addOutput('${r.name}_ring_reset') <= r.reset;
    }

    // MDIO.
    final c45 = config.mdioC45;
    final mReg = regs.field('MDIO_CTRL.REG');
    final mPhy = regs.field('MDIO_CTRL.PHY');
    final mWrite = regs.field('MDIO_CTRL.WRITE');
    final mC45 = c45 ? regs.field('MDIO_CTRL.C45') : null;
    final mDevad = c45 ? regs.field('MDIO_CTRL.DEVAD') : null;
    final mData = Logic(name: 'mdio_data_r', width: 16);
    final mAddr = c45 ? regs.field('MDIO_DATA.ADDR') : null;
    final mDiv = regs.field('MDIO_DIV.DIV');
    final mStart = Logic(name: 'mdio_start_r');
    addOutput('mdio_start') <= mStart;
    addOutput('mdio_write') <= mWrite;
    addOutput('mdio_c45') <= (mC45 ?? c(0, 1));
    addOutput('mdio_phy', width: 5) <= mPhy;
    addOutput('mdio_reg', width: 5) <= mReg;
    addOutput('mdio_devad', width: 5) <= (mDevad ?? c(0, 5));
    addOutput('mdio_wdata', width: 16) <= mData;
    addOutput('mdio_addr', width: 16) <= (mAddr ?? c(0, 16));
    addOutput('mdio_div', width: HarborEthMdio.divWidth) <= mDiv;
    final mdioBusyRead = (mdioBusy | mStart).named('mdio_busy_read');
    regs.live('MDIO_CTRL.BUSY') <= mdioBusyRead;
    regs.live('MDIO_DATA.DATA') <= mData;

    // Counters.
    for (final (reg, name, ev) in [
      ('TX_FRAMES', 'tx_frames', evTxFrame),
      ('RX_FRAMES', 'rx_frames', evRxFrame),
      ('RX_FCS_ERR', 'rx_fcs_err', evRxFcs),
      ('RX_MISSED', 'rx_missed', rxMissed),
      ('RX_OVERFLOW', 'rx_overflow', rxOverflow),
      ('RX_RUNT', 'rx_runt', evRxRunt),
      ('RX_OVERSIZE', 'rx_oversize', evRxOversize),
    ]) {
      final cnt = Logic(name: 'cnt_$name', width: 32);
      Sequential(clk, reset: reset, [
        If(ev, then: [cnt < cnt + 1]),
      ]);
      regs.live('$reg.COUNT') <= cnt;
    }
    regs.checkDriven();

    // Ring register writes and their ring_reset pulses.
    for (final r in rings) {
      final up = r.name.toUpperCase();
      final baseWrite =
          regs.writeStrobe('${up}_RING_LO') |
          regs.writeStrobe('${up}_RING_SIZE');
      final hiWrite = hiW > 0 ? regs.writeStrobe('${up}_RING_HI') : c(0, 1);
      final sizeIn = regs.writeRaw('${up}_RING_SIZE').getRange(0, 4);
      final sizeClamped = mux(
        sizeIn.eq(0),
        c(1, 4),
        mux(sizeIn.gt(12), c(12, 4), sizeIn),
      );
      final base = [if (hiW > 0) r.hi!, r.lo, c(0, lowBits)].concat();
      // The DMA takes a new ring only in idle, where it also applies its
      // ring_reset. Until then it keeps the ring of its frame.
      final apply = (r.pend & ~r.busy).named('${r.name}_ring_apply');
      Sequential(
        clk,
        reset: reset,
        resetValues: {r.size: c(1, 4), r.appSize: c(1, 4)},
        [
          r.reset < (baseWrite | hiWrite | softR),
          If.block([
            Iff(baseWrite | hiWrite | softR, [r.pend < 1]),
            Iff(apply, [r.pend < 0]),
          ]),
          If(apply, then: [r.appBase < base, r.appSize < r.size]),
          If(
            regs.writeStrobe('${up}_RING_LO'),
            then: [
              r.lo <
                  regs
                      .writeData('${up}_RING_LO')
                      .getRange(lowBits, lowBits + loW),
            ],
          ),
          if (hiW > 0)
            If(
              hiWrite,
              then: [r.hi! < regs.writeData('${up}_RING_HI').getRange(0, hiW)],
            ),
          If(regs.writeStrobe('${up}_RING_SIZE'), then: [r.size < sizeClamped]),
          If.block([
            Iff(softR | baseWrite | hiWrite, [r.tail < c(0, iw)]),
            Iff(regs.writeStrobe('${up}_TAIL'), [
              r.tail < regs.writeData('${up}_TAIL').getRange(0, iw) & r.mask,
            ]),
          ]),
        ],
      );
    }

    Sequential(clk, reset: reset, [
      softR < 0,
      txClkClear < 0,
      rxClkClear < 0,
      mStart < 0,
      txRingErrD < txRingErr,
      rxRingErrD < rxRingErr,
      irqR < (intStatus & intEnable).or(),

      // CTRL.
      If(
        ctrlLo,
        then: [
          if (promiscR != null) promiscR < ctrlData[2],
          speedR < ctrlData.getRange(4, gig ? 6 : 5),
          If(ctrlData[7], then: [softPend < 1]),
        ],
      ),
      if (gate)
        If(
          (~txRunning | txClkLost | txStall!) & (~rxRunning | rxClkLost),
          then: [
            speedA < mux(ctrlLo, ctrlData.getRange(4, gig ? 6 : 5), speedR),
          ],
        ),
      If(softFire, then: [softPend < 0, softR < 1]),
      phyStartR < ctrlHi & ctrlData[8],
      if (padR != null) If(ctrlHi, then: [padR < ctrlData[9]]),

      // STATUS.
      rxClkClear < statusLo & statusData[4],
      txClkClear < statusLo & statusData[5],

      // Addresses.
      If(regs.writeStrobe('MAC_LO'), then: [macLo < regs.writeData('MAC_LO')]),
      If(
        regs.writeStrobe('MAC_HI'),
        then: [macHi < regs.writeData('MAC_HI').getRange(0, 16)],
      ),
      if (hashLo != null && hashHi != null) ...[
        If(
          regs.writeStrobe('MC_HASH_LO'),
          then: [hashLo < regs.writeData('MC_HASH_LO')],
        ),
        If(
          regs.writeStrobe('MC_HASH_HI'),
          then: [hashHi < regs.writeData('MC_HASH_HI')],
        ),
      ],

      // MDIO.
      If(
        regs.writeLane('MDIO_CTRL', 1) &
            regs.writeRaw('MDIO_CTRL')[12] &
            ~mdioBusyRead,
        then: [mStart < 1],
      ),
      If.block([
        Iff(mdioRdone, [mData < mdioRdata]),
        Iff(regs.writeStrobe('MDIO_DATA'), [
          mData < regs.writeData('MDIO_DATA').getRange(0, 16),
        ]),
      ]),
    ]);
  }
}

/// Registers of one descriptor ring.
class _Ring {
  final String name;
  final Logic head;
  final Logic lo;
  final Logic? hi;
  final Logic size;
  final Logic tail;
  final Logic reset;
  final Logic busy;
  final Logic pend;
  final Logic appBase;
  final Logic appSize;
  late final Logic mask;
  late final Logic tailMasked;
  late final Logic tailOut;

  _Ring(this.name, this.head, this.busy, int loW, int hiW, int aw)
    : pend = Logic(name: '${name}_ring_pend'),
      appBase = Logic(name: '${name}_ring_base_applied', width: aw),
      appSize = Logic(name: '${name}_ring_size_applied', width: 4),
      lo = Logic(name: '${name}_ring_lo', width: loW),
      hi = hiW > 0 ? Logic(name: '${name}_ring_hi', width: hiW) : null,
      size = Logic(name: '${name}_ring_size_r', width: 4),
      tail = Logic(name: '${name}_tail_r', width: HarborEthDmaTx.indexWidth),
      reset = Logic(name: '${name}_ring_reset_r') {
    const iw = HarborEthDmaTx.indexWidth;
    // Ones in the low `size` bits.
    Logic ones(Logic n) =>
        ~(Const((1 << iw) - 1, width: iw) << n.zeroExtend(iw));
    mask = ones(size).named('${name}_mask');
    tailMasked = (tail & mask).named('${name}_tail_masked');
    tailOut = (tail & ones(appSize)).named('${name}_tail_out');
  }
}
