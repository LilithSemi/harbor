import 'package:harbor/harbor.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

class _Ram extends BridgeModule
    with HarborDeviceTreeNodeProvider, HarborSystemMemoryProvider {
  final int base;
  final int bytes;

  _Ram(this.base, this.bytes) : super('DocRam', name: 'ram') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['test,ram'],
    reg: BusAddressRange(base, bytes),
  );

  @override
  List<BusAddressRange> get systemMemory => [BusAddressRange(base, bytes)];

  @override
  HarborMemoryInfo get memoryInfo => HarborMemoryInfo(
    kind: HarborMemoryKind.psram,
    sizeBytes: bytes,
    widthBits: 32,
  );
}

/// A small SoC with one hart, a UART, a 32 pin GPIO, a CLINT, a PLIC and a
/// RAM, for tests of the documentation facts.
Future<HarborSoC> buildDocSoc() async {
  final soc = HarborSoC(
    name: 'DocSoc',
    compatible: 'test,doc',
    target: const HarborSimTarget(frequency: 50000000),
    cpus: [HarborCpu(hartId: 0, isa: 'rv64imac')],
    clocks: [
      HarborClockConfig.fixed(
        name: 'sys',
        frequency: 50000000,
        sourceFrequency: 50000000,
        isPrimary: true,
      ),
    ],
  );
  soc.addPeripheral(HarborClint(baseAddress: 0x02000000, name: 'clint'));
  soc.addPeripheral(
    HarborPlic(baseAddress: 0x0C000000, sources: 32, name: 'plic'),
  );
  soc.addPeripheral(HarborUart(baseAddress: 0x10000000, name: 'uart0'));
  soc.addPeripheral(
    HarborGpio(baseAddress: 0x10001000, pinCount: 32, name: 'gpio0'),
  );
  soc.addPeripheral(_Ram(0x80000000, 0x10000));
  return soc;
}
