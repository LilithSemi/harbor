import '../pinmux.dart';
import '../register_map.dart';

/// The first FUNC register of a GPIO with pinmux banks.
const harborGpioFuncOffset = 0x38;

/// The registers of the GPIO block with [pinCount] pins. Each register is in
/// its own 64-bit slot. Bit n of each register is pin n. The registers are 32
/// bits wide with up to 32 pins and 64 bits wide with more. The FUNC
/// registers of [banks] follow IRQ_FALL, each in its own 64-bit slot. The
/// banks take the pins in order from pin 0.
HarborRegisterMap harborGpioRegisters({
  required int pinCount,
  List<HarborPinmuxBank> banks = const [],
}) {
  HarborRegister reg(
    String name,
    int offset,
    String description,
    HarborField field,
  ) => HarborRegister(
    name,
    offset: offset,
    description: description,
    width: pinCount > 32 ? 64 : null,
    fields: [field],
  );
  HarborField pins(
    String description, {
    HarborAccess access = HarborAccess.rw,
    HarborFieldSource source = HarborFieldSource.storage,
  }) => HarborField(
    'PINS',
    bit: 0,
    width: pinCount,
    access: access,
    source: source,
    description: description,
  );
  return HarborRegisterMap(
    name: 'gpio',
    description:
        'General purpose input and output with $pinCount pins. Bit n of each '
        'register is pin n.',
    size: 0x1000,
    registers: [
      reg(
        'INPUT',
        0x00,
        'Pin input.',
        pins(
          'The value on each pin.',
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
        ),
      ),
      reg(
        'OUTPUT',
        0x08,
        'Pin output.',
        pins('The value that each output pin drives.'),
      ),
      reg(
        'DIR',
        0x10,
        'Pin direction.',
        pins('1 makes the pin an output. 0 makes it an input.'),
      ),
      reg(
        'IRQ_EN',
        0x18,
        'Interrupt enable.',
        pins('1 enables the interrupt of the pin.'),
      ),
      reg(
        'IRQ_STATUS',
        0x20,
        'Interrupt status.',
        pins(
          'The interrupt of the pin occurred. Write 1 to clear the bit.',
          access: HarborAccess.w1c,
        ),
      ),
      reg(
        'IRQ_EDGE',
        0x28,
        'Interrupt trigger.',
        pins('1 sets an edge trigger. 0 sets a level trigger.'),
      ),
      reg(
        'IRQ_FALL',
        0x30,
        'Interrupt edge.',
        pins('1 sets the falling edge. 0 sets the rising edge.'),
      ),
      ...harborPinmuxRegisters(
        banks,
        offset: harborGpioFuncOffset,
        firstPins: [
          for (var b = 0, pin = 0; b < banks.length; pin += banks[b++].padCount)
            pin,
        ],
      ),
    ],
  );
}
