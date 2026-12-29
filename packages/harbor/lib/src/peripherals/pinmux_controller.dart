import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import 'pinmux.dart';
import 'register_map.dart';

/// The registers of a pinmux controller: the FUNC registers of [banks] from
/// 0x00, each in its own 64-bit slot. The window is [size] bytes.
HarborRegisterMap harborPinmuxMap(
  List<HarborPinmuxBank> banks, {
  int size = 0x1000,
}) => HarborRegisterMap(
  name: 'pinmux',
  description:
      'Pin function select. FUNC value k of a pad selects its function '
      'k + 1. The value 0 selects the first function.',
  size: size,
  registers: harborPinmuxRegisters(banks, offset: 0),
);

/// A pinmux controller with no GPIO. Each pad has only device functions,
/// and FUNC 0 after reset selects the first function of the pad.
///
/// Pad p of the controller has `pad_in[p]`, `pad_out[p]` and `pad_oe[p]`.
/// The banks take the pads in order from pad 0. The function ports are the
/// same as on [HarborPinmuxBank] hosts: see [harborPinmuxPorts].
class HarborPinmux extends BridgeModule
    with HarborDeviceTreeNodeProvider, HarborSvdPeripheralProvider {
  final int baseAddress;
  final List<HarborPinmuxBank> banks;

  /// The window size in bytes, a power of two.
  final int size;
  late final BusSlavePort bus;

  /// The pinmux signals in port order.
  late final List<HarborPinFunction> pinSignals = HarborPinmuxBank.signals(
    banks,
  );

  int get padCount => banks.fold(0, (n, b) => n + b.padCount);

  HarborPinmux({
    required this.baseAddress,
    required this.banks,
    this.size = 0x1000,
    int busAddressWidth = 12,
    int busDataWidth = 32,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborPinmux', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: busAddressWidth,
             dataWidth: busDataWidth,
             cross: crossFabricClock,
           ),
           'h${HarborPinmuxBank.hash(banks)}',
           's${size.toRadixString(16)}',
         ]),
         name: name ?? 'pinmux',
       ) {
    if (banks.isEmpty || banks.any((b) => b.hosted)) {
      throw ArgumentError.value(
        banks,
        'banks',
        'must be one or more banks with no host',
      );
    }
    HarborPinmuxBank.validate(banks);

    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('pad_in', PortDirection.input, width: padCount);
    addOutput('pad_out', width: padCount);
    addOutput('pad_oe', width: padCount);
    harborPinmuxPorts(this, pinSignals);

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: busAddressWidth,
      dataWidth: busDataWidth,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );
    final clk = input('clk');
    final regs = harborPinmuxMap(banks, size: size).build(bus, clk, bus.reset);
    final selects = harborPinmuxSelects(regs, banks, clk, bus.reset);
    regs.checkDriven();

    final index = {for (final (k, s) in pinSignals.indexed) s.name: k};
    final outBits = <Logic>[for (var p = 0; p < padCount; p++) Const(0)];
    final oeBits = <Logic>[for (var p = 0; p < padCount; p++) Const(0)];
    harborPinmuxPads(
      banks,
      selects,
      padIn: input('pad_in'),
      out: outBits,
      oe: oeBits,
      fnOut: (n) => input('fn_out_${index[n]}'),
      fnOe: (n) => input('fn_oe_${index[n]}'),
      fnIn: (n, v) => output('fn_in_${index[n]}') <= v,
    );
    output('pad_out') <= outBits.rconcat();
    output('pad_oe') <= oeBits.rconcat();
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['harbor,pinmux'],
    reg: BusAddressRange(baseAddress, size),
    properties: {'harbor,pads': padCount},
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: name.toUpperCase(),
    groupName: 'PINMUX',
    description: 'Pin function select',
    baseAddress: baseAddress,
    size: size,
    registers: harborPinmuxMap(banks, size: size),
  );
}
