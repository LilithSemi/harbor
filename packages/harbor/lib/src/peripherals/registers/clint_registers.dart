import '../register_map.dart';

/// The registers of the SiFive-compatible CLINT for [hartCount] harts.
HarborRegisterMap harborClintRegisters({
  required int hartCount,
}) => HarborRegisterMap(
  name: 'clint',
  description:
      'The core-local interruptor is compatible with the SiFive CLINT. It gives '
      'each hart a software interrupt and a timer interrupt.',
  size: 0x10000,
  registers: [
    HarborRegister(
      'MSIP',
      offset: 0x0000,
      count: hartCount,
      stride: 4,
      description: 'Software interrupt of one hart.',
      fields: const [
        HarborField(
          'MSIP',
          bit: 0,
          description:
              'The machine software interrupt of the hart is pending while this bit is 1.',
        ),
      ],
    ),
    HarborRegister(
      'MTIMECMP',
      offset: 0x4000,
      count: hartCount,
      stride: 8,
      width: 64,
      description: 'Timer compare of one hart.',
      fields: const [
        HarborField(
          'MTIMECMP',
          bit: 0,
          width: 64,
          reset: -1,
          description:
              'The timer interrupt of the hart is pending while MTIME is equal to '
              'or more than this value. The reset value keeps the interrupt off.',
        ),
      ],
    ),
    const HarborRegister(
      'MTIME',
      offset: 0xbff8,
      width: 64,
      description: 'Machine timer.',
      fields: [
        HarborField(
          'MTIME',
          bit: 0,
          width: 64,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          description: 'Counts up by 1 in each clock. A write has no effect.',
        ),
      ],
    ),
  ],
);
