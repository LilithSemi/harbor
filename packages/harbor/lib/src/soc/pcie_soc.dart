import 'dart:math';

import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../bus/bus.dart';
import '../bus/fabric.dart';
import '../bus/port/fabric_kind.dart';
import '../clock/cdc.dart';
import '../peripherals/aplic.dart';
import '../peripherals/imsic.dart';
import '../peripherals/pcie/pcie_dma.dart';
import '../peripherals/pcie/pcie_endpoint.dart';
import '../peripherals/pcie/pcie_host_bridge.dart';
import '../peripherals/pcie/pcie_memory_completer.dart';
import '../peripherals/pcie/pcie_memory_crossing.dart';
import '../peripherals/pcie/pcie_router.dart';
import '../peripherals/pcie/pcie_status.dart';
import '../peripherals/pcie/pcie_stream.dart';
import 'harbor_soc.dart';
import 'interrupt_routing.dart';
import 'target.dart';

/// The signals of a PCIe link that [HarborSoC.addPcieFunctions] needs. All
/// of them are on [userClk] except where it says otherwise.
class HarborPcieLink {
  /// The user clock of the link.
  final Logic userClk;

  /// The user clock in Hz.
  final int userClkHz;

  /// High while the user logic is in reset.
  final Logic userReset;

  /// High while the link is up.
  final Logic linkUp;

  /// The completer ID, 16 bits.
  final Logic completerId;

  /// Maximum payload size, in the encoding of the endpoint.
  final Logic maxPayload;

  /// Maximum read request size, in the encoding of the endpoint.
  final Logic maxReadRequest;

  /// The read completion boundary is 128 bytes.
  final Logic rcb128;

  /// The host enabled bus mastering.
  final Logic busMasterEnable;

  /// The host enabled MSI.
  final Logic msiEnable;

  /// The MSI vector count the host granted, as log2.
  final Logic msiVectorsGranted;

  /// Packets from the host.
  final HarborPcieStream rx;

  /// Packets to the host.
  final HarborPcieStream tx;

  /// The 64 bit reset counter status of the link, or null.
  final Logic? resetStatus;

  /// The config the endpoint was built with.
  final HarborPcieEndpointConfig config;

  /// The level per MSI vector that the link takes. The builder drives it.
  final Logic irqPending;

  /// One request per high cycle of a bit, for each MSI vector. It does not
  /// merge with [irqPending]. The builder drives it.
  final Logic irqRequest;

  /// The status words of the link, 32 bits each, from word 0 of the status
  /// registers at 0x10.
  final List<Logic> diagnostics;

  /// Index in [diagnostics] of the low half of a 64 bit word, or null.
  final int? wideDiagnostic;

  /// True when the link runs at 5 GT/s.
  final bool gen2;

  /// True when the PHY is a GTX.
  final bool gtx;

  HarborPcieLink({
    required this.userClk,
    required this.userClkHz,
    required this.userReset,
    required this.linkUp,
    required this.completerId,
    required this.maxPayload,
    required this.maxReadRequest,
    required this.rcb128,
    required this.busMasterEnable,
    required this.msiEnable,
    required this.msiVectorsGranted,
    required this.rx,
    required this.tx,
    required this.config,
    required this.irqPending,
    Logic? irqRequest,
    this.resetStatus,
    this.diagnostics = const [],
    this.wideDiagnostic,
    this.gen2 = false,
    this.gtx = false,
  }) : irqRequest = irqRequest ?? Logic(name: 'irq_request', width: 8);
}

/// The host bridge of [HarborSoC.addPcieEndpoint] and
/// [HarborSoC.addPcieFunctions]: the outbound windows, the ECAM window, the
/// BAR4 registers, the MSI forward and the status page.
///
/// The SoC must have AIA interrupt routing: a [HarborAplic] and one
/// [HarborImsic], which takes the MSI forwards. The forwards reach only its
/// supervisor files.
///
/// The config of the endpoint must have `bar4Bytes` of 4096. The bridge takes
/// the tags `firstTag` to 31 of the link, and the DMA engine takes the tags
/// below `firstTag`.
class HarborPcieHostBridgeOptions {
  /// Address of the 1 MiB ECAM window.
  final int ecamBase;

  /// Address of the MEM window, a multiple of [memBytes].
  final int memBase;

  /// Size of the MEM window, a power of two.
  final int memBytes;

  /// Address of the PREF window, a multiple of [prefBytes]. Ignored when
  /// [prefBytes] is 0.
  final int prefBase;

  /// Size of the PREF window, a power of two, or 0 for no PREF window.
  final int prefBytes;

  /// Address of the 4 KiB status page of the bridge.
  final int statusBase;

  /// Entries of the MSI forward queue, 1 to 255.
  final int forwardDepth;

  /// Sub-windows of the bridge, 1 to 8.
  final int subWindows;

  /// Host reads in flight, 1 to 16.
  final int readTags;

  /// The first tag of the bridge, or null for `32 - readTags`.
  final int? firstTag;

  /// True to write the MCFG table and the ACPI device of the bridge.
  final bool acpiTables;

  const HarborPcieHostBridgeOptions({
    required this.ecamBase,
    required this.memBase,
    required this.statusBase,
    this.memBytes = 256 << 20,
    this.prefBase = 0,
    this.prefBytes = 1 << 30,
    this.forwardDepth = 8,
    this.subWindows = 8,
    this.readTags = 4,
    this.firstTag,
    this.acpiTables = true,
  });
}

/// The parts that [HarborSoC.addPcieEndpoint] and
/// [HarborSoC.addPcieFunctions] built.
class HarborPcieBlock {
  /// The endpoint, or null when the link came from [HarborSoC.addPcieFunctions].
  final HarborPcieEndpoint? endpoint;

  final HarborPcieRouter router;

  /// The DMA engine, or null with no DMA.
  final HarborPcieDma? dma;

  /// The BAR2 completer, or null with no BAR2 memory.
  final HarborPcieMemoryCompleter? completer;

  /// The status registers on the SoC bus.
  final HarborPcieStatus status;

  /// The reset of the logic on the user clock: the user reset, or the link
  /// down.
  final Logic dataReset;

  /// The debug outputs of the memory crossings, on the fabric clock. The key
  /// is `dma` or `mem`. Each map holds `dropped`, `recover`,
  /// `recover_timeouts` and `giveup_held`. A function that is not built has no
  /// key.
  final Map<String, Map<String, Logic>> crossingDebug;

  /// The host bridge, or null when [HarborPcieHostBridgeOptions] was not set.
  final HarborPcieHostBridge? hostBridge;

  const HarborPcieBlock({
    required this.endpoint,
    required this.router,
    required this.dma,
    required this.completer,
    required this.status,
    required this.dataReset,
    this.crossingDebug = const {},
    this.hostBridge,
  });
}

Logic _word(List<Logic> lsbFirst) {
  final w = lsbFirst.rconcat();
  return w.width == 32 ? w : w.zeroExtend(32);
}

Logic _zero(int width) => Const(0, width: width);

extension HarborSoCPcie on HarborSoC {
  static const _pins = [
    'pcie_refclk_p',
    'pcie_refclk_n',
    'pcie_perst_n',
    'pcie_rxp',
    'pcie_rxn',
    'pcie_txp',
    'pcie_txn',
  ];

  /// Adds a x1 PCIe endpoint with the functions of a PCIe device on the SoC.
  ///
  /// The endpoint is a GTX endpoint on a Kintex-7 target and a GTP endpoint
  /// on an Artix-7 target, as [HarborPcieEndpoint] picks it. The helper makes
  /// the top ports `pcie_refclk_p`, `pcie_refclk_n`, `pcie_perst_n`,
  /// `pcie_rxp`, `pcie_rxn`, `pcie_txp` and `pcie_txn`, each 1 bit. An FPGA
  /// target must have all of them in its pin map. For a board with the
  /// `pcie_rxp[0]` pins, pass `HarborBoard.pcieLane0Pins` as `extraPins` of
  /// `fpgaTarget`. The clock rates of the PHY go to the XDC and the nextpnr
  /// script from the endpoint, with the paths of this SoC.
  ///
  /// The functions are the ones of [addPcieFunctions], and each is a build
  /// option: [dmaChannels] for the DMA engine behind BAR0, [bar2Memory] for the
  /// BAR2 window, and [irqLines] with [msiVectors] for MSI vectors of SoC
  /// interrupts. The registers of [HarborPcieStatus] sit at [baseAddress] and
  /// have the device tree node. The memory masters join the fabric through
  /// `addMaster`, each with a clock crossing from the user clock.
  ///
  /// [memoryRanges] are the ranges that both memory masters reach. A host with
  /// bus mastering can reach only these. They must hold the BAR2 window and
  /// the slaves of the SoC must cover them. The masters join the channel
  /// [name], which reaches only the slaves that overlap these ranges, so a host
  /// access outside them gets a bus error and never reaches a register.
  ///
  /// The status words, from register 0x10, are:
  ///
  /// - Word 0, link: [0] link up, [1] MMCM lock, [2] bus master enable, [3] MSI
  ///   enable, [6:4] granted MSI vectors as log2, [9:7] max payload, [12:10] max
  ///   read request, [13] RCB 128, [21:16] LTSSM state (GTX only).
  /// - Word 1: [15:0] completer ID.
  /// - Word 2 and 3: the reset counter status, low and high half. Read the
  ///   low half first.
  /// - Word 4, PHY reset: [3:0] state, [7:4] failure state, [15:8] retries,
  ///   [23:16] link retrains.
  /// - Word 5, GTX: [4:0] locks, [9:5] timeout flags, [10] PCLK select, [14:11]
  ///   TX sync, [17:15] TX sync seen, [21:18] phase align count.
  /// - Word 6: [14:0] GTX RX debug.
  /// - Word 7: the DMA debug word, 0 with no DMA.
  /// - Word 8: [15:0] BAR2 write errors, [31:16] BAR2 timeouts, 0 with no BAR2.
  ///
  /// - Word 9: the DMA crossing debug, 0 with no DMA. [15:0] dropped, [23:16]
  ///   recover timeouts, [24] recover, [25] give up held.
  /// - Word 10: the same fields for the BAR2 crossing, 0 with no BAR2.
  ///
  /// Words 9 and 10 come from the fabric clock and read with no handshake.
  ///
  /// With BAR2 or [hostBridge], two words of the user clock follow them:
  ///
  /// - Word 11, MSI forward: [15:0] forwards dropped for the address, [31:16]
  ///   forwards that the equal write counters released before the BAR2 writes
  ///   before them had retired. It reads 0 with no host bridge.
  /// - Word 12: [0] a forward waits for BAR2 writes, [1] the BAR2 completer is
  ///   wedged, [31:16] BAR2 write stalls on a full buffer.
  ///
  /// The status page of the bridge has all the forward counts and the host
  /// status. The errors and drops of the bridge itself are in the BAR4
  /// registers.
  ///
  /// [HarborPcieBlock.crossingDebug] holds the same signals. With
  /// [exposeDebugPins], each one is also a top port named
  /// `<name>_<dma or mem>_debug_<field>`, and an FPGA target needs a pin for
  /// each of them.
  ///
  /// [hostBridge] adds the host bridge, see [addPcieFunctions]. [bar4Memory] is
  /// described there.
  ///
  /// [gen2] and [userClkFreq] go to the endpoint. [msiVectors] replaces
  /// `config.msiVectors` when it is set. Call it before `buildFabric`.
  HarborPcieBlock addPcieEndpoint({
    required int baseAddress,
    HarborPcieEndpointConfig config = const HarborPcieEndpointConfig(),
    bool? gen2,
    int? userClkFreq,
    int? bar2Memory,
    int? bar4Memory,
    int dmaChannels = 1,
    int? msiVectors,
    Logic? irqLines,
    int memoryAddressWidth = 32,
    int memoryDataWidth = 64,
    int dmaOutstanding = 8,
    required List<BusAddressRange> memoryRanges,
    bool exposeDebugPins = false,
    HarborPcieHostBridgeOptions? hostBridge,
    String name = 'pcie',
  }) {
    final t = target;
    if (t is! HarborFpgaTarget) {
      throw StateError('addPcieEndpoint needs an FPGA target');
    }
    final missing = [
      for (final p in _pins)
        if (!t.pinMap.containsKey(p)) p,
    ];
    if (missing.isNotEmpty) {
      throw ArgumentError(
        'The pin map of ${t.name} has no ${missing.join(', ')}. Pass '
        'HarborBoard.pcieLane0Pins as extraPins of fpgaTarget.',
      );
    }
    if (msiVectors != null) config = config.withMsiVectors(msiVectors);
    if (hostBridge != null &&
        config.classCode == HarborPcieEndpointConfig.defaultClassCode) {
      config = config.withClassCode(
        HarborPcieEndpointConfig.hostBridgeClassCode,
      );
    }

    for (final p in _pins.take(5)) {
      createPort(p, PortDirection.input);
    }
    final txP = addOutput('pcie_txp');
    final txN = addOutput('pcie_txn');
    final up = HarborPcieStream(width: 64, name: '${name}_ep_rx');
    final down = HarborPcieStream(width: 64, name: '${name}_ep_tx');
    final irqPending = Logic(name: '${name}_irq_pending', width: 8);
    final irqRequest = Logic(name: '${name}_irq_request', width: 8);
    final endpoint = HarborPcieEndpoint(
      target: t,
      refClkP: input('pcie_refclk_p'),
      refClkN: input('pcie_refclk_n'),
      perstN: input('pcie_perst_n'),
      rxP: input('pcie_rxp'),
      rxN: input('pcie_rxn'),
      rxReady: up.ready,
      txData: down.data,
      txKeep: down.keep,
      txLast: down.last,
      txValid: down.valid,
      config: config,
      irqPending: irqPending,
      irqRequest: irqRequest,
      gen2: gen2,
      userClkFreq: userClkFreq,
      freeClk: boardClk,
      name: '${name}_endpoint',
    );
    txP <= endpoint.txP;
    txN <= endpoint.txN;
    up.data <= endpoint.rxData;
    up.keep <= endpoint.rxKeep;
    up.last <= endpoint.rxLast;
    up.valid <= endpoint.rxValid;
    up.user <= endpoint.rxUser;
    down.ready <= endpoint.txReady;

    final gtx = endpoint.gtx;
    final diagnostics = [
      _word([
        endpoint.linkUp,
        endpoint.mmcmLock,
        endpoint.busMasterEnable,
        endpoint.msiEnable,
        endpoint.msiVectorsGranted,
        endpoint.maxPayload,
        endpoint.maxReadRequest,
        endpoint.rcb128,
        _zero(2),
        gtx ? endpoint.ltssmStateOut! : _zero(6),
      ]),
      _word([endpoint.completerId]),
      endpoint.resetStatus.slice(31, 0),
      endpoint.resetStatus.slice(63, 32),
      _word([
        endpoint.resetState,
        endpoint.resetFailState,
        endpoint.resetRetries,
        endpoint.linkRetrains ?? _zero(8),
      ]),
      gtx
          ? _word([
              endpoint.phyLocks!,
              endpoint.phyTimeoutFlags!,
              endpoint.pclkSel!,
              endpoint.phyTxSync!,
              endpoint.phyTxSyncSeen!,
              endpoint.phyPhAlignCount!,
            ])
          : _zero(32),
      gtx ? _word([endpoint.phyRxDebug!]) : _zero(32),
    ];

    final link = HarborPcieLink(
      userClk: endpoint.userClk,
      userClkHz: endpoint.userClkHz,
      userReset: endpoint.userReset,
      linkUp: endpoint.linkUp,
      completerId: endpoint.completerId,
      maxPayload: endpoint.maxPayload,
      maxReadRequest: endpoint.maxReadRequest,
      rcb128: endpoint.rcb128,
      busMasterEnable: endpoint.busMasterEnable,
      msiEnable: endpoint.msiEnable,
      msiVectorsGranted: endpoint.msiVectorsGranted,
      rx: up,
      tx: down,
      config: config,
      irqPending: irqPending,
      irqRequest: irqRequest,
      resetStatus: endpoint.resetStatus,
      diagnostics: diagnostics,
      wideDiagnostic: 2,
      gen2: endpoint.gen2,
      gtx: gtx,
    );
    final block = addPcieFunctions(
      link: link,
      baseAddress: baseAddress,
      bar2Memory: bar2Memory,
      bar4Memory: bar4Memory,
      dmaChannels: dmaChannels,
      irqLines: irqLines,
      memoryAddressWidth: memoryAddressWidth,
      memoryDataWidth: memoryDataWidth,
      dmaOutstanding: dmaOutstanding,
      memoryRanges: memoryRanges,
      exposeDebugPins: exposeDebugPins,
      hostBridge: hostBridge,
      name: name,
      endpoint: endpoint,
    );
    return block;
  }

  /// Adds the functions of a PCIe device behind [link]: a router, the DMA
  /// engine on BAR0, the memory completer on BAR2, the MSI of SoC interrupts
  /// and the status registers at [baseAddress].
  ///
  /// [dmaChannels] is 0 for no DMA engine or 1. BAR0 holds the registers of
  /// one engine. [bar2Memory] is the fabric address of BAR2 offset 0, or null
  /// for no completer. The BAR2 size comes from `link.config.bar2Bytes`, which
  /// must be set when [bar2Memory] is. [irqLines] is a bus of SoC interrupt
  /// levels on the SoC clock. Line `i` is MSI vector `i + 1`. The config must
  /// have at least 1 + the line count vectors.
  ///
  /// The DMA and the completer run on the user clock. Each memory master
  /// crosses to the fabric clock in a [HarborPcieMemoryCrossing] that joins the
  /// fabric with `addMaster`. [memoryRanges] is passed as the target and burst
  /// ranges of both masters, so a host reaches only these and the DMA issues
  /// bursts in them. The BAR2 window must lie inside one range.
  /// The masters join the channel `name`, which belongs to the PCIe block. The
  /// build checks only the masters that this call adds, so do not add another
  /// master to that channel later.
  ///
  /// [bar4Memory] is the fabric address of BAR4 offset 0, or null for no
  /// register window. The size is `link.config.bar4Bytes`. The window is a
  /// register completer that sends each word as one single-beat access, and
  /// it cannot go with [hostBridge], which takes BAR4. The master of
  /// the window reaches only the window.
  ///
  /// The fabric kind is the one of the SoC, and [memoryAddressWidth] and [memoryDataWidth] are the width of the memory
  /// ports. The same data width is the one of the status registers.
  ///
  /// [hostBridge] adds a [HarborPcieHostBridge] on BAR4 on the user clock. The
  /// config must have a BAR4 of 4096 bytes. The windows and the status page
  /// join the fabric as slaves, and the MSI forward joins it as a master
  /// through `addMaster`. The ports cross to the fabric clock. The bridge is a
  /// router client with the tags `firstTag` to 31, and the DMA engine takes the
  /// tags below `firstTag`. The bridge request output goes to the `irqRequest`
  /// edge input of the link. The write counters of the BAR2 completer go to the
  /// forward, so a forward waits for the BAR2 writes before it. The bridge
  /// ports always cross to the fabric clock, so a link drop ends a CPU access
  /// with an error also when the user clock is the fabric clock.
  ///
  /// The [HarborImsic] of the SoC is the MSI target. A forward reaches only
  /// its supervisor files, and the ECAM node has its supervisor node as
  /// `msi-parent`. The SoC needs AIA interrupt routing.
  ///
  /// The functions add no latency to the endpoint paths other than the
  /// register stages that [HarborPcieDma] and [HarborPcieMemoryCompleter] have.
  HarborPcieBlock addPcieFunctions({
    required HarborPcieLink link,
    required int baseAddress,
    int? bar2Memory,
    int? bar4Memory,
    int dmaChannels = 1,
    Logic? irqLines,
    int memoryAddressWidth = 32,
    int memoryDataWidth = 64,
    int dmaOutstanding = 8,
    required List<BusAddressRange> memoryRanges,
    bool exposeDebugPins = false,
    HarborPcieHostBridgeOptions? hostBridge,
    String name = 'pcie',
    HarborPcieEndpoint? endpoint,
  }) {
    if (dmaChannels < 0 || dmaChannels > 1) {
      throw ArgumentError.value(
        dmaChannels,
        'dmaChannels',
        'BAR0 holds the registers of one DMA engine, so it is 0 or 1',
      );
    }
    final config = link.config;
    if (bar2Memory != null && config.bar2Bytes == 0) {
      throw ArgumentError.value(
        bar2Memory,
        'bar2Memory',
        'the endpoint config has no BAR2, set bar2Bytes',
      );
    }
    if (bar2Memory != null) {
      final end = bar2Memory + config.bar2Bytes;
      if (!memoryRanges.any((r) => r.start <= bar2Memory && end <= r.end)) {
        throw ArgumentError.value(
          memoryRanges,
          'memoryRanges',
          'no range holds the BAR2 window 0x${bar2Memory.toRadixString(16)} '
              'to 0x${end.toRadixString(16)}',
        );
      }
    }
    if (bar4Memory != null && config.bar4Bytes == 0) {
      throw ArgumentError.value(
        bar4Memory,
        'bar4Memory',
        'the endpoint config has no BAR4, set bar4Bytes',
      );
    }
    if (bar4Memory != null && hostBridge != null) {
      throw ArgumentError.value(
        bar4Memory,
        'bar4Memory',
        'the host bridge takes BAR4',
      );
    }
    final lines = irqLines?.width ?? 0;
    if (lines > 0 && dmaChannels == 0) {
      throw ArgumentError.value(
        irqLines,
        'irqLines',
        'the MSI lines are a function of the DMA engine',
      );
    }
    final hb = hostBridge;
    final hbFirstTag = hb == null ? 32 : hb.firstTag ?? 32 - hb.readTags;
    if (hb != null) {
      if (peripherals.any((p) => p is HarborPcieHostBridge)) {
        throw StateError(
          'the SoC has a PCIe host bridge already, and the ACPI names '
          'PCI0 and the MCFG table allow one',
        );
      }
      if (config.bar4Bytes != 0x1000) {
        throw ArgumentError.value(
          config.bar4Bytes,
          'config.bar4Bytes',
          'the host bridge registers are BAR4, set bar4Bytes to 4096',
        );
      }
      if (config.classCode == HarborPcieEndpointConfig.defaultClassCode) {
        throw ArgumentError.value(
          config.classCode,
          'config.classCode',
          'a host bridge build is not a VGA controller, set classCode to '
              '0x${HarborPcieEndpointConfig.hostBridgeClassCode.toRadixString(16)}',
        );
      }
      if (hb.forwardDepth < 1 || hb.forwardDepth > 255) {
        throw RangeError.range(
          hb.forwardDepth,
          1,
          255,
          'hostBridge.forwardDepth',
          'the MSI forward queue needs 1 to 255 entries',
        );
      }
      _msiTarget();
      if (hbFirstTag < 0 || hbFirstTag + hb.readTags > 32) {
        throw RangeError(
          'the host bridge tags $hbFirstTag to ${hbFirstTag + hb.readTags - 1} '
          'are not in 0 to 31',
        );
      }
      for (final (n, base, bytes) in [
        ('memBase', hb.memBase, hb.memBytes),
        if (hb.prefBytes != 0) ('prefBase', hb.prefBase, hb.prefBytes),
      ]) {
        if (bytes <= 0 || bytes & (bytes - 1) != 0 || base % bytes != 0) {
          throw ArgumentError.value(
            base,
            n,
            'a window is a power of two size at an address of that size',
          );
        }
      }
      final windows = [
        BusAddressRange(hb.ecamBase, HarborPcieHostBridge.ecamBytes),
        BusAddressRange(hb.memBase, hb.memBytes),
        if (hb.prefBytes != 0) BusAddressRange(hb.prefBase, hb.prefBytes),
      ];
      if (memoryRanges.any(
        (r) => windows.any((w) => r.start < w.end && w.start < r.end),
      )) {
        throw ArgumentError.value(
          memoryRanges,
          'memoryRanges',
          'must not overlap the ECAM, MEM or PREF window of the host bridge: '
              'a host access through BAR2 would go out through the bridge',
        );
      }
      // A Wishbone master keeps its grant until the bridge answers, and the
      // bridge answers a read only after the BAR2 writes retire.
      if (fabricKind == HarborFabricKind.wishbone &&
          bar2Memory != null &&
          fabricTopology == HarborFabricTopology.shared) {
        throw StateError(
          'on Wishbone the BAR2 completer must not share a grant with a '
          'master that reaches the host bridge windows: a CPU read of a '
          'window waits for the BAR2 writes, and the writes wait for the '
          'grant. Remove fabricTopology: shared so that the completer gets '
          'its own channel, or use AXI4.',
        );
      }
    }
    final dataReset = (link.userReset | ~link.linkUp).named(
      '${name}_data_reset',
    );

    HarborPcieStream stream(String n) =>
        HarborPcieStream(width: 64, name: '${name}_$n');
    final dmaRx = dmaChannels == 1 ? stream('dma_rx') : null;
    final dmaTx = dmaChannels == 1 ? stream('dma_tx') : null;
    final memRx = bar2Memory != null ? stream('mem_rx') : null;
    final memTx = bar2Memory != null ? stream('mem_tx') : null;
    final regRx = bar4Memory != null ? stream('reg_rx') : null;
    final regTx = bar4Memory != null ? stream('reg_tx') : null;
    final hbRx = hb != null ? stream('hb_rx') : null;
    final hbTx = hb != null ? stream('hb_tx') : null;

    HarborPcieDma? dma;
    if (dmaChannels == 1) {
      Logic? syncedLines;
      if (lines > 0) {
        final sync = HarborCdcSync(width: lines, name: '${name}_irq_sync');
        addSubModule(sync);
        var source = irqLines!;
        if (!harborFromFlop(source)) {
          final (clk, reset) = defaultClock;
          final q = Logic(name: '${name}_irq_src', width: lines);
          Sequential(clk, reset: reset, [q < source]);
          source = q;
        }
        sync.input('async_in').srcConnection! <= source;
        sync.input('dst_clk').srcConnection! <= link.userClk;
        sync.input('dst_reset').srcConnection! <= dataReset;
        syncedLines = sync.syncOut;
      }
      dma = HarborPcieDma(
        clk: link.userClk,
        reset: dataReset,
        completerId: link.completerId,
        maxPayload: link.maxPayload,
        maxReadRequest: link.maxReadRequest,
        rcb128: link.rcb128,
        busMasterEnable: link.busMasterEnable,
        msiEnable: link.msiEnable,
        msiVectorsGranted: link.msiVectorsGranted,
        irqLines: lines,
        irqInputs: syncedLines,
        tagSpace: hbFirstTag,
        rx: dmaRx!,
        tx: dmaTx!,
        resetStatus: link.resetStatus,
        resetMemoryOnEngineReset: true,
        endpointConfig: config,
        fabricKind: fabricKind,
        addressWidth: memoryAddressWidth,
        dataWidth: memoryDataWidth,
        memoryOutstanding: dmaOutstanding,
        timeoutCycles: link.userClkHz ~/ 20,
        name: '${name}_dma',
      );
      addSubModule(dma);
      link.irqPending <= dma.irqPending;
    } else {
      link.irqPending <= _zero(8);
    }

    HarborPcieMemoryCompleter? completer;
    if (bar2Memory != null) {
      completer = HarborPcieMemoryCompleter(
        clk: link.userClk,
        reset: dataReset,
        maxPayload: link.maxPayload,
        rcb128: link.rcb128,
        completerId: link.completerId,
        rx: memRx!,
        tx: memTx!,
        endpointConfig: config,
        fabricKind: fabricKind,
        addressWidth: memoryAddressWidth,
        dataWidth: memoryDataWidth,
        memoryOffset: bar2Memory,
        name: '${name}_mem',
      );
      addSubModule(completer);
    }

    HarborPcieMemoryCompleter? regCompleter;
    if (bar4Memory != null) {
      regCompleter = HarborPcieMemoryCompleter(
        clk: link.userClk,
        reset: dataReset,
        maxPayload: link.maxPayload,
        rcb128: link.rcb128,
        completerId: link.completerId,
        rx: regRx!,
        tx: regTx!,
        endpointConfig: config,
        fabricKind: fabricKind,
        addressWidth: memoryAddressWidth,
        dataWidth: memoryDataWidth,
        memoryOffset: bar4Memory,
        barHitBit: 6,
        registerMode: true,
        name: '${name}_reg',
      );
      addSubModule(regCompleter);
    }

    final cplUnclaimed = Logic(name: '${name}_cpl_unclaimed', width: 16);
    final hostBridgeModule = hb == null
        ? null
        : _addHostBridge(
            hb,
            link: link,
            dataReset: dataReset,
            completer: completer,
            cplUnclaimed: cplUnclaimed,
            rx: hbRx!,
            tx: hbTx!,
            firstTag: hbFirstTag,
            memoryRanges: memoryRanges,
            fabricKind: fabricKind,
            addressWidth: memoryAddressWidth,
            dataWidth: memoryDataWidth,
            name: name,
          );
    link.irqRequest <= (hostBridgeModule?.output('irq_request') ?? _zero(8));

    final router = HarborPcieRouter(
      clk: link.userClk,
      reset: dataReset,
      width: 64,
      completerId: link.completerId,
      upstreamRx: link.rx,
      upstreamTx: link.tx,
      clients: [
        if (dma != null)
          HarborPcieRouterClient(
            name: 'dma',
            barMask: HarborPcieStream.userBar0,
            rx: dmaRx!,
            tx: dmaTx!,
            takesCompletions: true,
            completionTags: hb == null ? null : dma.completionTags,
          ),
        if (hostBridgeModule != null)
          HarborPcieRouterClient(
            name: 'hb',
            barMask: HarborPcieHostBridge.barMask,
            rx: hbRx!,
            tx: hbTx!,
            takesCompletions: true,
            completionTags: hostBridgeModule.completionTags,
          ),
        if (completer != null)
          HarborPcieRouterClient(
            name: 'mem',
            barMask: HarborPcieStream.userBar2,
            rx: memRx!,
            tx: memTx!,
          ),
        if (regCompleter != null)
          HarborPcieRouterClient(
            name: 'reg',
            barMask: HarborPcieStream.userBar4,
            rx: regRx!,
            tx: regTx!,
          ),
      ],
      name: '${name}_router',
    );
    cplUnclaimed <= router.cplUnclaimed;

    final crossingDebug = <String, Map<String, Logic>>{};
    for (final (master, deviceReset, outstanding, label, idWidth, ranges)
        in <(BridgeModule, Logic, int, String, int?, List<BusAddressRange>)>[
          if (dma != null)
            (
              dma,
              dataReset | dma.memoryReset,
              dmaOutstanding,
              'dma',
              null,
              memoryRanges,
            ),
          if (completer != null)
            (
              completer,
              dataReset,
              completer.memoryConfig.outstanding,
              'mem',
              completer.memoryConfig.idWidth,
              memoryRanges,
            ),
          if (regCompleter != null)
            (
              regCompleter,
              dataReset,
              regCompleter.memoryConfig.outstanding,
              'reg',
              regCompleter.memoryConfig.idWidth,
              [BusAddressRange(bar4Memory!, config.bar4Bytes)],
            ),
        ]) {
      final crossing = addMaster(
        HarborPcieMemoryCrossing(
          deviceClk: link.userClk,
          deviceReset: deviceReset,
          fabricKind: fabricKind,
          addressWidth: memoryAddressWidth,
          dataWidth: memoryDataWidth,
          outstanding: outstanding,
          idWidth: idWidth,
          name: '${name}_${label}_cdc',
        ),
        busInterfaceName: 'memory',
        memory: true,
        outstanding: outstanding,
        targetRanges: ranges,
        burstRanges: ranges,
        channel: name,
        reachTargetsOnly: true,
      );
      connectInterfaces(
        master.interface('memory'),
        crossing.interface('device'),
      );
      for (final o in const [
        'dropped',
        'recover',
        'recover_timeouts',
        'giveup_held',
      ]) {
        final port = crossing.output('debug_$o');
        (crossingDebug[label] ??= {})[o] = port;
        if (exposeDebugPins && (label == 'dma' || label == 'mem')) {
          addOutput('${name}_${label}_debug_$o', width: port.width) <= port;
        }
      }
    }
    Logic debugWord(String label) {
      final d = crossingDebug[label];
      if (d == null) return _zero(32);
      return _word([
        d['dropped']!,
        d['recover_timeouts']!,
        d['recover']!,
        d['giveup_held']!,
      ]);
    }

    final words = [
      ...link.diagnostics,
      dma?.debug ?? _zero(32),
      completer == null
          ? _zero(32)
          : _word([completer.writeErrors, completer.timeoutErrors]),
    ];
    final trailingWords = [
      if (hostBridgeModule != null || completer != null) ...[
        hostBridgeModule == null
            ? _zero(32)
            : _word([
                hostBridgeModule.output('fwd_dropped_range'),
                hostBridgeModule.output('fwd_forced'),
              ]),
        _word([
          hostBridgeModule?.output('fwd_waiting') ?? Const(0),
          completer?.memoryWedged ?? Const(0),
          _zero(14),
          completer?.writeFullStalls ?? _zero(16),
        ]),
      ],
    ];
    final caps =
        (link.gtx ? 1 : 0) |
        (link.gen2 ? 2 : 0) |
        (dma != null ? 4 : 0) |
        (completer != null ? 8 : 0) |
        ((config.msiVectors.bitLength - 1) << 4) |
        ((link.userClkHz ~/ 1000000) << 8) |
        (1 << 16);
    final status = addPeripheral(
      HarborPcieStatus(
        baseAddress: baseAddress,
        userClk: link.userClk,
        words: words,
        fabricWords: [debugWord('dma'), debugWord('mem')],
        trailingWords: trailingWords,
        wideWord: link.wideDiagnostic,
        caps: caps,
        fabricKind: fabricKind,
        busDataWidth: memoryDataWidth,
        name: name,
        dtProperties: {
          'max-link-speed': link.gen2 ? 2 : 1,
          'num-lanes': 1,
          'harbor,msi-vectors': config.msiVectors,
          if (dma != null) 'harbor,dma': true,
          if (completer != null) 'harbor,bar2-bytes': config.bar2Bytes,
        },
      ),
    );
    return HarborPcieBlock(
      endpoint: endpoint,
      router: router,
      dma: dma,
      completer: completer,
      status: status,
      dataReset: dataReset,
      crossingDebug: crossingDebug,
      hostBridge: hostBridgeModule,
    );
  }

  // The IMSIC that takes the MSI forwards of the host bridge.
  HarborImsic _msiTarget() {
    final imsics = peripherals.whereType<HarborImsic>().toList();
    if (imsics.length != 1) {
      throw StateError(
        'a PCIe host bridge needs one HarborImsic in the SoC as its MSI '
        'target, and the SoC has ${imsics.length}. Add it with addImsic '
        'before the host bridge.',
      );
    }
    final routing = HarborInterruptRouting.forSoC(this);
    if (routing?.aplic == null ||
        routing?.imsic == null ||
        !routing!.aplic!.hasSupervisor) {
      throw StateError(
        'a PCIe host bridge needs AIA interrupt routing: a HarborAplic in MSI '
        'delivery mode with a supervisor domain on the HarborImsic, and no '
        'HarborPlic. Give the APLIC HarborAplicMsiConfig.forImsic and add it '
        'before the host bridge.',
      );
    }
    return imsics.single;
  }

  // Adds the host bridge on the user clock. It takes its clock from the link
  // and crosses its SoC ports to the fabric clock.
  HarborPcieHostBridge _addHostBridge(
    HarborPcieHostBridgeOptions options, {
    required HarborPcieLink link,
    required Logic dataReset,
    required HarborPcieMemoryCompleter? completer,
    required Logic cplUnclaimed,
    required HarborPcieStream rx,
    required HarborPcieStream tx,
    required int firstTag,
    required List<BusAddressRange> memoryRanges,
    required HarborFabricKind fabricKind,
    required int addressWidth,
    required int dataWidth,
    required String name,
  }) {
    final inboundBase = completer?.memoryOffset ?? 0;
    final dramBytes = completer == null
        ? 0
        : min(
            link.config.bar2Bytes,
            memoryRanges
                    .firstWhere(
                      (r) => r.start <= inboundBase && inboundBase < r.end,
                    )
                    .end -
                inboundBase,
          );
    final bridge = HarborPcieHostBridge(
      clk: link.userClk,
      reset: dataReset,
      completerId: link.completerId,
      maxPayload: link.maxPayload,
      maxReadRequest: link.maxReadRequest,
      busMasterEnable: link.busMasterEnable,
      cplUnclaimed: cplUnclaimed,
      rx: rx,
      tx: tx,
      clockHz: link.userClkHz,
      fabricKind: fabricKind,
      addressWidth: addressWidth,
      dataWidth: dataWidth,
      memBytes: options.memBytes,
      prefBytes: options.prefBytes,
      subWindows: options.subWindows,
      readTags: options.readTags,
      firstTag: firstTag,
      inboundBase: inboundBase,
      dramBytes: dramBytes,
      forwardDepth: options.forwardDepth,
      msiTarget: _msiTarget(),
      statusBase: options.statusBase,
      barAccepted: completer?.writesAccepted,
      barRetired: completer?.writesRetired,
      barWedged: completer?.memoryWedged,
      barWriteFullStalls: completer?.writeFullStalls,
      ecamBase: options.ecamBase,
      memBase: options.memBase,
      prefBase: options.prefBase,
      ownClock: true,
      acpi: options.acpiTables,
      crossFabricClock: true,
      name: '${name}_host_bridge',
    );
    addPeripheral(bridge);
    addMaster(bridge, busInterfaceName: 'forward');
    return bridge;
  }
}
