import '../register_map.dart';

/// The registers of the write port of the SPI flash controller.
HarborRegisterMap harborSpiFlashPortRegisters() {
  const ro = HarborAccess.ro;
  const live = HarborFieldSource.live;
  const onWrite = HarborHook.write;
  return const HarborRegisterMap(
    name: 'spi_flash_port',
    description:
        'The write port starts a sector erase or a page program. It has a 256-byte '
        'page buffer, a partition lock mask and a claim register for software.',
    size: 0x1000,
    registers: [
      HarborRegister(
        'CTRL',
        offset: 0x00,
        description: 'Operation control.',
        fields: [
          HarborField(
            'OP',
            bit: 0,
            width: 2,
            source: live,
            hook: onWrite,
            description:
                'The operation. A write while BUSY is 1 has no effect.',
            values: [
              HarborFieldValue('ERASE', 1, 'Erase one 4 KiB sector.'),
              HarborFieldValue(
                'PROGRAM',
                2,
                'Program LEN bytes from the page buffer.',
              ),
            ],
          ),
          HarborField(
            'GO',
            bit: 31,
            access: HarborAccess.wo,
            source: live,
            hook: onWrite,
            description:
                'Write 1 to start the operation. A start while BUSY is 1 sets ERR.',
          ),
        ],
      ),
      HarborRegister(
        'ADDR',
        offset: 0x04,
        description: 'Flash address.',
        fields: [
          HarborField(
            'ADDR',
            bit: 0,
            width: 32,
            source: live,
            hook: onWrite,
            description:
                'Flash byte offset of the operation. A write while BUSY is 1 has no effect.',
          ),
        ],
      ),
      HarborRegister(
        'LEN',
        offset: 0x08,
        description: 'Program length.',
        fields: [
          HarborField(
            'LEN',
            bit: 0,
            width: 32,
            source: live,
            hook: onWrite,
            description:
                'Program byte count, 1 to 256. A write while BUSY is 1 has no effect.',
          ),
        ],
      ),
      HarborRegister(
        'STATUS',
        offset: 0x0c,
        description: 'Operation status.',
        fields: [
          HarborField(
            'BUSY',
            bit: 0,
            access: ro,
            source: live,
            description: 'An operation runs.',
          ),
          HarborField(
            'DONE',
            bit: 1,
            access: ro,
            source: live,
            description: 'The last operation is complete. A start clears it.',
          ),
          HarborField(
            'ERR',
            bit: 2,
            access: HarborAccess.w1c,
            source: live,
            hook: onWrite,
            description:
                'The port refused an operation or the engine failed. Write 1 to '
                'clear ERR and LOCKED.',
          ),
          HarborField(
            'LOCKED',
            bit: 3,
            access: ro,
            source: live,
            description: 'The lock refused the last refused operation.',
          ),
        ],
      ),
      HarborRegister(
        'LOCK_MASK',
        offset: 0x10,
        description: 'Partition lock.',
        fields: [
          HarborField(
            'MASK',
            bit: 0,
            width: 32,
            access: HarborAccess.w1s,
            description:
                'Bit n locks partition n. A write sets bits. Only a reset clears them.',
          ),
        ],
      ),
      HarborRegister(
        'QE_STATUS',
        offset: 0x14,
        description: 'Quad enable sequence status.',
        fields: [
          HarborField(
            'DONE',
            bit: 0,
            access: ro,
            source: live,
            description:
                'The quad enable sequence is complete. A part that needs no QE bit reads 1.',
          ),
          HarborField(
            'SET',
            bit: 1,
            access: ro,
            source: live,
            description: 'The QE bit of the part is set.',
          ),
          HarborField(
            'ERR',
            bit: 2,
            access: ro,
            source: live,
            description:
                'The sequence could not set the bit. Reads use one data line.',
          ),
          HarborField(
            'ID_ERR',
            bit: 3,
            access: ro,
            source: live,
            description:
                'The JEDEC manufacturer did not match the QE method. The port sent no vendor command.',
          ),
        ],
      ),
      HarborRegister(
        'CLAIM',
        offset: 0x1c,
        description: 'Software claim.',
        fields: [
          HarborField(
            'FREE',
            bit: 0,
            reset: 1,
            source: live,
            hook: HarborHook.both,
            description:
                'A 32-bit read gives 1 and takes the claim when it is free, and gives 0 '
                'when it is taken. A read of another size does not take it. Write 1 to give it back.',
          ),
        ],
      ),
    ],
    windows: [
      HarborRegisterWindow(
        'PAGE',
        offset: 0x100,
        size: 0x100,
        description:
            'Program data. Byte 0 goes to flash offset ADDR first. The buffer reads 0 '
            'and ignores writes while BUSY is 1.',
      ),
    ],
  );
}
