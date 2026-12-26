import 'dart:math';

import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../../bus/bus.dart';
import '../../bus/bus_master_port.dart';
import '../../bus/bus_slave_port.dart';
import '../../bus/port/memory_port.dart';
import '../../bus/port/memory_waist.dart';
import '../../bus/port/reg_fifo.dart';
import '../../soc/acpi.dart';
import '../../soc/device_tree.dart';
import '../imsic.dart';
import 'pcie_bank_ram.dart';
import 'pcie_stream.dart';

/// The SoC side of a host to host PCIe bridge: outbound memory windows and
/// the BAR4 register page.
///
/// The bridge is a `HarborPcieRouter` client with [barMask] and
/// [completionTags]. The host programs it through BAR4.
///
/// The MEM window and the PREF window are memory slave ports. Their offsets
/// make one offset space, with PREF after MEM. Each of the [subWindows]
/// sub-windows maps a range of that space to a host address. OFFSET, SIZE
/// and HOST have their low 12 bits at 0, so a sub-window is a set of whole
/// 4 KiB pages and host 4 KiB boundaries are the same as offset 4 KiB
/// boundaries. The lowest enabled sub-window that holds the start of an
/// access is used.
///
/// In direct mode, a read burst becomes memory reads and a write burst
/// becomes memory writes at HOST plus the offset in the sub-window. A memory
/// read stays in one aligned block of the max read request size, and a
/// memory write in one aligned block of the max payload size. A host address
/// at or above 4 GiB gets a 4 DW header. A write keeps the byte enables of
/// its beats. When the enables of a block do not fit one memory write, each
/// DW with enables goes in a memory write of its own. A write response goes
/// out only after the last memory write of the burst has left `tx`.
///
/// Reads use [readTags] tags with a reorder buffer, and the read data goes
/// back in request order. A tag that times out gives an error at once and
/// then stays out of use until a completion that ends its read comes, or
/// for 8 more OUT_TIMEOUT periods.
///
/// The ECAM window is a third slave port of 1 MiB with bus 0, 32 devices and
/// 8 functions. A trapped sub-window and the ECAM window go through the host
/// mailbox. Each access writes a 32 byte record to a ring in host memory and
/// sends the host MSI vector of MBOX_CTRL. A config read, a config write and
/// a trapped read wait for the host to write MBOX_ANSWER with the sequence
/// number of the record. A trapped write is posted, and its fabric response
/// goes out when the record has left `tx`. One access at a time uses the
/// mailbox, and the other accesses wait on the fabric. A trapped access is a
/// single beat of 1 to 8 bytes in one 8 byte slot. Any other shape gets a
/// fabric error with OUT_STATUS bit 6, because a host register read can have
/// side effects and a split access would change how many register accesses
/// the host sees.
///
/// These accesses get a fabric error and send no packet: no enabled
/// sub-window, a FIXED burst of more than one beat, a
/// bad WRAP burst, a burst across 4 KiB, a write burst of beats narrower
/// than a DW, and bus master enable off. A completion timeout, UR, CA or
/// poisoned data also gives a fabric error. Each error sets a bit in
/// OUT_STATUS and adds one to OUT_ERR_COUNT.
///
/// A stalled mailbox access also holds the MEM and PREF direct accesses behind
/// it for up to MBOX_TIMEOUT. A Wishbone read gives no byte enables to the
/// bridge, so a trapped or ECAM read on Wishbone always asks for the whole bus
/// word, 4 or 8 bytes. A Wishbone bridge with a 128 bit data width does not
/// build.
///
/// The host MSI is a request on the 8 bit `irq_request` output, one cycle for
/// each record. A vector at or above the granted MSI count goes out as
/// vector 0.
///
/// A BAR4 read of up to 2 DWs gets data. A longer read gets status CA, and
/// other non-posted requests get status UR.
///
/// The MSI forward turns a host write into a fabric write, so the host
/// server can send a device MSI to a supervisor file of [msiTarget]. The host
/// writes MSI_ADDR_LO, MSI_ADDR_HI and then MSI_DATA at BAR4 0x800, 0x804 and
/// 0x808. The MSI_DATA write fires the forward, if one of its byte enables is
/// set. These three registers are shared, so the host server fires with one
/// 12 byte write at 0x800, or serializes the three writes of each forward. A
/// fire adds the address, the data and the `bar_accepted` count of that cycle
/// to a queue of [forwardDepth] entries. The head of the queue goes out as a
/// 32 bit write on the `forward` master port when `bar_retired` has reached
/// the count of its entry, or when `bar_accepted` equals `bar_retired`. So a
/// forward passes no earlier BAR2 write, and later writes do not delay it.
/// Tie `bar_accepted` and `bar_retired` to 0 when there is no completer. A
/// fire never stalls RX. A fire that finds the queue full, or an address that
/// is not 4 byte aligned, does not fit the fabric address width or is outside
/// [forwardRanges], is dropped and counted. The head decision is a flop, so a
/// forward goes out one cycle after its count is reached. MSI_STATUS at 0x80C
/// is read only:
/// bit 0 is set while a forward waits, and bits 15:8 are the queue fill. The
/// other BAR4 offsets from 0x800 to 0xFFF read 0.
///
/// A CPU read does not end before the BAR2 writes that came before its
/// completion or its MBOX_ANSWER. When the completion or the MBOX_ANSWER
/// comes, the bridge keeps the `bar_accepted` count. The read data goes to
/// the fabric when `bar_retired` reaches that count, or when `bar_accepted`
/// equals `bar_retired`. A config write that ends with MBOX_ANSWER waits in
/// the same way. RX does not stop while a read waits. A flop keeps the
/// release, so a read goes out one cycle after its count is reached. When
/// no BAR2 write is in flight, the read does not wait. A BAR2 write that the
/// completer ends by timeout or error counts as retired, so a read can end
/// before a write that never lands. On Wishbone, a master that keeps the
/// grant of the completer must not read the windows, because the read and
/// the BAR2 writes then wait for each other until the completer timeout.
///
/// With [statusBase], the bridge has a 4 KiB `status` slave page for the SoC.
/// The counts have 16 bits and saturate:
/// - 0x000 HOST_STATUS: bit 0 host ready, which is the mailbox enable with a
///   ring size above 0, and bit 1 mailbox busy.
/// - 0x004: copy of MBOX_TIMEOUT.
/// - 0x010: forwards dropped on a full queue.
/// - 0x014: forwards dropped for the address.
/// - 0x018: forwards that ended with a fabric error.
/// - 0x01C: forwards that went out because `bar_accepted` equaled
///   `bar_retired` before their count was reached.
/// - 0x020: bit 0 is the completer wedged input `bar_wedged`.
/// - 0x024: the `bar_write_full_stalls` input.
///
/// All other offsets read 0, and writes have no effect. The page has the
/// device tree node `harbor,pcie-host-bridge-status`. The outputs
/// `fwd_dropped_full`, `fwd_dropped_range`, `fwd_error`, `fwd_forced` and
/// `fwd_waiting` carry the same values. The `bar_*` signals are in the bridge
/// `clk` domain.
class HarborPcieHostBridge extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborAcpiTableProvider,
        HarborSecondarySlaveProvider,
        HarborNarrowSlaveOk,
        HarborOwnClockModule {
  /// Value of the ID register, "HPHB".
  static const identifier = 0x48504842;

  /// Value of the VERSION register.
  static const version = 2;

  /// The router `barMask` of the bridge.
  static const barMask = HarborPcieStream.userBar4;

  static const registerId = 0x000;
  static const registerVersion = 0x004;
  static const registerCaps = 0x008;
  static const registerInbBaseLow = 0x010;
  static const registerInbBaseHigh = 0x014;
  static const registerInbSizeLow = 0x018;
  static const registerInbSizeHigh = 0x01c;
  static const registerMemSize = 0x020;
  static const registerPrefSizeLow = 0x024;
  static const registerPrefSizeHigh = 0x028;

  /// Completions in the bridge tag range that match no waiting read or do
  /// not fit it, 16 bits, saturating, read only.
  static const registerCplDropped = 0x02c;
  static const registerOutStatus = 0x030;
  static const registerOutErrCount = 0x034;
  static const registerOutTimeout = 0x038;

  /// The router `cpl_unclaimed` count, read only.
  static const registerCplUnclaimed = 0x03c;
  static const registerMboxRingLow = 0x040;
  static const registerMboxRingHigh = 0x044;
  static const registerMboxRingSize = 0x048;
  static const registerMboxProd = 0x04c;
  static const registerMboxCons = 0x050;
  static const registerMboxCtrl = 0x054;
  static const registerMboxAnswerLow = 0x058;
  static const registerMboxAnswerHigh = 0x05c;
  static const registerMboxAnswer = 0x060;
  static const registerMboxStatus = 0x064;
  static const registerMboxTimeout = 0x068;

  /// The MSI forward registers. A write to MSI_DATA fires the forward.
  static const registerMsiAddrLow = 0x800;
  static const registerMsiAddrHigh = 0x804;
  static const registerMsiData = 0x808;
  static const registerMsiStatus = 0x80c;

  /// The offsets of the `status` page.
  static const statusHost = 0x000;
  static const statusMboxTimeout = 0x004;
  static const statusDroppedFull = 0x010;
  static const statusDroppedRange = 0x014;
  static const statusForwardError = 0x018;
  static const statusForced = 0x01c;
  static const statusWedged = 0x020;
  static const statusWriteFullStalls = 0x024;

  static const ctrlEnable = 1 << 0;
  static const ctrlReset = 1 << 1;

  static const mboxStatusTimeout = 1 << 0;
  static const mboxStatusStale = 1 << 1;
  static const mboxStatusBusy = 1 << 2;

  static const kindConfigRead = 0;
  static const kindConfigWrite = 1;
  static const kindMmioRead = 2;
  static const kindMmioWrite = 3;

  /// Bytes in a mailbox record.
  static const recordBytes = 32;

  /// Version in DW0 of a record.
  static const recordVersion = 1;

  /// Reset value of MBOX_TIMEOUT in microseconds.
  static const mboxTimeoutReset = 200000;

  /// Size of the ECAM window in bytes.
  static const ecamBytes = 1 << 20;

  /// Sub-window `n` starts at this offset plus [subWindowStride] times `n`.
  static const registerSubWindow = 0x100;
  static const subWindowStride = 0x20;
  static const subOffsetLow = 0x00;
  static const subOffsetHigh = 0x04;
  static const subSizeLow = 0x08;
  static const subSizeHigh = 0x0c;
  static const subHostLow = 0x10;
  static const subHostHigh = 0x14;
  static const subMode = 0x18;

  static const modeTrapped = 1 << 0;
  static const modeEnable = 1 << 31;

  static const statusTimeout = 1 << 0;
  static const statusUnsupported = 1 << 1;
  static const statusAbort = 1 << 2;
  static const statusPoisoned = 1 << 3;
  static const statusBusMasterOff = 1 << 4;
  static const statusNoWindow = 1 << 5;
  static const statusBadShape = 1 << 6;

  /// Reset value of OUT_TIMEOUT in microseconds.
  static const outTimeoutReset = 50000;

  /// Longest BAR4 read that gets data, in DWs.
  static const maxRegisterReadDw = 2;

  /// Stream width in bits, 64 or 128.
  final int width;

  /// Fabric kind of the window ports.
  final HarborFabricKind fabricKind;

  /// Fabric data width in bits, 32, 64 or 128.
  final int dataWidth;

  /// Request ID width of the window ports.
  final int idWidth;

  /// MEM window size in bytes, a power of two.
  final int memBytes;

  /// PREF window size in bytes, a power of two, or 0 for no PREF window.
  final int prefBytes;

  /// Clock frequency in Hz. OUT_TIMEOUT counts microseconds of this clock.
  final int clockHz;

  /// Number of sub-windows, 1 to 8.
  final int subWindows;

  /// Host reads in flight, 1 to 16.
  final int readTags;

  /// Tag of read slot 0. Slot `i` uses tag `firstTag + i`. The card has no
  /// extended tags, so `firstTag + readTags` is at most 32.
  final int firstTag;

  /// Largest memory read, and the reorder buffer size of each tag.
  final int maxReadRequestBytes;

  /// Largest memory write payload, and the write buffer size.
  final int maxPayloadBytes;

  /// River address at BAR2 offset 0, for INB_BASE.
  final int inboundBase;

  /// DRAM size in bytes, for INB_SIZE. 0 when the card has no inbound BAR2.
  final int dramBytes;

  /// See [HarborMemorySlavePort.create]. It applies to the PREF port. The
  /// MEM port reads one beat at a time.
  final int wishboneBurstBeats;

  /// Entries of the MSI forward queue, 1 to 255, or 0 for no MSI forward. The
  /// bridge then has no `forward` port, and BAR4 0x800 to 0xFFF reads 0.
  final int forwardDepth;

  /// The addresses that an MSI forward may write. A bridge with an MSI
  /// forward needs them, from this or from [msiTarget]. Each range must end
  /// at or below `2^addressWidth`, or `2^32` with no address width. With
  /// [msiTarget], this is the span of its supervisor files.
  final List<BusAddressRange>? forwardRanges;

  /// The IMSIC that takes the forwards, or null. It gives [forwardRanges]
  /// and the `msi-parent` of the node.
  final HarborImsic? msiTarget;

  /// Address of the 4 KiB `status` page in the SoC memory map, or null for no
  /// page.
  final int? statusBase;

  /// Address width of the window ports, or null for the width of each window
  /// size. The ports use only the low bits of an address that hold the offset
  /// in the window, so a window must lie at an address of its own size.
  final int? addressWidth;

  /// Address of the ECAM window in the SoC memory map.
  final int ecamBase;

  /// Address of the MEM window in the SoC memory map.
  final int memBase;

  /// Address of the PREF window in the SoC memory map.
  final int prefBase;

  /// True when the builder drives `clk` and `reset`. See
  /// [HarborOwnClockModule].
  @override
  final bool ownClock;

  /// True when the bridge has ACPI tables.
  final bool acpi;

  /// The MEM window port.
  late final HarborMemorySlavePort mem;

  /// The PREF window port, or null when [prefBytes] is 0.
  late final HarborMemorySlavePort? pref;

  /// The ECAM window port. It is the `bus` interface of the module, so the
  /// SoC maps it as the main port, and [mem] and [pref] as second ports.
  late final HarborMemorySlavePort ecam;

  /// The router completion tags of the bridge.
  ({int first, int count}) get completionTags =>
      (first: firstTag, count: readTags);

  /// The CAPS register value.
  int get caps =>
      readTags |
      subWindows << 16 |
      1 << 20 |
      (forwardDepth > 0 ? 1 : 0) << 21 |
      (dramBytes > 0 ? 1 : 0) << 22;

  /// The OUT_STATUS bits.
  Logic get outStatus => output('out_status');

  /// The CPL_DROPPED value.
  Logic get cplDropped => output('cpl_dropped');

  /// The OUT_ERR_COUNT value.
  Logic get outErrCount => output('out_err_count');

  /// Bits of the offset space.
  int get spaceBits => (memBytes + prefBytes - 1).bitLength;

  /// Requests a window port can have in flight.
  int get outstanding => max(2, readTags);

  BusAddressRange get _memRange => BusAddressRange(memBase, memBytes);
  BusAddressRange get _prefRange => BusAddressRange(prefBase, prefBytes);

  @override
  List<({String busInterfaceName, BusAddressRange range})>
  get secondarySlaves => [
    (busInterfaceName: 'mem', range: _memRange),
    if (prefBytes != 0) (busInterfaceName: 'pref', range: _prefRange),
    if (statusBase != null)
      (busInterfaceName: 'status', range: BusAddressRange(statusBase!, 0x1000)),
  ];

  // The PCI address of a window is its CPU address. A memory space code of
  // 32 bits is for a window that ends below 4 GiB.
  static const _pciMem32 = 0x02000000;
  static const _pciMem64 = 0x03000000;
  static const _pciPref64 = 0x43000000;

  HarborDeviceTreePciRange _pciRange(int flags, BusAddressRange r) =>
      HarborDeviceTreePciRange(
        flags: flags,
        pciAddress: r.start,
        cpuAddress: r.start,
        size: r.size,
      );

  /// The label of the node of the status page.
  String get statusLabel => harborDeviceTreeLabel('${name}_status');

  @override
  List<HarborDeviceTreeNode> get extraDtNodes => [
    if (statusBase case final b?)
      HarborDeviceTreeNode(
        compatible: const ['harbor,pcie-host-bridge-status'],
        name: 'bridge-status',
        label: statusLabel,
        reg: BusAddressRange(b, 0x1000),
      ),
  ];

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: const ['pci-host-ecam-generic'],
    name: 'pci',
    reg: BusAddressRange(ecamBase, ecamBytes),
    properties: {
      'device_type': 'pci',
      '#address-cells': 3,
      '#size-cells': 2,
      'bus-range': const HarborDeviceTreeCells([0, 0]),
      'ranges': HarborDeviceTreePciRanges([
        _pciRange(
          _memRange.end <= 0x100000000 ? _pciMem32 : _pciMem64,
          _memRange,
        ),
        if (prefBytes != 0) _pciRange(_pciPref64, _prefRange),
      ]),
      if (dramBytes > 0)
        'dma-ranges': HarborDeviceTreePciRanges([
          _pciRange(_pciPref64, BusAddressRange(inboundBase, dramBytes)),
        ]),
      if (msiTarget case final t?)
        'msi-parent': HarborDeviceTreeRef(t.dtNode.label!),
    },
  );

  @override
  HarborAcpiDevice? get acpiDevice => acpi
      ? HarborAcpiDevice(
          hid: 'PNP0A08',
          cid: const ['PNP0A03'],
          name: 'PCI0',
          pci: HarborAcpiPciHost(
            windows: [
              HarborAcpiPciWindow(_memRange),
              if (prefBytes != 0)
                HarborAcpiPciWindow(_prefRange, prefetchable: true),
            ],
          ),
        )
      : null;

  @override
  List<HarborAcpiTable> acpiDataTables({
    required String oemId,
    required String oemTableId,
  }) => [
    if (acpi)
      harborAcpiMcfg(
        oemId: oemId,
        oemTableId: oemTableId,
        regions: [HarborAcpiMcfgRegion(base: ecamBase)],
      ),
  ];

  HarborPcieHostBridge({
    required Logic clk,
    required Logic reset,
    required Logic completerId,
    required Logic maxPayload,
    required Logic maxReadRequest,
    required Logic busMasterEnable,
    required Logic cplUnclaimed,
    required HarborPcieStream rx,
    required HarborPcieStream tx,
    required this.clockHz,
    this.fabricKind = HarborFabricKind.axi4,
    this.dataWidth = 64,
    this.idWidth = 4,
    this.memBytes = 256 << 20,
    this.prefBytes = 1 << 30,
    this.subWindows = 8,
    this.readTags = 4,
    this.firstTag = 28,
    this.maxReadRequestBytes = 512,
    this.maxPayloadBytes = 256,
    this.inboundBase = 0,
    this.dramBytes = 0,
    this.wishboneBurstBeats = 8,
    this.forwardDepth = 8,
    List<BusAddressRange>? forwardRanges,
    this.msiTarget,
    this.statusBase,
    Logic? barAccepted,
    Logic? barRetired,
    Logic? barWedged,
    Logic? barWriteFullStalls,
    this.addressWidth,
    this.ecamBase = 0,
    this.memBase = 0,
    this.prefBase = 0,
    this.ownClock = false,
    this.acpi = false,
    bool crossFabricClock = false,
    String? name,
  }) : width = rx.width,
       forwardRanges = _ranges(msiTarget, forwardRanges),
       super(
         'HarborPcieHostBridge_W${rx.width}_D${dataWidth}_I${idWidth}_'
         '${fabricKind.name}_M${_log2(memBytes)}_P${_log2(prefBytes)}'
         '_S${subWindows}_T${readTags}_F${firstTag < 0 ? 'n${-firstTag}' : firstTag}_R${maxReadRequestBytes}'
         '_L${maxPayloadBytes}_C$clockHz'
         '_B${inboundBase.toRadixString(16)}_${dramBytes.toRadixString(16)}'
         '${_checkDepth(forwardDepth) == 0 ? '' : '_Q$forwardDepth'}'
         '${[for (final r in _ranges(msiTarget, forwardRanges) ?? const <BusAddressRange>[]) '_N${r.start.toRadixString(16)}_${r.size.toRadixString(16)}'].join()}'
         '${statusBase == null ? '' : '_H'}'
         '${addressWidth == null ? '' : '_A$addressWidth'}'
         '${crossFabricClock ? '_X' : ''}',
         name: name ?? 'pcie_host_bridge',
       ) {
    _validate(tx);
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    completerId = addInput('completer_id', completerId, width: 16);
    maxPayload = addInput('max_payload', maxPayload, width: 3);
    maxReadRequest = addInput('max_read_request', maxReadRequest, width: 3);
    busMasterEnable = addInput('bus_master_enable', busMasterEnable);
    cplUnclaimed = addInput('cpl_unclaimed', cplUnclaimed, width: 16);
    final accepted = addInput(
      'bar_accepted',
      barAccepted ?? Const(0, width: 16),
      width: 16,
    );
    final retired = addInput(
      'bar_retired',
      barRetired ?? Const(0, width: 16),
      width: 16,
    );
    final wedged = addInput('bar_wedged', barWedged ?? Const(0));
    final writeFullStalls = addInput(
      'bar_write_full_stalls',
      barWriteFullStalls ?? Const(0, width: 16),
      width: 16,
    );

    final fabricClock = BusSlavePort.fabricClockInputs(
      this,
      cross: crossFabricClock,
    );
    HarborMemorySlavePort port(String n, int bytes) =>
        HarborMemorySlavePort.create(
          module: this,
          name: n,
          kind: fabricKind,
          config: HarborMemoryWaistConfig(
            addressWidth: addressWidth ?? _log2(bytes),
            dataWidth: dataWidth,
            idWidth: idWidth,
            outstanding: outstanding,
          ),
          clk: clk,
          reset: reset,
          wishboneBurstBeats: n == 'pref' ? wishboneBurstBeats : 1,
          fabricClock: fabricClock,
        );
    mem = port('mem', memBytes);
    pref = prefBytes == 0 ? null : port('pref', prefBytes);
    ecam = port('bus', ecamBytes);
    final statusPort = statusBase == null
        ? null
        : BusSlavePort.create(
            module: this,
            name: 'status',
            kind: fabricKind,
            addressWidth: 12,
            dataWidth: 32,
            clk: clk,
            reset: reset,
            fabricClock: fabricClock,
          );
    final forwardPort = forwardDepth == 0
        ? null
        : BusMasterPort.create(
            module: this,
            name: 'forward',
            kind: fabricKind,
            addressWidth: addressWidth ?? 32,
            dataWidth: dataWidth,
            clk: clk,
            reset: reset,
            useErr: true,
            fabricClock: fabricClock,
          );
    final core = [mem.reset, ?pref?.reset, ecam.reset].reduce((a, b) => a | b);

    // A register stage on RX keeps the decode away from the router.
    final rxIn = HarborPcieStream.addSink(this, rx);
    final rxs = HarborPcieStream(width: width, name: 'rx_reg');
    HarborPcieStreamRegister(
      clk: clk,
      reset: core,
      upstream: rxIn,
      downstream: rxs,
      name: 'rx_register',
    );
    // User bit 0 marks the last beat of an outbound request. It does not go
    // out.
    final txOut = HarborPcieStream.addSource(this, tx);
    final txi = HarborPcieStream(width: width, name: 'tx_int');
    final txr = HarborPcieStream(width: width, name: 'tx_reg');
    HarborPcieStreamRegister(
      clk: clk,
      reset: core,
      upstream: txi,
      downstream: txr,
      name: 'tx_register',
    );
    txOut.valid <= txr.valid;
    txOut.data <= txr.data;
    txOut.keep <= txr.keep;
    txOut.last <= txr.last;
    txOut.user <= Const(0, width: HarborPcieStream.userWidth);
    txr.ready <= txOut.ready;

    _build(
      clk,
      core,
      completerId,
      maxPayload,
      maxReadRequest,
      busMasterEnable,
      cplUnclaimed,
      rxs,
      txi,
      txr,
      statusPort,
      forwardPort,
      accepted,
      retired,
      wedged,
      writeFullStalls,
    );
  }

  static int _checkDepth(int depth) {
    if (depth < 0 || depth > 255) {
      throw RangeError.range(depth, 0, 255, 'forwardDepth');
    }
    return depth;
  }

  static List<BusAddressRange>? _ranges(
    HarborImsic? target,
    List<BusAddressRange>? ranges,
  ) {
    if (target != null && ranges != null) {
      throw ArgumentError.value(
        ranges,
        'forwardRanges',
        'the ranges come from msiTarget, give one of them',
      );
    }
    return target == null ? ranges : [target.sRange];
  }

  static int _log2(int v) => v <= 0 ? 0 : v.bitLength - 1;
  static bool _pow2(int v) => v > 0 && v & (v - 1) == 0;

  void _validate(HarborPcieStream tx) {
    if (width != 64 && width != 128) {
      throw ArgumentError.value(width, 'width', 'must be 64 or 128');
    }
    if (tx.width != width) {
      throw ArgumentError('tx width ${tx.width} differs from rx width $width');
    }
    if (![32, 64, 128].contains(dataWidth)) {
      throw ArgumentError.value(dataWidth, 'dataWidth', 'must be 32/64/128');
    }
    if (idWidth < 1) throw RangeError.value(idWidth, 'idWidth', 'must be >= 1');
    if (fabricKind == HarborFabricKind.wishbone && dataWidth == 128) {
      throw ArgumentError.value(
        dataWidth,
        'dataWidth',
        'a Wishbone bridge needs 32 or 64: a 128 bit word is wider than the 8 '
            'byte slot of a trapped or ECAM access',
      );
    }
    if (!_pow2(memBytes) || memBytes < 0x10000 || memBytes > 1 << 31) {
      throw ArgumentError.value(
        memBytes,
        'memBytes',
        'power of two from 64 KiB to 2 GiB',
      );
    }
    if (prefBytes != 0 && (!_pow2(prefBytes) || prefBytes < 0x1000)) {
      throw ArgumentError.value(
        prefBytes,
        'prefBytes',
        '0 or a power of two of at least 4 KiB',
      );
    }
    if (spaceBits > 52) {
      throw ArgumentError('the offset space is larger than 2^52 bytes');
    }
    if (addressWidth case final w?
        when w < max(_log2(memBytes), _log2(prefBytes))) {
      throw ArgumentError.value(
        w,
        'addressWidth',
        'a window needs more address bits',
      );
    }
    if (subWindows < 1 || subWindows > 8) {
      throw RangeError.range(subWindows, 1, 8, 'subWindows');
    }
    if (readTags < 1 || readTags > 16) {
      throw RangeError.range(readTags, 1, 16, 'readTags');
    }
    if (firstTag < 0 || firstTag + readTags > 32) {
      throw RangeError.range(firstTag, 0, 32 - readTags, 'firstTag');
    }
    if (!_pow2(maxReadRequestBytes) ||
        maxReadRequestBytes < 128 ||
        maxReadRequestBytes > 4096) {
      throw ArgumentError.value(
        maxReadRequestBytes,
        'maxReadRequestBytes',
        'power of two from 128 to 4096',
      );
    }
    if (!_pow2(maxPayloadBytes) ||
        maxPayloadBytes < 128 ||
        maxPayloadBytes > 1024) {
      throw ArgumentError.value(
        maxPayloadBytes,
        'maxPayloadBytes',
        'power of two from 128 to 1024',
      );
    }
    if (clockHz < 1000000) {
      throw RangeError.value(clockHz, 'clockHz', 'must be >= 1 MHz');
    }
    if (forwardDepth < 0 || forwardDepth > 255) {
      throw RangeError.range(forwardDepth, 0, 255, 'forwardDepth');
    }
    if (forwardDepth > 0 && forwardRanges == null) {
      throw ArgumentError.value(
        forwardRanges,
        'forwardRanges',
        'is necessary with an MSI forward, give it or msiTarget',
      );
    }
    final aw = addressWidth ?? 32;
    for (final r in forwardRanges ?? const <BusAddressRange>[]) {
      final end = r.start + r.size;
      if (r.start < 0 || r.size <= 0 || end <= r.start || end > 1 << 62) {
        throw ArgumentError.value(r, 'forwardRanges', 'not a valid range');
      }
      if (aw < 64 && end > 1 << aw) {
        throw ArgumentError.value(
          r,
          'forwardRanges',
          'the range does not fit the $aw bit forward address',
        );
      }
    }
    if (statusBase case final b? when b < 0 || b & 0xfff != 0) {
      throw ArgumentError.value(b, 'statusBase', 'a 4 KiB aligned address');
    }
    if (inboundBase < 0 || dramBytes < 0) {
      throw ArgumentError('inbound base and size must not be negative');
    }
  }

  static Logic _c(int v, int w) => Const(v, width: w);

  static Logic _or(Iterable<Logic> xs) =>
      xs.isEmpty ? Const(0) : xs.reduce((a, b) => a | b);

  static Logic _min(Logic a, Logic b) => mux(a.lt(b), a, b);

  /// The value of [values] whose bit in [select] is set. One bit at most.
  static Logic _pick(List<Logic> select, List<Logic> values) => [
    for (var i = 0; i < values.length; i++)
      select[i].replicate(values[i].width) & values[i],
  ].reduce((a, b) => a | b);

  /// [v] cut or zero extended to [w] bits.
  static Logic _fit(Logic v, int w) =>
      v.width >= w ? v.getRange(0, w) : v.zeroExtend(w);

  /// The end of the aligned block of `128 << code` bytes that holds [cur].
  static Logic _blockEnd(Logic cur, Logic code, int maxCode) {
    Logic mask = _c(127, 13);
    for (var c = 1; c <= maxCode; c++) {
      mask = mux(code.eq(c), _c((128 << c) - 1, 13), mask);
    }
    return (cur | mask) + 1;
  }

  static Logic _contHigh(Logic be) =>
      be.eq(0x8) | be.eq(0xc) | be.eq(0xe) | be.eq(0xf);

  static Logic _contLow(Logic be) =>
      be.eq(0x1) | be.eq(0x3) | be.eq(0x7) | be.eq(0xf);

  static Logic _firstSet(Logic be) => mux(
    be[0],
    _c(0, 2),
    mux(be[1], _c(1, 2), mux(be[2], _c(2, 2), mux(be[3], _c(3, 2), _c(0, 2)))),
  );

  static Logic _lastTrim(Logic be) => mux(
    be[3],
    _c(0, 2),
    mux(be[2], _c(1, 2), mux(be[1], _c(2, 2), mux(be[0], _c(3, 2), _c(0, 2)))),
  );

  static int _pow2Ceil(int v) {
    var p = 2;
    while (p < v) {
      p <<= 1;
    }
    return p;
  }

  /// Index width of a [HarborPcieWindowBuffer] of [entries] in [banks].
  static int _bufferIndexWidth(int entries, int banks) =>
      _log2(banks * _pow2Ceil((entries + banks - 1) ~/ banks));

  void _build(
    Logic clk,
    Logic reset,
    Logic completerId,
    Logic maxPayload,
    Logic maxReadRequest,
    Logic bme,
    Logic cplUnclaimed,
    HarborPcieStream rxs,
    HarborPcieStream txi,
    HarborPcieStream txr,
    BusSlavePort? statusPort,
    BusMasterPort? forwardPort,
    Logic accepted,
    Logic retired,
    Logic wedged,
    Logic writeFullStalls,
  ) {
    final n = width ~/ 32;
    final bw = dataWidth ~/ 32;
    final busBytes = dataWidth ~/ 8;
    final busLog = _log2(busBytes);
    final banks = max(2, max(n, bw));
    final sb = spaceBits;
    final ow = sb - 12;
    final slotBytes = maxReadRequestBytes;
    final slotLog = _log2(slotBytes);
    final slotDw = slotBytes ~/ 4;
    final slotDwBits = _log2(slotDw);
    final slotBits = max(1, (readTags - 1).bitLength);
    final rIdxW = _bufferIndexWidth(readTags * slotDw, banks);
    final mpsDw = maxPayloadBytes ~/ 4;
    final mpsBits = _log2(mpsDw);
    final wIdxW = _bufferIndexWidth(mpsDw, banks);
    final maxRrCode = _log2(maxReadRequestBytes ~/ 128);
    final maxPlCode = _log2(maxPayloadBytes ~/ 128);
    final w = subWindows;

    // ------------------------------------------------------------------
    // Registers.
    final outStatusReg = Logic(name: 'out_status_reg', width: 7);
    final errCount = Logic(name: 'out_err_count_reg', width: 32);
    final outTimeout = Logic(name: 'out_timeout', width: 32);
    final swOffset = [
      for (var i = 0; i < w; i++) Logic(name: 'sw_offset_$i', width: ow),
    ];
    final swSize = [
      for (var i = 0; i < w; i++) Logic(name: 'sw_size_$i', width: ow + 1),
    ];
    final swHost = [
      for (var i = 0; i < w; i++) Logic(name: 'sw_host_$i', width: 52),
    ];
    final swTrap = [for (var i = 0; i < w; i++) Logic(name: 'sw_trap_$i')];
    final swEn = [for (var i = 0; i < w; i++) Logic(name: 'sw_en_$i')];
    // Mailbox registers. The mailbox block drives them.
    final mRingLow = Logic(name: 'mbox_ring_low', width: 32);
    final mRingHigh = Logic(name: 'mbox_ring_high', width: 32);
    final mRingSize = Logic(name: 'mbox_ring_size', width: 13);
    final mProd = Logic(name: 'mbox_prod', width: 32);
    final mCons = Logic(name: 'mbox_cons', width: 32);
    final mEnable = Logic(name: 'mbox_enable_reg');
    final mVector = Logic(name: 'mbox_vector', width: 3);
    final mAnsLow = Logic(name: 'mbox_answer_low', width: 32);
    final mAnsHigh = Logic(name: 'mbox_answer_high', width: 32);
    final mAnsSeq = Logic(name: 'mbox_answer_seq', width: 16);
    final mStatTimeout = Logic(name: 'mbox_stat_timeout');
    final mStatStale = Logic(name: 'mbox_stat_stale');
    final mTimeoutReg = Logic(name: 'mbox_timeout_reg', width: 32);
    final mBusy = Logic(name: 'mbox_busy_reg');
    final fwdAddrLow = Logic(name: 'msi_addr_low', width: 32);
    final fwdAddrHigh = Logic(name: 'msi_addr_high', width: 32);
    final fwdData = Logic(name: 'msi_data_reg', width: 32);
    final fwdCount = Logic(
      name: 'fwd_count',
      width: max(1, forwardDepth.bitLength),
    );
    final fwdWaiting = Logic(name: 'fwd_waiting');
    addOutput('out_status', width: 7) <= outStatusReg;
    addOutput('out_err_count', width: 32) <= errCount;
    final dropCount = Logic(name: 'cpl_dropped_reg', width: 16);
    final dropEvent = Logic(name: 'cpl_drop_event');
    addOutput('cpl_dropped', width: 16) <= dropCount;

    // BAR4 register write port, one DW per cycle.
    final regWe = Logic(name: 'reg_we');
    final regDw = Logic(name: 'reg_dw', width: 10);
    final regData = Logic(name: 'reg_data', width: 32);
    final regBe = Logic(name: 'reg_be', width: 4);
    final regMask = [
      for (var b = 3; b >= 0; b--) regBe[b].replicate(8),
    ].concat();
    Logic merge(Logic old) => (old & ~regMask) | (regData & regMask);
    Logic writes(int byteOffset) => regWe & regDw.eq(byteOffset ~/ 4);
    Logic view64(Logic field) =>
        [field, Const(0, width: 12)].concat().zeroExtend(64);
    List<Conditional> write64(Logic field, int lowOffset) {
      final v = view64(field);
      Logic take(Logic v64) => v64.getRange(12, 12 + field.width);
      return [
        If(
          writes(lowOffset),
          then: [
            field < take([v.slice(63, 32), merge(v.slice(31, 0))].concat()),
          ],
        ),
        If(
          writes(lowOffset + 4),
          then: [
            field < take([merge(v.slice(63, 32)), v.slice(31, 0)].concat()),
          ],
        ),
      ];
    }

    // Error events from the engine, the completions and the timeouts.
    final engEvent = Logic(name: 'eng_event');
    final engBits = Logic(name: 'eng_event_bits', width: 7);
    final cplEvent = Logic(name: 'cpl_event');
    final cplBits = Logic(name: 'cpl_event_bits', width: 7);
    final toEvent = [
      for (var i = 0; i < readTags; i++) Logic(name: 'timeout_event_$i'),
    ];
    final eventCount = [
      engEvent,
      cplEvent,
      ...toEvent,
    ].map((e) => e.zeroExtend(6)).reduce((a, b) => a + b);
    final eventBits =
        mux(engEvent, engBits, _c(0, 7)) |
        mux(cplEvent, cplBits, _c(0, 7)) |
        mux(_or(toEvent), _c(statusTimeout, 7), _c(0, 7));
    final countSum = errCount.zeroExtend(33) + eventCount.zeroExtend(33);

    Sequential(clk, [
      If(
        reset,
        then: [
          outStatusReg < 0,
          errCount < 0,
          dropCount < 0,
          outTimeout < outTimeoutReset,
          fwdAddrLow < 0,
          fwdAddrHigh < 0,
          fwdData < 0,
          for (var i = 0; i < w; i++) ...[
            swOffset[i] < 0,
            swSize[i] < 0,
            swHost[i] < 0,
            swTrap[i] < 0,
            swEn[i] < 0,
          ],
        ],
        orElse: [
          outStatusReg <
              (outStatusReg &
                      ~mux(
                        writes(registerOutStatus),
                        regData.slice(6, 0) & regMask.slice(6, 0),
                        _c(0, 7),
                      )) |
                  eventBits,
          dropCount <
              mux(dropEvent & ~dropCount.eq(0xffff), dropCount + 1, dropCount),
          errCount <
              mux(countSum[32], _c(0xffffffff, 32), countSum.slice(31, 0)),
          If(
            writes(registerOutTimeout),
            then: [outTimeout < merge(outTimeout)],
          ),
          if (forwardDepth > 0) ...[
            If(
              writes(registerMsiAddrLow),
              then: [fwdAddrLow < merge(fwdAddrLow)],
            ),
            If(
              writes(registerMsiAddrHigh),
              then: [fwdAddrHigh < merge(fwdAddrHigh)],
            ),
            If(writes(registerMsiData), then: [fwdData < merge(fwdData)]),
          ],
          for (var i = 0; i < w; i++) ...[
            ...write64(swOffset[i], registerSubWindow + i * subWindowStride),
            ...write64(
              swSize[i],
              registerSubWindow + i * subWindowStride + subSizeLow,
            ),
            ...write64(
              swHost[i],
              registerSubWindow + i * subWindowStride + subHostLow,
            ),
            If(
              writes(registerSubWindow + i * subWindowStride + subMode),
              then: [
                If(regBe[0], then: [swTrap[i] < regData[0]]),
                If(regBe[3], then: [swEn[i] < regData[31]]),
              ],
            ),
          ],
        ],
      ),
    ]);

    Logic regRead(Logic dw) {
      final values = <int, Logic>{
        registerId: _c(identifier, 32),
        registerVersion: _c(version, 32),
        registerCaps: _c(caps, 32),
        registerInbBaseLow: _c(inboundBase & 0xffffffff, 32),
        registerInbBaseHigh: _c(inboundBase >> 32, 32),
        registerInbSizeLow: _c(dramBytes & 0xffffffff, 32),
        registerInbSizeHigh: _c(dramBytes >> 32, 32),
        registerMemSize: _c(memBytes & 0xffffffff, 32),
        registerPrefSizeLow: _c(prefBytes & 0xffffffff, 32),
        registerPrefSizeHigh: _c(prefBytes >> 32, 32),
        registerCplDropped: dropCount.zeroExtend(32),
        registerOutStatus: outStatusReg.zeroExtend(32),
        registerOutErrCount: errCount,
        registerOutTimeout: outTimeout,
        registerCplUnclaimed: cplUnclaimed.zeroExtend(32),
        registerMboxRingLow: mRingLow,
        registerMboxRingHigh: mRingHigh,
        registerMboxRingSize: mRingSize.zeroExtend(32),
        registerMboxProd: mProd,
        registerMboxCons: mCons,
        registerMboxCtrl: [
          Const(0, width: 21),
          mVector,
          Const(0, width: 7),
          mEnable,
        ].concat(),
        registerMboxAnswerLow: mAnsLow,
        registerMboxAnswerHigh: mAnsHigh,
        registerMboxAnswer: mAnsSeq.zeroExtend(32),
        registerMboxStatus: [
          Const(0, width: 29),
          mBusy,
          mStatStale,
          mStatTimeout,
        ].concat(),
        registerMboxTimeout: mTimeoutReg,
        if (forwardDepth > 0) ...{
          registerMsiAddrLow: fwdAddrLow,
          registerMsiAddrHigh: fwdAddrHigh,
          registerMsiData: fwdData,
          registerMsiStatus: [
            Const(0, width: 16),
            fwdCount.zeroExtend(8),
            Const(0, width: 7),
            fwdWaiting,
          ].concat(),
        },
        for (var i = 0; i < w; i++) ...{
          for (final (o, f) in [
            (subOffsetLow, swOffset[i]),
            (subSizeLow, swSize[i]),
            (subHostLow, swHost[i]),
          ]) ...{
            registerSubWindow + i * subWindowStride + o: view64(f).slice(31, 0),
            registerSubWindow + i * subWindowStride + o + 4: view64(
              f,
            ).slice(63, 32),
          },
          registerSubWindow + i * subWindowStride + subMode: [
            swEn[i],
            Const(0, width: 30),
            swTrap[i],
          ].concat(),
        },
      };
      final out = Logic(name: 'reg_read', width: 32);
      Combinational([
        Case(
          dw,
          [
            for (final MapEntry(:key, :value) in values.entries)
              CaseItem(_c(key ~/ 4, 10), [out < value]),
          ],
          defaultItem: [out < 0],
        ),
      ]);
      return out;
    }

    // Microsecond ticks for the timeouts. The quarantine counts in units of
    // 8 microseconds.
    final usCycles = max(1, (clockHz / 1000000).round());
    final prescW = max(1, usCycles.bitLength);
    final presc = Logic(name: 'us_presc', width: prescW);
    final tick8Count = Logic(name: 'us_tick8', width: 3);
    final tick = presc.eq(usCycles - 1).named('us_tick');
    final tick8 = (tick & tick8Count.eq(7)).named('us_tick_8');
    Sequential(clk, [
      If(
        reset,
        then: [presc < 0, tick8Count < 0],
        orElse: [
          presc < mux(tick, _c(0, prescW), presc + 1),
          If(tick, then: [tick8Count < tick8Count + 1]),
        ],
      ),
    ]);

    // ------------------------------------------------------------------
    // RX: header decode.
    final cap = HarborPcieHeaderCapture(
      clk: clk,
      reset: reset,
      stream: rxs,
      name: 'rx_header',
    );
    final header = cap.header;
    final fmt = header.slice(31, 29);
    final type = header.slice(28, 24);
    final hasData = fmt[1];
    final isCpl = (type.eq(0x0a) & ~fmt[2] & ~fmt[0]).named('rx_is_cpl');
    final isMRd = (type.eq(0) & ~hasData & ~fmt[2]).named('rx_is_mrd');
    final isMWr = (type.eq(0) & hasData & ~fmt[2]).named('rx_is_mwr');
    final nonPosted =
        ((type.eq(0) | type.eq(1)) & ~hasData |
                type.eq(2) |
                type.eq(4) |
                type.eq(5) |
                (type.eq(0x0c) | type.eq(0x0d) | type.eq(0x0e)) & hasData)
            .named('rx_non_posted');
    final hdrLenRaw = tlpLength(header);
    final hdrLen = mux(
      hdrLenRaw.eq(0),
      _c(1024, 11),
      hdrLenRaw.zeroExtend(11),
    ).named('rx_len');
    final hdrAddr = tlpAddress(header);
    final hdrDw = hdrAddr.slice(11, 2);
    final hdrFbe = tlpFirstBe(header);
    final hdrLbe = tlpLastBe(header);

    const modeDrop = 0;
    const modeCpl = 1;
    const modeReg = 2;
    final inPayload = Logic(name: 'rx_in_payload');
    final rxMode = Logic(name: 'rx_mode', width: 2);

    // BAR4 completion generator states.
    const cIdle = 0;
    const cRead0 = 1;
    const cRead1 = 2;
    const cSend = 3;
    final cState = Logic(name: 'c_state', width: 2);
    final cFree = cState.eq(cIdle);

    // BAR4 write payload: one DW per cycle.
    final wrLane = Logic(name: 'reg_w_lane', width: max(1, _log2(n)));
    final wrLeft = Logic(name: 'reg_w_left', width: 11);
    final wrDw = Logic(name: 'reg_w_dw', width: 10);
    final wrFirst = Logic(name: 'reg_w_first');
    final wrFbe = Logic(name: 'reg_w_fbe', width: 4);
    final wrLbe = Logic(name: 'reg_w_lbe', width: 4);
    final walkDone = (wrLane.eq(n - 1) | wrLeft.lte(1)).named('reg_w_done');

    final hdrReady = mux(
      isCpl | isMWr,
      Const(1),
      mux(nonPosted, cFree, Const(1)),
    );
    rxs.ready <=
        mux(
          cap.headerValid,
          hdrReady,
          mux(inPayload & rxMode.eq(modeReg), walkDone, Const(1)),
        );
    final rxFire = (rxs.valid & rxs.ready).named('rx_fire');
    final hdrFire = (cap.headerValid & rxs.ready).named('rx_hdr_fire');
    final payFire = (rxFire & inPayload & ~cap.headerValid).named(
      'rx_pay_fire',
    );

    final barWrite = hdrFire & ~isCpl & isMWr & ~tlpPoisoned(header);
    final barHdrWrite = barWrite & cap.payloadInHeaderBeat;
    final rxLanes = [
      for (var i = 0; i < n; i++) rxs.data.slice(32 * i + 31, 32 * i),
    ];
    final walkWrite =
        (rxs.valid & inPayload & rxMode.eq(modeReg)) &
        ~cap.headerValid &
        ~wrLeft.eq(0);
    regWe <= barHdrWrite | walkWrite;
    regDw <= mux(barHdrWrite, hdrDw, wrDw);
    regData <=
        tlpSwapBytes(
          mux(
            barHdrWrite,
            cap.firstPayloadDw,
            n == 1 ? rxLanes[0] : wrLane.selectFrom(rxLanes),
          ),
        );
    regBe <=
        mux(
          barHdrWrite,
          hdrFbe,
          mux(wrFirst, wrFbe, mux(wrLeft.eq(1), wrLbe, _c(0xf, 4))),
        );

    Sequential(clk, [
      If(
        reset,
        then: [inPayload < 0, rxMode < modeDrop, wrLane < 0, wrLeft < 0],
        orElse: [
          If(
            hdrFire,
            then: [
              inPayload < ~rxs.last,
              rxMode <
                  mux(
                    isCpl,
                    _c(modeCpl, 2),
                    mux(barWrite, _c(modeReg, 2), _c(modeDrop, 2)),
                  ),
              wrLane < 0,
              wrFbe < hdrFbe,
              wrLbe < hdrLbe,
              If(
                cap.payloadInHeaderBeat,
                then: [wrLeft < hdrLen - 1, wrDw < hdrDw + 1, wrFirst < 0],
                orElse: [wrLeft < hdrLen, wrDw < hdrDw, wrFirst < 1],
              ),
            ],
            orElse: [
              If(payFire & rxs.last, then: [inPayload < 0]),
              If(
                rxs.valid & inPayload & rxMode.eq(modeReg),
                then: [
                  If(
                    ~wrLeft.eq(0),
                    then: [wrLeft < wrLeft - 1, wrDw < wrDw + 1, wrFirst < 0],
                  ),
                  wrLane < mux(walkDone, _c(0, wrLane.width), wrLane + 1),
                ],
              ),
            ],
          ),
        ],
      ),
    ]);

    // ------------------------------------------------------------------
    // BAR4 completion generator.
    final cReqId = Logic(name: 'c_req_id', width: 16);
    final cTag = Logic(name: 'c_tag', width: 8);
    final cTc = Logic(name: 'c_tc', width: 3);
    final cAttr = Logic(name: 'c_attr', width: 2);
    final cDw = Logic(name: 'c_dw', width: 10);
    final cStatus = Logic(name: 'c_status', width: 3);
    final cLen = Logic(name: 'c_len', width: 2);
    final cBc = Logic(name: 'c_bc', width: 12);
    final cLow = Logic(name: 'c_low', width: 7);
    final cP0 = Logic(name: 'c_p0', width: 32);
    final cP1 = Logic(name: 'c_p1', width: 32);
    final cG0 = Logic(name: 'c_g0', width: 4);
    final readValue = regRead(mux(cState.eq(cRead1), cDw + 1, cDw));
    final fe = _firstSet(hdrFbe);
    final trim = _lastTrim(mux(hdrLen.eq(1), hdrFbe, hdrLbe));
    final zeroLen = hdrLen.eq(1) & hdrFbe.eq(0);
    final byteCount = mux(
      zeroLen,
      _c(1, 13),
      (hdrLen.zeroExtend(13) << 2) - fe.zeroExtend(13) - trim.zeroExtend(13),
    );
    final readOk = hdrLen.lte(maxRegisterReadDw);
    final cTotal = (cLen.zeroExtend(4) + 3).named('c_total');
    final cDws = [
      [
        mux(cLen.eq(0), _c(0x0a, 8), _c(0x4a, 8)),
        Const(0, width: 1),
        cTc,
        Const(0, width: 6),
        cAttr,
        Const(0, width: 2),
        cLen.zeroExtend(10),
      ].concat(),
      [completerId, cStatus, Const(0, width: 1), cBc].concat(),
      [cReqId, cTag, Const(0, width: 1), cLow].concat(),
      tlpSwapBytes(cP0),
      tlpSwapBytes(cP1),
    ];
    final cValid = cState.eq(cSend);
    final cLast = (cG0 + n).gte(cTotal);
    final cData = [
      for (var j = n - 1; j >= 0; j--)
        () {
          final g = cG0 + j;
          Logic v = Const(0, width: 32);
          for (var k = 0; k < cDws.length; k++) {
            v = mux(g.eq(k) & g.lt(cTotal), cDws[k], v);
          }
          return v;
        }(),
    ].concat();
    final cKeep = [
      for (var j = n - 1; j >= 0; j--) (cG0 + j).lt(cTotal).replicate(4),
    ].concat();
    final cReady = Logic(name: 'c_ready');
    final cFire = cValid & cReady;
    Sequential(clk, [
      If(
        reset,
        then: [cState < cIdle],
        orElse: [
          Case(cState, [
            CaseItem(_c(cIdle, 2), [
              If(
                hdrFire & ~isCpl & nonPosted,
                then: [
                  cReqId < tlpRequesterId(header),
                  cTag < tlpTag(header),
                  cTc < header.slice(22, 20),
                  cAttr < header.slice(13, 12),
                  cDw < hdrDw,
                  cG0 < 0,
                  If.block([
                    Iff(isMRd & readOk, [
                      cStatus < 0,
                      cLen < hdrLen.slice(1, 0),
                      cBc < byteCount.slice(11, 0),
                      cLow < [hdrAddr.slice(6, 2), fe].concat(),
                      cState < cRead0,
                    ]),
                    ElseIf(isMRd, [
                      cStatus < 4,
                      cLen < 0,
                      cBc < byteCount.slice(11, 0),
                      cLow < [hdrAddr.slice(6, 2), fe].concat(),
                      cState < cSend,
                    ]),
                    Else([
                      cStatus < 1,
                      cLen < 0,
                      cBc < 4,
                      cLow < 0,
                      cState < cSend,
                    ]),
                  ]),
                ],
              ),
            ]),
            CaseItem(_c(cRead0, 2), [cP0 < readValue, cState < cRead1]),
            CaseItem(_c(cRead1, 2), [cP1 < readValue, cState < cSend]),
            CaseItem(_c(cSend, 2), [
              If(
                cFire,
                then: [
                  If(cLast, then: [cState < cIdle], orElse: [cG0 < cG0 + n]),
                ],
              ),
            ]),
          ]),
        ],
      ),
    ]);

    // ------------------------------------------------------------------
    // Read slots and the reorder buffer.
    final busy = [for (var i = 0; i < readTags; i++) Logic(name: 'busy_$i')];
    final waiting = [for (var i = 0; i < readTags; i++) Logic(name: 'wait_$i')];
    final done = [for (var i = 0; i < readTags; i++) Logic(name: 'done_$i')];
    final quar = [for (var i = 0; i < readTags; i++) Logic(name: 'quar_$i')];
    final ordered = [
      for (var i = 0; i < readTags; i++) Logic(name: 'ordered_$i'),
    ];
    final orderTarget = [
      for (var i = 0; i < readTags; i++)
        Logic(name: 'order_target_$i', width: 16),
    ];
    final barIdle = accepted.eq(retired).named('bar_idle');
    Logic barReached(Logic target) => ~(retired - target)[15];
    final err = [
      for (var i = 0; i < readTags; i++) Logic(name: 'err_$i', width: 3),
    ];
    final remBytes = [
      for (var i = 0; i < readTags; i++) Logic(name: 'rem_bytes_$i', width: 13),
    ];
    final remDw = [
      for (var i = 0; i < readTags; i++) Logic(name: 'rem_dw_$i', width: 11),
    ];
    final expLow = [
      for (var i = 0; i < readTags; i++) Logic(name: 'exp_low_$i', width: 7),
    ];
    final pos = [
      for (var i = 0; i < readTags; i++)
        Logic(name: 'pos_$i', width: max(1, slotDwBits)),
    ];
    final timer = [
      for (var i = 0; i < readTags; i++) Logic(name: 'timer_$i', width: 32),
    ];
    const errNone = 0;
    const errTimeout = 1;
    const errUr = 2;
    const errCa = 3;
    const errPoisoned = 4;
    const errBme = 5;

    Logic slotIndex(Logic slot, Logic offset) =>
        _fit([slot, _fit(offset, slotDwBits)].concat(), rIdxW);

    // Completion check.
    final tag = tlpCplTag(header);
    final match = [
      for (var i = 0; i < readTags; i++)
        (tag.eq(firstTag + i) & waiting[i]).named('cpl_match_$i'),
    ];
    final cplHdr = (hdrFire & isCpl).named('cpl_hdr');
    final hit = _or(match).named('cpl_hit');
    final selRemBytes = _pick(match, remBytes);
    final selRemDw = _pick(match, remDw);
    final selExpLow = _pick(match, expLow);
    final selPos = _pick(match, pos);
    final selDone = _pick(match, done);
    final selErr = _pick(match, err);
    final selSlot = _pick(match, [
      for (var i = 0; i < readTags; i++) _c(i, slotBits),
    ]);
    final status = tlpCplStatus(header);
    final isSc = status.eq(0);
    final bcRaw = tlpByteCount(header);
    final bc = mux(bcRaw.eq(0), _c(4096, 13), bcRaw.zeroExtend(13));
    final low = tlpLowerAddress(header);
    final consistent =
        (hasData &
                bc.eq(selRemBytes) &
                low.eq(selExpLow) &
                hdrLen.lte(selRemDw))
            .named('cpl_consistent');
    final poisoned = tlpPoisoned(header);
    final cplFinal = (~isSc | consistent & hdrLen.eq(selRemDw)).named(
      'cpl_final',
    );
    final consumed =
        ((hdrLen.zeroExtend(13) << 2) - selExpLow.slice(1, 0).zeroExtend(13))
            .named('cpl_consumed');
    final open = ~selDone & selErr.eq(errNone);
    final good = (isSc & consistent & ~poisoned & open).named('cpl_good');
    final inRange = (tag.gte(firstTag) & tag.lt(firstTag + readTags)).named(
      'cpl_in_range',
    );
    dropEvent <= cplHdr & inRange & ~(hit & (~isSc | consistent));
    cplEvent <= cplHdr & hit & open & (~isSc | consistent & poisoned);
    cplBits <=
        mux(
          ~isSc,
          mux(status.eq(1), _c(statusUnsupported, 7), _c(statusAbort, 7)),
          _c(statusPoisoned, 7),
        );
    final cplErrCode = mux(
      ~isSc,
      mux(status.eq(1), _c(errUr, 3), _c(errCa, 3)),
      _c(errPoisoned, 3),
    );

    // Payload writes. The completion header beat holds the first payload DW.
    final pktWrite = Logic(name: 'pkt_write');
    final pktFinal = Logic(name: 'pkt_final');
    final pktSlot = Logic(name: 'pkt_slot', width: slotBits);
    final pktPtr = Logic(name: 'pkt_ptr', width: rIdxW);
    final pktLeft = Logic(name: 'pkt_left', width: 11);
    final hdrWrite = cplHdr & hit & good & cap.payloadInHeaderBeat;
    final beatWrite = payFire & rxMode.eq(modeCpl) & pktWrite;
    final hdrStart = slotIndex(selSlot, selPos);
    final rbWrEn = (hdrWrite | beatWrite).named('rb_wr_en');
    final rbWrStart = mux(hdrWrite, hdrStart, pktPtr).named('rb_wr_start');
    final beatCount = mux(pktLeft.lt(n), pktLeft.slice(2, 0), _c(n, 3));
    final rbWrCount = mux(hdrWrite, _c(1, 3), beatCount);
    final rbLanes = [
      for (var i = 0; i < n; i++)
        tlpSwapBytes(
          i == 0 ? mux(hdrWrite, cap.firstPayloadDw, rxLanes[0]) : rxLanes[i],
        ),
    ];
    final rbRdStart = Logic(name: 'rb_rd_start', width: rIdxW);
    final rb = HarborPcieWindowBuffer(
      clk,
      entries: readTags * slotDw,
      banks: banks,
      wrEn: rbWrEn,
      wrStart: rbWrStart,
      wrCount: rbWrCount,
      wrLanes: rbLanes,
      rdStart: rbRdStart,
      name: 'reorder',
    );
    final pktEnd =
        cplHdr & hit & cplFinal & ~selDone & rxs.last |
        payFire & rxMode.eq(modeCpl) & pktFinal & rxs.last;
    final pktEndSlot = mux(cplHdr, selSlot, pktSlot);
    Sequential(clk, [
      If(
        reset,
        then: [pktWrite < 0, pktFinal < 0],
        orElse: [
          If(
            cplHdr,
            then: [
              pktWrite < hit & good,
              pktFinal < hit & cplFinal & ~selDone,
              pktSlot < selSlot,
              pktPtr < hdrStart + cap.payloadInHeaderBeat.zeroExtend(rIdxW),
              pktLeft < mux(cap.payloadInHeaderBeat, hdrLen - 1, hdrLen),
            ],
            orElse: [
              If(
                beatWrite,
                then: [
                  pktPtr < pktPtr + beatCount.zeroExtend(rIdxW),
                  pktLeft < pktLeft - beatCount.zeroExtend(11),
                ],
              ),
            ],
          ),
        ],
      ),
    ]);

    // ------------------------------------------------------------------
    // Engine.
    const sIdle = 0;
    const sDec = 1;
    const sSel = 2;
    const sCheck = 3;
    const sRdIssue = 4;
    const sWrCollect = 5;
    const sWrSend = 6;
    const sWrScan = 7;
    const sWrNext = 8;
    const sWrWait = 9;
    const sWrResp = 10;
    const sWrDrop = 11;
    const sMbox = 12;
    final state = Logic(name: 'state', width: 4);
    Logic inState(int s) => state.eq(s);

    final mw = mem.waist;
    final pw = pref?.waist;
    final ew = ecam.waist;
    final mValid = mw.reqValid;
    final pValid = pw?.reqValid ?? Const(0);
    final xValid = ew.reqValid;
    // The port that was served last: 0 MEM, 1 PREF, 2 ECAM. The next port in
    // that order with a request goes first.
    final lastPort = Logic(name: 'last_port', width: 2);
    final valids = [mValid, pValid, xValid];
    final picks = <Logic>[Const(0), Const(0), Const(0)];
    for (var last = 0; last < 3; last++) {
      Logic taken = Const(0);
      for (var step = 1; step <= 3; step++) {
        final port = (last + step) % 3;
        final chosen = valids[port] & ~taken;
        picks[port] = picks[port] | lastPort.eq(last) & chosen;
        taken = taken | valids[port];
      }
    }
    final pickMem = picks[0].named('pick_mem');
    final pickPref = picks[1].named('pick_pref');
    final pickEcam = picks[2].named('pick_ecam');
    final accept = inState(sIdle) & (mValid | pValid | xValid);
    mw.reqReady <= inState(sIdle) & pickMem;
    if (pw != null) pw.reqReady <= inState(sIdle) & pickPref;
    ew.reqReady <= inState(sIdle) & pickEcam;

    final ePort = Logic(name: 'e_port');
    final eEcam = Logic(name: 'e_ecam');
    final eId = Logic(name: 'e_id', width: idWidth);
    final eWrite = Logic(name: 'e_write');
    final eSpaceBits = max(sb, 20);
    final eSpace = Logic(name: 'e_space', width: eSpaceBits);
    final eLen = Logic(name: 'e_len', width: 8);
    final eSize = Logic(name: 'e_size', width: 3);
    final eBurst = Logic(name: 'e_burst', width: 2);
    final eLow = eSpace.slice(11, 0);
    final pageNum = eSpace.slice(sb - 1, 12);

    Logic offsetIn(HarborMemoryWaist w, int bytes) =>
        _fit(w.reqAddr.slice(_log2(bytes) - 1, 0), sb);
    final memSpace = pw == null
        ? offsetIn(mw, memBytes)
        : mux(
            pickPref,
            offsetIn(pw, prefBytes) + _c(memBytes, sb),
            offsetIn(mw, memBytes),
          );
    final reqSpace = mux(
      pickEcam,
      _fit(ew.reqAddr.slice(_log2(ecamBytes) - 1, 0), eSpaceBits),
      _fit(memSpace, eSpaceBits),
    );
    Logic reqField(Logic Function(HarborMemoryWaist) f) =>
        mux(pickEcam, f(ew), pw == null ? f(mw) : mux(pickPref, f(pw), f(mw)));

    // Decode stage.
    final eTotal = Logic(name: 'e_total', width: 13);
    final eWrapBase = Logic(name: 'e_wrap_base', width: 13);
    final eLimit = Logic(name: 'e_limit', width: 13);
    final eWrap = Logic(name: 'e_wrap');
    final eUnsup = Logic(name: 'e_unsup');
    final winHit = [
      for (var i = 0; i < w; i++)
        (swEn[i] &
                ~swSize[i].eq(0) &
                pageNum.gte(swOffset[i]) &
                (pageNum.zeroExtend(ow + 1) - swOffset[i].zeroExtend(ow + 1))
                    .lt(swSize[i]))
            .named('win_hit_$i'),
    ];
    final beatBytes = (_c(1, 13) << eSize).named('beat_bytes');
    final span = ((eLen.zeroExtend(13) + 1) << eSize).named('burst_span');
    final aligned = eLow.zeroExtend(13) & ~(beatBytes - 1);
    final isFixed = eBurst.eq(HarborMemoryBurst.fixed.value);
    final isWrap = eBurst.eq(HarborMemoryBurst.wrap.value);
    final wrapLenOk = eLen.eq(1) | eLen.eq(3) | eLen.eq(7) | eLen.eq(15);
    final wrapBase = eLow.zeroExtend(13) & ~(span - 1);
    final unsup =
        eSize.gt(busLog) |
        eBurst.eq(3) |
        isFixed & ~eLen.eq(0) |
        isWrap & (~wrapLenOk | ~(eLow.zeroExtend(13) & (beatBytes - 1)).eq(0)) |
        ~isWrap & (aligned.zeroExtend(14) + span.zeroExtend(14)).gt(4096) |
        eWrite & ~eLen.eq(0) & eSize.lt(2);

    // Select stage. The sub-window that wins is latched in the decode stage,
    // so a register write between the two stages cannot mix two windows.
    final eAnyHit = Logic(name: 'e_any_hit');
    final eTrap = Logic(name: 'e_trap');
    final eSelOffset = Logic(name: 'e_sel_offset', width: ow);
    final eSelHost = Logic(name: 'e_sel_host', width: 52);
    final eHostPage = Logic(name: 'e_host_page', width: 52);
    final eSubPage = Logic(name: 'e_sub_page', width: ow);
    final eSelIdx = Logic(name: 'e_sel_idx', width: 3);
    final first = <Logic>[];
    Logic before = Const(0);
    for (var i = 0; i < w; i++) {
      first.add(winHit[i] & ~before);
      before = before | winHit[i];
    }
    final selOffset = _pick(first, swOffset);
    final selHost = _pick(first, swHost);
    final selTrap = _pick(first, swTrap);
    final selIdx = [
      for (var b = 2; b >= 0; b--)
        _or([
          for (var i = 0; i < w; i++)
            if (i & (1 << b) != 0) first[i],
        ]),
    ].concat();

    // Chunks.
    final cur = Logic(name: 'cur', width: 13);
    final left = Logic(name: 'left', width: 13);
    final code = Logic(name: 'code', width: 3);
    final rrCode = _min(maxReadRequest, _c(maxRrCode, 3));
    final plCode = _min(maxPayload, _c(maxPlCode, 3));
    final chunkEnd = _min(
      _min(_blockEnd(cur, code, max(maxRrCode, maxPlCode)), cur + left),
      eLimit,
    ).named('chunk_end');
    final chunkLen = (chunkEnd - cur).named('chunk_len');
    final wrapJump = eWrap & chunkEnd.eq(eLimit);
    final nextCur = mux(wrapJump, eWrapBase, chunkEnd).named('next_cur');
    final leftAfter = (left - chunkLen).named('left_after');

    // Command to the packetizer.
    final cmdValid = Logic(name: 'cmd_valid');
    final cmdWrite = Logic(name: 'cmd_write');
    final cmdAddr = Logic(name: 'cmd_addr', width: 62);
    final cmdLen = Logic(name: 'cmd_len', width: 11);
    final cmdFbe = Logic(name: 'cmd_fbe', width: 4);
    final cmdLbe = Logic(name: 'cmd_lbe', width: 4);
    final cmdTag = Logic(name: 'cmd_tag', width: 8);
    final cmdBuf = Logic(name: 'cmd_buf', width: wIdxW);
    final pLoad = Logic(name: 'p_load');
    final pIdle = Logic(name: 'p_idle');
    final outCount = Logic(name: 'out_count', width: 4);

    // Read issue.
    final freeSlot = [
      for (var i = 0; i < readTags; i++) ~busy[i] & ~waiting[i],
    ];
    final slotFree = _or(freeSlot).named('slot_free');
    final firstFree = <Logic>[];
    Logic taken = Const(0);
    for (final f in freeSlot) {
      firstFree.add(f & ~taken);
      taken = taken | f;
    }
    final allocPtr = _pick(firstFree, [
      for (var i = 0; i < readTags; i++) _c(i, slotBits),
    ]).named('alloc_ptr');
    final rdDwStart = cur.slice(11, 2);
    final rdDwEnd = ((chunkEnd + 3) >> 2).slice(10, 0);
    final rdLenDw = (rdDwEnd - rdDwStart.zeroExtend(11)).named('rd_len_dw');
    final rdFbe = (_c(0xf, 4) << cur.slice(1, 0)).named('rd_fbe');
    final rdLbe = (_c(0xf, 4) >> (_c(3, 2) - (chunkEnd - 1).slice(1, 0))).named(
      'rd_lbe',
    );
    final rdOne = rdLenDw.eq(1);
    final issue = (inState(sRdIssue) & slotFree & (~cmdValid | ~bme)).named(
      'rd_issue',
    );
    final alloc = issue;
    final allocWait = bme;

    // Drain queue.
    final drainPush = Logic(name: 'drain_push');
    final drainPop = Logic(name: 'drain_pop');
    final entryWidths = [1, 1, 1, idWidth, 1, 12, 3, 8, 2, 3];
    final immErr = Logic(name: 'imm_err');
    final goMb = Logic(name: 'go_mbox');
    final drainQ = HarborRegFifo(
      name: 'drain_q',
      clk: clk,
      reset: reset,
      depth: outstanding,
      pushValid: drainPush,
      pushData: harborPack([
        ePort,
        eEcam,
        goMb,
        eId,
        immErr,
        eLow,
        eSize,
        eLen,
        eBurst,
        rrCode,
      ]),
      popReady: drainPop,
    );
    // A trapped access and an ECAM access are one beat of at most 8 bytes.
    final mbAccess = (eEcam | eAnyHit & eTrap).named('mbox_access');
    final shapeBad = mux(
      mbAccess,
      eUnsup | ~eLen.eq(0) | eSize.gt(3),
      eUnsup,
    ).named('shape_bad');
    final immNoWin = (shapeBad | ~eEcam & ~eAnyHit).named('imm_no_window');
    immErr <= immNoWin | ~bme & ~mbAccess;
    goMb <= mbAccess & ~immNoWin;
    drainPush <= inState(sCheck) & ~eWrite & drainQ.pushReady;

    // Write collect.
    final wbe = [
      for (var j = 0; j < mpsDw; j++) Logic(name: 'wbe_$j', width: 4),
    ];
    final ba = Logic(name: 'ba', width: 13);
    final wErr = Logic(name: 'w_err');
    final wLastChunk = Logic(name: 'w_last_chunk');
    final tSeen = Logic(name: 't_seen');
    final tFirst = Logic(name: 't_first', width: mpsBits);
    final tFirstBe = Logic(name: 't_first_be', width: 4);
    final tLast = Logic(name: 't_last', width: mpsBits);
    final tLastBe = Logic(name: 't_last_be', width: 4);
    final tBad = Logic(name: 't_bad');
    final sIdx = Logic(name: 's_idx', width: mpsBits);

    // Mailbox states.
    const mIdle = 0;
    const mWData = 1;
    const mDecide = 2;
    const mWait = 3;
    const mRec = 4;
    const mSend = 5;
    const mLeave = 6;
    const mAnswer = 7;
    const mFin = 8;
    final mState = Logic(name: 'm_state', width: 4);
    Logic inM(int s) => mState.eq(s);

    // The record the mailbox sends, one DW per cycle into the write buffer.
    final mSeq = Logic(name: 'mbox_seq', width: 16);
    final mCurSeq = Logic(name: 'mbox_cur_seq', width: 16);
    final mBe = Logic(name: 'mbox_be', width: 8);
    final mWd = Logic(name: 'mbox_wdata', width: 64);
    final mDw = Logic(name: 'mbox_dw', width: 3);
    final mBusData = Logic(name: 'mbox_bus_data', width: dataWidth);
    final mResErr = Logic(name: 'mbox_res_err');
    final mTaken = Logic(name: 'mbox_taken');
    final mFinish = Logic(name: 'mbox_finish');
    final mReset = (writes(registerMboxCtrl) & regBe[0] & regData[1]).named(
      'mbox_reset',
    );
    final mOff = (~mEnable | mRingSize.eq(0)).named('mbox_off');
    final mCancel = (mOff | mReset).named('mbox_cancel');
    final mStart = (inState(sCheck) & goMb & (eWrite | drainQ.pushReady)).named(
      'mbox_start',
    );
    final mCmdSet = (inM(mSend) & ~mCancel & bme & ~cmdValid).named(
      'mbox_cmd_set',
    );
    final ringIdx = mProd.slice(11, 0) & (mRingSize - 1).slice(11, 0);
    final ringAddr =
        ([mRingHigh, mRingLow].concat() +
                [Const(0, width: 47), ringIdx, Const(0, width: 5)].concat())
            .named('mbox_ring_addr');
    final mKind = [~eEcam, eWrite].concat();
    final recWrEn = inM(mRec);
    final mOffset = mux(
      eEcam,
      [
        Const(0, width: 52 - 12),
        eLow.slice(11, 3),
        Const(0, width: 3),
      ].concat(),
      [
        eSubPage.zeroExtend(52 - 12),
        eLow.slice(11, 3),
        Const(0, width: 3),
      ].concat(),
    ).named('mbox_offset');
    final recDws = [
      [
        Const(recordVersion, width: 8),
        Const(0, width: 1),
        mux(eEcam, Const(0, width: 3), eSelIdx),
        Const(0, width: 2),
        mKind,
        mCurSeq,
      ].concat(),
      mBe.zeroExtend(32),
      mux(
        eEcam,
        [
          Const(0, width: 16),
          eSpace.slice(19, 15),
          eSpace.slice(14, 12),
          Const(0, width: 8),
        ].concat(),
        Const(0, width: 32),
      ),
      mOffset.slice(31, 0),
      mOffset.zeroExtend(64).slice(63, 32),
      mux(eWrite, mWd.slice(31, 0), Const(0, width: 32)),
      mux(eWrite, mWd.slice(63, 32), Const(0, width: 32)),
      Const(0, width: 32),
    ];
    final recDw = mDw.selectFrom(recDws).named('mbox_record_dw');

    Logic portField(Logic Function(HarborMemoryWaist) f) =>
        mux(eEcam, f(ew), pw == null ? f(mw) : mux(ePort, f(pw), f(mw)));
    final wValid = portField((x) => x.wdataValid);
    final wData = portField((x) => x.wdataData);
    final wStrbRaw = portField((x) => x.wdataStrb);
    final wLastIn = portField((x) => x.wdataLast);
    final wTake = inState(sWrCollect) | inState(sWrDrop) | inM(mWData);
    mw.wdataReady <= wTake & ~ePort & ~eEcam;
    if (pw != null) pw.wdataReady <= wTake & ePort & ~eEcam;
    ew.wdataReady <= wTake & eEcam;
    final wFire = (wTake & wValid).named('w_fire');
    final collectFire = (wFire & inState(sWrCollect)).named('collect_fire');
    final wStrb = wStrbRaw & harborLaneMask(ba, eSize, busBytes);
    final beatAligned = ba & ~(beatBytes - 1);
    final rawNext = (beatAligned + beatBytes).named('raw_next');
    final beatDw0 = ba.slice(11, 2);
    final beatDwEnd = ((rawNext + 3) >> 2).slice(10, 0);
    final beatCnt = (beatDwEnd - beatDw0.zeroExtend(11)).slice(2, 0);
    final laneOff = bw == 1 ? Const(0, width: 1) : ba.slice(busLog - 1, 2);
    final busDws = [
      for (var l = 0; l < bw; l++) wData.slice(32 * l + 31, 32 * l),
    ];
    final busBes = [for (var l = 0; l < bw; l++) wStrb.slice(4 * l + 3, 4 * l)];
    Logic rotate(List<Logic> xs, int k) =>
        bw == 1 ? xs[0] : (laneOff + _c(k, laneOff.width)).selectFrom(xs);
    final beatLanes = [for (var k = 0; k < bw; k++) rotate(busDws, k)];
    final beatBes = [for (var k = 0; k < bw; k++) rotate(busBes, k)];
    final idx0 = beatDw0.getRange(0, mpsBits);
    final laneOn = [
      for (var k = 0; k < bw; k++)
        (collectFire & _c(k, 3).lt(beatCnt) & ~beatBes[k].eq(0)).named(
          'lane_on_$k',
        ),
    ];
    final laneIdx = [for (var k = 0; k < bw; k++) idx0 + _c(k, mpsBits)];
    var nSeen = tSeen;
    var nFirst = tFirst;
    var nFirstBe = tFirstBe;
    var nLast = tLast;
    var nLastBe = tLastBe;
    var nBad = tBad;
    for (var k = 0; k < bw; k++) {
      final on = laneOn[k];
      final gap =
          ~laneIdx[k].eq(nLast + 1) | (~nLast.eq(nFirst) & ~nLastBe.eq(0xf));
      nBad = mux(on & nSeen, nBad | gap, nBad);
      nFirst = mux(on & ~nSeen, laneIdx[k], nFirst);
      nFirstBe = mux(on & ~nSeen, beatBes[k], nFirstBe);
      nLast = mux(on, laneIdx[k], nLast);
      nLastBe = mux(on, beatBes[k], nLastBe);
      nSeen = nSeen | on;
    }
    final wbWrStart = _fit(idx0, wIdxW);
    final wbRdStart = Logic(name: 'wb_rd_start', width: wIdxW);
    final wb = HarborPcieWindowBuffer(
      clk,
      entries: mpsDw,
      banks: banks,
      wrEn: collectFire | recWrEn,
      wrStart: mux(recWrEn, _fit(mDw, wIdxW), wbWrStart),
      wrCount: mux(recWrEn, _c(1, 3), beatCnt),
      wrLanes: [mux(recWrEn, recDw, beatLanes[0]), ...beatLanes.skip(1)],
      rdStart: wbRdStart,
      name: 'wbuf',
    );
    final endChunk = (wLastIn | rawNext.gte(chunkEnd)).named('end_chunk');
    final baNext = mux(eWrap & rawNext.eq(eLimit), eWrapBase, rawNext);

    // Write send.
    final legal =
        (~tBad &
                (tLast.eq(tFirst) |
                    tLast.eq(tFirst + 1) & ~tFirst[0] & ~tFirst.and() |
                    _contHigh(tFirstBe) & _contLow(tLastBe)))
            .named('w_legal');
    final blockDw = (cur.slice(11, 2) & ~_c(mpsDw - 1, 10)).named('block_dw');
    final wLen = (tLast.zeroExtend(11) - tFirst.zeroExtend(11) + 1).named(
      'w_len',
    );
    final scanBe = sIdx.selectFrom(wbe);
    final clearBe = Logic(name: 'clear_be');
    final wDone = (outCount.eq(0) & ~cmdValid).named('w_done');

    final wrespValid = inState(sWrResp);
    final wrespFire = (wrespValid & portField((x) => x.wrespReady)).named(
      'wresp_fire',
    );
    for (final (p, waist) in [(0, mw), if (pw != null) (1, pw), (2, ew)]) {
      waist.wrespValid <=
          wrespValid &
              (p == 2 ? eEcam : (p == 1 ? ePort & ~eEcam : ~ePort & ~eEcam));
      waist.wrespId <= eId;
      waist.wrespErr <= wErr;
      waist.wrespExOkay <= Const(0);
    }

    final engEventNow = Logic(name: 'eng_event_now');
    final engBitsNow = Logic(name: 'eng_bits_now', width: 7);
    final checkErrBits = mux(
      immNoWin,
      mux(
        shapeBad & (eEcam | eAnyHit),
        _c(statusBadShape, 7),
        _c(statusNoWindow, 7),
      ),
      _c(statusBusMasterOff, 7),
    );
    final checkEvent = inState(sCheck) & immErr & (eWrite | drainQ.pushReady);
    final bmeEvent =
        issue & ~bme |
        inState(sWrSend) & tSeen & ~bme |
        inState(sWrScan) & ~scanBe.eq(0) & ~bme;
    final mEvent = Logic(name: 'mbox_event');
    final mEventBits = Logic(name: 'mbox_event_bits', width: 7);
    engEventNow <= checkEvent | bmeEvent;
    engBitsNow <= mux(checkEvent, checkErrBits, _c(statusBusMasterOff, 7));
    engEvent <= engEventNow | mEvent;
    engBits <= mux(mEvent, mEventBits, engBitsNow);

    final sendDone = Logic(name: 'send_done');
    final cmdSet = Logic(name: 'cmd_set');
    final scanLast = sIdx.eq(tLast);
    Combinational([
      sendDone < 0,
      cmdSet < 0,
      clearBe < 0,
      If(
        inState(sWrSend),
        then: [
          If.block([
            Iff(~tSeen | ~bme, [sendDone < 1]),
            ElseIf(legal & ~cmdValid, [cmdSet < 1, sendDone < 1]),
          ]),
        ],
      ),
      If(
        inState(sWrScan),
        then: [
          If.block([
            Iff(~bme, [sendDone < 1]),
            ElseIf(scanBe.eq(0), [sendDone < scanLast]),
            ElseIf(~cmdValid, [cmdSet < 1, sendDone < scanLast]),
          ]),
        ],
      ),
      If(sendDone, then: [clearBe < 1]),
    ]);

    Sequential(clk, [
      If(
        reset,
        then: [state < sIdle, lastPort < 0, cmdValid < 0, tSeen < 0, wErr < 0],
        orElse: [
          If(pLoad, then: [cmdValid < 0]),
          Case(state, [
            CaseItem(_c(sIdle, 4), [
              If(
                accept,
                then: [
                  ePort < pickPref,
                  eEcam < pickEcam,
                  lastPort <
                      mux(
                        pickEcam,
                        _c(2, 2),
                        mux(pickPref, _c(1, 2), _c(0, 2)),
                      ),
                  eId < reqField((x) => x.reqId),
                  eWrite < reqField((x) => x.reqWrite),
                  eSpace < reqSpace,
                  eLen < reqField((x) => x.reqLen),
                  eSize < reqField((x) => x.reqSize),
                  eBurst < reqField((x) => x.reqBurst),
                  wErr < 0,
                  state < sDec,
                ],
              ),
            ]),
            CaseItem(_c(sDec, 4), [
              eAnyHit < _or(winHit) & ~eEcam,
              eSelOffset < selOffset,
              eSelHost < selHost,
              eTrap < selTrap,
              eSelIdx < selIdx,
              eUnsup < unsup,
              eWrap < isWrap,
              eTotal < mux(isWrap, span, aligned + span - eLow.zeroExtend(13)),
              eWrapBase < wrapBase,
              eLimit < mux(isWrap, wrapBase + span, _c(4096, 13)),
              state < sSel,
            ]),
            CaseItem(_c(sSel, 4), [
              eHostPage <
                  eSelHost +
                      (pageNum.zeroExtend(52) - eSelOffset.zeroExtend(52)),
              eSubPage < pageNum.zeroExtend(ow) - eSelOffset,
              state < sCheck,
            ]),
            CaseItem(_c(sCheck, 4), [
              cur < eLow.zeroExtend(13),
              ba < eLow.zeroExtend(13),
              left < eTotal,
              code < mux(eWrite, plCode, rrCode),
              tSeen < 0,
              tBad < 0,
              If.block([
                Iff(eWrite & immErr, [wErr < 1, state < sWrDrop]),
                ElseIf(eWrite & goMb, [state < sMbox]),
                ElseIf(eWrite, [state < sWrCollect]),
                ElseIf(drainQ.pushReady & immErr, [state < sIdle]),
                ElseIf(drainQ.pushReady & goMb, [state < sMbox]),
                ElseIf(drainQ.pushReady, [state < sRdIssue]),
              ]),
            ]),
            CaseItem(_c(sRdIssue, 4), [
              If(
                issue,
                then: [
                  If(
                    bme,
                    then: [
                      cmdValid < 1,
                      cmdWrite < 0,
                      cmdAddr < [eHostPage, rdDwStart].concat(),
                      cmdLen < rdLenDw,
                      cmdFbe < mux(rdOne, rdFbe & rdLbe, rdFbe),
                      cmdLbe < mux(rdOne, _c(0, 4), rdLbe),
                      cmdTag < (_c(firstTag, 8) + allocPtr.zeroExtend(8)),
                      cmdBuf < 0,
                    ],
                  ),
                  cur < nextCur,
                  left < leftAfter,
                  If(leftAfter.eq(0), then: [state < sIdle]),
                ],
              ),
            ]),
            CaseItem(_c(sWrCollect, 4), [
              If(
                collectFire,
                then: [
                  tSeen < nSeen,
                  tFirst < nFirst,
                  tFirstBe < nFirstBe,
                  tLast < nLast,
                  tLastBe < nLastBe,
                  tBad < nBad,
                  ba < baNext,
                  If(
                    endChunk,
                    then: [
                      wLastChunk < wLastIn,
                      sIdx < nFirst,
                      state < sWrSend,
                    ],
                  ),
                ],
              ),
            ]),
            CaseItem(_c(sWrSend, 4), [
              If(~bme & tSeen, then: [wErr < 1]),
              If(
                cmdSet,
                then: [
                  cmdValid < 1,
                  cmdWrite < 1,
                  cmdAddr <
                      [eHostPage, blockDw + tFirst.zeroExtend(10)].concat(),
                  cmdLen < wLen,
                  cmdFbe < tFirstBe,
                  cmdLbe < mux(wLen.eq(1), _c(0, 4), tLastBe),
                  cmdTag < 0,
                  cmdBuf < _fit(tFirst, wIdxW),
                ],
              ),
              If(
                sendDone,
                then: [
                  cur < nextCur,
                  left < leftAfter,
                  tSeen < 0,
                  tBad < 0,
                  state < mux(wLastChunk, _c(sWrWait, 4), _c(sWrNext, 4)),
                ],
                orElse: [
                  If(~legal & tSeen & bme, then: [state < sWrScan]),
                ],
              ),
            ]),
            CaseItem(_c(sWrScan, 4), [
              If(~bme, then: [wErr < 1]),
              If(
                cmdSet,
                then: [
                  cmdValid < 1,
                  cmdWrite < 1,
                  cmdAddr < [eHostPage, blockDw + sIdx.zeroExtend(10)].concat(),
                  cmdLen < 1,
                  cmdFbe < scanBe,
                  cmdLbe < 0,
                  cmdTag < 0,
                  cmdBuf < _fit(sIdx, wIdxW),
                ],
              ),
              If(
                bme & (scanBe.eq(0) | ~cmdValid) & ~scanLast,
                then: [sIdx < sIdx + 1],
              ),
              If(
                sendDone,
                then: [
                  cur < nextCur,
                  left < leftAfter,
                  tSeen < 0,
                  tBad < 0,
                  state < mux(wLastChunk, _c(sWrWait, 4), _c(sWrNext, 4)),
                ],
              ),
            ]),
            CaseItem(_c(sWrNext, 4), [
              If(pIdle & ~cmdValid, then: [state < sWrCollect]),
            ]),
            CaseItem(_c(sWrWait, 4), [
              If(wDone, then: [state < sWrResp]),
            ]),
            CaseItem(_c(sWrResp, 4), [
              If(wrespFire, then: [state < sIdle]),
            ]),
            CaseItem(_c(sWrDrop, 4), [
              If(wFire & wLastIn, then: [state < sWrResp]),
            ]),
            CaseItem(_c(sMbox, 4), [
              If(
                mFinish,
                then: [
                  If(
                    eWrite,
                    then: [wErr < mResErr, state < sWrResp],
                    orElse: [state < sIdle],
                  ),
                ],
              ),
            ]),
          ]),
          If(
            mCmdSet,
            then: [
              cmdValid < 1,
              cmdWrite < 1,
              cmdAddr < ringAddr.slice(63, 2),
              cmdLen < _c(recordBytes ~/ 4, 11),
              cmdFbe < _c(0xf, 4),
              cmdLbe < _c(0xf, 4),
              cmdTag < 0,
              cmdBuf < 0,
            ],
          ),
        ],
      ),
    ]);

    // ------------------------------------------------------------------
    // Host mailbox.
    final mTimer = Logic(name: 'mbox_timer', width: 32);
    final mAbort = Logic(name: 'mbox_abort');
    final mMsi = Logic(name: 'mbox_msi');
    final mTimeoutPulse = Logic(name: 'mbox_timeout_pulse');
    final mOrdered = Logic(name: 'mbox_ordered');
    final mOrderTarget = Logic(name: 'mbox_order_target', width: 16);
    final isMmio = ~eEcam;
    final used = mProd - mCons;
    final ringOk =
        (~mRingSize.eq(0) &
                mux(
                  eWrite | eEcam,
                  used.lt(mRingSize.zeroExtend(32)),
                  used.eq(0),
                ))
            .named('mbox_ring_ok');
    final timedOut = mTimer.gte(mTimeoutReg).named('mbox_timed_out');
    final ansWrite = writes(registerMboxAnswer);
    final ansValue = merge(mAnsSeq.zeroExtend(32)).slice(15, 0);
    final ansMatch = (ansWrite & inM(mAnswer) & ansValue.eq(mCurSeq)).named(
      'mbox_answer_match',
    );
    final prodInc = (inM(mLeave) & wDone & ~mAbort & ~mReset).named(
      'mbox_prod_inc',
    );
    mFinish <= inM(mFin) & mOrdered & (eWrite | mTaken);
    mBusy <= ~inM(mIdle);

    Logic slotOf(Logic bus) => switch (dataWidth) {
      32 => mux(
        eLow[2],
        [bus, Const(0, width: 32)].concat(),
        bus.zeroExtend(64),
      ),
      64 => bus,
      _ => mux(eLow[3], bus.slice(127, 64), bus.slice(63, 0)),
    };
    Logic slotBeOf(Logic be) => switch (dataWidth) {
      32 => mux(eLow[2], [be, Const(0, width: 4)].concat(), be.zeroExtend(8)),
      64 => be,
      _ => mux(eLow[3], be.slice(15, 8), be.slice(7, 0)),
    };
    Logic busOf(Logic slot) => switch (dataWidth) {
      32 => mux(eLow[2], slot.slice(63, 32), slot.slice(31, 0)),
      64 => slot,
      _ => mux(
        eLow[3],
        [slot, Const(0, width: 64)].concat(),
        slot.zeroExtend(128),
      ),
    };
    final readLanes = harborLaneMask(eLow, eSize, busBytes);
    final writeLanes = wStrbRaw & readLanes;
    final sizeNew = merge(mRingSize.zeroExtend(32));
    final sizeLegal =
        sizeNew.gte(2) & sizeNew.lte(4096) & (sizeNew & (sizeNew - 1)).eq(0);
    final allOnes = ~Const(0, width: dataWidth);

    // The access ends without an answer. A mmio access gets a fabric error.
    List<Conditional> failEnd({bool bmeOff = false, bool timeout = false}) => [
      mState < mFin,
      mBusData < allOnes,
      mResErr < isMmio,
      mEvent < (bmeOff ? Const(1) : isMmio),
      mEventBits < (bmeOff ? _c(statusBusMasterOff, 7) : _c(0, 7)),
      if (timeout) mTimeoutPulse < 1,
    ];

    Sequential(clk, [
      If(
        reset,
        then: [
          mState < mIdle,
          mTimer < 0,
          mAbort < 0,
          mMsi < 0,
          mTimeoutPulse < 0,
          mEvent < 0,
          mEventBits < 0,
          mResErr < 0,
          mOrdered < 1,
          mOrderTarget < 0,
          mBusData < 0,
          mBe < 0,
          mWd < 0,
          mDw < 0,
          mCurSeq < 0,
          mSeq < 0,
          mProd < 0,
          mCons < 0,
          mRingLow < 0,
          mRingHigh < 0,
          mRingSize < 0,
          mEnable < 0,
          mVector < 0,
          mAnsLow < 0,
          mAnsHigh < 0,
          mAnsSeq < 0,
          mStatTimeout < 0,
          mStatStale < 0,
          mTimeoutReg < mboxTimeoutReset,
        ],
        orElse: [
          mEvent < 0,
          mEventBits < 0,
          mTimeoutPulse < 0,
          mMsi < prodInc,
          If(tick & ~inM(mIdle), then: [mTimer < mTimer + 1]),
          Case(mState, [
            CaseItem(_c(mIdle, 4), [
              If(
                mStart,
                then: [
                  mAbort < 0,
                  mBe < slotBeOf(readLanes),
                  mState < mux(eWrite, _c(mWData, 4), _c(mDecide, 4)),
                ],
              ),
            ]),
            CaseItem(_c(mWData, 4), [
              If(
                wFire,
                then: [
                  mBe < slotBeOf(writeLanes),
                  mWd <
                      slotOf(wData) &
                          [
                            for (var b = 7; b >= 0; b--)
                              slotBeOf(writeLanes)[b].replicate(8),
                          ].concat(),
                  mState < mDecide,
                ],
              ),
            ]),
            CaseItem(_c(mDecide, 4), [
              If.block([
                Iff(mCancel, failEnd()),
                ElseIf(~bme, failEnd(bmeOff: true)),
                Else([mTimer < 0, mCurSeq < mSeq, mState < mWait]),
              ]),
            ]),
            CaseItem(_c(mWait, 4), [
              If.block([
                Iff(mCancel, failEnd()),
                ElseIf(timedOut, failEnd(timeout: true)),
                ElseIf(ringOk, [mDw < 0, mState < mRec]),
              ]),
            ]),
            CaseItem(_c(mRec, 4), [
              If.block([
                Iff(mCancel, failEnd()),
                Else([
                  mDw < mDw + 1,
                  If(mDw.eq(7), then: [mState < mSend]),
                ]),
              ]),
            ]),
            CaseItem(_c(mSend, 4), [
              If.block([
                Iff(mCancel, failEnd()),
                ElseIf(~bme, failEnd(bmeOff: true)),
                ElseIf(~cmdValid, [mState < mLeave]),
              ]),
            ]),
            CaseItem(_c(mLeave, 4), [
              If(mReset, then: [mAbort < 1]),
              If(
                wDone,
                then: [
                  If.block([
                    Iff(mAbort | mReset, failEnd()),
                    Else([
                      If(
                        eWrite & isMmio,
                        then: [mState < mFin, mResErr < 0, mBusData < allOnes],
                        orElse: [mState < mAnswer],
                      ),
                    ]),
                  ]),
                ],
              ),
            ]),
            CaseItem(_c(mAnswer, 4), [
              If.block([
                Iff(ansMatch, [
                  mState < mFin,
                  mResErr < 0,
                  mOrderTarget < accepted,
                  mOrdered < barIdle,
                  mBusData < busOf([mAnsHigh, mAnsLow].concat()),
                ]),
                ElseIf(mCancel, failEnd()),
                ElseIf(timedOut, failEnd(timeout: true)),
              ]),
            ]),
            CaseItem(_c(mFin, 4), [
              If(
                ~mOrdered,
                then: [mOrdered < barIdle | barReached(mOrderTarget)],
              ),
              If(mFinish, then: [mState < mIdle]),
            ]),
          ]),
          If(prodInc, then: [mProd < mProd + 1, mSeq < mSeq + 1]),
          If(
            writes(registerMboxRingLow),
            then: [mRingLow < (merge(mRingLow) & _c(0xffffffe0, 32))],
          ),
          If(
            writes(registerMboxRingHigh),
            then: [mRingHigh < merge(mRingHigh)],
          ),
          If(
            writes(registerMboxRingSize) & sizeLegal,
            then: [mRingSize < sizeNew.slice(12, 0)],
          ),
          If(writes(registerMboxCons), then: [mCons < merge(mCons)]),
          If(
            writes(registerMboxCtrl),
            then: [
              If(regBe[0], then: [mEnable < regData[0]]),
              If(regBe[1], then: [mVector < regData.slice(10, 8)]),
            ],
          ),
          If(writes(registerMboxAnswerLow), then: [mAnsLow < merge(mAnsLow)]),
          If(
            writes(registerMboxAnswerHigh),
            then: [mAnsHigh < merge(mAnsHigh)],
          ),
          If(writes(registerMboxAnswer), then: [mAnsSeq < ansValue]),
          If(
            writes(registerMboxTimeout),
            then: [mTimeoutReg < merge(mTimeoutReg)],
          ),
          mStatTimeout <
              (mStatTimeout &
                      ~(writes(registerMboxStatus) & regBe[0] & regData[0])) |
                  mTimeoutPulse,
          mStatStale <
              (mStatStale &
                      ~(writes(registerMboxStatus) & regBe[0] & regData[1])) |
                  (ansWrite & ~ansMatch),
          If(mTimeoutPulse, then: [mEnable < 0]),
          If(mReset, then: [mProd < 0, mCons < 0, mSeq < 0]),
        ],
      ),
    ]);

    addOutput('irq_request', width: 8) <=
        [for (var i = 7; i >= 0; i--) mMsi & mVector.eq(i)].concat();
    addOutput('mbox_enable') <= ~mOff;
    addOutput('mbox_busy') <= mBusy;
    addOutput('mbox_timeout', width: 32) <= mTimeoutReg;
    addOutput('mbox_status', width: 3) <=
        [mBusy, mStatStale, mStatTimeout].concat();

    // ------------------------------------------------------------------
    // MSI forward and the SoC status page.
    final dropFull = Logic(name: 'fwd_dropped_full_reg', width: 16);
    final dropRange = Logic(name: 'fwd_dropped_range_reg', width: 16);
    final fwdErr = Logic(name: 'fwd_error_reg', width: 16);
    final forced = Logic(name: 'fwd_forced_reg', width: 16);
    if (forwardPort == null) {
      for (final c in [dropFull, dropRange, fwdErr, forced]) {
        c <= Const(0, width: 16);
      }
      fwdCount <= Const(0, width: fwdCount.width);
      fwdWaiting <= Const(0);
    } else {
      final aw = addressWidth ?? 32;
      final idxBits = max(1, (forwardDepth - 1).bitLength);
      final addr64 = [fwdAddrHigh, fwdAddrLow].concat();
      final inRange =
          (fwdAddrLow.slice(1, 0).eq(0) &
                  (aw >= 64 ? Const(1) : addr64.getRange(aw, 64).eq(0)) &
                  _or([
                    for (final w in forwardRanges!)
                      addr64.gte(_c(w.start, 64)) &
                          addr64.lt(_c(w.start + w.size, 64)),
                  ]))
              .named('fwd_in_range');
      final wp = Logic(name: 'fwd_wp', width: idxBits);
      final rp = Logic(name: 'fwd_rp', width: idxBits);
      final entAddr = [
        for (var i = 0; i < forwardDepth; i++)
          Logic(name: 'fwd_addr_$i', width: aw),
      ];
      final entData = [
        for (var i = 0; i < forwardDepth; i++)
          Logic(name: 'fwd_data_$i', width: 32),
      ];
      final entTarget = [
        for (var i = 0; i < forwardDepth; i++)
          Logic(name: 'fwd_target_$i', width: 16),
      ];
      Logic next(Logic p) => mux(p.eq(forwardDepth - 1), _c(0, idxBits), p + 1);
      final fire = (writes(registerMsiData) & regBe.or()).named('fwd_fire');
      final full = fwdCount.eq(forwardDepth);
      final push = (fire & inRange & ~full).named('fwd_push');
      final atHead = [for (var i = 0; i < forwardDepth; i++) rp.eq(i)];
      final headTarget = _pick(atHead, entTarget);
      final head = fwdCount.neq(0).named('fwd_head');
      final reached = barReached(headTarget);
      // A flop holds the request until its ack. The head starts the next
      // request only in the cycle after a pop, so its count is the new one.
      final stb = Logic(name: 'fwd_stb');
      final start = (~stb & head & (reached | barIdle)).named('fwd_start');
      final done = forwardPort.ack;
      final pop = (stb & done).named('fwd_pop');
      forwardPort.stb <= stb;
      forwardPort.we <= Const(1);
      // The 32 bit write sits in the lane of its address in the bus word.
      final headAddr = _pick(atHead, entAddr);
      final laneCount = busBytes ~/ 4;
      final lane = laneCount == 1 ? Const(0) : headAddr.slice(busLog - 1, 2);
      forwardPort.addr <=
          [headAddr.getRange(busLog, aw), Const(0, width: busLog)].concat();
      final headData = _pick(atHead, entData);
      forwardPort.dataOut <=
          [for (var i = 0; i < laneCount; i++) headData].concat();
      forwardPort.sel <=
          _pick(
            [for (var i = 0; i < laneCount; i++) lane.eq(i)],
            [for (var i = 0; i < laneCount; i++) _c(0xf << (4 * i), busBytes)],
          );
      fwdWaiting <= head;
      Logic sat(Logic c, Logic event) => mux(event & ~c.eq(0xffff), c + 1, c);
      Sequential(clk, [
        If(
          reset,
          then: [
            wp < 0,
            rp < 0,
            fwdCount < 0,
            stb < 0,
            dropFull < 0,
            dropRange < 0,
            fwdErr < 0,
            forced < 0,
          ],
          orElse: [
            for (var i = 0; i < forwardDepth; i++)
              If(
                push & wp.eq(i),
                then: [
                  entAddr[i] < addr64.getRange(0, aw),
                  entData[i] < merge(fwdData),
                  entTarget[i] < accepted,
                ],
              ),
            If(push, then: [wp < next(wp)]),
            If(pop, then: [rp < next(rp)]),
            fwdCount <
                mux(
                  push & ~pop,
                  fwdCount + 1,
                  mux(pop & ~push, fwdCount - 1, fwdCount),
                ),
            stb < mux(stb, ~done, start),
            dropRange < sat(dropRange, fire & ~inRange),
            dropFull < sat(dropFull, fire & inRange & full),
            fwdErr < sat(fwdErr, pop & forwardPort.err),
            forced < sat(forced, start & ~reached),
          ],
        ),
      ]);
    }
    addOutput('fwd_dropped_full', width: 16) <= dropFull;
    addOutput('fwd_dropped_range', width: 16) <= dropRange;
    addOutput('fwd_error', width: 16) <= fwdErr;
    addOutput('fwd_forced', width: 16) <= forced;
    addOutput('fwd_waiting') <= fwdWaiting;

    if (statusPort != null) {
      final st = statusPort;
      final fire = (st.stb & ~st.ack).named('status_fire');
      final dw = st.windowAddr(0x1000).slice(11, 2);
      final out = Logic(name: 'status_read', width: 32);
      Combinational([
        Case(
          dw,
          [
            CaseItem(_c(statusHost ~/ 4, 10), [
              out < [Const(0, width: 30), mBusy, ~mOff].concat(),
            ]),
            CaseItem(_c(statusMboxTimeout ~/ 4, 10), [out < mTimeoutReg]),
            CaseItem(_c(statusDroppedFull ~/ 4, 10), [
              out < dropFull.zeroExtend(32),
            ]),
            CaseItem(_c(statusDroppedRange ~/ 4, 10), [
              out < dropRange.zeroExtend(32),
            ]),
            CaseItem(_c(statusForwardError ~/ 4, 10), [
              out < fwdErr.zeroExtend(32),
            ]),
            CaseItem(_c(statusForced ~/ 4, 10), [out < forced.zeroExtend(32)]),
            CaseItem(_c(statusWedged ~/ 4, 10), [out < wedged.zeroExtend(32)]),
            CaseItem(_c(statusWriteFullStalls ~/ 4, 10), [
              out < writeFullStalls.zeroExtend(32),
            ]),
          ],
          defaultItem: [out < 0],
        ),
      ]);
      Sequential(clk, [
        If(
          st.reset,
          then: [st.ack < 0, st.dataOut < 0],
          orElse: [st.ack < fire, st.dataOut < mux(fire, out, _c(0, 32))],
        ),
      ]);
    }

    // Write enables of the write buffer.
    Sequential(clk, [
      for (var j = 0; j < mpsDw; j++)
        If(
          reset | clearBe,
          then: [wbe[j] < 0],
          orElse: [
            for (var k = 0; k < bw; k++)
              If(laneOn[k] & laneIdx[k].eq(j), then: [wbe[j] < beatBes[k]]),
          ],
        ),
    ]);

    // ------------------------------------------------------------------
    // Slot state.
    final drainFree = Logic(name: 'drain_free');
    final dPtr = Logic(name: 'd_ptr', width: slotBits);
    // Slots in the order of their reads. Any free slot can take a new read,
    // and the data still goes back in request order.
    final slotQ = HarborRegFifo(
      name: 'slot_q',
      clk: clk,
      reset: reset,
      depth: max(2, readTags),
      pushValid: alloc,
      pushData: allocPtr,
      popReady: drainFree,
    );
    dPtr <= slotQ.popData;
    final allocErr = mux(bme, _c(errNone, 3), _c(errBme, 3));
    for (var i = 0; i < readTags; i++) {
      final expire = timer[i].gte(outTimeout).named('expire_$i');
      final m = cplHdr & match[i];
      toEvent[i] <=
          waiting[i] & ~quar[i] & expire & ~m & ~done[i] & err[i].eq(errNone);
      final inc = mux(quar[i], tick8, tick).zeroExtend(32);
      Sequential(clk, [
        If(
          reset,
          then: [
            busy[i] < 0,
            waiting[i] < 0,
            done[i] < 0,
            quar[i] < 0,
            err[i] < 0,
            timer[i] < 0,
          ],
          orElse: [
            If.block([
              Iff(alloc & allocPtr.eq(i), [
                busy[i] < 1,
                waiting[i] < allocWait,
                done[i] < ~allocWait,
                quar[i] < 0,
                err[i] < allocErr,
                timer[i] < 0,
                remBytes[i] < chunkLen,
                remDw[i] < rdLenDw,
                expLow[i] < cur.slice(6, 0),
                pos[i] <
                    (slotDwBits == 0
                        ? Const(0, width: 1)
                        : cur.slice(slotLog - 1, 2)),
              ]),
              Else([
                If(drainFree & dPtr.eq(i), then: [busy[i] < 0]),
                If.block([
                  Iff(m, [
                    If(
                      ~isSc,
                      then: [
                        If(open, then: [err[i] < cplErrCode]),
                      ],
                      orElse: [
                        If(
                          consistent,
                          then: [
                            remDw[i] < remDw[i] - hdrLen,
                            remBytes[i] < remBytes[i] - consumed,
                            expLow[i] < expLow[i] + consumed.slice(6, 0),
                            pos[i] < pos[i] + _fit(hdrLen, pos[i].width),
                            If(poisoned & open, then: [err[i] < cplErrCode]),
                          ],
                        ),
                      ],
                    ),
                    If(cplFinal, then: [waiting[i] < 0, quar[i] < 0]),
                  ]),
                  ElseIf(waiting[i] & ~quar[i] & expire, [
                    quar[i] < 1,
                    timer[i] < 0,
                    done[i] < 1,
                    If(err[i].eq(errNone), then: [err[i] < errTimeout]),
                  ]),
                  ElseIf(waiting[i] & quar[i] & expire, [
                    waiting[i] < 0,
                    quar[i] < 0,
                  ]),
                  ElseIf(waiting[i], [timer[i] < timer[i] + inc]),
                ]),
                If(pktEnd & pktEndSlot.eq(i), then: [done[i] < 1]),
              ]),
            ]),
          ],
        ),
      ]);
      // The read data waits for the BAR2 writes before its completion.
      Sequential(clk, [
        If(
          reset,
          then: [ordered[i] < 1, orderTarget[i] < 0],
          orElse: [
            If.block([
              Iff(alloc & allocPtr.eq(i), [ordered[i] < 1]),
              ElseIf(m, [orderTarget[i] < accepted, ordered[i] < barIdle]),
              ElseIf(~ordered[i], [
                ordered[i] < barIdle | barReached(orderTarget[i]),
              ]),
            ]),
          ],
        ),
      ]);
    }

    // ------------------------------------------------------------------
    // Drain: read data back in request order.
    final [qPort, qEcam, qMbox, qId, qErr, qLow, qSize, qLen, qBurst, qCode] =
        harborUnpack(drainQ.popData, entryWidths);
    final dActive = Logic(name: 'd_active');
    final dPort = Logic(name: 'd_port');
    final dEcam = Logic(name: 'd_ecam');
    final dMbox = Logic(name: 'd_mbox');
    final dId = Logic(name: 'd_id', width: idWidth);
    final dErr = Logic(name: 'd_err');
    final dBa = Logic(name: 'd_ba', width: 13);
    final dLeft = Logic(name: 'd_left', width: 8);
    final dSize = Logic(name: 'd_size', width: 3);
    final dWrap = Logic(name: 'd_wrap');
    final dWrapBase = Logic(name: 'd_wrap_base', width: 13);
    final dLimit = Logic(name: 'd_limit', width: 13);
    final dCode = Logic(name: 'd_code', width: 3);
    final dLoad = ~dActive & drainQ.popValid;
    drainPop <= dLoad;
    final qSpan = (qLen.zeroExtend(13) + 1) << qSize;
    final qWrapBase = qLow.zeroExtend(13) & ~(qSpan - 1);
    final qWrap = qBurst.eq(HarborMemoryBurst.wrap.value);

    const outDepth = 4;
    final rdataPop = Logic(name: 'rdata_pop');
    final bValid = Logic(name: 'b_valid');
    final bPort = Logic(name: 'b_port');
    final bEcam = Logic(name: 'b_ecam');
    final bMbox = Logic(name: 'b_mbox');
    final bId = Logic(name: 'b_id', width: idWidth);
    final bErr = Logic(name: 'b_err');
    final bLast = Logic(name: 'b_last');
    final bZero = Logic(name: 'b_zero');
    final window = [for (var l = 0; l < bw; l++) rb.window[l]].rconcat();
    final outQ = HarborRegFifo(
      name: 'rdata_q',
      clk: clk,
      reset: reset,
      depth: outDepth,
      pushValid: bValid,
      pushData: harborPack([
        bPort,
        bEcam,
        bId,
        bErr,
        bLast,
        mux(bMbox, mBusData, mux(bZero, Const(0, width: dataWidth), window)),
      ]),
      popReady: rdataPop,
    );
    final credit = (outQ.count.zeroExtend(4) + bValid.zeroExtend(4)).lt(
      outDepth,
    );
    final slotReady = mux(
      dMbox,
      inM(mFin) & mOrdered,
      slotQ.popValid &
          dPtr.selectFrom(busy) &
          dPtr.selectFrom(done) &
          dPtr.selectFrom(ordered),
    );
    final slotErr = ~dPtr.selectFrom(err).eq(errNone);
    final dIssue = (dActive & credit & (dErr | slotReady)).named('d_issue');
    final dBeatBytes = _c(1, 13) << dSize;
    final dRawNext = (dBa & ~(dBeatBytes - 1)) + dBeatBytes;
    final dBlockEnd = mux(dCode.eq(0), ~dRawNext.slice(6, 0).or(), Const(0));
    Logic blockEdge = dBlockEnd;
    for (var c = 1; c <= maxRrCode; c++) {
      blockEdge = mux(dCode.eq(c), ~dRawNext.slice(6 + c, 0).or(), blockEdge);
    }
    final dWrapHit = dWrap & dRawNext.eq(dLimit);
    final dLastBeat = dLeft.eq(0);
    final dEndChunk = dLastBeat | blockEdge | dWrapHit;
    drainFree <= dIssue & ~dErr & ~dMbox & dEndChunk;
    mTaken <= dIssue & dMbox;
    final dOffset = dBa.slice(slotLog - 1, 2);
    rbRdStart <=
        slotIndex(
          dPtr,
          busLog > 2
              ? (dOffset & ~_c((1 << (busLog - 2)) - 1, dOffset.width))
              : dOffset,
        );
    Sequential(clk, [
      If(
        reset,
        then: [dActive < 0, bValid < 0],
        orElse: [
          bValid < dIssue,
          If(
            dIssue,
            then: [
              bPort < dPort,
              bEcam < dEcam,
              bMbox < dMbox,
              bId < dId,
              bErr < dErr | mux(dMbox, mResErr, slotErr),
              bLast < dLastBeat,
              bZero < dErr,
            ],
          ),
          If(
            dLoad,
            then: [
              dActive < 1,
              dPort < qPort,
              dEcam < qEcam,
              dMbox < qMbox,
              dId < qId,
              dErr < qErr,
              dBa < qLow.zeroExtend(13),
              dLeft < qLen,
              dSize < qSize,
              dWrap < qWrap,
              dWrapBase < qWrapBase,
              dLimit < qWrapBase + qSpan,
              dCode < qCode,
            ],
            orElse: [
              If(
                dIssue,
                then: [
                  dBa < mux(dWrapHit, dWrapBase, dRawNext),
                  dLeft < dLeft - 1,
                  If(dLastBeat, then: [dActive < 0]),
                ],
              ),
            ],
          ),
        ],
      ),
    ]);
    final [oPort, oEcam, oId, oErr, oLast, oData] = harborUnpack(outQ.popData, [
      1,
      1,
      idWidth,
      1,
      1,
      dataWidth,
    ]);
    final rReady = mux(
      oEcam,
      ew.rdataReady,
      pw == null ? mw.rdataReady : mux(oPort, pw.rdataReady, mw.rdataReady),
    );
    rdataPop <= outQ.popValid & rReady;
    for (final (p, waist) in [(0, mw), if (pw != null) (1, pw), (2, ew)]) {
      waist.rdataValid <=
          outQ.popValid &
              (p == 2 ? oEcam : (p == 1 ? oPort & ~oEcam : ~oPort & ~oEcam));
      waist.rdataId <= oId;
      waist.rdataData <= oData;
      waist.rdataErr <= oErr;
      waist.rdataLast <= oLast;
      waist.rdataExOkay <= Const(0);
    }

    // ------------------------------------------------------------------
    // Packetizer for memory reads and writes.
    final pActive = Logic(name: 'p_active');
    final pWrite = Logic(name: 'p_write');
    final p4 = Logic(name: 'p_4dw');
    final pG0 = Logic(name: 'p_g0', width: 11);
    final pTotal = Logic(name: 'p_total', width: 11);
    final pBuf = Logic(name: 'p_buf', width: wIdxW);
    final pHdr = [for (var i = 0; i < 4; i++) Logic(name: 'p_h$i', width: 32)];
    final pReady = Logic(name: 'p_ready');
    final pAdvance = (pActive & pReady).named('p_advance');
    final pLast = (pG0 + n).gte(pTotal).named('p_last');
    pLoad <= cmdValid & (~pActive | pAdvance & pLast);
    pIdle <= ~pActive;
    final cmd4 = cmdAddr.slice(61, 30).or();
    final cmdFmt = [
      Const(0, width: 1),
      cmdWrite,
      cmd4,
      Const(0, width: 5),
    ].concat();
    final hdrIn = [
      [cmdFmt, Const(0, width: 14), cmdLen.slice(9, 0)].concat(),
      [completerId, cmdTag, cmdLbe, cmdFbe].concat(),
      mux(
        cmd4,
        cmdAddr.slice(61, 30),
        [cmdAddr.slice(29, 0), Const(0, width: 2)].concat(),
      ),
      [cmdAddr.slice(29, 0), Const(0, width: 2)].concat(),
    ];
    final hdrN = mux(p4, _c(4, 11), _c(3, 11));
    final g0Next = mux(pLoad, _c(0, 11), mux(pAdvance, pG0 + n, pG0));
    final hdrNext = mux(pLoad, mux(cmd4, _c(4, 11), _c(3, 11)), hdrN);
    final bufNext = mux(pLoad, cmdBuf, pBuf);
    wbRdStart <=
        bufNext +
            _fit(mux(g0Next.gt(hdrNext), g0Next - hdrNext, _c(0, 11)), wIdxW);
    final pPayBeat = pG0.gte(hdrN);
    final pLanes = <Logic>[];
    final pKeep = <Logic>[];
    for (var j = 0; j < n; j++) {
      final g = pG0 + j;
      final isHdr = g.lt(hdrN);
      final isPay = ~isHdr & g.lt(pTotal);
      Logic hv = pHdr[0];
      for (var k = 1; k < 4; k++) {
        hv = mux(g.eq(k), pHdr[k], hv);
      }
      final pay = tlpSwapBytes(
        j == 0 ? wb.window[0] : mux(pPayBeat, wb.window[j], wb.window[0]),
      );
      pLanes.add(mux(isHdr, hv, mux(isPay, pay, Const(0, width: 32))));
      pKeep.add(g.lt(pTotal).replicate(4));
    }
    Sequential(clk, [
      If(
        reset,
        then: [pActive < 0, pG0 < 0],
        orElse: [
          pG0 < g0Next,
          If(
            pLoad,
            then: [
              pActive < 1,
              pWrite < cmdWrite,
              p4 < cmd4,
              pBuf < cmdBuf,
              pTotal <
                  mux(cmd4, _c(4, 11), _c(3, 11)) +
                      mux(cmdWrite, cmdLen, _c(0, 11)),
              for (var k = 0; k < 4; k++) pHdr[k] < hdrIn[k],
            ],
            orElse: [
              If(pAdvance & pLast, then: [pActive < 0]),
            ],
          ),
        ],
      ),
    ]);

    // ------------------------------------------------------------------
    // TX arbiter between the packetizer and the BAR4 completions.
    final gSel = Logic(name: 'tx_sel');
    final locked = Logic(name: 'tx_locked');
    final pUser = mux(
      pLast,
      _c(1, HarborPcieStream.userWidth),
      _c(0, HarborPcieStream.userWidth),
    );
    txi.valid <= mux(gSel, cValid, pActive);
    txi.data <= mux(gSel, cData, pLanes.rconcat());
    txi.keep <= mux(gSel, cKeep, pKeep.rconcat());
    txi.last <= mux(gSel, cLast, pLast);
    txi.user <= mux(gSel, _c(0, HarborPcieStream.userWidth), pUser);
    pReady <= ~gSel & txi.ready;
    cReady <= gSel & txi.ready;
    final txFire = txi.valid & txi.ready;
    final other = mux(gSel, pActive, cValid);
    Sequential(clk, [
      If(
        reset,
        then: [gSel < 0, locked < 0],
        orElse: [
          If.block([
            Iff(txFire & txi.last, [
              locked < 0,
              If(other, then: [gSel < ~gSel]),
            ]),
            ElseIf(txFire, [locked < 1]),
            ElseIf(~locked & ~txi.valid & other, [gSel < ~gSel]),
          ]),
        ],
      ),
    ]);

    // Requests that have left the bridge TX port.
    final leave = txr.valid & txr.ready & txr.last & txr.user[0];
    Sequential(clk, [
      If(
        reset,
        then: [outCount < 0],
        orElse: [
          outCount < outCount + pLoad.zeroExtend(4) - leave.zeroExtend(4),
        ],
      ),
    ]);
  }
}
