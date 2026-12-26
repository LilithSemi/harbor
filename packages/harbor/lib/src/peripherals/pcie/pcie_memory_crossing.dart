import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../../bus/port/fabric_kind.dart';
import '../../bus/port/memory_port.dart';
import '../../bus/port/memory_waist.dart';
import '../../bus/port/port_cdc.dart';

/// Crosses a memory master of the PCIe user clock to the fabric clock.
///
/// The `device` interface is a native memory slave on the device clock. The
/// `memory` interface is a native memory master on the clock of the module,
/// which a SoC drives with the fabric clock. Add it to a SoC with `addMaster`
/// and connect the `memory` interface of the PCIe DMA or of the memory
/// completer to `device`.
///
/// [deviceReset] resets the device side of the crossing. For the DMA it is
/// the reset of the DMA joined with `memory_reset`, so that the slave port
/// and the crossing reset together.
///
/// The outputs `debug_dropped`, `debug_recover`, `debug_recover_timeouts` and
/// `debug_giveup_held` show what the crossing dropped after a device reset.
class HarborPcieMemoryCrossing extends BridgeModule {
  HarborPcieMemoryCrossing({
    required Logic deviceClk,
    required Logic deviceReset,
    required HarborFabricKind fabricKind,
    int addressWidth = 32,
    int dataWidth = 64,
    int outstanding = 1,
    int? idWidth,
    super.name = 'pcie_memory_crossing',
  }) : super(
         'HarborPcieMemoryCrossing_A${addressWidth}_D${dataWidth}'
         '_${fabricKind.name}${outstanding == 1 ? '' : '_N$outstanding'}'
         '${idWidth == null ? '' : '_I$idWidth'}',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    deviceClk = addInput('device_clk', deviceClk);
    deviceReset = addInput('device_reset', deviceReset);

    final config = HarborMemoryWaistConfig(
      addressWidth: addressWidth,
      dataWidth: dataWidth,
      idWidth: idWidth ?? (outstanding > 1 ? (outstanding - 1).bitLength : 1),
      outstanding: outstanding,
    );
    final device = HarborMemorySlavePort.create(
      module: this,
      name: 'device',
      kind: fabricKind,
      config: config,
      clk: deviceClk,
      reset: deviceReset,
    );
    final memory = HarborMemoryMasterPort.create(
      module: this,
      name: 'memory',
      kind: fabricKind,
      config: config,
      clk: deviceClk,
      reset: deviceReset,
      fabricClock: HarborFabricClock(clk: input('clk'), reset: input('reset')),
    );
    memory.addDebugOutputs(this, 'debug');
    _connect(device.waist, memory.waist);
  }

  static void _connect(HarborMemoryWaist source, HarborMemoryWaist sink) {
    sink.reqValid <= source.reqValid;
    sink.reqId <= source.reqId;
    sink.reqWrite <= source.reqWrite;
    sink.reqAddr <= source.reqAddr;
    sink.reqLen <= source.reqLen;
    sink.reqSize <= source.reqSize;
    sink.reqBurst <= source.reqBurst;
    sink.reqExclusive <= source.reqExclusive;
    source.reqReady <= sink.reqReady;

    sink.wdataValid <= source.wdataValid;
    sink.wdataData <= source.wdataData;
    sink.wdataStrb <= source.wdataStrb;
    sink.wdataLast <= source.wdataLast;
    source.wdataReady <= sink.wdataReady;

    source.rdataValid <= sink.rdataValid;
    source.rdataId <= sink.rdataId;
    source.rdataData <= sink.rdataData;
    source.rdataErr <= sink.rdataErr;
    source.rdataLast <= sink.rdataLast;
    source.rdataExOkay <= sink.rdataExOkay;
    sink.rdataReady <= source.rdataReady;

    source.wrespValid <= sink.wrespValid;
    source.wrespId <= sink.wrespId;
    source.wrespErr <= sink.wrespErr;
    source.wrespExOkay <= sink.wrespExOkay;
    sink.wrespReady <= source.wrespReady;
  }
}
