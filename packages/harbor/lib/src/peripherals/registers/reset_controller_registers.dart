import '../register_map.dart';
import '../reset_controller.dart';

/// The registers of the reset controller. Each register is in its own 64-bit
/// slot.
HarborRegisterMap harborResetControllerRegisters({
  required int domainCount,
  required int minHoldCycles,
}) {
  const live = HarborFieldSource.live;
  const wo = HarborAccess.wo;
  const ro = HarborAccess.ro;
  const write = HarborHook.write;
  return HarborRegisterMap(
    name: 'reset_controller',
    description:
        'Reset controller. It holds the system reset for HOLD_TIME clocks and '
        'keeps the cause of the last reset.',
    size: 0x1000,
    registers: [
      const HarborRegister(
        'CTRL',
        offset: 0x00,
        description: 'Control.',
        fields: [
          HarborField(
            'GLOBAL_RST',
            bit: 0,
            access: wo,
            source: live,
            hook: write,
            description: 'Write 1 to start a global reset.',
          ),
          HarborField(
            'CAUSE_CLR',
            bit: 4,
            access: wo,
            source: live,
            hook: write,
            description: 'Write 1 to clear STATUS CAUSE.',
          ),
        ],
      ),
      const HarborRegister(
        'STATUS',
        offset: 0x08,
        description: 'Status.',
        fields: [
          HarborField(
            'CAUSE',
            bit: 0,
            width: 3,
            access: ro,
            source: live,
            description: 'The cause of the last reset.',
            values: [
              HarborFieldValue('POR', 0, 'Power-on reset.'),
              HarborFieldValue('EXTERNAL', 1, 'External reset pin.'),
              HarborFieldValue('WATCHDOG', 2, 'Watchdog timeout.'),
              HarborFieldValue('DEBUG', 3, 'Debug module reset.'),
              HarborFieldValue('SOFTWARE', 4, 'Software reset.'),
            ],
          ),
          HarborField(
            'ACTIVE',
            bit: 3,
            access: ro,
            source: live,
            description: 'A reset is held.',
          ),
        ],
      ),
      HarborRegister(
        'HOLD_TIME',
        offset: 0x10,
        description: 'Reset hold time.',
        fields: [
          HarborField(
            'CYCLES',
            bit: 0,
            width: 16,
            reset: HarborResetController.holdTimeReset,
            source: live,
            hook: write,
            description:
                'Clocks that the reset stays on. A write of less than '
                '$minHoldCycles gives $minHoldCycles.',
          ),
        ],
      ),
      HarborRegister(
        'DOMAIN_RST',
        offset: 0x18,
        description: 'Domain reset.',
        fields: [
          HarborField(
            'DOMAINS',
            bit: 0,
            width: domainCount,
            description: 'Bit n holds domain n in reset.',
          ),
        ],
      ),
      const HarborRegister(
        'WDOG_RST_EN',
        offset: 0x28,
        description: 'Watchdog reset enable.',
        fields: [
          HarborField(
            'EN',
            bit: 0,
            source: live,
            hook: write,
            description:
                'A watchdog timeout gives a global reset. The power-on value '
                'is the watchdog_wired input.',
          ),
        ],
      ),
      const HarborRegister(
        'SW_RST_KEY',
        offset: 0x30,
        description: 'Software reset key.',
        fields: [
          HarborField(
            'KEY',
            bit: 0,
            width: 16,
            access: wo,
            source: live,
            hook: write,
            description:
                'Write 0xDEAD to start a software reset. Other values have '
                'no effect.',
          ),
        ],
      ),
    ],
  );
}
