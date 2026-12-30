import '../register_map.dart';

/// The registers of the ring oscillator noise source.
const harborTrngRegisters = HarborRegisterMap(
  name: 'trng',
  description:
      'Raw samples of four ring oscillators, after health tests. Software '
      'must condition the samples before it uses them as keys.',
  size: 0x10,
  registers: [
    HarborRegister(
      'STATUS',
      offset: 0x0,
      description: 'Status.',
      fields: [
        HarborField(
          'WAITS',
          bit: 0,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          description: 'A word waits in DATA.',
        ),
        HarborField(
          'FAILED',
          bit: 1,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          description:
              'A ring failed its health tests. No data comes until a reset.',
        ),
        HarborField(
          'PASSED',
          bit: 2,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          description: 'Each ring passed its first window of samples.',
        ),
        HarborField(
          'RING_FAILED',
          bit: 4,
          width: 4,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          description: 'Bit n is high when ring n failed.',
        ),
      ],
    ),
    HarborRegister(
      'DATA',
      offset: 0x4,
      description: 'Samples.',
      fields: [
        HarborField(
          'VALUE',
          bit: 0,
          width: 32,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          hook: HarborHook.read,
          description:
              '8 samples of the 4 rings, the oldest in bits 31:28. Bit 4k + n '
              'is ring n. A read takes the word. 0 when no word waits. A read '
              'in the clock that a word fills drops that word, so read STATUS '
              'first.',
        ),
      ],
    ),
    HarborRegister(
      'CONTROL',
      offset: 0x8,
      description: 'Control.',
      fields: [
        HarborField(
          'CODE',
          bit: 0,
          width: 32,
          access: HarborAccess.wo,
          source: HarborFieldSource.live,
          hook: HarborHook.write,
          description:
              'A full word write of START starts the rings and of STOP stops '
              'them. Other writes have no effect. The rings are off after '
              'reset.',
          values: [
            HarborFieldValue('START', 0xA, 'Starts the rings.'),
            HarborFieldValue('STOP', 0x5, 'Stops the rings.'),
          ],
        ),
      ],
    ),
  ],
);
