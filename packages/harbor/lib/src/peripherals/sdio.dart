import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../blackbox/ecp5/ecp5.dart';
import '../blackbox/xilinx/xilinx.dart';
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../bus/port/memory_port.dart';
import '../bus/port/memory_waist.dart';
import '../bus/port/port_cdc.dart';
import '../bus/port/reg_fifo.dart' show HarborFifoRam;
import '../clock/cdc.dart' show harborInterruptFlop;
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/idelay_ctrl.dart';
import '../soc/svd.dart';
import '../soc/target.dart';
import '../util/pretty_string.dart';

/// SD/SDIO bus width.
enum HarborSdioBusWidth {
  /// 1-bit data bus.
  one(1),

  /// 4-bit data bus.
  four(4),

  /// 8-bit data bus (eMMC only).
  eight(8);

  final int width;
  const HarborSdioBusWidth(this.width);
}

/// SD/SDIO speed mode.
enum HarborSdioSpeed {
  /// Default speed (25 MHz, SD).
  defaultSpeed,

  /// High speed (50 MHz, SD).
  highSpeed,

  /// UHS-I SDR12 (25 MHz, SD 3.0).
  sdr12,

  /// UHS-I SDR25 (50 MHz, SD 3.0).
  sdr25,

  /// UHS-I SDR50 (100 MHz, SD 3.0).
  sdr50,

  /// UHS-I SDR104 (208 MHz, SD 3.0).
  sdr104,

  /// UHS-I DDR50 (50 MHz DDR, SD 3.0).
  ddr50,

  /// HS200 (200 MHz, eMMC 4.5).
  hs200,

  /// HS400 (200 MHz DDR, eMMC 5.0).
  hs400,
}

/// The register that drives or samples an SD pad.
enum _SdIoReg { flop, xilinx, ecp5 }

/// SD/SDIO controller configuration.
class HarborSdioConfig with HarborPrettyString {
  /// Maximum bus width supported.
  final HarborSdioBusWidth maxBusWidth;

  /// Maximum speed mode supported.
  final HarborSdioSpeed maxSpeed;

  /// Whether SDIO (I/O card) mode is supported.
  final bool supportsIo;

  /// Whether eMMC mode is supported.
  final bool supportsEmmc;

  /// Whether 1.8V signaling is supported (UHS-I).
  final bool supports1v8;

  /// Maximum clock frequency in Hz.
  final int maxFrequency;

  /// Maximum number of SDIO I/O functions (1-7, 0 = no I/O support).
  ///
  /// WiFi/BT combo chips typically use 2 functions
  /// (function 1: WiFi, function 2: Bluetooth).
  final int maxIoFunctions;

  /// Fixes the read-data sample edge on the SD clock falling edge.
  ///
  /// When false, CTRL[8] selects the edge at run time and resets to the
  /// rising edge. When true, CTRL[8] stays 1. A High Speed or UHS card
  /// launches DAT on the rising edge, so this edge has no margin for it above
  /// 12.5 MHz, and the controller refuses that combination.
  final bool sampleReadOnFall;

  /// Invert the physical card-detect input before exposing STATUS[0].
  /// Some sockets assert their detect switch low when a card is inserted.
  final bool cardDetectActiveLow;

  /// Mark card detect as unusable in the device tree and ACPI so the OS polls
  /// the card. STATUS[0] still follows the pin.
  final bool cardDetectBroken;

  /// The board has a card power switch that the controller drives on the
  /// `sd_power` output. CTRL[10] cuts the power and CTRL[11] reads 1.
  final bool cardPowerSwitch;

  /// The power switch turns the card on with `sd_power` low.
  final bool cardPowerActiveLow;

  const HarborSdioConfig({
    this.maxBusWidth = HarborSdioBusWidth.four,
    this.maxSpeed = HarborSdioSpeed.highSpeed,
    this.supportsIo = false,
    this.supportsEmmc = false,
    this.supports1v8 = false,
    this.maxFrequency = 50000000,
    this.maxIoFunctions = 0,
    this.sampleReadOnFall = false,
    this.cardDetectActiveLow = false,
    this.cardDetectBroken = false,
    this.cardPowerSwitch = false,
    this.cardPowerActiveLow = false,
  });

  /// SD card controller (standard 4-bit, up to high speed).
  const HarborSdioConfig.sd()
    : maxBusWidth = HarborSdioBusWidth.four,
      maxSpeed = HarborSdioSpeed.highSpeed,
      supportsIo = false,
      supportsEmmc = false,
      supports1v8 = false,
      maxFrequency = 50000000,
      maxIoFunctions = 0,
      sampleReadOnFall = false,
      cardDetectActiveLow = false,
      cardDetectBroken = false,
      cardPowerSwitch = false,
      cardPowerActiveLow = false;

  /// SDIO WiFi/BT controller (4-bit, high speed, I/O functions).
  ///
  /// Suitable for chips like ESP32, CYW43455, RTL8822, etc.
  const HarborSdioConfig.wifi()
    : maxBusWidth = HarborSdioBusWidth.four,
      maxSpeed = HarborSdioSpeed.highSpeed,
      supportsIo = true,
      supportsEmmc = false,
      supports1v8 = false,
      maxFrequency = 50000000,
      maxIoFunctions = 2,
      sampleReadOnFall = false,
      cardDetectActiveLow = false,
      cardDetectBroken = false,
      cardPowerSwitch = false,
      cardPowerActiveLow = false;

  /// SD 3.0 UHS-I controller with full SDIO support.
  const HarborSdioConfig.uhs()
    : maxBusWidth = HarborSdioBusWidth.four,
      maxSpeed = HarborSdioSpeed.sdr104,
      supportsIo = true,
      supportsEmmc = false,
      supports1v8 = true,
      maxFrequency = 208000000,
      maxIoFunctions = 7,
      sampleReadOnFall = false,
      cardDetectActiveLow = false,
      cardDetectBroken = false,
      cardPowerSwitch = false,
      cardPowerActiveLow = false;

  /// eMMC controller (8-bit, HS200).
  const HarborSdioConfig.emmc()
    : maxBusWidth = HarborSdioBusWidth.eight,
      maxSpeed = HarborSdioSpeed.hs200,
      supportsIo = false,
      supportsEmmc = true,
      supports1v8 = true,
      maxFrequency = 200000000,
      maxIoFunctions = 0,
      sampleReadOnFall = false,
      cardDetectActiveLow = false,
      cardDetectBroken = false,
      cardPowerSwitch = false,
      cardPowerActiveLow = false;

  @override
  String toString() =>
      'HarborSdioConfig(${maxBusWidth.width}-bit, ${maxSpeed.name}, '
      '${maxFrequency ~/ 1000000} MHz'
      '${cardDetectActiveLow ? ', active-low CD' : ''}'
      '${cardDetectBroken ? ', broken CD' : ''}'
      '${cardPowerSwitch ? (cardPowerActiveLow ? ', power low' : ', power high') : ''})';

  @override
  String toPrettyString([
    HarborPrettyStringOptions options = const HarborPrettyStringOptions(),
  ]) {
    final p = options.prefix;
    final c = options.childPrefix;
    final buf = StringBuffer('${p}HarborSdioConfig(\n');
    buf.writeln('${c}busWidth: ${maxBusWidth.width}-bit,');
    buf.writeln('${c}speed: ${maxSpeed.name},');
    buf.writeln('${c}maxFrequency: ${maxFrequency ~/ 1000000} MHz,');
    if (cardDetectActiveLow) buf.writeln('${c}cardDetectActiveLow,');
    if (cardDetectBroken) buf.writeln('${c}cardDetectBroken,');
    if (cardPowerSwitch) {
      buf.writeln(
        '${c}cardPower: ${cardPowerActiveLow ? "active low" : "active high"},',
      );
    }
    if (supportsIo) buf.writeln('${c}SDIO I/O,');
    if (supportsEmmc) buf.writeln('${c}eMMC,');
    if (supports1v8) buf.writeln('${c}1.8V signaling,');
    buf.write('$p)');
    return buf.toString();
  }
}

/// SD/SDIO/eMMC host controller.
///
/// Register map (each register in its own 8-byte slot; the byte-addressed fabric
/// decodes byte-offset >> 3, so these byte offsets map to indices 0,1,2,...):
/// - 0x00: CTRL      ([0] enable, [5:4] bus width, [8] sample edge (a build with
///   sampleReadOnFall holds it at 1), [9] DAT
///   reset, write 1. It also stops a command in flight. Wait for STATUS[8] to
///   clear before the buffer is used again, since memory writes already sent
///   still finish. [10] card power off, 0 after reset so the card is
///   powered, only with a power switch. [11] reads 1 when the build has the
///   power switch. A write of 1 to [10] cuts the power and a write of 0 turns
///   it on again.)
/// - 0x08: STATUS    ([0] card detect, [8] busy, [9] data ready, [15:12]
///   DAT engine state, 0 when idle, for diagnostics)
/// - 0x10: CLK_DIV   (clock divider)
/// - 0x18: CMD       (command index + argument trigger)
/// - 0x20: CMD_ARG   (command argument)
/// - 0x28: RESP0     (response bits 31:0)
/// - 0x30: RESP1     (response bits 63:32)
/// - 0x38: RESP2     (response bits 95:64)
/// - 0x40: RESP3     (response bits 127:96)
/// - 0x48: DATA      (read/write data FIFO)
/// - 0x50: BLK_SIZE  (block size for data transfers)
/// - 0x58: BLK_COUNT (block count for multi-block transfers)
/// - 0x60: INT_STATUS (interrupt status, write-1-to-clear)
/// - 0x68: INT_ENABLE (interrupt enable)
/// - 0x70: ADMA_ADDR  (DMA buffer address, or descriptor table base)
/// - 0x78: DATA_TIMEOUT (SD clocks a card read waits for a block start bit,
///   0 is off, reset 4194304). A timeout on a PIO read raises only the
///   timeout bit, there is no data-done. A DMA read adds data-done once the
///   ADMA has drained.
/// - 0x80: ADMA_ERR (read only, ADMA Error State of the first ADMA error:
///   1 fetching a descriptor, 3 transferring data, 0 no error). The codes
///   are those of the ADMA Error State field of the SD Host Controller
///   Simplified Specification. It has no Length Mismatch bit.
/// - 0x88: ADMA_ERR_ADDR (read only, the address of the access that failed:
///   the descriptor word for state 1 and the data address for state 3, or
///   for a write error the start address of the burst that failed. The
///   specification gives a descriptor address for both states.)
/// - 0x90: DIAG     (read only, the raw bus: [0] sampled CMD level, [1] CMD
///   pad enable, [11:4] sampled DAT levels, [23:16] DAT pad enables. The
///   same value leaves the `sd_diag` port.)
///
/// The first error stays in ADMA_ERR and ADMA_ERR_ADDR until a write of 1
/// to INT_STATUS[7] clears them. A later error does not replace it.
///
/// CMD bits: [5:0] index, [7:6] response type (0 none, 1 short, 2 long R2,
/// 3 short+busy), [8] data present, [9] direction (0 write, 1 read), [10] use
/// ADMA DMA, [11] ADMA_ADDR is a descriptor table, [12] the response has no
/// CRC7 (R3), [13] the response does not echo the index (R3). INT_STATUS bits (each
/// write-1-to-clear): [0] cmd-done, [1] data-done, [2] data-request,
/// [3] data-CRC-error, [4] cmd-timeout, [5] write-error, [6] RX overrun,
/// [7] ADMA error, [8] data timeout, [9] response CRC7 error, [10] response
/// end bit or transmission bit error, [11] response index error. A response
/// with one of these errors never sets cmd-done. A driver must set CMD[12]
/// and CMD[13] for an R3 command such as ACMD41, or bits 9 and 11 set.
///
/// DMA: with CMD[10] set and CMD[11] clear, ADMA_ADDR is the buffer address
/// and BLK_COUNT * BLK_SIZE is its length. With CMD[11] set, ADMA_ADDR points
/// to a table of 8-byte descriptors: word 0 is the buffer address, word 1 has
/// the byte length in [15:0] and the end flag in [31]. Buffer addresses and
/// lengths are word multiples.
///
/// The ADMA is a memory master on the interface `dma`, of the same fabric
/// kind as `bus`. A card read sends INCR write bursts of up to
/// [dmaBurstBeats] beats that do not cross a 4 KB boundary. On a 64-bit port
/// an 8-byte aligned run uses full beats of two words. Data-done comes after
/// the last write response, so the data is in memory when the driver sees
/// it. Reads (descriptors and card-write data) go out only when no write is
/// in flight. Add it to a SoC with
/// `soc.addMaster(sdio, busInterfaceName: 'dma', memory: true,
/// outstanding: sdio.dmaOutstanding, writeStallFree: true)`. The ADMA sends a
/// write request only when it holds a batch of [dmaWriteBatch] words, so it
/// never stalls write data inside a burst.
///
/// An error response (Wishbone ERR, AXI4 SLVERR or DECERR, TileLink denied
/// or corrupt) on a descriptor fetch, a data read or a data write stops the
/// walker. It sets INT_STATUS[7] ADMA error, which the SD Host Controller
/// Simplified Specification calls ADMA Error in the Error Interrupt Status
/// register, and it fills ADMA_ERR and ADMA_ERR_ADDR (see above).
/// INT_ENABLE[7] raises `interrupt`. Data-done does not set for the failed
/// transfer. The transfer still ends and BUSY clears: on a card read the
/// controller drops the rest of the card data, on a card write it sends zero
/// words to the card until the block count ends. Each card write block from
/// the error on goes out with an inverted CRC16, so the card rejects it and
/// does not program it. The driver must treat the transfer as failed.
///
/// STATUS[8] busy is also set while an ADMA access is in flight, for example
/// after a command timeout. A CMD write while busy is ignored, so the driver
/// must wait for busy to clear first.
class HarborSdioController extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborSimModelProvider,
        HarborInputClockConsumer
    implements HarborIdelayCtrlUser {
  /// Controller configuration.
  final HarborSdioConfig config;

  /// Base address in the SoC memory map.
  final int baseAddress;

  /// Bus slave port.
  late final BusSlavePort bus;

  /// Build target. When set on a UHS-capable [config], the read sampling path
  /// is conditioned with per-vendor IO primitives (input delay for SDR50/104
  /// tuning, DDR gearing for DDR50/HS400). This is a structural,
  /// not-yet-calibrated layer (placeholder taps), the SDIO analogue of the
  /// Xilinx DDR PHY. Null or a non-UHS config leaves the proven SDR datapath
  /// untouched.
  ///
  /// With [ownPads] and an FPGA target, every SD pad register is a vendor IO
  /// register, so the pad timing does not change with the route. An iCE40
  /// target throws, because no IO register is modelled for it.
  final HarborDeviceTarget? target;

  /// Interrupt output.
  Logic get interrupt => output('interrupt');

  /// Collapse the split CMD/DAT out+oe+in triplets into single bidirectional
  /// `sd_cmd` / `sd_dat` pads (a vendor IO buffer per line on an FPGA
  /// [target], else a `TriStateBuffer`), the shape an FPGA IOBUF wants. Off
  /// by default so the verification tests drive the split ports; genip turns
  /// it on to bind one inout pad per line to a board pin.
  final bool ownPads;

  /// Fixed input delay taps between each CMD and DAT pad and its input
  /// register, 0 for none. On Xilinx this is an IDELAYE2 with taps of 78 ps at
  /// a 200 MHz reference, 0 to 31. On ECP5 it is a DELAYG with taps of about
  /// 25 ps, 0 to 127. It needs the vendor IO registers ([ownPads] and an FPGA
  /// [target]) and a config below SDR50.
  final int padInputDelayTaps;

  /// Whether the Xilinx input delays, on the pads or on the UHS read path,
  /// build their own IDELAYCTRL on the `clk200` input. With false the controller gives the RST that it needs on
  /// [HarborIdelayCtrlUser.rstPort] for an IDELAYCTRL with a 200 MHz
  /// reference, and its delay lines are in the group
  /// [HarborIdelayCtrlUser.group].
  final bool padIdelayCtrl;

  // Xilinx delay lines on the pads or on the UHS read path.
  bool get _delayLines =>
      target is HarborFpgaTarget &&
      switch ((target as HarborFpgaTarget).vendor) {
        HarborFpgaVendor.vivado || HarborFpgaVendor.openXc7 =>
          (padInputDelayTaps > 0 && ownPads) || _uhsTuned,
        _ => false,
      };

  @override
  int? get idelayRefMhz => _delayLines && !padIdelayCtrl ? 200 : null;

  @override
  bool get ownIdelayCtrl => _delayLines && padIdelayCtrl;

  @override
  String? get idelayLoc => null;

  /// The ADMA memory master port, interface `dma`.
  late final HarborMemoryMasterPort dmaPort;

  /// Address width of the ADMA master. The ADMA engine computes 32-bit
  /// addresses. On a wider fabric they are zero-extended.
  final int dmaAddressWidth;

  /// Data width of the ADMA master, 32 or 64. On a 64-bit port a single word
  /// goes in the half of the beat its address selects, and reads take that
  /// same half.
  final int dmaDataWidth;

  /// Requests the ADMA master can have in flight.
  final int dmaOutstanding;

  /// Controller input clock in Hz (the system clock the CLK_DIV register
  /// divides). Emitted as `clock-frequency`, because a driver cannot pick a
  /// divider without it: the SD clock is this rate over 2 * (CLK_DIV + 1).
  /// 0 leaves the property out.
  int clockFrequency;

  /// The most beats in one ADMA write request, 1 to 256.
  final int dmaBurstBeats;

  /// Depth of the elastic RX FIFO, in 32-bit words. It decouples the SD receive
  /// engine from memory latency: the SD clock only stalls once this many words
  /// are waiting to be drained. 16 words (64 bytes) covers a slow-DDR round trip
  /// with room to spare. Must be a power of two.
  final int rxFifoDepth;

  /// Register (slave) bus widths. Default to a 32-bit register interface for the
  /// unit tests; genip sets them to the SoC fabric widths (e.g. 64) so the
  /// controller drops onto a wider fabric. The 32-bit registers read/write in
  /// the low word of a wider bus.
  final int busAddressWidth;
  final int busDataWidth;

  /// Words the card-read ADMA waits for before it sends a write request, so
  /// requests carry bursts and not single words. The end of the SD data phase
  /// releases a smaller tail. Clamped to the RX FIFO depth.
  final int dmaWriteBatch;

  /// SD clocks a card write waits for the end of the card's busy after the
  /// CRC status. Then the transfer ends with write error and data-done. The
  /// default is one second at the configured maximum SD clock.
  final int writeBusyTimeout;

  /// SD clocks after a write status token in which the card must pull DAT0
  /// low. A card that does not has no busy phase. This is a chosen margin, not
  /// a limit taken from the physical layer specification.
  static const writeBusyStartClocks = 16;

  /// SD clocks the host keeps CMD released after a response that ended with an
  /// error or a reset: a long response frame (136) plus the longest response
  /// delay (64). A card that is still answering finds the line free.
  static const cmdQuietClocks = 200;

  /// High SD clocks the host keeps on CMD between the end of one frame and
  /// the start bit of the next command (NCC and NRC, 8 at minimum).
  static const cmdGapClocks = 8;

  /// SD clocks the host runs after enable before it sends the first command.
  /// The physical layer specification asks for 74 at minimum.
  static const initClocks = 80;

  /// The fastest SD clock where a fixed fall sample has margin for a card
  /// that launches DAT on the rising edge.
  static const fixedFallMaxHz = 12500000;

  /// The fastest SD clock: the input clock over 2 at CLK_DIV 0, limited by
  /// `max-frequency`. With no input clock rate, only that limit applies.
  int get maxSdClockHz => sdClockLimit(config, clockFrequency);

  /// [maxSdClockHz] of a [config] and an input clock of [clockFrequency] Hz.
  static int sdClockLimit(HarborSdioConfig config, int clockFrequency) =>
      clockFrequency > 0 && clockFrequency ~/ 2 < config.maxFrequency
      ? clockFrequency ~/ 2
      : config.maxFrequency;

  /// The message that the controller throws when a fixed fall sample has no
  /// margin, or null when [config] and the input clock of [clockFrequency] Hz
  /// are valid.
  static String? sampleEdgeRefusal(
    HarborSdioConfig config,
    int clockFrequency,
  ) {
    final maxHz = sdClockLimit(config, clockFrequency);
    if (!config.sampleReadOnFall ||
        config.maxSpeed == HarborSdioSpeed.defaultSpeed ||
        maxHz <= fixedFallMaxHz) {
      return null;
    }
    return 'sampleReadOnFall fixes the read sample on the falling edge, but '
        '${config.maxSpeed.name} lets the card launch DAT on the rising edge '
        'at up to $maxHz Hz. Above $fixedFallMaxHz Hz that sample has '
        'no timing margin. Remove sampleReadOnFall so the driver picks the '
        'edge, set maxSpeed to defaultSpeed, or set maxFrequency to at most '
        '$fixedFallMaxHz.';
  }

  void _checkSampleEdge() {
    final message = sampleEdgeRefusal(config, clockFrequency);
    if (message != null) throw ArgumentError(message);
  }

  /// The reset value of DATA_TIMEOUT: 4194304 SD clocks. A 25 MHz system clock
  /// gives at most a 12.5 MHz SD clock, so this is at least 335 ms.
  static const defaultDataTimeout = 1 << 22;

  // With [ownPads], the FSM's CMD/DAT input signals come from the inout pads;
  // held here so the late pad wiring can drive them.
  Logic? _sdCmdInInt;
  List<Logic>? _sdDatInInt;

  HarborSdioController({
    required this.baseAddress,
    this.config = const HarborSdioConfig.sd(),
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    this.target,
    this.ownPads = false,
    this.padInputDelayTaps = 0,
    this.padIdelayCtrl = true,
    this.dmaAddressWidth = 32,
    this.dmaDataWidth = 32,
    this.dmaOutstanding = 4,
    this.busAddressWidth = 12,
    this.busDataWidth = 32,
    this.clockFrequency = 0,
    this.rxFifoDepth = 16,
    this.dmaBurstBeats = 16,
    this.dmaWriteBatch = 4,
    int? writeBusyTimeout,
    String? name,
  }) : assert(
         dmaDataWidth == 32 || dmaDataWidth == 64,
         'dmaDataWidth must be 32 or 64',
       ),
       assert(
         dmaBurstBeats >= 1 && dmaBurstBeats <= 256,
         'dmaBurstBeats must be 1 to 256',
       ),
       assert(dmaWriteBatch >= 1, 'dmaWriteBatch must be at least 1'),
       assert(dmaOutstanding >= 1, 'dmaOutstanding must be at least 1'),
       writeBusyTimeout = writeBusyTimeout ?? config.maxFrequency,
       super(
         harborStableDefinitionName('HarborSdioController', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: busAddressWidth,
             dataWidth: busDataWidth,
             cross: crossFabricClock,
           ),
           'bw${config.maxBusWidth.width}',
           'sp${config.maxSpeed.name}',
           'sf${config.sampleReadOnFall}',
           if (config.cardDetectActiveLow) 'cdlow',
           if (config.cardPowerSwitch)
             'pw${config.cardPowerActiveLow ? 'l' : 'h'}',
           if (target is HarborFpgaTarget) 'tg${target.vendor.name}',
           if (ownPads) 'pads',
           if (padInputDelayTaps > 0)
             'id$padInputDelayTaps${padIdelayCtrl ? 'c' : ''}',
           if (!padIdelayCtrl && padInputDelayTaps == 0) 'nc',
           'ma$dmaAddressWidth',
           'md$dmaDataWidth',
           'mo$dmaOutstanding',
           if (crossFabricClock) 'mx${harborCdcDepth(dmaOutstanding)}',
           'rx$rxFifoDepth',
           'db$dmaBurstBeats',
           'wb$dmaWriteBatch',
           if (writeBusyTimeout != null) 'bt$writeBusyTimeout',
         ]),
         name: name ?? 'sdio',
       ) {
    if (rxFifoDepth < 2 || (rxFifoDepth & (rxFifoDepth - 1)) != 0) {
      throw ArgumentError.value(
        rxFifoDepth,
        'rxFifoDepth',
        'must be a power of two, at least 2',
      );
    }
    if (clockFrequency > 0) _checkSampleEdge();
    if (this.writeBusyTimeout <= writeBusyStartClocks) {
      throw ArgumentError.value(
        this.writeBusyTimeout,
        'writeBusyTimeout',
        'must be larger than $writeBusyStartClocks SD clocks',
      );
    }
    final ioReg = _ioReg;
    final delayTaps = padInputDelayTaps;
    if (delayTaps < 0 ||
        (delayTaps > 0 && (ioReg == _SdIoReg.flop || _uhsTuned)) ||
        delayTaps > (ioReg == _SdIoReg.xilinx ? 31 : 127)) {
      throw ArgumentError.value(
        delayTaps,
        'padInputDelayTaps',
        'needs the vendor IO registers and a config below SDR50, with 0 to 31 '
            'taps on Xilinx and 0 to 127 on ECP5',
      );
    }
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);

    final maxBusW = config.maxBusWidth.width;
    final dw = busDataWidth; // register-bus data width (32 or the fabric width)

    // SD/SDIO pins. With [ownPads] the bidirectional CMD/DAT lines are single
    // inout pads (tristate driven below); otherwise they are the split
    // out/oe/in triplets the sim tests exercise.
    addOutput('sd_clk');
    if (ownPads) {
      createPort('sd_cmd', PortDirection.inOut);
      // One scalar inout pad per DAT lane (sd_dat0..sd_datN-1). Separate scalars
      // each bind to their own board pin with a plain XDC constraint; a single
      // N-bit inout would need indexed `get_ports name[i]` that the openXC7 XDC
      // parser chokes on.
      for (var l = 0; l < maxBusW; l++) {
        createPort('sd_dat$l', PortDirection.inOut);
      }
      _sdCmdInInt = Logic(name: 'sd_cmd_in_int');
      _sdDatInInt = [
        for (var l = 0; l < maxBusW; l++) Logic(name: 'sd_dat${l}_in_int'),
      ];
    } else {
      addOutput('sd_cmd_out');
      addOutput('sd_cmd_oe');
      createPort('sd_cmd_in', PortDirection.input);
      addOutput('sd_dat_out', width: maxBusW);
      addOutput('sd_dat_oe', width: maxBusW);
      createPort('sd_dat_in', PortDirection.input, width: maxBusW);
    }
    createPort('sd_cd', PortDirection.input); // card detect
    if (config.cardPowerSwitch) addOutput('sd_power');
    addOutput('sd_diag', width: 32);
    addOutput('interrupt');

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
      dataWidth: dw,
      fabricClock: fabricClock,
      registerRequest: true,
    );
    dmaPort = HarborMemoryMasterPort.create(
      module: this,
      name: 'dma',
      kind: fabricKind,
      // The ADMA makes 32-bit addresses. On a wider AXI4 bus the waist stays
      // 32 bits and the port puts zeros above it.
      config: HarborMemoryWaistConfig(
        addressWidth:
            fabricKind == HarborFabricKind.axi4 && dmaAddressWidth > 32
            ? 32
            : dmaAddressWidth,
        dataWidth: dmaDataWidth,
        outstanding: dmaOutstanding,
      ),
      clk: input('clk'),
      reset: input('reset'),
      fabricClock: fabricClock,
      busAddressWidth: dmaAddressWidth,
    );

    final clk = input('clk');
    final reset = crossFabricClock
        ? (bus.reset | dmaPort.reset).named('core_reset')
        : bus.reset;
    final cardDetect = input('sd_cd');
    final cardPresent = config.cardDetectActiveLow ? ~cardDetect : cardDetect;
    // Raw CMD-in source: the inout pad's captured value (ownPads) or the split
    // input port. CMD stays SDR even in HS400, so it only gets input-delay tune.
    final cmdInRaw = ownPads ? _sdCmdInInt! : input('sd_cmd_in');
    final cmdInConditioned = _uhsTuned
        ? _uhsConditionBit(cmdInRaw, 'cmd', ddr: false)
        : cmdInRaw;
    // Every pad input goes through one register in the IO tile, so no logic
    // reads a pad directly and the capture point does not change with the
    // route.
    if (_delayLines && padIdelayCtrl) {
      createPort('clk200', PortDirection.input);
      XilinxIdelayctrl(
        refclk: input('clk200'),
        rst: input('reset'),
        name: 'sd_idelayctrl',
      );
    } else if (_delayLines) {
      addOutput(HarborIdelayCtrlUser.rstPort) <= input('reset');
    }
    Logic padDelay(Logic d, String n) => switch (ioReg) {
      _ when delayTaps == 0 => d,
      _SdIoReg.xilinx => XilinxIdelaye2(
        idatain: d,
        idelayValue: delayTaps,
        iodelayGroup: padIdelayCtrl ? null : HarborIdelayCtrlUser.group,
        name: '${n}_idelay',
      ).dataout,
      _ => Ecp5Delayg(a: d, delValue: delayTaps, name: '${n}_delay').z,
    };
    Logic padIn(Logic d, String n) => switch (ioReg) {
      _SdIoReg.xilinx => XilinxIddr(
        c: clk,
        d: padDelay(d, n),
        name: '${n}_iddr',
      ).q1,
      _SdIoReg.ecp5 => Ecp5Ifs1p3bx(
        d: padDelay(d, n),
        sclk: clk,
        name: '${n}_ifs',
      ).q,
      _SdIoReg.flop => flop(clk, d),
    };
    final cmdIn = padIn(cmdInConditioned, 'sd_cmd').named('cmd_in_q');

    // CMD FSM states.
    const sIdle = 0;
    const sSend = 1;
    const sWait = 2;
    const sRecv = 3;
    const sEnd = 4; // hold the end bit for one SD clock
    const sBusy = 5; // wait for the card to release DAT0 after an R1b

    // INT_STATUS bits.
    const intCmdDone = 0x01;
    const intCmdTimeout = 0x10;

    // Response NCR timeout, in SD clocks (spec allows up to 64, round up).
    const respTimeout = 128;
    final timeoutW = respTimeout.bitLength;

    // Registers
    final ctrlEnable = Logic(name: 'ctrl_enable');
    // Read-data sample edge (CTRL[8]). 0 samples the read DAT lines on the SD
    // clock rising edge, 1 samples on the falling edge (half a period later)
    // so the card round-trip has more time to settle. Resets to the configured
    // default and is firmware-overridable.
    final sampleFall = Logic(name: 'sample_fall');
    // CTRL[10]: 1 cuts the card power. It resets to 0, so the card is powered.
    final powerOff = Logic(name: 'card_power_off');
    final clkDiv = Logic(name: 'clk_div', width: 16);
    final cmdIndex = Logic(name: 'cmd_index', width: 6);
    final cmdArg = Logic(name: 'cmd_arg', width: 32);
    final cmdRespType = Logic(name: 'cmd_resp_type', width: 2);
    final cmdDataPresent = Logic(name: 'cmd_data_present');
    final cmdDataDir = Logic(name: 'cmd_data_dir');
    // Bits [127:0] of the last response frame, and whether it was an R2.
    // RESP0-3 read from them. A short response puts its 32-bit payload, frame
    // bits [39:8], in RESP0 and reads 0 in RESP1-3.
    final respRaw = Logic(name: 'resp_raw', width: 128);
    final respLong = Logic(name: 'resp_long');
    // CMD[12] no CRC7 in the response, CMD[13] no echoed index (R3).
    final cmdNoCrc = Logic(name: 'cmd_no_crc');
    final cmdNoIdx = Logic(name: 'cmd_no_idx');
    final respCrc = Logic(name: 'resp_crc', width: 7);
    final respTxBad = Logic(name: 'resp_tx_bad');
    final cmdHold = Logic(name: 'cmd_hold', width: 8);
    final cmdGap = Logic(name: 'cmd_gap', width: 4);
    final initCnt = Logic(name: 'init_cnt', width: 8);
    // A command may start when no hold, gap or power-up time is left.
    final cmdFree =
        (cmdHold.eq(Const(0, width: 8)) &
                cmdGap.eq(Const(0, width: 4)) &
                initCnt.eq(Const(0, width: 8)))
            .named('cmd_free');
    final resp = [
      mux(respLong, respRaw.getRange(0, 32), respRaw.getRange(8, 40)),
      for (var i = 1; i < 4; i++)
        respRaw.getRange(32 * i, 32 * i + 32) & respLong.replicate(32),
    ];
    final blkSize = Logic(name: 'blk_size', width: 12);
    final blkCount = Logic(name: 'blk_count', width: 16);
    // SD clocks a card read waits for a block start bit. 0 turns it off.
    final dataTimeout = Logic(name: 'data_timeout', width: 24);
    final dataTimeoutCnt = Logic(name: 'data_timeout_cnt', width: 24);
    final dataTimeoutNext =
        (dataTimeoutCnt.zeroExtend(25) + Const(1, width: 25)).named(
          'data_timeout_next',
        );
    // The limit minus one, one clock behind a write of the limit. It lets the
    // compare run beside the adder of the count.
    final dataTimeoutLast = flop(
      clk,
      dataTimeout - Const(1, width: 24),
      reset: reset,
      resetValue: Const(
        defaultDataTimeout == 0 ? 0 : defaultDataTimeout - 1,
        width: 24,
      ),
    ).named('data_timeout_last');
    // Set when the count has reached the limit. It follows the count one
    // clock late, and the clears of the count set it at the same time. Two
    // read edges are never in adjacent clocks, so it is current at each one.
    final dataTimeoutHit = Logic(name: 'data_timeout_hit');
    // INT_STATUS, one register per bit. Events in the same cycle that set
    // different bits all latch.
    final intBits = [for (var i = 0; i < 12; i++) Logic(name: 'int_status_$i')];
    final intStatus = intBits.rconcat().named('int_status');
    // High while a DMA transfer has failed on the bus. Data-done does not
    // latch then, so a failed transfer never reports that it finished.
    final dmaStopped = Logic(name: 'dma_stopped');
    List<Conditional> setInt(int mask) => [
      for (var i = 0; i < 12; i++)
        if ((mask >> i) & 1 == 1)
          if (i == 1)
            If(~dmaStopped, then: [intBits[i] < Const(1)])
          else
            intBits[i] < Const(1),
    ];
    final intEnable = Logic(name: 'int_enable', width: 12);
    final busy = Logic(name: 'busy');
    final divCount = Logic(name: 'div_count', width: 16);
    // Equals divCount == 0 at all times.
    final divZero = Logic(name: 'div_zero');
    final sdClkReg = Logic(name: 'sd_clk_reg');

    // CMD engine state.
    final state = Logic(name: 'cmd_state', width: 3);
    final cmdShift = Logic(name: 'cmd_shift', width: 40);
    final cmdCrc = Logic(name: 'cmd_crc', width: 7);
    final cmdCnt = Logic(name: 'cmd_cnt', width: 7);
    final cmdOut = Logic(name: 'cmd_out');
    final cmdOe = Logic(name: 'cmd_oe');
    final respShift = Logic(name: 'resp_shift', width: 128);
    final respCnt = Logic(name: 'resp_cnt', width: 8);
    final toCnt = Logic(name: 'to_cnt', width: timeoutW);

    // DAT engine state. PIO block read/write at 1/4/8-bit width (selected at
    // runtime via CTRL[5:4]): [laneCount] bits move per SD clock, one per lane,
    // each lane carrying its own CRC16. A one-word holding register the CPU
    // services through DATA carries the payload, with a data-request flag.
    const dIdle = 0;
    const dRWait = 1; // read: hunt for the block start bit
    const dRead = 2; // read: shift data bytes in
    const dRCrc = 3; // read: shift the 16-bit CRC in and check it
    const dWStart = 4; // write: drive the block start bit
    const dWrite = 5; // write: shift data bytes out
    const dWCrc = 6; // write: shift the 16-bit CRC out
    const dWEnd = 7; // write: end bit
    const dWStatWait = 8; // write: hunt for the CRC status token start bit
    const dWStat = 9; // write: capture the 3-bit CRC status
    const dWBusy = 10; // write: wait out card programming (DAT0 busy)
    const dWEndHold = 11; // write: hold the end bit for one SD clock
    const dWStatEnd = 12; // write: check the end bit of the CRC status token
    const dWLate = 13; // write: wait for a card that turned busy late

    const intDataDone = 0x02;
    const intDataReq = 0x04;
    const intDataCrcErr = 0x08;
    const intWriteErr = 0x20; // card reported a write/CRC-status error
    const intRxOverrun = 0x40; // a received word was dropped (RX FIFO full)
    const intCmdCrcErr = 0x200; // response CRC7 mismatch
    const intCmdEndErr = 0x400; // response end bit or transmission bit wrong
    const intCmdIdxErr = 0x800; // response index differs from the command
    const intDataTimeout = 0x100; // no block start bit within DATA_TIMEOUT

    final maxW = config.maxBusWidth.width;
    final datState = Logic(name: 'dat_state', width: 4);
    // One flag per state on the deep paths. Each flag changes with datState
    // through goDat, so it is always equal to its datState compare.
    final datIsRWait = Logic(name: 'dat_is_rwait');
    final datIsRead = Logic(name: 'dat_is_read');
    final datIsRCrc = Logic(name: 'dat_is_rcrc');
    final datIsWStart = Logic(name: 'dat_is_wstart');
    final datIsWrite = Logic(name: 'dat_is_write');
    final datIsWCrc = Logic(name: 'dat_is_wcrc');
    final datFlags = [
      (datIsRWait, dRWait),
      (datIsRead, dRead),
      (datIsRCrc, dRCrc),
      (datIsWStart, dWStart),
      (datIsWrite, dWrite),
      (datIsWCrc, dWCrc),
    ];
    List<Conditional> goDat(int s) => [
      datState < Const(s, width: 4),
      for (final (f, fs) in datFlags) f < Const(s == fs ? 1 : 0),
    ];
    // One CRC16 register per data lane. It runs over the data bits, then over
    // the 16 CRC bits: a card read ends with a zero remainder, a card write
    // shifts the register out.
    final crc16 = [
      for (var l = 0; l < maxW; l++) Logic(name: 'dat_crc16_$l', width: 16),
    ];
    final byteShift = Logic(name: 'dat_byte_shift', width: 8);
    final bitsInByte = Logic(name: 'dat_bits_in_byte', width: 4);
    final byteCnt = Logic(name: 'dat_byte_cnt', width: 13);
    final blockLeft = Logic(name: 'dat_block_left', width: 16);
    final crcBitCnt = Logic(name: 'dat_crc_bit_cnt', width: 5);
    // Card-write holding register: the CPU (through DATA) or the ADMA fills it
    // and the serializer drains it. The card-READ direction does NOT use this;
    // it goes through the elastic RX FIFO below.
    final dataReg = Logic(name: 'dat_word', width: 32);
    final dataValid = Logic(name: 'dat_word_valid');
    final byteInWord = Logic(name: 'dat_byte_in_word', width: 2);
    // Elastic RX FIFO, between the DAT receive engine and whoever drains it (the
    // ADMA on a DMA transfer, the CPU through DATA on a PIO one).
    //
    // Without it the SD clock had to stall for the WHOLE memory round-trip of
    // every single word, because the receive engine could not produce word N+1
    // until word N had reached DRAM. On a slow-DDR SoC that is milliseconds per
    // word and it capped card reads at a few KB/s. With the FIFO the SD clock
    // free-runs and the ADMA drains behind it, so the stall engages only if the
    // FIFO actually fills. This is what a real SDHCI host does.
    //
    // It also removes a lost-word race: the old single-register handshake had
    // the ADMA clear `dat_word_valid` on its memory ack while the receive engine
    // set it for a freshly completed word in the same cycle. Last-write-wins
    // dropped that word, and the ADMA then waited forever for a word count that
    // could no longer arrive, leaving its bus request asserted.
    final rxDepth = rxFifoDepth;
    final rxPtrW = (rxDepth - 1).bitLength;
    final rxRd = Logic(name: 'rx_fifo_rd', width: rxPtrW);
    final rxWr = Logic(name: 'rx_fifo_wr', width: rxPtrW);
    final rxWrEn = Logic(name: 'rx_fifo_wr_en');
    final rxWrData = Logic(name: 'rx_fifo_wr_data', width: 32);
    final rxCount = Logic(name: 'rx_fifo_count', width: rxPtrW + 1);
    // The status flags are flops. They change with the count, so they equal
    // the compare of the count and save the compare in the strobe logic.
    final rxEmpty = Logic(name: 'rx_empty');
    final rxFull = Logic(name: 'rx_full');
    final rxGe2 = Logic(name: 'rx_ge2');
    List<Conditional> rxClear() => [
      rxCount < Const(0, width: rxPtrW + 1),
      rxEmpty < Const(1),
      rxFull < Const(0),
      rxGe2 < Const(0),
    ];
    // The words are in a RAM with an asynchronous read, which is distributed
    // RAM on Xilinx and ECP5. [rxHead] is the oldest word. [rxHead2] is the
    // second oldest, which a full 64-bit beat carries together with
    // [rxHead]. It reads a second copy of the RAM at the next index.
    HarborFifoRam rxRam(String ramName, Logic rdAddr) => HarborFifoRam(
      name: ramName,
      clk: clk,
      wrEn: rxWrEn,
      wrAddr: rxWr,
      wrData: rxWrData,
      rdAddr: rdAddr,
      depth: rxDepth,
      zeroInit: false,
    );
    final rxHead = rxRam('rx_ram', rxRd).rdData.named('rx_head');
    final rxHead2 = dmaDataWidth == 64
        ? rxRam(
            'rx_ram2',
            (rxRd + 1).named('rx_fifo_rd2'),
          ).rdData.named('rx_head2')
        : rxHead;

    // Write: set when the serializer has consumed all four bytes of the holding
    // register and needs the NEXT word before it can shift again. The SD clock
    // is frozen while it is set (see [datStall]), so the producer (the ADMA, or
    // the CPU through DATA) refills on the always-on system clock and the DAT
    // stream stays gapless.
    final wrNeedFill = Logic(name: 'dat_wr_need_fill');
    // Set when the SD side of a DMA read has finished but the ADMA still has
    // buffered words to land in memory. busy stays high and data-done stays
    // clear until it drains, so a driver that copies its bounce buffer the
    // moment it sees data-done cannot read words the engine has not written.
    final dmaTailWait = Logic(name: 'dma_tail_wait');
    final busWidthSel = Logic(name: 'bus_width_sel', width: 2);
    // Write CRC-status token + busy tracking.
    final statShift = Logic(name: 'dat_stat_shift', width: 3);
    final statCntW = writeBusyStartClocks.bitLength;
    final statCnt = Logic(name: 'dat_stat_cnt', width: statCntW);
    final busySeen = Logic(name: 'dat_busy_seen');
    final statWaitCnt = Logic(name: 'dat_stat_wait', width: timeoutW);
    final busyW = this.writeBusyTimeout.bitLength;
    final busyCnt = Logic(name: 'dat_busy_wait', width: busyW);
    // Every write of busyCnt also writes these, so busyInc is busyCnt + 1 and
    // busyHit is busyCnt at the timeout. A step and a timeout check read only
    // flops.
    final busyInc = Logic(name: 'dat_busy_wait_inc', width: busyW);
    final busyHit = Logic(name: 'dat_busy_wait_hit');
    // Keep the write-data start at least two SD clock cycles after the
    // command response end, even when the first DMA/PIO word is already ready.
    final wrNwrCnt = Logic(name: 'dat_wr_nwr_count', width: 2);
    // DAT0 was high at the last sample edge, so the card is not busy.
    final wrLineFree = Logic(name: 'dat_wr_line_free');

    // ADMA. It bridges memory to the DAT word handshake: on a card read it
    // writes the RX FIFO words to memory, on a card write it reads words into
    // dataReg. It walks a descriptor table when CMD[11] is set.
    const aIdle = 0;
    const aFetch = 1; // read descriptor word [fetchHi]
    const aMemRead = 2; // card write: read a word from memory
    const aMemWrite = 3; // card read: write FIFO words to memory
    const aNext = 4; // advance within or past the current descriptor

    final dmaMode = Logic(name: 'dma_mode');
    final admaState = Logic(name: 'adma_state', width: 3);
    final descPtr = Logic(name: 'adma_desc_ptr', width: 32);
    final descAddr = Logic(name: 'adma_addr', width: 32);
    // Wide enough for BLK_COUNT * BLK_SIZE on a direct transfer.
    const descBytesW = 28;
    final descBytes = Logic(name: 'adma_bytes', width: descBytesW);
    // BLK_COUNT * BLK_SIZE, registered. Only a CMD write reads it. A register
    // access is two or more clocks after the one before it, because ACK
    // blocks the next access for one clock. So the product of a BLK_SIZE or
    // BLK_COUNT write is ready for the CMD write after it.
    final blkBytesNow =
        blkCount.zeroExtend(descBytesW) * blkSize.zeroExtend(descBytesW);
    final blkBytes = flop(
      clk,
      blkBytesNow,
      reset: reset,
      resetValue: Const(512, width: descBytesW),
    ).named('blk_bytes');
    final descEnd = Logic(name: 'adma_end');
    final admaBase = Logic(name: 'adma_base', width: 32);
    final fetchHi = Logic(name: 'adma_fetch_hi');
    final admaErr = Logic(name: 'adma_err');
    // The transfer in flight got a bus error. Clears when a command starts.
    final dmaFailed = Logic(name: 'adma_failed');
    // ADMA Error State of the first error, and the address of its access.
    final admaErrState = Logic(name: 'adma_err_state', width: 2);
    final admaErrAddr = Logic(name: 'adma_err_addr', width: 32);
    // Start addresses of the write bursts sent and not yet answered, oldest
    // first. A write error response names the burst at the head.
    final qW = dmaOutstanding <= 1 ? 1 : (dmaOutstanding - 1).bitLength;
    final wrQ = [
      for (var i = 0; i < dmaOutstanding; i++)
        Logic(name: 'dma_wq_$i', width: 32),
    ];
    final wrQTail = Logic(name: 'dma_wq_tail', width: qW);
    final wrQHead = Logic(name: 'dma_wq_head', width: qW);
    // Set by an error in a card write. The CRC16 then goes out inverted.
    final wrAbort = Logic(name: 'dat_wr_abort');
    // A buffer address or length that is not a word multiple is an ADMA error.
    // This flag lasts one cycle and joins the bus errors in [dmaFault], with
    // the error state in [alignState] and the address in [descAddr].
    final alignPend = Logic(name: 'adma_align_pend');
    final alignState = Logic(name: 'adma_align_state', width: 2);

    final mw = dmaPort.waist;
    final reqValid = Logic(name: 'dma_req_valid');
    final reqWrite = Logic(name: 'dma_req_write');
    final reqAddr = Logic(name: 'dma_req_addr', width: 32);
    final reqLen = Logic(name: 'dma_req_len', width: 8);
    final reqSize = Logic(name: 'dma_req_size', width: 3);
    // One read in flight at most, and which half of a 64-bit beat it wants.
    final rdPending = Logic(name: 'dma_rd_pending');
    final rdHi = Logic(name: 'dma_rd_hi');
    // Write data of the request last sent: beats left, two words per beat,
    // and the half a single word goes in.
    final wActive = Logic(name: 'dma_w_active');
    final wLeft = Logic(name: 'dma_w_left', width: 8);
    final wPack = Logic(name: 'dma_w_pack');
    final wHi = Logic(name: 'dma_w_hi');
    // Write requests sent and not yet answered.
    final ifW = (dmaOutstanding + 1).bitLength;
    final wInflight = Logic(name: 'dma_w_inflight', width: ifW);

    final reqFire = (reqValid & mw.reqReady).named('dma_req_fire');
    final wFire = (wActive & mw.wdataReady).named('dma_w_fire');
    // A read response goes through one register before the walker sees it.
    // The pop uses the exact FIFO flag, so it can not take from an empty FIFO.
    final rBufValid = Logic(name: 'dma_r_buf_valid');
    final rBufErr = Logic(name: 'dma_r_buf_err');
    final rBufData = Logic(name: 'dma_r_buf_data', width: mw.rdataData.width);
    final rPop = (rdPending & ~rBufValid & mw.rdataValid).named('dma_r_pop');
    final rFire = rBufValid;
    final rdErr = rBufErr;
    final bFire = (mw.wrespValid & mw.wrespReady).named('dma_b_fire');
    final dmaFault = ((rFire & rdErr) | (bFire & mw.wrespErr) | alignPend)
        .named('dma_fault');
    final writesBusy = (wActive | wInflight.neq(Const(0, width: ifW))).named(
      'dma_writes_busy',
    );
    dmaStopped <= dmaMode & (dmaFailed | dmaFault);
    final dmaInFlight = (writesBusy | reqValid | rdPending).named(
      'dma_in_flight',
    );
    final rdWord = dmaDataWidth == 32
        ? rBufData
        : mux(
            rdHi,
            rBufData.getRange(32, 64),
            rBufData.getRange(0, 32),
          ).named('dma_rd_word');
    // Read assembles bytes 0..2 here, byte 3 is the live one.
    final asmB0 = Logic(name: 'dat_asm_b0', width: 8);
    final asmB1 = Logic(name: 'dat_asm_b1', width: 8);
    final asmB2 = Logic(name: 'dat_asm_b2', width: 8);
    final datOutReg = Logic(name: 'dat_out_reg', width: maxW);
    final datOeReg = Logic(name: 'dat_oe_reg');

    // Active lane count (1/4/8, clamped to the configured maximum) and the
    // matching low-lane mask, selected at runtime from CTRL[5:4].
    final wSel1 = busWidthSel.eq(Const(0, width: 2));
    final wSel4 = busWidthSel.eq(Const(1, width: 2));
    final Logic laneCountNow;
    final Logic laneMaskNow;
    if (maxW >= 8) {
      laneCountNow = mux(
        wSel1,
        Const(1, width: 4),
        mux<Logic>(wSel4, Const(4, width: 4), Const(8, width: 4)),
      );
      laneMaskNow = mux(
        wSel1,
        Const(0x01, width: maxW),
        mux<Logic>(wSel4, Const(0x0F, width: maxW), Const(0xFF, width: maxW)),
      );
    } else if (maxW >= 4) {
      laneCountNow = mux<Logic>(wSel1, Const(1, width: 4), Const(4, width: 4));
      laneMaskNow = mux<Logic>(
        wSel1,
        Const(0x01, width: maxW),
        Const(0x0F, width: maxW),
      );
    } else {
      laneCountNow = Const(1, width: 4);
      laneMaskNow = Const(0x01, width: maxW);
    }
    // The lane values follow CTRL one clock late, long before a command can
    // start a data phase. Registers keep the width decode out of the data path.
    final laneCount = flop(
      clk,
      laneCountNow,
      reset: reset,
      resetValue: Const(1, width: 4),
    ).named('dat_lane_count');
    final laneMask = flop(
      clk,
      laneMaskNow,
      reset: reset,
      resetValue: Const(1, width: maxW),
    ).named('dat_lane_mask');
    final lane1 = maxW >= 4
        ? flop(clk, wSel1, reset: reset, resetValue: Const(1))
        : Const(1);
    final lane4 = maxW >= 8
        ? flop(clk, wSel4, reset: reset, resetValue: Const(0))
        : Const(1);
    // Picks the value for the active lane count from constants.
    Logic lanePick(Logic Function(int n) f) {
      if (maxW >= 8) return mux(lane1, f(1), mux<Logic>(lane4, f(4), f(8)));
      if (maxW >= 4) return mux<Logic>(lane1, f(1), f(4));
      return f(1);
    }

    Logic laneShl(Logic v) => lanePick(
      (n) => n >= v.width ? Const(0, width: v.width) : v << Const(n, width: 4),
    );

    // SD clock and its sysclk-domain edge strobes. The engine drives CMD on the
    // falling edge and samples on the rising edge, all in the sysclk domain (the
    // SD clock is a gated divide of sysclk, so there is no clock crossing).
    // DMA read backpressure. When a received word has not yet been drained by the
    // ADMA (dataValid still set) and the SD clock is low, hold it low so the card
    // pauses and the receive engine does not produce the next word on top of the
    // undrained one. The ADMA runs on the always-on system clock, drains the word,
    // and the clock resumes. This is SD-native flow control (the host may stop
    // SDCLK mid-block), so DMA lands correctly regardless of memory latency, with
    // no startup word drops, and the descriptor/bounce can live in ordinary DRAM.
    // A word in the push stage still counts as taken: the strobe is two cycles
    // behind the SD clock edge it belongs to. At CLK_DIV 0 a fall sample can
    // push one cycle after this check. The clock then runs one more SD clock,
    // but a word needs four clocks at the least, so the FIFO cannot overflow.
    final rxPushNow = Logic(name: 'rx_push_now');
    final rxFullSoon =
        (rxFull |
                (rxPushNow & rxCount.eq(Const(rxDepth - 1, width: rxPtrW + 1))))
            .named('rx_full_soon');
    final datDmaStall =
        (dmaMode & cmdDataDir & datIsRead & rxFullSoon & ~sdClkReg).named(
          'dat_dma_stall',
        );
    // Write backpressure, the mirror of the read stall above. The serializer
    // empties the holding register every four bytes; hold the clock low until
    // the producer refills it and the shifter takes the new word's first byte.
    // Without this the engine kept shifting and put a stale byte on the wire.
    final datWrStall = (datIsWrite & wrNeedFill & ~sdClkReg).named(
      'dat_wr_stall',
    );
    final datStall = (datDmaStall | datWrStall).named('dat_stall');
    final divTick = (ctrlEnable & divZero & ~datStall).named('div_tick');
    final sdRise = (divTick & ~sdClkReg).named('sd_rise');
    // Each stall term needs the clock low, so a fall does not read them.
    final sdFall = (ctrlEnable & divZero & sdClkReg).named('sd_fall');
    // The edge the read datapath samples DAT on. All four read-DAT consumers
    // (the start-bit hunt, the data shift, the CRC shift, and the RX FIFO push
    // strobe) MUST share this so the byte counter and the FIFO push stay in
    // lockstep. Rising is the default, falling shifts the sample half a period
    // later for round-trip margin. A CTRL[8] change during a read data phase
    // is undefined, as is a width change during a transfer.
    // The strobes are two cycles late: the output register puts the SD clock
    // edge on the pin one cycle late, and the input register samples the pad
    // at that pin edge. The logic thus sees each pad value at the pin edge it
    // was sampled on.
    Logic late2(Logic s, String n) => flop(
      clk,
      flop(clk, s, reset: reset).named('${n}_pin'),
      reset: reset,
    ).named(n);
    final readEdge = late2(mux(sampleFall, sdFall, sdRise), 'read_edge');
    final respEdge = late2(sdRise, 'resp_edge');

    // Receive combinationals, hoisted out of the DAT engine below so the RX FIFO
    // push condition can share them: the lane group sampled this SD clock, the
    // byte it completes, and whether it completes one.
    final rawDatIn = [
      for (var l = 0; l < maxW; l++)
        ownPads ? _sdDatInInt![l] : input('sd_dat_in')[l],
    ];
    final datInConditioned = [
      for (var l = 0; l < maxW; l++)
        _uhsTuned
            ? _uhsConditionBit(rawDatIn[l], 'dat$l', ddr: _uhsDdr)
            : rawDatIn[l],
    ];
    // The UHS DDR input already has its IO register.
    final datIn = [
      for (var l = 0; l < maxW; l++)
        _uhsTuned && _uhsDdr
            ? flop(clk, datInConditioned[l])
            : padIn(datInConditioned[l], 'sd_dat$l'),
    ].rconcat().named('dat_in_q');

    final rdGroup = (datIn & laneMask).named('dat_rd_group');
    final rdFull = (laneShl(byteShift) | rdGroup.zeroExtend(8))
        .getRange(0, 8)
        .named('dat_rd_full');
    final byteDoneNow = bitsInByte
        .eq(laneCount.zeroExtend(4))
        .named('dat_byte_done_now');
    // The inputs change only on a read edge, an SD clock fall, a refill, a
    // CTRL width change, a CMD handoff or a DAT reset. The next edge that
    // reads the registers comes two or more clocks after each of these, so
    // the registers are current on that edge.
    final byteDone = flop(
      clk,
      byteDoneNow,
      reset: reset,
      resetValue: Const(0),
    ).named('dat_byte_done');
    final wrPickNow =
        (byteDoneNow &
                byteCnt.neq(Const(1, width: 13)) &
                byteInWord.neq(Const(3, width: 2)))
            .named('dat_wr_pick_now');
    final wrPick = flop(
      clk,
      wrPickNow,
      reset: reset,
      resetValue: Const(0),
    ).named('dat_wr_pick');
    // The block count changes only on a CMD handoff, a block end or a reset.
    // Only dRCrc and dWBusy read these registers, a block or more after each
    // change, so they are current there.
    final lastBlockNow = blockLeft.eq(Const(1, width: 16));
    final lastBlock = flop(
      clk,
      lastBlockNow,
      reset: reset,
      resetValue: Const(0),
    ).named('dat_last_block');
    final blockLeftDecNow = blockLeft - Const(1, width: 16);
    final blockLeftDec = flop(
      clk,
      blockLeftDecNow,
      reset: reset,
      resetValue: Const(0xFFFF, width: 16),
    ).named('dat_block_left_dec');
    // Simulation check: stop when a flag or one of the registers above
    // differs from the value it replaces, or when a refill and a fall occur
    // together in dWrite.
    final datCheckBad = [
      for (final (f, fs) in datFlags) f.neq(datState.eq(Const(fs, width: 4))),
      (datIsRCrc | datState.eq(Const(dWBusy, width: 4))) &
          (lastBlock.neq(lastBlockNow) | blockLeftDec.neq(blockLeftDecNow)),
      busyInc.neq(busyCnt + Const(1, width: busyW)) |
          busyHit.neq(busyCnt.eq(Const(this.writeBusyTimeout, width: busyW))),
      ((datIsRead & readEdge) | (datIsWrite & sdFall)) &
          byteDone.neq(byteDoneNow),
      datIsWrite & sdFall & (wrPick.neq(wrPickNow) | wrNeedFill),
    ].reduce((a, b) => a | b);
    clk.glitch.listen((args) {
      if (LogicValue.isPosedge(
            args.previousValue,
            args.newValue,
            ignoreInvalid: true,
          ) &&
          datCheckBad.value == LogicValue.one) {
        Simulator.throwException(
          Exception('sdio data state flags or byte registers out of step'),
          StackTrace.current,
        );
      }
    });

    // A received word completes on the SD clock that finishes byte 3. This is
    // the RX FIFO's push strobe, and the word it pushes.
    final rxPush =
        (datIsRead & readEdge & byteDone & byteInWord.eq(Const(3, width: 2)))
            .named('rx_push');
    rxPushNow <= rxPush;
    final rxWord = [asmB0, asmB1, asmB2, rdFull].rconcat().named('rx_word');

    // One register access per bus cycle. ACK is a single-cycle pulse, so a
    // master that keeps STB asserted after seeing it would re-enter the handler
    // and run the access a second time - which on a DATA read pops the RX FIFO
    // twice and skips a word. `busServed` holds until STB drops.
    // Only a direct Wishbone port needs this. The AXI4 and TileLink ports and
    // the crossing present each access once, and can keep STB high across two
    // accesses, which this hold would stall forever.
    final busServed = Logic(name: 'bus_served');
    final holdServed =
        bus.kind == HarborFabricKind.wishbone && bus.cdcDepth == 0;
    final busAccess =
        (holdServed ? bus.stb & ~bus.ack & ~busServed : bus.stb & ~bus.ack)
            .named('bus_access');

    // Register index: the byte offset >> 3 in the 0x1000 window.
    final regIndex = bus.windowAddr(0x1000).getRange(3).named('reg_index');

    // Simulation check: stop when a CMD write is accepted while the product
    // register differs from BLK_COUNT * BLK_SIZE.
    final cmdAccept =
        (busAccess &
                bus.we &
                regIndex.eq(Const(0x03, width: 9)) &
                bus.selAny(0x18, 2) &
                ~busy &
                ~dmaInFlight)
            .named('cmd_accept');
    final blkBytesBad = cmdAccept & blkBytes.neq(blkBytesNow);
    clk.glitch.listen((args) {
      if (LogicValue.isPosedge(
            args.previousValue,
            args.newValue,
            ignoreInvalid: true,
          ) &&
          blkBytesBad.value == LogicValue.one) {
        Simulator.throwException(
          Exception('sdio blk_bytes stale at a CMD write'),
          StackTrace.current,
        );
      }
    });

    // Simulation check: stop when a status flag differs from its count compare.
    final rxFlagsBad =
        (rxEmpty ^ rxCount.eq(Const(0, width: rxPtrW + 1))) |
        (rxFull ^ rxCount.eq(Const(rxDepth, width: rxPtrW + 1))) |
        (rxGe2 ^ rxCount.gte(Const(2, width: rxPtrW + 1)));
    clk.glitch.listen((args) {
      if (LogicValue.isPosedge(
            args.previousValue,
            args.newValue,
            ignoreInvalid: true,
          ) &&
          rxFlagsBad.value == LogicValue.one) {
        Simulator.throwException(
          Exception('sdio rx fifo flags differ from the count'),
          StackTrace.current,
        );
      }
    });

    // Pop strobes. The ADMA retires its word or words on the WDATA handshake.
    // The CPU retires one by reading DATA during a card read. A walker that
    // has parked during a DMA card read drops the words that are left, so a
    // failed or short transfer cannot stall the SD clock.
    final rxPopAdma = (wFire & ~wPack).named('rx_pop_adma');
    final rxPopAdma2 = (wFire & wPack).named('rx_pop_adma2');
    final rxPopCpu =
        (busAccess &
                ~bus.we &
                cmdDataDir &
                ~rxEmpty &
                regIndex.eq(Const(0x09, width: 9)) &
                bus.selAny(0x48, 4))
            .named('rx_pop_cpu');
    final rxPopDrop =
        (dmaMode &
                cmdDataDir &
                admaState.eq(Const(aIdle, width: 3)) &
                ~wActive &
                ~rxEmpty)
            .named('rx_pop_drop');
    final rxPop = (rxPopAdma | rxPopCpu | rxPopDrop).named('rx_pop');
    // How many words leave the FIFO this cycle. A packed pop is only armed when
    // two words were counted, so the count cannot underflow.
    final rxPop2Ok = (rxPopAdma2 & rxGe2).named('rx_pop2_ok');
    final rxPop1Ok = (rxPop & ~rxEmpty & ~rxPop2Ok).named('rx_pop1_ok');
    // A push goes in when the FIFO has room, or when a pop in the same cycle
    // makes room. The pop reads its words before the push writes the RAM.
    final rxPushOk = (rxPush & (~rxFull | rxPopAdma2 | rxPop)).named(
      'rx_push_ok',
    );
    // The count and the flags take one of four values, picked by the pop size
    // and the push. A pop makes room, so the push needs no room check there.
    final rxPushFree = (rxPush & ~rxFull).named('rx_push_free');
    Logic rxPick(Logic same, Logic dec1, Logic dec2, Logic inc) => mux(
      rxPop2Ok,
      mux(rxPush, dec1, dec2),
      mux(rxPop1Ok, mux(rxPush, same, dec1), mux(rxPushFree, inc, same)),
    );
    final rxW = rxPtrW + 1;
    List<Conditional> rxStep() => [
      rxCount <
          rxPick(
            rxCount,
            rxCount - Const(1, width: rxW),
            rxCount - Const(2, width: rxW),
            rxCount + Const(1, width: rxW),
          ),
      rxEmpty <
          rxPick(
            rxEmpty,
            rxCount.eq(Const(1, width: rxW)),
            rxCount.eq(Const(2, width: rxW)),
            Const(0),
          ),
      rxFull <
          rxPick(
            rxFull,
            Const(0),
            Const(0),
            rxCount.eq(Const(rxDepth - 1, width: rxW)),
          ),
      rxGe2 <
          rxPick(
            rxGe2,
            rxCount.gte(Const(3, width: rxW)),
            rxCount.gte(Const(4, width: rxW)),
            rxCount.gte(Const(1, width: rxW)),
          ),
    ];
    rxWrEn <= rxPushOk;
    rxWrData <= rxWord;

    // Card-read write requests. A request covers only words already in the
    // RX FIFO, so its write data never waits on the card. On a 64-bit port a
    // run at an 8-byte aligned address with at least 8 bytes left uses full
    // beats of two words. Otherwise a beat carries one word in its addressed
    // half.
    final packTarget = dmaDataWidth == 64
        ? (~descAddr[2] & descBytes.gte(Const(8, width: descBytesW))).named(
            'dma_pack_target',
          )
        : Const(0);
    final rxHavePair = rxCount
        .gte(Const(2, width: rxPtrW + 1))
        .named('rx_have_pair');
    final usePack = (packTarget & rxHavePair).named('dma_use_pack');
    // A lone word waits for its partner while the card is still sending.
    final useSingle = (~rxEmpty & (~packTarget | dmaTailWait)).named(
      'dma_use_single',
    );
    // Wait for a batch of words so a request carries a burst. The end of the
    // SD data phase releases the tail.
    final batchWords = dmaWriteBatch > rxDepth ? rxDepth : dmaWriteBatch;
    final dmaBatchReady =
        (rxCount.gte(Const(batchWords, width: rxPtrW + 1)) | dmaTailWait).named(
          'dma_batch_ready',
        );
    final wRoom = wInflight
        .lt(Const(dmaOutstanding, width: ifW))
        .named('dma_w_room');
    // Beats of the request: the fewest of the burst cap, the words ready, the
    // descriptor bytes left and the beats to the next 4 KB boundary. Three
    // register stages compute them. A push, a pop, a running write or a state
    // change restarts the window, so the inputs hold for the whole window and
    // the issue waits for [sizeOk]. The request goes out three clocks after
    // the push that fills the batch.
    const cw = descBytesW + 1;
    final capW = dmaBurstBeats.bitLength;
    // A term with a bit set above the width of the cap is larger than the cap.
    Logic clampCap(Logic t) {
      final fits = t.getRange(capW).eq(Const(0, width: t.width - capW));
      final low = t.getRange(0, capW);
      final cap = Const(dmaBurstBeats, width: capW);
      return mux(fits & low.lt(cap), low, cap);
    }

    Logic min3(Logic a, Logic b, Logic c) =>
        mux(a.lte(b) & a.lte(c), a, mux(b.lte(c), b, c));

    // A word multiple address and length lets the length shifts drop the
    // round up. The walker stops a transfer that is not a word multiple.
    final to4k =
        (Const(4096, width: cw) - descAddr.getRange(0, 12).zeroExtend(cw))
            .named('dma_to_4k');
    final bytesLeft = descBytes.zeroExtend(cw);
    final wordsReady = rxCount.zeroExtend(cw);
    final shiftBeats = dmaDataWidth == 32 ? 2 : 3;
    final Logic sizeBeats;
    if (dmaBurstBeats == 1) {
      // Every term is at least one, because a request needs a word, a whole
      // beat of bytes and room to the 4 KB boundary.
      sizeBeats = Const(1, width: capW);
    } else {
      final terms = [
        dmaDataWidth == 32 ? wordsReady : wordsReady >> 1,
        bytesLeft >> shiftBeats,
        to4k >> shiftBeats,
      ];
      final c = [for (final t in terms) flop(clk, clampCap(t), reset: reset)];
      sizeBeats = flop(clk, min3(c[0], c[1], c[2]), reset: reset);
    }
    // The pair flag follows the beats through the same two stages.
    final pair = flop(clk, flop(clk, usePack, reset: reset), reset: reset);
    final one = Const(1, width: capW);
    final beats = dmaDataWidth == 32 ? sizeBeats : mux(pair, sizeBeats, one);
    final sizeLen = flop(
      clk,
      (beats.zeroExtend(cw) - Const(1, width: cw)).getRange(0, 8),
      reset: reset,
    );
    final bytesNow = dmaDataWidth == 32
        ? beats.zeroExtend(cw) << 2
        : mux(pair, beats.zeroExtend(cw) << 3, Const(4, width: cw));
    final sizeBytes = flop(clk, bytesNow, reset: reset);
    // The request takes every byte that is left.
    final sizeLast = flop(clk, bytesLeft.lte(bytesNow), reset: reset);
    final sizeNz = flop(clk, beats.neq(Const(0, width: capW)), reset: reset);
    final sizePair = flop(clk, pair, reset: reset);
    final sizeBase =
        (admaState.eq(Const(aMemWrite, width: 3)) &
                ~wActive &
                ~rxPopCpu &
                ~rxPush)
            .named('dma_size_base');
    final sizeAge1 = flop(clk, sizeBase, reset: reset);
    final sizeAge2 = flop(clk, sizeAge1 & sizeBase, reset: reset);
    final sizeOk = (flop(clk, sizeAge2 & sizeBase, reset: reset) & sizeNz)
        .named('dma_size_ok');
    final issueWrite =
        (admaState.eq(Const(aMemWrite, width: 3)) &
                descBytes.neq(Const(0, width: descBytesW)) &
                ~wActive &
                ~reqValid &
                wRoom &
                dmaBatchReady &
                sizeOk &
                (sizePair | useSingle))
            .named('dma_issue_write');
    final wrLen = sizeLen;
    final wrBytes = sizeBytes;
    // The walker moves through a buffer by one word on a card write and by
    // [wrBytes] on a card read. One adder and one subtractor serve both.
    final stepBytes = mux(
      cmdDataDir,
      wrBytes,
      Const(4, width: cw),
    ).named('adma_step_bytes');
    final descAddrNext = (descAddr + stepBytes.zeroExtend(32)).named(
      'adma_addr_next',
    );
    // Bytes left after the step, 0 when the step takes them all. The top
    // bit of the difference is the borrow.
    final bytesDiff =
        (bytesLeft.zeroExtend(cw + 1) - stepBytes.zeroExtend(cw + 1)).named(
          'adma_bytes_diff',
        );
    final bytesAfter = mux(
      bytesDiff[cw],
      Const(0, width: descBytesW),
      bytesDiff.getRange(0, descBytesW),
    ).named('dma_bytes_after');

    // Reads go out only when no write is in flight. The descriptor pointer
    // moves by one word after each descriptor word.
    final fetchAddr = descPtr;
    final readReady = (~rdPending & ~reqValid & ~writesBusy).named(
      'dma_read_ready',
    );
    final issueFetch = (admaState.eq(Const(aFetch, width: 3)) & readReady)
        .named('dma_issue_fetch');
    final issueMemRead =
        (admaState.eq(Const(aMemRead, width: 3)) &
                busy &
                ~dataValid &
                readReady)
            .named('dma_issue_mem_read');

    mw.reqValid <= reqValid;
    mw.reqId <= Const(0, width: mw.config.idWidth);
    mw.reqWrite <= reqWrite;
    mw.reqAddr <=
        (mw.config.addressWidth <= 32
            ? reqAddr.getRange(0, mw.config.addressWidth)
            : reqAddr.zeroExtend(mw.config.addressWidth));
    mw.reqLen <= reqLen;
    mw.reqSize <= reqSize;
    mw.reqBurst <= Const(HarborMemoryBurst.incr.value, width: 2);
    mw.reqExclusive <= Const(0);
    mw.wdataValid <= wActive;
    mw.wdataLast <= wLeft.eq(Const(0, width: 8));
    if (dmaDataWidth == 32) {
      mw.wdataData <= rxHead;
      mw.wdataStrb <= Const(0xF, width: 4);
    } else {
      mw.wdataData <= [mux(wPack, rxHead2, rxHead), rxHead].concat();
      mw.wdataStrb <=
          mux(
            wPack,
            Const(0xFF, width: 8),
            mux<Logic>(wHi, Const(0xF0, width: 8), Const(0x0F, width: 8)),
          );
    }
    mw.rdataReady <= rdPending & ~rBufValid;
    mw.wrespReady <= writesBusy | (reqValid & reqWrite);

    // Each pad output goes through one register in the IO tile. The SD clock,
    // CMD and DAT thus change on the pins together, one cycle after the
    // engine registers.
    Logic padOut(Logic d, String n, {bool idleHigh = true}) => switch (ioReg) {
      _SdIoReg.xilinx => XilinxOddr(
        c: clk,
        d1: d,
        d2: d,
        r: Const(0),
        name: '${n}_oddr',
      ).q,
      _SdIoReg.ecp5 =>
        idleHigh
            ? Ecp5Ofs1p3bx(d: d, sclk: clk, name: '${n}_ofs').q
            : Ecp5Ofs1p3dx(d: d, sclk: clk, name: '${n}_ofs').q,
      _SdIoReg.flop => flop(clk, d, reset: reset).named('${n}_q'),
    };
    // The pad tristate register, high when the pad is released. On Xilinx it
    // is a fabric flop, because openXC7 writes no bitstream bits for the
    // OLOGIC tristate register. Only the turnaround uses it. It powers up
    // high, so no pad is driven before the first reset clock.
    Logic padT(Logic oe, String n) => switch (ioReg) {
      _SdIoReg.ecp5 => Ecp5Ofs1p3bx(
        d: ~oe,
        sclk: clk,
        keep: true,
        name: '${n}_t_ofs',
      ).q,
      _SdIoReg.xilinx => XilinxFdse(
        c: clk,
        d: ~oe,
        s: reset,
        name: '${n}_t_fdse',
      ).q,
      _SdIoReg.flop => flop(clk, ~oe, reset: reset, resetValue: 1),
    };
    output('sd_clk') <=
        padOut(sdClkReg & ctrlEnable, 'sd_clk', idleHigh: false);
    // Per-lane drive. The host drives a lane only while it writes on it. DAT3
    // is released in 1-bit mode too. The card pull-up holds it high, so the
    // card does not read an SPI mode select. The pad or board must also pull
    // each DAT line up.
    final datOePins = [
      for (var l = 0; l < maxW; l++) datOeReg & laneMask[l],
    ].rconcat().named('dat_oe_pins');
    final datOutPins = datOutReg;
    // The host drives CMD only while it sends a command. At rest CMD is
    // released and relies on the pad or board pull-up. A board without one
    // must add a pull-up in its pin constraints.
    final cmdPadOe = cmdOe;
    // The pad enables one cycle late, the same cycle as the pad registers.
    // DIAG reads them, because an IO tile register cannot drive the fabric.
    final cmdOeQ = flop(clk, cmdPadOe, reset: reset).named('cmd_oe_q');
    final datOeQ = flop(clk, datOePins, reset: reset).named('dat_oe_q');
    if (ownPads && ioReg != _SdIoReg.flop) {
      Logic pad(Logic out, Logic oe, String n) {
        final i = padOut(out, n);
        final t = padT(oe, n);
        return ioReg == _SdIoReg.xilinx
            ? XilinxIobuf(i: i, t: t, io: inOut(n), name: '${n}_iobuf').o
            : Ecp5Bb(i: i, t: t, b: inOut(n), name: '${n}_bb').o;
      }

      _sdCmdInInt! <= pad(cmdOut, cmdPadOe, 'sd_cmd');
      for (var l = 0; l < maxBusW; l++) {
        _sdDatInInt![l] <= pad(datOutPins[l], datOePins[l], 'sd_dat$l');
      }
    } else if (ownPads) {
      // One tristate buffer per bidirectional line: drive when the FSM
      // asserts its output enable, otherwise release and read the pad back in.
      final cmdPad = inOut('sd_cmd');
      cmdPad <= TriStateBuffer(padOut(cmdOut, 'sd_cmd'), enable: cmdOeQ).out;
      _sdCmdInInt! <= cmdPad;
      for (var l = 0; l < maxBusW; l++) {
        final datPad = inOut('sd_dat$l');
        datPad <=
            TriStateBuffer(
              padOut(datOutPins[l], 'sd_dat$l'),
              enable: datOeQ[l],
            ).out;
        _sdDatInInt![l] <= datPad;
      }
    } else {
      output('sd_cmd_out') <= padOut(cmdOut, 'sd_cmd_out');
      output('sd_cmd_oe') <= cmdOeQ;
      output('sd_dat_out') <= padOut(datOutPins, 'sd_dat_out');
      output('sd_dat_oe') <= datOeQ;
    }
    final intView = (intStatus | (admaErr.zeroExtend(12) << 7)).named(
      'int_view',
    );
    interrupt <=
        harborInterruptFlop(
          clk,
          reset,
          (intView & intEnable).or(),
          cross: crossFabricClock,
        );

    // Command content from the value being written to CMD (index + flags) plus
    // the already-latched argument: {0, 1, index[5:0], arg[31:0]}. The send
    // logic adds the CRC7 and the end bit, MSB-first.
    final wrIndex = bus.dataIn.getRange(0, 6);
    final cmdContent = [
      Const(0, width: 1),
      Const(1, width: 1),
      wrIndex,
      cmdArg,
    ].concat();

    // Raw bus view: [0] CMD level, [1] CMD pad enable, [11:4] DAT levels,
    // [23:16] DAT pad enables. The levels are the outputs of the pad input
    // registers. The enables are fabric copies of the pad tristate
    // registers, with the same timing.
    final diag =
        (cmdIn.zeroExtend(32) |
                (cmdOeQ.zeroExtend(32) << 1) |
                (datIn.zeroExtend(32) << 4) |
                (datOeQ.zeroExtend(32) << 16))
            .named('sd_diag_value');
    output('sd_diag') <= diag;
    if (config.cardPowerSwitch) {
      output('sd_power') <= (config.cardPowerActiveLow ? powerOff : ~powerOff);
    }

    // Register read data, by register index. An index past the last
    // register reads 0.
    var ctrlRead =
        ctrlEnable.zeroExtend(32) |
        (busWidthSel.zeroExtend(32) << 4) |
        (sampleFall.zeroExtend(32) << 8);
    if (config.cardPowerSwitch) {
      ctrlRead =
          ctrlRead |
          (powerOff.zeroExtend(32) << 10) |
          Const(1 << 11, width: 32);
    }
    final readValues = <Logic>[
      ctrlRead,
      cardPresent.zeroExtend(32) |
          ((busy | dmaInFlight).zeroExtend(32) << 8) |
          (mux(cmdDataDir, ~rxEmpty, dataValid).zeroExtend(32) << 9) |
          // [15:12] the DAT engine state, for diagnostics. A read of the
          // state as data also stops yosys from making the engine a new FSM.
          (datState.zeroExtend(32) << 12),
      clkDiv.zeroExtend(32),
      cmdIndex.zeroExtend(32) | (cmdRespType.zeroExtend(32) << 6),
      cmdArg,
      ...resp,
      // A card read pops the RX FIFO (see `rxPopCpu`). A card write reads
      // back the holding register.
      mux(cmdDataDir, mux(rxEmpty, Const(0, width: 32), rxHead), dataReg),
      blkSize.zeroExtend(32),
      blkCount.zeroExtend(32),
      intView.zeroExtend(32),
      intEnable.zeroExtend(32),
      admaBase,
      dataTimeout.zeroExtend(32),
      admaErrState.zeroExtend(32),
      admaErrAddr,
      diag,
    ];
    final readWord = Logic(name: 'reg_read_word', width: 32);
    Combinational([
      Case(
        regIndex.getRange(0, 5),
        [
          for (var i = 0; i < readValues.length; i++)
            CaseItem(Const(i, width: 5), [readWord < readValues[i]]),
        ],
        defaultItem: [readWord < Const(0, width: 32)],
      ),
    ]);
    // The card did not answer the command in time.
    final cmdTimeoutNow =
        (state.eq(Const(sWait, width: 3)) &
                respEdge &
                cmdIn &
                toCnt.eq(Const(respTimeout, width: timeoutW)))
            .named('cmd_timeout_now');

    // INT_STATUS bits a write clears in this cycle.
    final intClear =
        ((busAccess & bus.we & regIndex.eq(Const(0x0C, width: 9))).replicate(
                  12,
                ) &
                bus.selMasked(0x60, 12))
            .named('int_clear');
    final readHit = (~bus.we & regIndex.getRange(5).eq(Const(0, width: 4)))
        .named('reg_read_hit');

    // Received response after the in-flight bit is shifted in.
    final respNext = [respShift.getRange(0, 127), cmdIn].concat();

    // Checks on the last response bit: end bit, CRC7 remainder and echoed
    // index. A card sends the transmission bit as 0.
    final respIsLong = cmdRespType.eq(Const(2, width: 2));
    final respLast =
        (state.eq(Const(sRecv, width: 3)) &
                respEdge &
                respCnt.eq(Const(1, width: 8)))
            .named('resp_last');
    final respEndBad = (~cmdIn | respTxBad).named('resp_end_bad');
    // The CRC remainder and the index bits stop changing one response edge
    // before the last bit, and two edges are at least two clocks apart. A
    // register one clock behind them is current on the last edge.
    final respCrcBad = flop(
      clk,
      respCrc.neq(Const(0, width: 7)) & ~cmdNoCrc,
      reset: reset,
    ).named('resp_crc_bad');
    final respIdxBad = flop(
      clk,
      ~respIsLong & ~cmdNoIdx & respShift.getRange(39, 45).neq(cmdIndex),
      reset: reset,
    ).named('resp_idx_bad');
    final respErrNow = (respLast & (respEndBad | respCrcBad | respIdxBad))
        .named('resp_err_now');

    // Stops the walker for an address or length that is not a word multiple.
    List<Conditional> alignError(Logic state) => [
      admaState < Const(aIdle, width: 3),
      alignPend < Const(1),
      alignState < state,
    ];

    Sequential(clk, [
      If(
        reset,
        then: [
          ctrlEnable < Const(0),
          sampleFall < Const(config.sampleReadOnFall ? 1 : 0),
          if (config.cardPowerSwitch) powerOff < Const(0),
          clkDiv < Const(124, width: 16), // ~400 kHz from 50 MHz
          cmdIndex < Const(0, width: 6),
          cmdArg < Const(0, width: 32),
          cmdRespType < Const(0, width: 2),
          cmdDataPresent < Const(0),
          cmdDataDir < Const(0),
          respRaw < Const(0, width: 128),
          respLong < Const(0),
          cmdNoCrc < Const(0),
          cmdNoIdx < Const(0),
          respCrc < Const(0, width: 7),
          respTxBad < Const(0),
          cmdHold < Const(0, width: 8),
          cmdGap < Const(0, width: 4),
          initCnt < Const(initClocks, width: 8),
          blkSize < Const(512, width: 12),
          blkCount < Const(1, width: 16),
          dataTimeout < Const(defaultDataTimeout, width: 24),
          dataTimeoutCnt < Const(0, width: 24),
          dataTimeoutHit < Const(0),
          for (final b in intBits) b < Const(0),
          intEnable < Const(0, width: 12),
          busy < Const(0),
          divCount < Const(0, width: 16),
          divZero < Const(1),
          sdClkReg < Const(0),
          state < Const(sIdle, width: 3),
          cmdShift < Const(0, width: 40),
          cmdCrc < Const(0, width: 7),
          cmdCnt < Const(0, width: 7),
          cmdOut < Const(1), // CMD idles high
          cmdOe < Const(0),
          respShift < Const(0, width: 128),
          respCnt < Const(0, width: 8),
          toCnt < Const(0, width: timeoutW),
          ...goDat(dIdle),
          for (final c in crc16) c < Const(0, width: 16),
          byteShift < Const(0, width: 8),
          bitsInByte < Const(8, width: 4),
          byteCnt < Const(0, width: 13),
          blockLeft < Const(0, width: 16),
          crcBitCnt < Const(0, width: 5),
          dataReg < Const(0, width: 32),
          dataValid < Const(0),
          ...rxClear(),
          rxRd < Const(0, width: rxPtrW),
          rxWr < Const(0, width: rxPtrW),
          byteInWord < Const(0, width: 2),
          wrNeedFill < Const(0),
          busWidthSel < Const(0, width: 2),
          statShift < Const(0, width: 3),
          statCnt < Const(0, width: statCntW),
          busySeen < Const(0),
          statWaitCnt < Const(0, width: timeoutW),
          busyCnt < Const(0, width: busyW),
          busyInc < Const(1, width: busyW),
          busyHit < Const(0),
          wrNwrCnt < Const(0, width: 2),
          wrLineFree < Const(1),
          dmaMode < Const(0),
          admaState < Const(aIdle, width: 3),
          descPtr < Const(0, width: 32),
          descAddr < Const(0, width: 32),
          descBytes < Const(0, width: descBytesW),
          descEnd < Const(0),
          admaBase < Const(0, width: 32),
          fetchHi < Const(0),
          admaErr < Const(0),
          dmaFailed < Const(0),
          admaErrState < Const(0, width: 2),
          admaErrAddr < Const(0, width: 32),
          wrQTail < Const(0, width: qW),
          wrQHead < Const(0, width: qW),
          wrAbort < Const(0),
          alignPend < Const(0),
          alignState < Const(0, width: 2),
          reqValid < Const(0),
          reqWrite < Const(0),
          reqAddr < Const(0, width: 32),
          reqLen < Const(0, width: 8),
          reqSize < Const(0, width: 3),
          rdPending < Const(0),
          rdHi < Const(0),
          rBufValid < Const(0),
          rBufErr < Const(0),
          rBufData < Const(0, width: mw.rdataData.width),
          wActive < Const(0),
          wLeft < Const(0, width: 8),
          wPack < Const(0),
          wHi < Const(0),
          wInflight < Const(0, width: ifW),
          dmaTailWait < Const(0),
          asmB0 < Const(0, width: 8),
          asmB1 < Const(0, width: 8),
          asmB2 < Const(0, width: 8),
          datOutReg < Const(0, width: maxW),
          datOeReg < Const(0),
          bus.ack < Const(0),
          busServed < Const(0),
          bus.dataOut < Const(0, width: dw),
        ],
        orElse: [
          // INT_STATUS write-1-to-clear. It comes before every event that
          // sets a bit, so a set in the same cycle wins.
          for (var i = 0; i < 12; i++)
            If(intClear[i], then: [intBits[i] < Const(0)]),
          If(
            intClear[7],
            then: [
              admaErr < Const(0),
              admaErrState < Const(0, width: 2),
              admaErrAddr < Const(0, width: 32),
            ],
          ),
          bus.ack < Const(0),
          bus.dataOut < Const(0, width: dw),
          alignPend < Const(0),
          dataTimeoutHit <
              (dataTimeoutCnt.gte(dataTimeoutLast) &
                  dataTimeout.neq(Const(0, width: 24))),

          // SD clock divider. Frozen while datStall holds, so the clock stays
          // low and the card pauses until the ADMA drains the pending read word
          // or refills the pending write word.
          If(
            ctrlEnable & ~datStall,
            then: [
              If(
                divZero,
                then: [
                  divCount < clkDiv,
                  divZero < clkDiv.eq(Const(0, width: 16)),
                  sdClkReg < ~sdClkReg,
                ],
                orElse: [
                  divCount < (divCount - Const(1, width: 16)),
                  divZero < divCount.eq(Const(1, width: 16)),
                ],
              ),
            ],
          ),

          // Counts the quiet time after a failed response.
          If(
            sdRise & cmdHold.neq(Const(0, width: 8)),
            then: [cmdHold < (cmdHold - Const(1, width: 8))],
          ),
          If(
            sdFall & cmdGap.neq(Const(0, width: 4)),
            then: [cmdGap < (cmdGap - Const(1, width: 4))],
          ),
          // The power-up clocks count from enable, and a cleared enable
          // starts them again.
          If(
            ~ctrlEnable,
            then: [initCnt < Const(initClocks, width: 8)],
            orElse: [
              If(
                sdFall & initCnt.neq(Const(0, width: 8)),
                then: [initCnt < (initCnt - Const(1, width: 8))],
              ),
            ],
          ),

          // CMD engine.
          Case(state, [
            // Serialize the command, MSB-first, one bit per SD falling edge.
            CaseItem(Const(sSend, width: 3), [
              // A command written while the quiet time runs waits for it. CMD
              // stays released until then, and STATUS shows busy meanwhile.
              If(~cmdOe & cmdFree, then: [cmdOe < Const(1)]),
              If(
                sdFall & cmdOe,
                then: [
                  // Bits 48 to 9 are the content, which runs through the CRC7.
                  // Then the CRC goes out, and the ones that fill it from the
                  // right are the end bit.
                  If(
                    cmdCnt.gt(Const(8, width: 7)),
                    then: [
                      cmdOut < cmdShift[39],
                      cmdShift < [cmdShift.getRange(0, 39), Const(0)].concat(),
                      cmdCrc < _crc7Next(cmdCrc, cmdShift[39]),
                    ],
                    orElse: [
                      cmdOut < cmdCrc[6],
                      cmdCrc < [cmdCrc.getRange(0, 6), Const(1)].concat(),
                    ],
                  ),
                  cmdCnt < (cmdCnt - Const(1, width: 7)),
                  // The last bit is the end bit. Keep it driven for one more
                  // SD clock, so a pad with a slow pull-up reads it high.
                  If(
                    cmdCnt.eq(Const(1, width: 7)),
                    then: [state < Const(sEnd, width: 3)],
                  ),
                ],
              ),
            ]),
            CaseItem(Const(sEnd, width: 3), [
              If(
                sdFall,
                then: [
                  cmdOe < Const(0),
                  If(
                    cmdRespType.eq(Const(0, width: 2)),
                    // No response expected: the command is done.
                    then: [
                      cmdGap < Const(cmdGapClocks, width: 4),
                      state < Const(sIdle, width: 3),
                      busy < Const(0),
                      ...setInt(intCmdDone),
                    ],
                    // Wait for the card to drive the response.
                    orElse: [
                      state < Const(sWait, width: 3),
                      toCnt < Const(0, width: timeoutW),
                    ],
                  ),
                ],
              ),
            ]),
            // Hunt for the response start bit, with an NCR timeout.
            CaseItem(Const(sWait, width: 3), [
              If(
                respEdge,
                then: [
                  If(
                    ~cmdIn,
                    then: [
                      // The shift register is not cleared. The capture below
                      // takes only bits this response shifts in.
                      state < Const(sRecv, width: 3),
                      respCrc < Const(0, width: 7),
                      respTxBad < Const(0),
                      respCnt <
                          mux<Logic>(
                            cmdRespType.eq(Const(2, width: 2)),
                            Const(
                              135,
                              width: 8,
                            ), // R2 long response (136-bit frame)
                            Const(47, width: 8), // short 48-bit frame
                          ),
                    ],
                    orElse: [
                      toCnt < (toCnt + Const(1, width: timeoutW)),
                      If(
                        toCnt.eq(Const(respTimeout, width: timeoutW)),
                        then: [
                          state < Const(sIdle, width: 3),
                          busy < Const(0),
                          ...setInt(intCmdTimeout),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ]),
            // Shift the response in on rising edges, capture on the last bit.
            CaseItem(Const(sRecv, width: 3), [
              If(
                respEdge,
                then: [
                  respShift < respNext,
                  respCnt < (respCnt - Const(1, width: 8)),
                  // The CRC7 runs over the header and payload and then over
                  // the card CRC itself, so a good frame leaves zero. A long
                  // response covers only the register field.
                  If(
                    respCnt.gte(Const(2, width: 8)) &
                        (~respIsLong | respCnt.lte(Const(128, width: 8))),
                    then: [
                      respCrc <
                          [
                            respCrc[5],
                            respCrc[4],
                            respCrc[3],
                            respCrc[2] ^ (cmdIn ^ respCrc[6]),
                            respCrc[1],
                            respCrc[0],
                            cmdIn ^ respCrc[6],
                          ].concat(),
                    ],
                  ),
                  If(
                    respCnt.eq(
                      mux<Logic>(
                        respIsLong,
                        Const(135, width: 8),
                        Const(47, width: 8),
                      ),
                    ),
                    then: [respTxBad < cmdIn],
                  ),
                  If(
                    respCnt.eq(Const(1, width: 8)) & respErrNow,
                    then: [
                      state < Const(sIdle, width: 3),
                      busy < Const(0),
                      If(respEndBad, then: [...setInt(intCmdEndErr)]),
                      If(respCrcBad, then: [...setInt(intCmdCrcErr)]),
                      If(respIdxBad, then: [...setInt(intCmdIdxErr)]),
                    ],
                  ),
                  If(
                    respCnt.eq(Const(1, width: 8)) & ~respErrNow,
                    then: [
                      state < Const(sIdle, width: 3),
                      // The card drives the end bit until the next falling
                      // edge, and that edge does not count as a high clock.
                      cmdGap < Const(cmdGapClocks + 1, width: 4),
                      ...setInt(intCmdDone),
                      // Hand off to the data engine when the command carries a
                      // data phase, otherwise the command is done.
                      If(
                        cmdDataPresent,
                        then: [
                          dataTimeoutCnt < Const(0, width: 24),
                          dataTimeoutHit < dataTimeout.eq(Const(1, width: 24)),
                          byteCnt < blkSize.zeroExtend(13),
                          blockLeft < blkCount,
                          for (final c in crc16) c < Const(0, width: 16),
                          bitsInByte < Const(8, width: 4),
                          byteInWord < Const(0, width: 2),
                          If(
                            cmdDataDir,
                            then: [...goDat(dRWait)],
                            orElse: [
                              ...goDat(dWStart),
                              wrNwrCnt < Const(3, width: 2),
                              wrLineFree < Const(1),
                            ],
                          ),
                        ],
                        orElse: [
                          // A response with busy holds the command until the
                          // card releases DAT0.
                          If(
                            cmdRespType.eq(Const(3, width: 2)),
                            then: [
                              state < Const(sBusy, width: 3),
                              busySeen < Const(0),
                              busyCnt < Const(0, width: busyW),
                              busyInc < Const(1, width: busyW),
                              busyHit < Const(0),
                              statCnt <
                                  Const(writeBusyStartClocks, width: statCntW),
                            ],
                            orElse: [busy < Const(0)],
                          ),
                        ],
                      ),
                      // The ADMA descriptor fetch is kicked off at command issue
                      // (see the CMD write handler), not here, so the engine is
                      // already parked in its memory state before the first data
                      // word and no startup words are dropped.
                      // Keep the frame. RESP0-3 take their bits on a read.
                      respRaw < respNext,
                      respLong < cmdRespType.eq(Const(2, width: 2)),
                    ],
                  ),
                ],
              ),
            ]),
            // Wait for DAT0 to rise after an R1b. The card pulls it low
            // within [writeBusyStartClocks] clocks of the response, so a
            // line that stays high has no busy phase.
            CaseItem(Const(sBusy, width: 3), [
              If(
                readEdge,
                then: [
                  If(~datIn[0], then: [busySeen < Const(1)]),
                  If(
                    statCnt.neq(Const(0, width: statCntW)),
                    then: [statCnt < (statCnt - Const(1, width: statCntW))],
                  ),
                  busyCnt < busyInc,
                  busyInc < (busyInc + Const(1, width: busyW)),
                  busyHit <
                      busyInc.eq(Const(this.writeBusyTimeout, width: busyW)),
                  If(
                    busyHit,
                    then: [
                      state < Const(sIdle, width: 3),
                      busy < Const(0),
                      ...setInt(intCmdTimeout),
                    ],
                  ),
                  If(
                    (busySeen | statCnt.eq(Const(0, width: statCntW))) &
                        datIn[0],
                    then: [state < Const(sIdle, width: 3), busy < Const(0)],
                  ),
                ],
              ),
            ]),
          ]),

          If(
            respErrNow | cmdTimeoutNow,
            then: [cmdHold < Const(cmdQuietClocks, width: 8)],
          ),

          // DAT engine (1/4/8-bit PIO). Each SD clock moves [laneCount] bits,
          // one per active lane, MSB group first, each lane has its own CRC16.
          ...() {
            final bitsNext = mux(
              byteDone,
              Const(8, width: 4),
              lanePick((n) => _subConst4(bitsInByte, n)),
            );
            // Write: the group driven this clock (top [laneCount] bits of the
            // byte), aligned so lane 0 is the lowest of the group.
            final wrGroup =
                lanePick(
                  (n) => byteShift >> Const(8 - n, width: 4),
                ).getRange(0, maxW) &
                laneMask;
            // The CRC16 of each active lane steps on the edge that moves a bit.
            // The bit is the data bit of the lane, or the top CRC bit while a
            // card write sends the CRC, which shifts the register left.
            final datRdPhase = datIsRead | datIsRCrc;
            final datWrPhase = datIsWrite | datIsWCrc;
            final crcStepEn = (datRdPhase & readEdge) | (datWrPhase & sdFall);
            final crcNext = [
              for (var l = 0; l < maxW; l++)
                _crc16Next(
                  crc16[l],
                  mux(
                    datRdPhase,
                    datIn[l],
                    mux(datIsWCrc, crc16[l][15], wrGroup[l]),
                  ),
                ),
            ];
            final crcOutVec =
                [for (var l = 0; l < maxW; l++) crc16[l][15]].rconcat() &
                laneMask;
            // A good card CRC leaves a zero remainder on every active lane.
            var crcBad = Const(0) as Logic;
            for (var l = 0; l < maxW; l++) {
              crcBad = crcBad | (laneMask[l] & crcNext[l].or());
            }
            // Next data byte for write (within the current word).
            final nextByte = mux(
              byteInWord.eq(Const(0, width: 2)),
              dataReg.getRange(8, 16),
              mux(
                byteInWord.eq(Const(1, width: 2)),
                dataReg.getRange(16, 24),
                dataReg.getRange(24, 32),
              ),
            );
            // The byte shifter loads. The terms are exclusive: each state
            // has its own flag, and in dWrite a refill holds the SD clock
            // low, so it cannot occur with a fall.
            final rdShift = datIsRead & readEdge;
            final wrShift = datIsWrite & sdFall;
            final shiftZero =
                (datIsRWait & readEdge & ~datIn[0]) | (rdShift & byteDone);
            final shiftRd = rdShift & ~byteDone;
            final shiftWord =
                (datIsWStart &
                    sdFall &
                    wrNwrCnt.lte(Const(1, width: 2)) &
                    dataValid &
                    wrLineFree &
                    ~(readEdge & ~datIn[0])) |
                (datIsWrite & wrNeedFill & dataValid);
            final shiftNext = wrShift & wrPick;
            final shiftLane = wrShift & ~wrPick;
            final byteShiftEn =
                (shiftZero | shiftRd | shiftWord | shiftNext | shiftLane).named(
                  'dat_byte_shift_en',
                );
            final byteShiftNext =
                ((shiftRd.replicate(8) & rdFull) |
                        (shiftWord.replicate(8) & dataReg.getRange(0, 8)) |
                        (shiftNext.replicate(8) & nextByte) |
                        (shiftLane.replicate(8) & laneShl(byteShift)))
                    .named('dat_byte_shift_next');

            return [
              for (var l = 0; l < maxW; l++)
                If(crcStepEn & laneMask[l], then: [crc16[l] < crcNext[l]]),
              If(byteShiftEn, then: [byteShift < byteShiftNext]),
              Case(datState, [
                // READ: hunt for the block start bit (0) on DAT0.
                CaseItem(Const(dRWait, width: 4), [
                  If(
                    readEdge & ~datIn[0],
                    then: [...goDat(dRead), bitsInByte < Const(8, width: 4)],
                    orElse: [
                      If(
                        readEdge,
                        then: [
                          dataTimeoutCnt < dataTimeoutNext.getRange(0, 24),
                          If(
                            dataTimeoutHit,
                            then: [
                              ...goDat(dIdle),
                              ...setInt(intDataTimeout),
                              // A DMA read ends when the ADMA has landed what
                              // the card sent, as on a normal end.
                              If(
                                dmaMode,
                                then: [dmaTailWait < Const(1)],
                                orElse: [busy < Const(0)],
                              ),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                ]),
                // READ data, [laneCount] bits per clock, CRC16 per lane.
                CaseItem(Const(dRead, width: 4), [
                  If(
                    readEdge,
                    then: [
                      bitsInByte < bitsNext,
                      If(
                        byteDone,
                        then: [
                          // Assemble the byte into the word, byte 0 in the low lane.
                          Case(byteInWord, [
                            CaseItem(Const(0, width: 2), [asmB0 < rdFull]),
                            CaseItem(Const(1, width: 2), [asmB1 < rdFull]),
                            CaseItem(Const(2, width: 2), [asmB2 < rdFull]),
                            // Byte 3 completes a word. The word itself is pushed
                            // into the RX FIFO by the block below, off `rxPush`.
                            CaseItem(Const(3, width: 2), [
                              ...setInt(intDataReq),
                            ]),
                          ]),
                          byteInWord < (byteInWord + Const(1, width: 2)),
                          byteCnt < (byteCnt - Const(1, width: 13)),
                          If(
                            byteCnt.eq(Const(1, width: 13)),
                            then: [
                              ...goDat(dRCrc),
                              crcBitCnt < Const(16, width: 5),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                ]),
                // READ the per-lane 16-bit CRC and compare.
                CaseItem(Const(dRCrc, width: 4), [
                  If(
                    readEdge,
                    then: [
                      crcBitCnt < (crcBitCnt - Const(1, width: 5)),
                      If(
                        crcBitCnt.eq(Const(1, width: 5)),
                        then: [
                          // Each interrupt bit is its own register, so the CRC
                          // error and the data-done of the final block both
                          // latch in the same cycle.
                          If(crcBad, then: setInt(intDataCrcErr)),
                          If(lastBlock & ~dmaMode, then: setInt(intDataDone)),
                          If(
                            lastBlock,
                            then: [
                              ...goDat(dIdle),
                              // On a DMA read the transfer ends when the ADMA has
                              // landed the last buffered word, not here.
                              If(
                                dmaMode,
                                then: [dmaTailWait < Const(1)],
                                orElse: [busy < Const(0)],
                              ),
                            ],
                            orElse: [
                              blockLeft < blockLeftDec,
                              byteCnt < blkSize.zeroExtend(13),
                              for (final c in crc16) c < Const(0, width: 16),
                              byteInWord < Const(0, width: 2),
                              dataTimeoutCnt < Const(0, width: 24),
                              dataTimeoutHit <
                                  dataTimeout.eq(Const(1, width: 24)),
                              ...goDat(dRWait),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                ]),
                // WRITE: drive the start bit once the CPU has provided data.
                CaseItem(Const(dWStart, width: 4), [
                  If(
                    sdFall & wrNwrCnt.gt(Const(1, width: 2)),
                    then: [wrNwrCnt < (wrNwrCnt - Const(1, width: 2))],
                    orElse: [
                      // A card that turns busy late holds DAT0 low. Wait it out
                      // instead of driving the start bit onto a busy line.
                      If(readEdge, then: [wrLineFree < datIn[0]]),
                      If(
                        readEdge & ~datIn[0],
                        then: [
                          ...goDat(dWLate),
                          busyCnt < Const(0, width: busyW),
                          busyInc < Const(1, width: busyW),
                          busyHit < Const(0),
                        ],
                      ),
                      // The line was high at the last sample edge.
                      If(
                        sdFall &
                            dataValid &
                            wrLineFree &
                            ~(readEdge & ~datIn[0]),
                        then: [
                          datOeReg < Const(1),
                          datOutReg <
                              Const(0, width: maxW), // start bit (all lanes 0)
                          bitsInByte < Const(8, width: 4),
                          byteInWord < Const(0, width: 2),
                          wrNeedFill < Const(0),
                          ...goDat(dWrite),
                        ],
                      ),
                    ],
                  ),
                ]),
                // WRITE data, [laneCount] bits per clock, CRC16 per lane.
                CaseItem(Const(dWrite, width: 4), [
                  If(
                    sdFall,
                    then: [
                      datOutReg < wrGroup,
                      bitsInByte < bitsNext,
                      If(
                        byteDone,
                        then: [
                          byteCnt < (byteCnt - Const(1, width: 13)),
                          byteInWord < (byteInWord + Const(1, width: 2)),
                          If(
                            byteCnt.eq(Const(1, width: 13)),
                            then: [
                              // Last data byte: send the finished CRC next. Release
                              // the holding register too, so a multi-block write
                              // starts its next block on a freshly supplied word
                              // instead of replaying this block's last one.
                              crcBitCnt < Const(16, width: 5),
                              dataValid < Const(0),
                              ...setInt(intDataReq),
                              ...goDat(dWCrc),
                            ],
                            orElse: [
                              If(
                                byteInWord.eq(Const(3, width: 2)),
                                // Word exhausted. Release it and ask for the next.
                                // `nextByte` cannot serve here: it reads the word
                                // being retired, so loading it replayed byte 3.
                                // Raise wrNeedFill instead, which freezes the SD
                                // clock until the refill below lands.
                                then: [
                                  dataValid < Const(0),
                                  wrNeedFill < Const(1),
                                  ...setInt(intDataReq),
                                ],
                              ),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                  // Refill from the next word, on the system clock rather than an
                  // SD edge: the clock is frozen while wrNeedFill holds, so this
                  // costs no bit time and the DAT stream has no gap.
                  If(
                    wrNeedFill & dataValid,
                    then: [
                      bitsInByte < Const(8, width: 4),
                      wrNeedFill < Const(0),
                    ],
                  ),
                ]),
                // WRITE the per-lane 16-bit CRC, MSB-first.
                CaseItem(Const(dWCrc, width: 4), [
                  If(
                    sdFall,
                    then: [
                      datOutReg <
                          mux(wrAbort, ~crcOutVec & laneMask, crcOutVec),
                      crcBitCnt < (crcBitCnt - Const(1, width: 5)),
                      If(
                        crcBitCnt.eq(Const(1, width: 5)),
                        then: [...goDat(dWEnd)],
                      ),
                    ],
                  ),
                ]),
                // WRITE the end bit and keep it driven for one SD clock.
                CaseItem(Const(dWEnd, width: 4), [
                  If(
                    sdFall,
                    then: [
                      datOutReg < laneMask, // end bit (1 on active lanes)
                      ...goDat(dWEndHold),
                    ],
                  ),
                ]),
                // Release the line for the card's CRC-status token.
                CaseItem(Const(dWEndHold, width: 4), [
                  If(
                    sdFall,
                    then: [
                      datOeReg < Const(0),
                      ...goDat(dWStatWait),
                      statWaitCnt < Const(0, width: timeoutW),
                    ],
                  ),
                ]),
                // WRITE: hunt for the CRC status token start bit on DAT0.
                CaseItem(Const(dWStatWait, width: 4), [
                  If(
                    readEdge,
                    then: [
                      If(
                        ~datIn[0],
                        then: [
                          ...goDat(dWStat),
                          statShift < Const(0, width: 3),
                          statCnt < Const(3, width: statCntW),
                        ],
                        orElse: [
                          statWaitCnt <
                              (statWaitCnt + Const(1, width: timeoutW)),
                          If(
                            statWaitCnt.eq(Const(respTimeout, width: timeoutW)),
                            then: [
                              // No token: treat as a write error and finish.
                              ...goDat(dIdle),
                              busy < Const(0),
                              ...setInt(intWriteErr | intDataDone),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                ]),
                // WRITE: capture the 3-bit CRC status (010 == accepted).
                CaseItem(Const(dWStat, width: 4), [
                  If(
                    readEdge,
                    then: [
                      statShift < [statShift.getRange(0, 2), datIn[0]].concat(),
                      statCnt < (statCnt - Const(1, width: statCntW)),
                      If(
                        statCnt.eq(Const(1, width: statCntW)),
                        then: [
                          // A rejected block has no busy, so the transfer
                          // ends here.
                          If(
                            [
                              statShift.getRange(0, 2),
                              datIn[0],
                            ].concat().neq(Const(0x2, width: 3)),
                            then: [
                              ...goDat(dIdle),
                              busy < Const(0),
                              ...setInt(intWriteErr | intDataDone),
                            ],
                            orElse: [...goDat(dWStatEnd)],
                          ),
                          busySeen < Const(0),
                          busyCnt < Const(0, width: busyW),
                          busyInc < Const(1, width: busyW),
                          busyHit < Const(0),
                        ],
                      ),
                    ],
                  ),
                ]),
                // WRITE: the end bit of the CRC status token must be high.
                CaseItem(Const(dWStatEnd, width: 4), [
                  If(
                    readEdge,
                    then: [
                      If(
                        datIn[0],
                        then: [
                          ...goDat(dWBusy),
                          statCnt <
                              Const(writeBusyStartClocks, width: statCntW),
                        ],
                        orElse: [
                          ...goDat(dIdle),
                          busy < Const(0),
                          ...setInt(intWriteErr | intDataDone),
                        ],
                      ),
                    ],
                  ),
                ]),
                // WRITE: DAT0 went low after the busy window closed. Wait for
                // the card to release it, then start the block again.
                CaseItem(Const(dWLate, width: 4), [
                  If(
                    readEdge,
                    then: [
                      busyCnt < busyInc,
                      busyInc < (busyInc + Const(1, width: busyW)),
                      busyHit <
                          busyInc.eq(
                            Const(this.writeBusyTimeout, width: busyW),
                          ),
                      If(
                        datIn[0],
                        then: [
                          ...goDat(dWStart),
                          wrNwrCnt < Const(3, width: 2),
                          wrLineFree < Const(1),
                        ],
                        orElse: [
                          If(
                            busyHit,
                            then: [
                              ...goDat(dIdle),
                              busy < Const(0),
                              ...setInt(intWriteErr | intDataDone),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                ]),
                // WRITE: wait out programming. The card pulls DAT0 low (busy)
                // within [writeBusyStartClocks] SD clocks of the token, then releases it high when
                // done. A card that never pulls it low has no busy phase.
                CaseItem(Const(dWBusy, width: 4), [
                  If(
                    readEdge,
                    then: [
                      If(~datIn[0], then: [busySeen < Const(1)]),
                      If(
                        statCnt.neq(Const(0, width: statCntW)),
                        then: [statCnt < (statCnt - Const(1, width: statCntW))],
                      ),
                      busyCnt < busyInc,
                      busyInc < (busyInc + Const(1, width: busyW)),
                      busyHit <
                          busyInc.eq(
                            Const(this.writeBusyTimeout, width: busyW),
                          ),
                      If(
                        busyHit,
                        then: [
                          ...goDat(dIdle),
                          busy < Const(0),
                          ...setInt(intWriteErr | intDataDone),
                        ],
                      ),
                      If(
                        (busySeen | statCnt.eq(Const(0, width: statCntW))) &
                            datIn[0],
                        then: [
                          If(
                            lastBlock,
                            then: [
                              ...goDat(dIdle),
                              busy < Const(0),
                              ...setInt(intDataDone),
                            ],
                            orElse: [
                              blockLeft < blockLeftDec,
                              byteCnt < blkSize.zeroExtend(13),
                              for (final c in crc16) c < Const(0, width: 16),
                              byteInWord < Const(0, width: 2),
                              ...goDat(dWStart),
                              wrNwrCnt < Const(3, width: 2),
                              wrLineFree < Const(1),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                ]),
              ]),
            ];
          }(),

          // RX FIFO update. Push and pop can land in the same cycle, so the
          // count moves by the net of the two. A push writes the RAM at
          // [rxWr], a pop moves [rxRd] past the words it retires.
          //
          // The push is GATED on the FIFO having room. An ungated push past the
          // last slot would overwrite an entry nobody has read yet, so the
          // transfer would return a mix of old and new words - a read that is
          // not byte-stable. It also broke the full flag itself:
          // `rx_fifo_count` is wide enough to hold depth+1, so one overflow
          // made `rx_full` compare false again and released the clock stall,
          // letting the corruption run away. Drop the word and say so instead.
          // The pointers and the count take one of a few sums that are ready
          // before the push and pop strobes, so the strobes only select.
          rxWr < mux(rxPushOk, rxWr + Const(1, width: rxPtrW), rxWr),
          rxRd <
              mux(
                rxPop2Ok,
                rxRd + Const(2, width: rxPtrW),
                mux(rxPop1Ok, rxRd + Const(1, width: rxPtrW), rxRd),
              ),
          If(rxPush & ~rxPushOk, then: [...setInt(intRxOverrun)]),
          ...rxStep(),

          // ADMA channels. A request holds until REQ_READY, and the write data
          // of the request last sent runs on its own until LAST.
          If(reqFire, then: [reqValid < Const(0)]),
          If(rFire, then: [rdPending < Const(0)]),
          rBufValid < rPop,
          If(rPop, then: [rBufErr < mw.rdataErr, rBufData < mw.rdataData]),
          If(
            wFire,
            then: [
              If(
                wLeft.eq(Const(0, width: 8)),
                then: [wActive < Const(0)],
                orElse: [wLeft < (wLeft - Const(1, width: 8))],
              ),
            ],
          ),
          wInflight <
              (wInflight + issueWrite.zeroExtend(ifW) - bFire.zeroExtend(ifW)),
          If(dmaFault, then: [admaErr < Const(1), dmaFailed < Const(1)]),
          // The first error keeps its state and address until INT_STATUS[7]
          // clears. A read error is on the descriptor fetch or on a data
          // read. A write error is on the data.
          for (var i = 0; i < dmaOutstanding; i++)
            If(
              issueWrite & wrQTail.eq(Const(i, width: qW)),
              then: [wrQ[i] < descAddr],
            ),
          If(
            issueWrite,
            then: [
              wrQTail <
                  mux<Logic>(
                    wrQTail.eq(Const(dmaOutstanding - 1, width: qW)),
                    Const(0, width: qW),
                    wrQTail + Const(1, width: qW),
                  ),
            ],
          ),
          If(
            bFire,
            then: [
              wrQHead <
                  mux<Logic>(
                    wrQHead.eq(Const(dmaOutstanding - 1, width: qW)),
                    Const(0, width: qW),
                    wrQHead + Const(1, width: qW),
                  ),
            ],
          ),
          If(
            dmaFault & (~admaErr | intClear[7]),
            then: [
              admaErrState <
                  mux<Logic>(
                    alignPend,
                    alignState,
                    mux<Logic>(
                      rFire & rdErr & admaState.eq(Const(aFetch, width: 3)),
                      Const(1, width: 2),
                      Const(3, width: 2),
                    ),
                  ),
              admaErrAddr <
                  mux<Logic>(
                    alignPend,
                    descAddr,
                    mux<Logic>(
                      rFire & rdErr,
                      reqAddr,
                      [
                        for (var i = dmaOutstanding - 1; i >= 0; i--) i,
                      ].fold<Logic>(
                        Const(0, width: 32),
                        (acc, i) => mux<Logic>(
                          wrQHead.eq(Const(i, width: qW)),
                          wrQ[i],
                          acc,
                        ),
                      ),
                    ),
                  ),
            ],
          ),
          If(dmaFault & dmaMode & ~cmdDataDir, then: [wrAbort < Const(1)]),

          // A DMA read completes when the walker has parked, the RX FIFO is
          // empty and every write response is back, so every received word
          // is in memory.
          If(
            dmaTailWait &
                admaState.eq(Const(aIdle, width: 3)) &
                rxEmpty &
                ~dmaInFlight,
            then: [
              dmaTailWait < Const(0),
              busy < Const(0),
              ...setInt(intDataDone),
            ],
          ),

          // ADMA walker. cmdDataDir 1 is a card read (words go to memory), 0
          // is a card write (words come from memory).
          Case(admaState, [
            CaseItem(Const(aFetch, width: 3), [
              If(
                issueFetch,
                then: [
                  reqValid < Const(1),
                  reqWrite < Const(0),
                  reqAddr < fetchAddr,
                  reqLen < Const(0, width: 8),
                  reqSize < Const(2, width: 3),
                  rdPending < Const(1),
                  rdHi < fetchAddr[2],
                ],
              ),
              If(
                rFire & ~rdErr,
                then: [
                  If(
                    fetchHi,
                    then: [
                      descBytes < rdWord.getRange(0, 16).zeroExtend(descBytesW),
                      descEnd < rdWord[31],
                      fetchHi < Const(0),
                      admaState < Const(aNext, width: 3),
                      If(
                        descAddr.getRange(0, 2).neq(Const(0, width: 2)) |
                            rdWord.getRange(0, 2).neq(Const(0, width: 2)),
                        then: alignError(Const(3, width: 2)),
                      ),
                    ],
                    orElse: [descAddr < rdWord, fetchHi < Const(1)],
                  ),
                  descPtr < (descPtr + Const(4, width: 32)),
                ],
              ),
            ]),
            // Card write: read a word into the DAT buffer when it is free.
            CaseItem(Const(aMemRead, width: 3), [
              If(
                issueMemRead,
                then: [
                  reqValid < Const(1),
                  reqWrite < Const(0),
                  reqAddr < descAddr,
                  reqLen < Const(0, width: 8),
                  reqSize < Const(2, width: 3),
                  rdPending < Const(1),
                  rdHi < descAddr[2],
                ],
              ),
              If(
                rFire & ~rdErr,
                then: [
                  dataReg < rdWord,
                  dataValid < Const(1),
                  descAddr < descAddrNext,
                  descBytes < bytesAfter,
                  admaState < Const(aNext, width: 3),
                ],
              ),
              // The card write ended before the descriptors did. A word
              // fetched for it is dropped.
              If(
                ~busy & ~rdPending,
                then: [
                  admaState < Const(aIdle, width: 3),
                  dataValid < Const(0),
                ],
              ),
            ]),
            // Card read: send the FIFO words as a write burst.
            CaseItem(Const(aMemWrite, width: 3), [
              If(
                issueWrite,
                then: [
                  reqValid < Const(1),
                  reqWrite < Const(1),
                  reqAddr < descAddr,
                  reqLen < wrLen,
                  reqSize <
                      mux<Logic>(
                        sizePair,
                        Const(3, width: 3),
                        Const(2, width: 3),
                      ),
                  wActive < Const(1),
                  wLeft < wrLen,
                  wPack < sizePair,
                  wHi < descAddr[2],
                  descAddr < descAddrNext,
                  descBytes < bytesAfter,
                  If(sizeLast, then: [admaState < Const(aNext, width: 3)]),
                ],
                // The card has finished and no word is left.
                orElse: [
                  If(
                    dmaTailWait & rxEmpty,
                    then: [admaState < Const(aIdle, width: 3)],
                  ),
                ],
              ),
            ]),
            CaseItem(Const(aNext, width: 3), [
              If(
                descBytes.eq(Const(0, width: descBytesW)),
                then: [
                  If(
                    descEnd,
                    then: [admaState < Const(aIdle, width: 3)],
                    orElse: [
                      fetchHi < Const(0),
                      admaState < Const(aFetch, width: 3),
                    ],
                  ),
                ],
                orElse: [
                  If(
                    cmdDataDir,
                    then: [admaState < Const(aMemWrite, width: 3)],
                    orElse: [admaState < Const(aMemRead, width: 3)],
                  ),
                ],
              ),
            ]),
          ]),
          // An error response stops the walker. Writes already sent finish.
          // A command with no response stops it too, so a later PIO
          // transfer finds no DMA work left.
          If(
            dmaFault | cmdTimeoutNow | respErrNow,
            then: [
              admaState < Const(aIdle, width: 3),
              // A card-write word loaded before the response, by PIO or by
              // the walker, is not sent. Drop it, so a retry starts at word 0.
              If(
                (cmdTimeoutNow | respErrNow) & cmdDataPresent & ~cmdDataDir,
                then: [dataValid < Const(0)],
              ),
            ],
          ),
          // A parked walker in a DMA card write feeds zero words, so the
          // serializer reaches the end of the block count.
          If(
            dmaMode &
                ~cmdDataDir &
                admaState.eq(Const(aIdle, width: 3)) &
                ~dataValid &
                (datIsWStart | (datIsWrite & wrNeedFill)),
            then: [dataReg < Const(0, width: 32), dataValid < Const(1)],
          ),

          // Bus access.
          If(~bus.stb, then: [busServed < Const(0)]),
          If(
            busAccess,
            then: [
              busServed < Const(1),
              bus.ack < Const(1),
              If(readHit, then: [bus.dataOut < readWord.zeroExtend(dw)]),

              // Each register sits in its own 8-byte slot (byte offset >> 3),
              // matching every other Harbor peripheral on the byte-addressed
              // fabric. The documented byte offsets 0x00,0x08,0x10,... map to
              // indices 0,1,2. Decode every address bit of the 0x1000 window
              // and ignore the bits above it, so absolute and relative
              // addresses both work. An unused offset reads 0 and ignores
              // writes. The read data comes from [readWord].
              Case(regIndex, [
                // 0x00: CTRL ([0] enable, [5:4] reports max bus width,
                // [8] read-data sample edge 0:rising 1:falling).
                CaseItem(Const(0x00, width: 9), [
                  If(
                    bus.we,
                    then: [
                      // [0] enable and [5:4] bus width live in byte 0; [8] the
                      // sample edge lives in byte 1. A store that selects only
                      // one of the two bytes must leave the other alone.
                      If(
                        bus.selAny(0x00, 1),
                        then: [
                          ctrlEnable < bus.dataIn[0],
                          // Without the clock a write cannot finish, so a
                          // disable stops it and releases the pads.
                          If(
                            ~bus.dataIn[0] &
                                datState.gte(Const(dWStart, width: 4)),
                            then: [
                              ...goDat(dIdle),
                              datOeReg < Const(0),
                              datOutReg < Const(0, width: maxW),
                              wrAbort < Const(0),
                              wrNeedFill < Const(0),
                              dmaTailWait < Const(0),
                              admaState < Const(aIdle, width: 3),
                              busy < Const(0),
                              ...setInt(intWriteErr | intDataDone),
                            ],
                          ),
                          If(
                            ~bus.dataIn[0] &
                                (state.eq(Const(sWait, width: 3)) |
                                    state.eq(Const(sRecv, width: 3))),
                            then: [cmdHold < Const(cmdQuietClocks, width: 8)],
                          ),
                          // A command that is on the wire stops with the
                          // clock. The card sees a short frame and may answer
                          // it, so CMD stays released for the quiet time.
                          If(
                            ~bus.dataIn[0] &
                                (state.eq(Const(sSend, width: 3)) |
                                    state.eq(Const(sEnd, width: 3))),
                            then: [
                              cmdOe < Const(0),
                              cmdOut < Const(1),
                              state < Const(sIdle, width: 3),
                              busy < Const(0),
                              cmdHold < Const(cmdQuietClocks, width: 8),
                              ...setInt(intCmdTimeout),
                            ],
                          ),
                          // A command that waits for busy end needs the clock too.
                          If(
                            ~bus.dataIn[0] & state.eq(Const(sBusy, width: 3)),
                            then: [
                              state < Const(sIdle, width: 3),
                              busy < Const(0),
                              ...setInt(intCmdTimeout),
                            ],
                          ),
                          // [5:4] selects the active bus width (0:1-bit,
                          // 1:4-bit, 2:8-bit), clamped to the configured
                          // maximum.
                          busWidthSel < bus.dataIn.getRange(4, 6),
                        ],
                      ),
                      // [8] picks the read-data sample edge. Firmware raises it
                      // to sample the read DAT on the falling edge for
                      // round-trip margin at speed.
                      If(
                        bus.selAny(0x01, 1),
                        then: [
                          // A build that fixes the sample edge keeps it.
                          sampleFall <
                              (config.sampleReadOnFall
                                  ? Const(1)
                                  : bus.dataIn[8]),
                          if (config.cardPowerSwitch) powerOff < bus.dataIn[10],
                          // [9] DAT reset: a write of 1 stops the data engine,
                          // empties the RX FIFO and parks the ADMA walker.
                          // Memory accesses already sent still finish.
                          If(
                            bus.dataIn[9],
                            then: [
                              ...goDat(dIdle),
                              datOeReg < Const(0),
                              datOutReg < Const(0, width: maxW),
                              wrAbort < Const(0),
                              ...rxClear(),
                              rxRd < Const(0, width: rxPtrW),
                              rxWr < Const(0, width: rxPtrW),
                              dmaTailWait < Const(0),
                              admaState < Const(aIdle, width: 3),
                              dataValid < Const(0),
                              wrNeedFill < Const(0),
                              byteInWord < Const(0, width: 2),
                              busy < Const(0),
                              // A command that waits for its answer stops
                              // too, so a late card answer starts nothing.
                              If(
                                state.eq(Const(sWait, width: 3)) |
                                    state.eq(Const(sRecv, width: 3)),
                                then: [
                                  cmdHold < Const(cmdQuietClocks, width: 8),
                                ],
                              ),
                              // A frame that is cut off keeps the card busy,
                              // so the next command waits for idle clocks.
                              If(
                                state.eq(Const(sSend, width: 3)) |
                                    state.eq(Const(sEnd, width: 3)),
                                then: [cmdGap < Const(cmdGapClocks, width: 4)],
                              ),
                              state < Const(sIdle, width: 3),
                              cmdOe < Const(0),
                              cmdOut < Const(1),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                ]),
                // 0x08: STATUS is read only. Busy includes ADMA accesses in
                // flight, which also block a CMD write.
                // 0x10: CLK_DIV.
                CaseItem(Const(0x02, width: 9), [
                  If(bus.we, then: [clkDiv < bus.selMerge(clkDiv, 0x10)]),
                ]),
                // 0x18: CMD. Writing triggers a command when not busy and the
                // ADMA has nothing in flight. [5:0] index, [7:6] response
                // type (0 none, 1 short, 2 long R2, 3 short+busy), [8] data
                // present, [9] data direction (0 write, 1 read), [10] use
                // ADMA DMA, [11] ADMA_ADDR is a descriptor table.
                CaseItem(Const(0x03, width: 9), [
                  If(
                    bus.we & bus.selAny(0x18, 2),
                    then: [
                      If(
                        ~busy & ~dmaInFlight,
                        then: [
                          cmdIndex < wrIndex,
                          cmdRespType < bus.dataIn.getRange(6, 8),
                          cmdDataPresent < bus.dataIn[8],
                          cmdDataDir < bus.dataIn[9],
                          cmdNoCrc < bus.dataIn[12],
                          cmdNoIdx < bus.dataIn[13],
                          wrAbort < Const(0),
                          dmaFailed < Const(0),
                          dmaMode < bus.dataIn[10],
                          cmdShift < cmdContent,
                          cmdCrc < Const(0, width: 7),
                          cmdCnt < Const(48, width: 7),
                          cmdOut < Const(1),
                          cmdOe < cmdFree,
                          busy < Const(1),
                          state < Const(sSend, width: 3),
                          // Start every data phase with an empty RX FIFO, so
                          // a word left by an earlier transfer cannot shift
                          // the new block, and with a parked walker. A DMA
                          // command below starts the walker again.
                          If(
                            bus.dataIn[8],
                            then: [
                              admaState < Const(aIdle, width: 3),
                              ...rxClear(),
                              rxRd < Const(0, width: rxPtrW),
                              rxWr < Const(0, width: rxPtrW),
                            ],
                          ),
                          // Start the ADMA at command issue, so its first
                          // memory access overlaps the command and response.
                          If(
                            bus.dataIn[10] & bus.dataIn[8],
                            then: [
                              fetchHi < Const(0),
                              If(
                                bus.dataIn[11],
                                then: [
                                  descPtr < admaBase,
                                  admaState < Const(aFetch, width: 3),
                                ],
                                // One buffer: ADMA_ADDR is its address and
                                // BLK_COUNT * BLK_SIZE its length.
                                orElse: [
                                  descAddr < admaBase,
                                  descBytes < blkBytes,
                                  descEnd < Const(1),
                                  If(
                                    bus.dataIn[9],
                                    then: [
                                      admaState < Const(aMemWrite, width: 3),
                                    ],
                                    orElse: [
                                      admaState < Const(aMemRead, width: 3),
                                    ],
                                  ),
                                ],
                              ),
                              If(
                                admaBase
                                        .getRange(0, 2)
                                        .neq(Const(0, width: 2)) |
                                    (~bus.dataIn[11] &
                                        blkBytes
                                            .getRange(0, 2)
                                            .neq(Const(0, width: 2))),
                                then: [
                                  descAddr < admaBase,
                                  ...alignError(
                                    mux(
                                      bus.dataIn[11],
                                      Const(1, width: 2),
                                      Const(3, width: 2),
                                    ),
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
                // 0x20: CMD_ARG.
                CaseItem(Const(0x04, width: 9), [
                  If(bus.we, then: [cmdArg < bus.selMerge(cmdArg, 0x20)]),
                ]),
                // 0x48: DATA. One-word PIO buffer. CPU writes fill it (for a
                // write transfer), reads drain it (for a read transfer).
                CaseItem(Const(0x09, width: 9), [
                  If(
                    bus.we & bus.selAny(0x48, 4),
                    then: [
                      dataReg < bus.selMerge(dataReg, 0x48),
                      dataValid < Const(1),
                    ],
                  ),
                ]),
                // 0x50: BLK_SIZE.
                CaseItem(Const(0x0A, width: 9), [
                  If(bus.we, then: [blkSize < bus.selMerge(blkSize, 0x50)]),
                ]),
                // 0x58: BLK_COUNT.
                CaseItem(Const(0x0B, width: 9), [
                  If(bus.we, then: [blkCount < bus.selMerge(blkCount, 0x58)]),
                ]),
                // 0x60: INT_STATUS (write-1-to-clear) is cleared at the top
                // of this block, by [intClear].
                // 0x68: INT_ENABLE.
                CaseItem(Const(0x0D, width: 9), [
                  If(bus.we, then: [intEnable < bus.selMerge(intEnable, 0x68)]),
                ]),
                // 0x78: DATA_TIMEOUT, SD clocks a card read waits for a block
                // start bit. 0 turns it off.
                CaseItem(Const(0x0F, width: 9), [
                  If(
                    bus.we,
                    then: [dataTimeout < bus.selMerge(dataTimeout, 0x78)],
                  ),
                ]),
                // 0x70: ADMA_ADDR (descriptor table base for DMA transfers).
                CaseItem(Const(0x0E, width: 9), [
                  If(bus.we, then: [admaBase < bus.selMerge(admaBase, 0x70)]),
                ]),
              ]),
            ],
          ),
        ],
      ),
    ]);
  }

  /// One step of the SD command CRC7 (polynomial x^7 + x^3 + 1) over [bit].
  /// Seed with zero at the start of a frame.
  Logic _crc7Next(Logic crc, Logic bit) {
    final inv = bit ^ crc[6];
    return [crc[5], crc[4], crc[3], crc[2] ^ inv, crc[1], crc[0], inv].concat();
  }

  /// One step of the SD data CRC16 (CCITT, x^16 + x^12 + x^5 + 1) over [bit].
  /// Returns the next 16-bit CRC, seed with zero at the start of each block.
  Logic _crc16Next(Logic crc, Logic bit) {
    final inv = bit ^ crc[15];
    final next = <Logic>[
      for (var i = 0; i < 16; i++)
        if (i == 0)
          inv
        else if (i == 5)
          crc[4] ^ inv
        else if (i == 12)
          crc[11] ^ inv
        else
          crc[i - 1],
    ];
    return next.rconcat(); // next[0] is the LSB
  }

  /// The kind of the pad registers: a vendor IO register when [ownPads] binds
  /// the pads on an FPGA target, else a plain flop.
  _SdIoReg get _ioReg {
    final t = target;
    if (!ownPads || t is! HarborFpgaTarget) return _SdIoReg.flop;
    return switch (t.vendor) {
      HarborFpgaVendor.vivado || HarborFpgaVendor.openXc7 => _SdIoReg.xilinx,
      HarborFpgaVendor.ecp5 => _SdIoReg.ecp5,
      HarborFpgaVendor.cyclone4 => throw UnsupportedError(
        'HarborSdioController has no IO register for Cyclone IV pads yet. '
        'Leave ownPads off.',
      ),
      HarborFpgaVendor.ice40 => throw UnsupportedError(
        'HarborSdioController has no IO register for iCE40 pads. Use an '
        'ECP5 or a Xilinx 7-series part, or leave ownPads off.',
      ),
    };
  }

  /// Whether the read path is conditioned with UHS IO primitives: a target is
  /// set and the config supports SDR50 or faster.
  bool get _uhsTuned =>
      target is HarborFpgaTarget &&
      config.maxSpeed.index >= HarborSdioSpeed.sdr50.index;

  /// Whether the config is a double-data-rate UHS mode (DDR50 / HS400).
  bool get _uhsDdr =>
      config.maxSpeed == HarborSdioSpeed.ddr50 ||
      config.maxSpeed == HarborSdioSpeed.hs400;

  /// Conditions one input bit with the per-vendor UHS IO primitives: a static
  /// input delay for SDR50/SDR104 sampling, then DDR capture when [ddr]. This
  /// is structural and NOT board-calibrated (placeholder tap values, rising
  /// half only), real bring-up tunes the tap via CMD19 and adds the
  /// falling-edge datapath. Lattice iCE40 has no UHS-class primitive, so it
  /// passes through.
  Logic _uhsConditionBit(Logic raw, String tag, {required bool ddr}) {
    final fpga = target as HarborFpgaTarget;
    final Logic delayed;
    switch (fpga.vendor) {
      case HarborFpgaVendor.vivado:
      case HarborFpgaVendor.openXc7:
        delayed = XilinxIdelaye2(
          idatain: raw,
          idelayValue: 8,
          iodelayGroup: padIdelayCtrl ? null : HarborIdelayCtrlUser.group,
          name: 'sd_idelay_$tag',
        ).dataout;
      case HarborFpgaVendor.ecp5:
        delayed = Ecp5Delayg(a: raw, delValue: 40, name: 'sd_delay_$tag').z;
      case HarborFpgaVendor.ice40:
        delayed = raw;
      case HarborFpgaVendor.cyclone4:
        throw UnsupportedError(
          'HarborSdioController has no UHS IO primitives for Cyclone IV yet.',
        );
    }
    if (!ddr) return delayed;
    switch (fpga.vendor) {
      case HarborFpgaVendor.vivado:
      case HarborFpgaVendor.openXc7:
        return XilinxIddr(c: input('clk'), d: delayed, name: 'sd_iddr_$tag').q1;
      case HarborFpgaVendor.ecp5:
        return Ecp5Iddrx1f(
          sclk: input('clk'),
          rst: bus.reset,
          d: delayed,
          name: 'sd_iddr_$tag',
        ).q0;
      case HarborFpgaVendor.ice40:
        return delayed;
      case HarborFpgaVendor.cyclone4:
        throw UnsupportedError(
          'HarborSdioController has no UHS IO primitives for Cyclone IV yet.',
        );
    }
  }

  @override
  int get inputClockHz => clockFrequency;

  @override
  void provideInputClockHz(int hz) {
    if (clockFrequency == 0) clockFrequency = hz;
  }

  @override
  Future<void> build() async {
    _checkSampleEdge();
    await super.build();
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: config.supportsEmmc ? ['harbor,sdhci-emmc'] : ['harbor,sdhci'],
    reg: BusAddressRange(baseAddress, 0x1000),
    properties: {
      'bus-width': config.maxBusWidth.width,
      'max-frequency': config.maxFrequency,
      if (clockFrequency > 0) 'clock-frequency': clockFrequency,
      if (config.supports1v8) 'sd-uhs-sdr12': true,
      if (config.supports1v8) 'sd-uhs-sdr25': true,
      if (config.maxSpeed.index >= HarborSdioSpeed.sdr50.index)
        'sd-uhs-sdr50': true,
      if (config.maxSpeed.index >= HarborSdioSpeed.sdr104.index)
        'sd-uhs-sdr104': true,
      if (config.supportsEmmc) 'non-removable': true,
      if (config.cardDetectBroken) 'broken-cd': true,
      'harbor,busy-timeout-clocks': writeBusyTimeout,
    },
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, 0x1000)],
    properties: {
      'compatible': config.supportsEmmc
          ? ['harbor,sdhci-emmc']
          : ['harbor,sdhci'],
      'bus-width': config.maxBusWidth.width,
      'max-frequency': config.maxFrequency,
      if (clockFrequency > 0) 'clock-frequency': clockFrequency,
      if (config.supports1v8) 'sd-uhs-sdr12': true,
      if (config.supports1v8) 'sd-uhs-sdr25': true,
      if (config.maxSpeed.index >= HarborSdioSpeed.sdr50.index)
        'sd-uhs-sdr50': true,
      if (config.maxSpeed.index >= HarborSdioSpeed.sdr104.index)
        'sd-uhs-sdr104': true,
      if (config.supportsEmmc) 'non-removable': true,
      if (config.cardDetectBroken) 'broken-cd': true,
      'harbor,busy-timeout-clocks': writeBusyTimeout,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'SDIO',
    groupName: 'SDIO',
    description: 'SD SDIO and eMMC host controller',
    baseAddress: baseAddress,
    size: 0x1000,
  );

  @override
  List<HarborSimModel> simModels(HarborSimModelContext ctx) {
    // Only when the split (ownPads=false) ports are exposed at the top level -
    // i.e. a Verilator build. On the FPGA/ASIC the CMD/DAT pads are inout and no
    // host model can drive them, so emit nothing.
    final clk = ctx.topPort('sd_clk');
    final cmdOe = ctx.topPort('sd_cmd_oe');
    final cmdOut = ctx.topPort('sd_cmd_out');
    final cmdIn = ctx.topPort('sd_cmd_in');
    final datOe = ctx.topPort('sd_dat_oe');
    final datOut = ctx.topPort('sd_dat_out');
    final datIn = ctx.topPort('sd_dat_in');
    if ([
      clk,
      cmdOe,
      cmdOut,
      cmdIn,
      datOe,
      datOut,
      datIn,
    ].any((p) => p == null)) {
      return const [];
    }
    final inst = '${name}_card';
    return [
      HarborSimModel(
        className: 'SdCard',
        clockPort: ctx.primaryClockPort,
        header: _sdCardHeader,
        declaration: 'static SdCard $inst("$name");',
        tick:
            '$inst.tick(top->$clk, top->$cmdOe, top->$cmdOut, top->$datOe, '
            'top->$datOut); top->$cmdIn = $inst.cmd_in; '
            'top->$datIn = $inst.dat_in;',
        cliOption:
            'else if (!strncmp(argv[a], "--sd-image=", 11))\n'
            '      $inst.open_image(argv[a] + 11);',
      ),
    ];
  }

  /// The C++ source of the simulated SD card, for a host test that compiles it.
  static const simCardHeader = _sdCardHeader;

  static const _sdCardHeader = r'''
#pragma once
// Simulated SD card for the Verilator harness. Speaks enough of the SD protocol
// for a host controller to identify the card (CMD0/8/55/ACMD41/2/3/9/7/16/ACMD6)
// and read 512-byte blocks (CMD17) off a raw disk image supplied with
// --sd-image=<path>. Presents as a high-capacity (SDHC, block-addressed) card.
//
// It drives the SD bus only: it collects the command frame off cmd_out while
// cmd_oe is high, then injects the response on cmd_in on FALLING SD-clock edges,
// and for a read injects the data block on the 4-bit dat_in lines. The real
// SDIO controller RTL (in the sim) shifts these off the bus into RESP0..3 / DATA
// and drives its own STATUS/INT_STATUS + ADMA - the card never touches registers.
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <cstdlib>

struct SdCard {
  const char* tag;
  FILE* img = nullptr;
  uint64_t num_blocks = 0;

  int prev_clk = 0;
  int prev_oe = 0;

  int   rx_active = 0;
  int   rx_n = 0;
  int   rx_extra = 0;
  uint8_t rx[48];

  int   resp_active = 0;
  int   resp_gap = 0;
  int   resp_len = 0;
  int   resp_i = 0;
  uint8_t resp[136];

  int   data_gap = 0;
  int   data_active = 0;
  int   data_i = 0;
  int   data_n = 0;
  uint8_t data_nib[1 + 1024 + 16 + 1];

  int  bus4 = 0;
  uint32_t rca = 0x0001;

  int cmd_in = 1;
  int dat_in = 0xf;

  explicit SdCard(const char* t) : tag(t), num_blocks(131072) {}

  void open_image(const char* image_path) {
    img = fopen(image_path, "rb");
    if (img) {
      fseek(img, 0, SEEK_END);
      num_blocks = (uint64_t)ftell(img) / 512;
      fseek(img, 0, SEEK_SET);
      fprintf(stderr, "[sd] %s: %s, %llu blocks\n", tag, image_path,
              (unsigned long long)num_blocks);
    } else {
      fprintf(stderr, "[sd] %s: could not open %s\n", tag, image_path);
    }
  }

  static uint8_t crc7(const uint8_t* b, int n) {
    uint8_t c = 0;
    for (int i = 0; i < n; i++) {
      uint8_t fb = ((c >> 6) & 1) ^ (b[i] & 1);
      c = (c << 1) & 0x7f;
      if (fb) c ^= 0x09;
    }
    return c & 0x7f;
  }
  static uint16_t crc16_next(uint16_t crc, int bit) {
    int inv = ((crc >> 15) ^ (bit & 1)) & 1;
    uint16_t n = 0;
    for (int i = 0; i < 16; i++) {
      int b;
      if (i == 0)       b = inv;
      else if (i == 5)  b = ((crc >> 4) & 1) ^ inv;
      else if (i == 12) b = ((crc >> 11) & 1) ^ inv;
      else              b = (crc >> (i - 1)) & 1;
      n |= (b & 1) << i;
    }
    return n;
  }

  void build_short(int index, uint32_t arg) {
    memset(resp, 0, sizeof(resp));
    resp[0] = 0;
    resp[1] = 0;
    for (int i = 0; i < 6; i++) resp[2 + i] = (index >> (5 - i)) & 1;
    for (int i = 0; i < 32; i++) resp[8 + i] = (arg >> (31 - i)) & 1;
    uint8_t c = crc7(resp, 40);
    for (int i = 0; i < 7; i++) resp[40 + i] = (c >> (6 - i)) & 1;
    resp[47] = 1;
    resp_len = 48;
  }

  void build_r2(const uint8_t reg[128]) {
    resp[0] = 0;
    resp[1] = 0;
    for (int i = 0; i < 6; i++) resp[2 + i] = 1;
    for (int i = 0; i < 128; i++) resp[8 + i] = reg[127 - i];
    // The CRC7 covers register bits 127:8 and replaces bits 7:1. Bit 0 is the
    // end bit.
    uint8_t c = crc7(resp + 8, 120);
    for (int i = 0; i < 7; i++) resp[128 + i] = (c >> (6 - i)) & 1;
    resp[135] = 1;
    resp_len = 136;
  }

  void csd_reg(uint8_t reg[128]) {
    memset(reg, 0, 128);
    uint32_t c_size = (uint32_t)(num_blocks / 1024);
    if (c_size) c_size -= 1;
    reg[127] = 0; reg[126] = 1;
    for (int i = 0; i < 22; i++) reg[48 + i] = (c_size >> i) & 1;
    reg[0] = 1;
  }
  void cid_reg(uint8_t reg[128]) {
    memset(reg, 0, 128);
    reg[127] = 1;
    reg[0] = 1;
  }

  void arm_data_read(uint64_t lba) {
    static uint8_t blk[512];
    if (img && lba < num_blocks) {
      fseek(img, (long)(lba * 512), SEEK_SET);
      if (fread(blk, 1, 512, img) != 512) memset(blk, 0, 512);
    } else {
      memset(blk, 0, 512);
    }
    int n = 0;
    data_nib[n++] = 0x0;
    uint16_t crc[4] = {0, 0, 0, 0};
    for (int i = 0; i < 512; i++) {
      uint8_t byte = blk[i];
      for (int half = 1; half >= 0; half--) {
        uint8_t nib = (byte >> (half * 4)) & 0xf;
        data_nib[n++] = nib;
        for (int l = 0; l < 4; l++) crc[l] = crc16_next(crc[l], (nib >> l) & 1);
      }
    }
    for (int k = 0; k < 16; k++) {
      uint8_t nib = 0;
      for (int l = 0; l < 4; l++) nib |= ((crc[l] >> (15 - k)) & 1) << l;
      data_nib[n++] = nib;
    }
    data_nib[n++] = 0xf;
    data_n = n; data_i = 0;
    data_gap = 3; data_active = 0;
  }

  void decode_and_respond() {
    int index = 0;
    for (int i = 0; i < 6; i++) index = (index << 1) | rx[2 + i];
    uint32_t arg = 0;
    for (int i = 0; i < 32; i++) arg = (arg << 1) | rx[8 + i];
    static int expect_acmd = 0;
    int acmd = expect_acmd; expect_acmd = 0;

    resp_gap = 2; resp_i = 0; resp_active = 1; data_active = 0; data_n = 0;

    if (index == 0) {
      resp_active = 0; return;
    }
    if (acmd && index == 41) {
      build_short(index, 0xC0FF8000);
      return;
    }
    if (acmd && index == 6) {
      bus4 = 1; build_short(index, 0); return;
    }
    switch (index) {
      case 8:  build_short(index, arg & 0xfff); break;
      case 55: build_short(index, 0); expect_acmd = 1; break;
      case 2:  { uint8_t r[128]; cid_reg(r); build_r2(r); } break;
      case 3:  build_short(index, rca << 16); break;
      case 9:  { uint8_t r[128]; csd_reg(r); build_r2(r); } break;
      case 7:  build_short(index, 0); break;
      case 16: build_short(index, 0); break;
      case 17: build_short(index, 0); arm_data_read(arg); break;
      default: build_short(index, 0); break;
    }
  }

  void tick(int sclk, int cmd_oe, int cmd_out, int /*dat_oe*/, int /*dat_out*/) {
    int rise = !prev_clk && sclk;
    int fall = prev_clk && !sclk;
    prev_clk = sclk;

    // The host releases CMD after a frame that expects a response. With no
    // response CMD stays driven high, so a clock past the end bit ends it.
    if (((prev_oe && !cmd_oe) || rx_extra) && rx_active && rx_n >= 40) {
      rx_active = 0;
      rx_extra = 0;
      decode_and_respond();
    }
    prev_oe = cmd_oe;

    if (rise) {
      if (cmd_oe) {
        if (!rx_active) {
          if (cmd_out == 0) { rx_active = 1; rx_n = 0; rx_extra = 0; rx[rx_n++] = 0; }
        } else if (rx_n < 48) {
          rx[rx_n++] = cmd_out & 1;
        } else {
          rx_extra = 1;
        }
      }
    }
    if (fall) {
      if (resp_active) {
        if (resp_gap > 0) { resp_gap--; cmd_in = 1; }
        else if (resp_i < resp_len) { cmd_in = resp[resp_i++]; }
        else {
          resp_active = 0; cmd_in = 1;
          if (data_n) data_active = 1;
        }
      } else {
        cmd_in = 1;
      }
      if (data_active) {
        if (data_gap > 0) { data_gap--; dat_in = 0xf; }
        else if (data_i < data_n) { dat_in = data_nib[data_i++]; }
        else { data_active = 0; data_n = 0; dat_in = 0xf; }
      } else {
        dat_in = 0xf;
      }
    }
  }
};
''';
}

/// [v] minus [n] for a 4-bit [v], as a lookup so it maps to plain LUTs.
Logic _subConst4(Logic v, int n) => [
  for (var b = 0; b < 4; b++)
    [
      for (var i = 0; i < 16; i++)
        if ((((i - n) & 15) >> b) & 1 == 1) v.eq(Const(i, width: 4)),
    ].fold<Logic>(Const(0), (a, e) => a | e),
].rconcat();
