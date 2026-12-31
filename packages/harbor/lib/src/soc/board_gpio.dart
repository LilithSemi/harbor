import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../clock/cdc.dart';
import '../peripherals/gpio.dart';
import 'board.dart';
import 'harbor_soc.dart';
import 'target.dart';

/// A set of board pins that [HarborSoCBoardGpio.bindBoardGpio] puts on a
/// [HarborGpio].
///
/// Pin `i` of a group is bit [firstBit] + `i` of the GPIO. Each group has its
/// own byte, so a group keeps its bits when another group is not bound. A
/// group has at most [bitsPerGroup] pins. Groups on the same bits must bind to
/// different GPIOs.
enum HarborBoardGpioGroup {
  /// Push buttons. Inputs on bits 0 to 7.
  buttons(0, input: true),

  /// DIP switches. Inputs on bits 8 to 15.
  dips(8, input: true),

  /// User LEDs. Outputs on bits 16 to 23. A LED is on when its output bit and
  /// its direction bit are both 1.
  leds(16, input: false);

  /// The GPIO bit of the first pin of the group.
  final int firstBit;

  /// True when the pins of the group are inputs of the FPGA.
  final bool input;

  /// Number of GPIO bits that one group has.
  static const bitsPerGroup = 8;

  const HarborBoardGpioGroup(this.firstBit, {required this.input});
}

/// The pins of one [HarborBoardGpioGroup] on a board.
class HarborBoardGpioPins {
  /// Pin catalog names. Entry `i` is bit `i` of the group.
  final List<String> pins;

  /// True when the pin is low for a pressed button, a switch that is on or a
  /// LED that is on. The GPIO bit is 1 for those states anyway.
  final bool activeLow;

  const HarborBoardGpioPins(this.pins, {this.activeLow = false});
}

extension HarborSoCBoardGpio on HarborSoC {
  /// Binds the [groups] pins of [board] to [gpio], at the bits of
  /// [HarborBoardGpioGroup].
  ///
  /// A catalog pin such as `dip[2]` is bit 2 of the top port `dip`, and a pin
  /// such as `btn_c` is a 1-bit port of the same name. Each input pin goes
  /// through a 2-flop synchronizer on the clock of [gpio]. An output pin is
  /// the output bit and the direction bit, and the INPUT register reads it
  /// back. The other bits of the INPUT register read 0. The pin names go to
  /// the `gpio-line-names` of the device tree node.
  ///
  /// Add [gpio] with `addPeripheral` first. Call it once for each GPIO. It
  /// throws when [gpio] has pads (see [HarborGpio.padCount]), when the board
  /// has no pins for a group, when a group does not fit the GPIO, when a pin
  /// is already a top port, or when the FPGA target has no site for a pin.
  void bindBoardGpio(
    HarborGpio gpio,
    HarborBoard board, {
    List<HarborBoardGpioGroup> groups = HarborBoardGpioGroup.values,
  }) {
    if (gpio.padCount > 0) {
      throw StateError('${gpio.name} has pads and cannot bind board pins');
    }
    final clk = gpio.input('clk').srcConnection;
    final reset = gpio.input('reset').srcConnection;
    if (clk == null || reset == null || clk.srcConnection == null) {
      throw StateError('add ${gpio.name} with addPeripheral before binding');
    }
    if (gpio.input('gpio_in').srcConnection?.srcConnection != null) {
      throw StateError('the inputs of ${gpio.name} are already driven');
    }

    final t = target;
    final names = List.filled(gpio.pinCount, '');
    final outBits = <int>{};
    final lowBits = <int>{};
    // Top port name to its bits by port index. A 1-bit port has a null index.
    final ports = <String, Map<int?, int>>{};
    for (final group in groups.toSet()) {
      final g = board.gpioGroups[group];
      if (g == null) {
        throw ArgumentError('${board.name} has no ${group.name} pins');
      }
      if (g.pins.length > HarborBoardGpioGroup.bitsPerGroup ||
          group.firstBit + g.pins.length > gpio.pinCount) {
        throw ArgumentError(
          '${g.pins.length} ${group.name} pins do not fit bits '
          '${group.firstBit} and up of ${gpio.name}',
        );
      }
      for (final (i, pin) in g.pins.indexed) {
        if (!board.pins.containsKey(pin)) {
          throw ArgumentError('${board.name} has no pin $pin');
        }
        if (t is HarborFpgaTarget && !t.pinMap.containsKey(pin)) {
          throw ArgumentError(
            'the pin map of ${t.name} has no $pin. Add the ${group.name} '
            'pins of ${board.name} to the pins of fpgaTarget.',
          );
        }
        final bit = group.firstBit + i;
        if (names[bit].isNotEmpty) {
          throw ArgumentError('$pin and ${names[bit]} are both on bit $bit');
        }
        final m = RegExp(r'^(\w+)\[(\d+)\]$').firstMatch(pin);
        final port = m?.group(1) ?? pin;
        final index = m == null ? null : int.parse(m.group(2)!);
        if (tryInput(port) != null || tryOutput(port) != null) {
          throw ArgumentError('pin $pin is already bound to the port $port');
        }
        final bits = ports[port] ??= {};
        if (bits.containsKey(index) ||
            bits.containsKey(null) ||
            (index == null && bits.isNotEmpty)) {
          throw ArgumentError('pin $pin is used twice');
        }
        bits[index] = bit;
        names[bit] = pin;
        if (!group.input) outBits.add(bit);
        if (g.activeLow) lowBits.add(bit);
      }
    }

    Logic level(int bit, Logic pin) => lowBits.contains(bit) ? ~pin : pin;
    final pinOut = (gpio.gpioOut & gpio.gpioDir).named('${gpio.name}_pins');
    final inBits = <int, Logic>{};
    for (final MapEntry(key: port, value: bitOf) in ports.entries) {
      final width = bitOf.length;
      if (!bitOf.containsKey(null)) {
        for (var i = 0; i < width; i++) {
          if (!bitOf.containsKey(i)) {
            throw ArgumentError('pin $port[$i] is missing');
          }
        }
      }
      final bits = bitOf.containsKey(null)
          ? [bitOf[null]!]
          : [for (var i = 0; i < width; i++) bitOf[i]!];
      final out = bits.map(outBits.contains).toSet();
      if (out.length > 1) {
        throw ArgumentError('the pins of $port are not all inputs or outputs');
      }
      if (out.single) {
        addOutput(port, width: width) <=
            [for (final b in bits) level(b, pinOut[b])].rconcat();
      } else {
        createPort(port, PortDirection.input, width: width);
        for (final (i, b) in bits.indexed) {
          inBits[b] = level(b, input(port)[i]);
        }
      }
    }

    final inputs = inBits.keys.toList()..sort();
    final synced = <int, Logic>{};
    if (inputs.isNotEmpty) {
      final sync = HarborCdcSync(
        width: inputs.length,
        name: '${gpio.name}_pin_sync',
      );
      addSubModule(sync);
      sync.input('async_in').srcConnection! <=
          [for (final b in inputs) inBits[b]!].rconcat();
      sync.input('dst_clk').srcConnection! <= clk;
      sync.input('dst_reset').srcConnection! <= reset;
      for (final (i, b) in inputs.indexed) {
        synced[b] = sync.syncOut[i];
      }
    }
    gpio.input('gpio_in').srcConnection! <=
        [
          for (var b = 0; b < gpio.pinCount; b++)
            synced[b] ?? (outBits.contains(b) ? pinOut[b] : Const(0)),
        ].rconcat();
    gpio.lineNames = names;
  }
}
