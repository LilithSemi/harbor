import '../register_map.dart';

/// The registers of the watchdog. Each register is in its own 64-bit slot.
HarborRegisterMap harborWatchdogRegisters({required int counterWidth}) {
  const live = HarborFieldSource.live;
  final timeoutReset = counterWidth >= 16 ? 0xffff : (1 << counterWidth) - 1;
  return HarborRegisterMap(
    name: 'watchdog',
    description:
        'Watchdog timer. If software does not kick it before the timeout, it '
        'gives a system reset or an interrupt. In window mode a kick that '
        'comes too early is also a fault.',
    size: 0x1000,
    registers: [
      const HarborRegister(
        'CTRL',
        offset: 0x00,
        description: 'Control.',
        fields: [
          HarborField('EN', bit: 0, description: 'Starts the counter.'),
          HarborField(
            'RESET_EN',
            bit: 1,
            reset: 1,
            description: 'A timeout gives a system reset.',
          ),
          HarborField(
            'IRQ_EN',
            bit: 2,
            description: 'A timeout gives an interrupt.',
          ),
          HarborField(
            'WINDOW_EN',
            bit: 3,
            description: 'A kick before WINDOW is a fault.',
          ),
        ],
      ),
      const HarborRegister(
        'STATUS',
        offset: 0x08,
        description: 'Status.',
        fields: [
          HarborField(
            'RUNNING',
            bit: 0,
            access: HarborAccess.ro,
            source: live,
            description: 'The counter runs.',
          ),
          HarborField(
            'EXPIRED',
            bit: 1,
            access: HarborAccess.ro,
            source: live,
            description:
                'A timeout or an early kick occurred. A good kick clears it.',
          ),
        ],
      ),
      HarborRegister(
        'TIMEOUT',
        offset: 0x10,
        description: 'Timeout.',
        fields: [
          HarborField(
            'VALUE',
            bit: 0,
            width: counterWidth,
            reset: timeoutReset,
            description: 'Timeout in clocks.',
          ),
        ],
      ),
      HarborRegister(
        'WINDOW',
        offset: 0x18,
        description: 'Kick window.',
        fields: [
          HarborField(
            'VALUE',
            bit: 0,
            width: counterWidth,
            description: 'Smallest count for a good kick in window mode.',
          ),
        ],
      ),
      const HarborRegister(
        'KICK',
        offset: 0x20,
        description: 'Kick.',
        fields: [
          HarborField(
            'KEY',
            bit: 0,
            width: 24,
            access: HarborAccess.wo,
            source: live,
            hook: HarborHook.write,
            description: 'Write 0x4B494B to kick. Other values have no effect.',
          ),
        ],
      ),
      HarborRegister(
        'COUNT',
        offset: 0x28,
        description: 'Counter.',
        fields: [
          HarborField(
            'VALUE',
            bit: 0,
            width: counterWidth,
            access: HarborAccess.ro,
            source: live,
            description: 'The counter value.',
          ),
        ],
      ),
    ],
  );
}
