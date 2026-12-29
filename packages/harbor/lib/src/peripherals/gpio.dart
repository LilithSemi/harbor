import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../clock/cdc.dart' show harborInterruptFlop;
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import 'pcie/device_table.dart';
import 'pinmux.dart';
import 'registers/gpio_registers.dart';

/// General-Purpose I/O (GPIO) peripheral.
///
/// Provides configurable input/output pins with direction control,
/// output value, and input readback registers.
///
/// Register map (each register in its own 64-bit-aligned slot, so a 32-bit
/// access lands in the low word on both a 32-bit and a 64-bit fabric, and the
/// byte-address decode needs no high/low-half selection):
/// - 0x00: INPUT   (read-only, current pin values)
/// - 0x08: OUTPUT  (read/write, output values)
/// - 0x10: DIR     (read/write, 1=output, 0=input)
/// - 0x18: IRQ_EN  (read/write, interrupt enable per pin)
/// - 0x20: IRQ_STATUS (read/write-1-to-clear, interrupt status)
/// - 0x28: IRQ_EDGE (read/write, 0=level, 1=edge triggered)
/// - 0x30: IRQ_FALL (read/write, 1=falling edge triggered)
///
/// A pin takes its trigger from the IRQ_EDGE and IRQ_FALL bits together:
/// both 0 is high level, IRQ_EDGE only is rising edge, IRQ_FALL only is
/// falling edge, and both 1 is both edges. There is no low level trigger.
///
/// With pinmux [banks], FUNC k of a pin gives the pad out and output enable
/// to its k-th function. An output function with no output enable makes the
/// pad an output, and an input function makes it an input. INPUT and the
/// interrupts still see every pad. A device input takes the level of the
/// lowest pad that selects it, or its idle value when no pad selects it.
class HarborGpio extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborDeviceTableProvider {
  /// Number of GPIO pins.
  final int pinCount;

  /// Base address in the SoC memory map.
  final int baseAddress;

  /// Wishbone slave address width. Defaults to 12 (the 0x1000 window).
  final int busAddressWidth;

  /// Wishbone slave data width. Must match the SoC fabric (e.g. 64 on an RV64
  /// SoC). The registers are 32 bits wide with up to 32 pins and 64 bits wide
  /// with 33 to 64 pins. The bus must be at least as wide as the registers.
  final int busDataWidth;

  /// Device tree label of the node, which a child node uses to name this
  /// controller in a `<&label pin flags>` property.
  final String dtLabel;

  /// The `gpio-line-names` of the device tree node, one name for each pin.
  /// An empty name is a pin with no name. The node has no such property when
  /// it is null. `HarborSoC.bindBoardGpio` sets it.
  List<String>? lineNames;

  /// The pinmux banks. They take the pins in order from pin 0.
  final List<HarborPinmuxBank> banks;

  /// The pinmux signals in port order. Signal k of an output has the input
  /// `fn_out_<k>` and, with an output enable, `fn_oe_<k>`. Signal k of an
  /// input has the output `fn_in_<k>`.
  late final List<HarborPinFunction> pinSignals = HarborPinmuxBank.signals(
    banks,
  );

  bool get hasPinmux => banks.any((b) => b.functions.isNotEmpty);

  /// Bus slave port.
  late final BusSlavePort bus;

  /// GPIO pin I/O (directly exposed for board connection).
  Logic get gpioIn => input('gpio_in');
  Logic get gpioOut => output('gpio_out');
  Logic get gpioDir => output('gpio_dir');

  /// Interrupt output.
  Logic get interrupt => output('interrupt');

  HarborGpio({
    required this.baseAddress,
    this.pinCount = 32,
    this.busAddressWidth = 12,
    this.busDataWidth = 32,
    this.dtLabel = 'gpio',
    this.banks = const [],
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborGpio', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: busAddressWidth,
             dataWidth: busDataWidth,
             cross: crossFabricClock,
           ),
           'p$pinCount',
           if (banks.any((b) => b.functions.isNotEmpty))
             'mux${_hash(HarborPinmuxBank.signature(banks))}',
         ]),
         name: name ?? 'gpio',
       ) {
    if (pinCount > busDataWidth || pinCount > 64) {
      throw ArgumentError.value(
        pinCount,
        'pinCount',
        'must not exceed busDataWidth ($busDataWidth) or 64',
      );
    }
    HarborPinmuxBank.validate(banks);
    final bankPins = banks.fold(0, (n, b) => n + b.padCount);
    if (bankPins > pinCount) {
      throw ArgumentError.value(
        bankPins,
        'banks',
        'have more pads than the $pinCount pins',
      );
    }

    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);

    createPort('gpio_in', PortDirection.input, width: pinCount);
    addOutput('gpio_out', width: pinCount);
    addOutput('gpio_dir', width: pinCount);
    addOutput('interrupt');
    for (final (k, s) in pinSignals.indexed) {
      if (s.isInput) {
        addOutput('fn_in_$k');
      } else {
        createPort('fn_out_$k', PortDirection.input);
        if (s.hasOe) createPort('fn_oe_$k', PortDirection.input);
      }
    }

    // Bus read-data width. A register narrower than the bus is zero-extended
    // into the low lanes.
    final dw = busDataWidth;

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: busAddressWidth,
      dataWidth: dw,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );

    final clk = input('clk');
    final reset = bus.reset;

    final prevInput = Logic(name: 'prev_input', width: pinCount);

    // Pins raising a status bit this cycle: a rising edge on an edge-triggered
    // pin, or a high level on a level-triggered one. This is one vector, not a
    // per-pin conditional.
    final irqDetect = Logic(name: 'irq_set', width: pinCount);

    final regs = harborGpioRegisters(
      pinCount: pinCount,
      banks: banks,
    ).build(bus, clk, reset, hwSet: {'IRQ_STATUS.PINS': irqDetect});
    regs.live('INPUT.PINS') <= gpioIn;
    final selects = harborPinmuxSelects(regs, banks, clk, reset);
    regs.checkDriven();
    final output = regs.field('OUTPUT.PINS');
    final dir = regs.field('DIR.PINS');
    final irqEn = regs.field('IRQ_EN.PINS');
    final irqStatus = regs.field('IRQ_STATUS.PINS');
    final irqEdge = regs.field('IRQ_EDGE.PINS');
    final irqFall = regs.field('IRQ_FALL.PINS');

    irqDetect <=
        ((irqEdge & gpioIn & ~prevInput) |
            (irqFall & ~gpioIn & prevInput) |
            (~irqEdge & ~irqFall & gpioIn));

    if (hasPinmux) {
      _buildPinmux(selects, output, dir);
    } else {
      gpioOut <= output;
      gpioDir <= dir;
    }

    // Interrupt: OR of all enabled, active interrupts
    interrupt <=
        harborInterruptFlop(
          clk,
          reset,
          (irqStatus & irqEn).or(),
          cross: crossFabricClock,
        );

    Sequential(clk, [
      If(
        reset,
        then: [prevInput < Const(0, width: pinCount)],
        orElse: [prevInput < gpioIn],
      ),
    ]);
  }

  void _buildPinmux(List<List<Logic>> selects, Logic out, Logic dir) {
    final index = {for (final (k, s) in pinSignals.indexed) s.name: k};
    final outBits = [for (var p = 0; p < pinCount; p++) out[p]];
    final oeBits = [for (var p = 0; p < pinCount; p++) dir[p]];
    final taps = <int, List<(int, Logic)>>{};
    var first = 0;
    for (final (b, bank) in banks.indexed) {
      for (var j = 0; j < bank.padCount && selects[b].isNotEmpty; j++) {
        final fns = bank.functionsOf(j);
        if (fns.isEmpty) continue;
        final p = first + j;
        final sel = selects[b][j];
        final host = sel.eq(Const(0, width: sel.width));
        final outs = [out[p] & host];
        final oes = [dir[p] & host];
        for (final (n, f) in fns.indexed) {
          final k = index[f.name]!;
          final hit = sel
              .eq(Const(n + 1, width: sel.width))
              .named('func_hit_p${p}_${n + 1}');
          if (f.isInput) {
            taps.putIfAbsent(k, () => []).add((p, hit));
          } else {
            outs.add(input('fn_out_$k') & hit);
            oes.add((f.hasOe ? input('fn_oe_$k') : Const(1)) & hit);
          }
        }
        outBits[p] = outs.reduce((a, c) => a | c);
        oeBits[p] = oes.reduce((a, c) => a | c);
      }
      first += bank.padCount;
    }
    gpioOut <= outBits.rconcat();
    gpioDir <= oeBits.rconcat();

    // The lowest pad that selects an input wins.
    for (final (k, s) in pinSignals.indexed) {
      if (!s.isInput) continue;
      Logic v = Const(s.idle);
      for (final (p, hit) in (taps[k] ?? const <(int, Logic)>[]).reversed) {
        v = mux(hit, gpioIn[p], v);
      }
      output('fn_in_$k') <= v;
    }
  }

  static String _hash(String text) {
    var h = 0x811c9dc5;
    for (final c in text.codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  @override
  int get deviceTableType => HarborDeviceTable.fourccGpio;

  @override
  int get deviceTableParam => pinCount;

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['harbor,gpio'],
    label: dtLabel,
    reg: BusAddressRange(baseAddress, 0x1000),
    // The driver builds an interrupt domain with two cells, the pin and the
    // trigger type, when the node has an interrupt.
    interruptDomainCells: 2,
    properties: {
      'ngpios': pinCount,
      '#gpio-cells': 2,
      'gpio-controller': true,
      if (lineNames case final names?) 'gpio-line-names': names,
    },
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, 0x1000)],
    properties: {
      'compatible': ['harbor,gpio'],
      'ngpios': pinCount,
      '#gpio-cells': 2,
      'gpio-controller': true,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'GPIO',
    groupName: 'GPIO',
    description: 'General-purpose I/O controller',
    baseAddress: baseAddress,
    size: 0x1000,
  );
}
