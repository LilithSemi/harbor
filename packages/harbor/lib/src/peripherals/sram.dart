import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../bus/axi4/axi4_exclusive.dart';
import '../bus/bus.dart';
import '../bus/port/fabric_kind.dart';
import '../bus/port/memory_port.dart';
import '../bus/port/memory_waist.dart';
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
/// [bus] is a memory slave port of [protocol] with an outstanding depth of 1.
/// [HarborMemoryBeats] runs each burst one beat at a time on the storage.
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

  /// The aligned block a Wishbone burst request covers.
  final int wishboneBurstBeats;

  /// The IDs of the AXI4 exclusive monitor, or null for no monitor. See
  /// [HarborMemorySlavePort.create].
  final HarborAxi4Exclusive? exclusive;

  /// The memory slave port. It takes one request at a time.
  late final HarborMemorySlavePort bus;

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

    bus = HarborMemorySlavePort.create(
      module: this,
      name: 'bus',
      kind: protocol,
      config: HarborMemoryWaistConfig(
        addressWidth: busAddressWidth ?? _addressWidth(size, dataWidth),
        dataWidth: dataWidth,
        idWidth: idWidth,
        outstanding: outstanding,
      ),
      clk: clk,
      reset: input('reset'),
      wishboneBurstBeats: wishboneBurstBeats,
      exclusive: exclusive,
      deviceAddressWidth: (size - 1).bitLength,
    );

    final ack = Logic(name: 'mem_ack');
    final datOut = Logic(name: 'mem_dat_out', width: dataWidth);
    final beats = HarborMemoryBeats(
      clk: clk,
      reset: bus.reset,
      waist: bus.waist,
      ack: ack,
      dataOut: datOut,
    );
    final stb = beats.stb;
    final we = beats.we;
    final addr = beats.addr;
    final datIn = beats.dataIn;
    final sel = beats.sel;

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
