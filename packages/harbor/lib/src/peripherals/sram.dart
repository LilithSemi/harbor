import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../bus/axi4/axi4_exclusive.dart';
import '../bus/bus.dart';
import '../bus/port/fabric_kind.dart';
import '../bus/port/memory_port.dart';
import '../bus/port/memory_waist.dart';
import '../bus/wishbone/wishbone_interface.dart';
import '../bus/wishbone/wishbone_memory_port.dart';
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import '../soc/target.dart';
import 'memory_waist_beats.dart';
import 'sram_core.dart';

/// On-chip SRAM memory module.
///
/// A bus adapter on a [HarborSramCore], which builds the memory of the
/// target: FPGA block RAM, PDK SRAM macros, a Verilator array, or a model.
/// The bus byte-lane selects are the write mask, so a sub-word store
/// changes only its bytes. The ack comes on the cycle after the strobe,
/// with the read data.
///
/// On AXI4 and TileLink, [bus] is a memory slave port of [protocol] with an
/// outstanding depth of 1, and [HarborMemoryBeats] runs each burst one beat
/// at a time on the storage.
///
/// On Wishbone, the `bus` port drives the core directly and [bus] is null.
/// Each beat is a classic cycle: the core access starts in the strobe cycle
/// and ACK comes on the next cycle. A burst (CTI 010) runs as classic
/// cycles, so each beat takes 2 cycles. ERR stays low. A write is in the
/// memory when its ACK comes.
class HarborSram extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider {
  final int? busDataWidth;
  final int size;
  final int baseAddress;
  final int dataWidth;

  /// The fabric kind of the native memory port.
  final HarborFabricKind protocol;

  /// Request ID width of the memory port.
  final int idWidth;

  /// The aligned block a Wishbone burst request covers. On Wishbone it only
  /// feeds the burst range check of the address map, because the bus runs
  /// each beat as a classic cycle.
  final int wishboneBurstBeats;

  /// The IDs of the AXI4 exclusive monitor, or null for no monitor. See
  /// [HarborMemorySlavePort.create].
  final HarborAxi4Exclusive? exclusive;

  /// The memory slave port. It takes one request at a time. Null on
  /// Wishbone.
  late final HarborMemorySlavePort? bus;

  /// Requests the memory holds in flight.
  static const int outstanding = 1;

  HarborSram({
    required this.baseAddress,
    required this.size,
    this.dataWidth = 32,
    int? busAddressWidth,
    this.busDataWidth,
    this.protocol = HarborFabricKind.wishbone,
    this.idWidth = 1,
    this.wishboneBurstBeats = 8,
    this.exclusive,
    HarborDeviceTarget? target,
    String? name,
  }) : super(
         _definitionName(
           size: size,
           dataWidth: dataWidth,
           addressWidth: busAddressWidth ?? _addressWidth(size, dataWidth),
           protocol: protocol,
           idWidth: idWidth,
           wishboneBurstBeats: wishboneBurstBeats,
           exclusive: exclusive,
           target: target,
         ),
         name: name ?? 'sram',
       ) {
    if (busDataWidth != null && busDataWidth != dataWidth) {
      throw ArgumentError.value(
        busDataWidth,
        'busDataWidth',
        'must match dataWidth $dataWidth',
      );
    }
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final clk = input('clk');

    final bytesPerWord = dataWidth ~/ 8;
    final numWords = size ~/ bytesPerWord;
    final addrWidth = numWords > 1 ? (numWords - 1).bitLength : 1;
    final byteOffsetBits = bytesPerWord > 1 ? (bytesPerWord - 1).bitLength : 0;

    final config = HarborMemoryWaistConfig(
      addressWidth: busAddressWidth ?? _addressWidth(size, dataWidth),
      dataWidth: dataWidth,
      idWidth: idWidth,
      outstanding: outstanding,
    );
    final ack = Logic(name: 'mem_ack');
    final datOut = Logic(name: 'mem_dat_out', width: dataWidth);
    final Logic stb;
    final Logic we;
    final Logic addr;
    final Logic datIn;
    final Logic sel;
    if (protocol == HarborFabricKind.wishbone) {
      if (exclusive != null) {
        throw ArgumentError('an exclusive monitor needs a full AXI4 port');
      }
      bus = null;
      final wb = addInterface(
        WishboneInterface(harborWishboneMemoryConfig(config)),
        name: 'bus',
        role: PairRole.consumer,
      ).internalInterface!;
      stb = wb.cyc & wb.stb & ~ack & ~input('reset');
      we = wb.we;
      addr = wb.adr;
      datIn = wb.datMosi;
      sel = wb.sel;
      wb.ack <= ack & wb.cyc & wb.stb;
      wb.err! <= Const(0);
      wb.datMiso <= datOut;
    } else {
      final port = HarborMemorySlavePort.create(
        module: this,
        name: 'bus',
        kind: protocol,
        config: config,
        clk: clk,
        reset: input('reset'),
        wishboneBurstBeats: wishboneBurstBeats,
        exclusive: exclusive,
        deviceAddressWidth: (size - 1).bitLength,
      );
      bus = port;
      final beats = HarborMemoryBeats(
        clk: clk,
        reset: port.reset,
        waist: port.waist,
        ack: ack,
        dataOut: datOut,
      );
      stb = beats.stb;
      we = beats.we;
      addr = beats.addr;
      datIn = beats.dataIn;
      sel = beats.sel;
    }

    final wordAddr = byteOffsetBits > 0
        ? addr.getRange(byteOffsetBits, byteOffsetBits + addrWidth)
        : addr.getRange(0, addrWidth);

    // The strobe is low in the ack cycle and in reset, so each beat is one
    // access of the core, and the ack comes with its read data.
    final core = addSubModule(
      HarborSramCore(
        target,
        words: numWords,
        dataWidth: dataWidth,
        name: 'core',
      ),
    );
    core.input('clk').srcConnection! <= clk;
    core.input('addr').srcConnection! <= wordAddr;
    core.input('wrData').srcConnection! <= datIn;
    core.input('wrMask').srcConnection! <= sel;
    core.input('write').srcConnection! <= stb & we;
    core.input('read').srcConnection! <= stb & ~we;
    datOut <= core.output('rdData');

    Sequential(clk, [ack < stb]);
  }

  // Byte address bits that cover [size].
  static int _addressWidth(int size, int dataWidth) {
    final bytesPerWord = dataWidth ~/ 8;
    final numWords = size ~/ bytesPerWord;
    final addrWidth = numWords > 1 ? (numWords - 1).bitLength : 1;
    final byteOffsetBits = bytesPerWord > 1 ? (bytesPerWord - 1).bitLength : 0;
    return addrWidth + byteOffsetBits;
  }

  static String _definitionName({
    required int size,
    required int dataWidth,
    required int addressWidth,
    required HarborFabricKind protocol,
    required int idWidth,
    required int wishboneBurstBeats,
    required HarborAxi4Exclusive? exclusive,
    required HarborDeviceTarget? target,
  }) {
    final store = switch (target) {
      null => 'generic',
      HarborFpgaTarget(:final vendor) => vendor.name,
      _ => target.name.replaceAll(RegExp('[^A-Za-z0-9]'), '_'),
    };
    final burst = protocol == HarborFabricKind.wishbone
        ? '_b$wishboneBurstBeats'
        : '';
    return 'HarborSram_${size}_d${dataWidth}_a$addressWidth'
        '_${protocol.name}_i${idWidth}_n${outstanding}_q0${burst}_$store'
        '${exclusive == null ? '' : '_${exclusive.tag}'}';
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['harbor,sram', 'mmio-sram'],
    reg: BusAddressRange(baseAddress, size),
    properties: {'data-width': dataWidth},
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, size)],
    properties: {
      'compatible': ['harbor,sram', 'mmio-sram'],
      'data-width': dataWidth,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'SRAM',
    groupName: 'SRAM',
    description: 'On-chip SRAM memory',
    baseAddress: baseAddress,
    size: size,
  );
}
