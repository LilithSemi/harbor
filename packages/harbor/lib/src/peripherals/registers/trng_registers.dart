import '../register_map.dart';

/// The registers of the TRNG. STATUS is in the next bus word after RAND.
HarborRegisterMap harborTrngRegisters({required int dataWidth}) =>
    HarborRegisterMap(
      name: 'trng',
      description:
          'Random number source. A DRBG gives the words. Health tests watch '
          'the noise source.',
      size: 0x1000,
      registers: [
        const HarborRegister(
          'RAND',
          offset: 0x00,
          description: 'Random word.',
          fields: [
            HarborField(
              'VALUE',
              bit: 0,
              width: 32,
              access: HarborAccess.ro,
              source: HarborFieldSource.live,
              hook: HarborHook.read,
              description:
                  'The next DRBG word. A read moves the DRBG to the next word.',
            ),
          ],
        ),
        HarborRegister(
          'STATUS',
          offset: dataWidth >= 64 ? 0x08 : 0x04,
          description: 'Status.',
          fields: const [
            HarborField(
              'READY',
              bit: 0,
              access: HarborAccess.ro,
              source: HarborFieldSource.live,
              description: 'The DRBG has a seed.',
            ),
            HarborField(
              'HEALTH_FAIL',
              bit: 1,
              access: HarborAccess.ro,
              source: HarborFieldSource.live,
              description:
                  'A health test failed. The noise source can be stuck.',
            ),
          ],
        ),
      ],
    );
