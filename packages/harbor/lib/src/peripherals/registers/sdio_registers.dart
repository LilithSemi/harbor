import '../register_map.dart';
import '../sdio.dart' show HarborSdioConfig, HarborSdioController;

/// The registers of the SD host controller. Each register is in its own
/// 8-byte slot. On a 32-bit bus the decode ignores address bit 2, so the
/// second word of a slot gives the same register. An option that [config]
/// does not build has no field and reads 0.
HarborRegisterMap harborSdioRegisters({required HarborSdioConfig config}) {
  const ro = HarborAccess.ro;
  const wo = HarborAccess.wo;
  const live = HarborFieldSource.live;
  const write = HarborHook.write;
  final lanes = config.maxBusWidth.width;
  final fixedFall = config.sampleReadOnFall;
  final power = config.cardPowerSwitch;

  HarborField intBit(String name, int bit, String what, {bool w1c = false}) =>
      HarborField(
        name,
        bit: bit,
        access: w1c ? HarborAccess.w1c : HarborAccess.rw,
        source: w1c ? live : HarborFieldSource.storage,
        hook: w1c ? write : HarborHook.none,
        description: what,
      );

  List<HarborField> intBits({required bool w1c}) => [
    intBit(
      'CMD_COMPLETE',
      0,
      'The command and its response are complete.',
      w1c: w1c,
    ),
    intBit(
      'XFER_COMPLETE',
      1,
      'The data transfer is complete. A DMA card read sets it after the last '
          'write to memory. A failed DMA transfer does not set it.',
      w1c: w1c,
    ),
    intBit(
      'BUF_READY',
      2,
      'The PIO data buffer has a word to read or room for a word.',
      w1c: w1c,
    ),
    intBit(
      'DATA_CRC_ERR',
      3,
      'A received data block has a CRC16 error.',
      w1c: w1c,
    ),
    intBit(
      'CMD_TIMEOUT_ERR',
      4,
      'The card did not answer the command, or a clock stop cut the command.',
      w1c: w1c,
    ),
    intBit(
      'WRITE_ERR',
      5,
      'The card gave a bad CRC status for a written block, or its busy time '
          'was too long.',
      w1c: w1c,
    ),
    intBit(
      'RX_OVERRUN',
      6,
      'The RX FIFO was full and the controller dropped a received word.',
      w1c: w1c,
    ),
    intBit(
      'ADMA_ERR',
      7,
      w1c
          ? 'The ADMA got an error response or an address that is not a word '
                'multiple. Write 1 to clear it, and ADMA_ERR and '
                'ADMA_ERR_ADDR also go to 0.'
          : 'The ADMA got an error response or an address that is not a word '
                'multiple.',
      w1c: w1c,
    ),
    intBit(
      'DATA_TIMEOUT_ERR',
      8,
      'No block start bit came in DATA_TIMEOUT SD clocks.',
      w1c: w1c,
    ),
    intBit('CMD_CRC_ERR', 9, 'The response has a CRC7 error.', w1c: w1c),
    intBit(
      'CMD_END_BIT_ERR',
      10,
      'The response end bit is 0 or its transmission bit is 1.',
      w1c: w1c,
    ),
    intBit(
      'CMD_INDEX_ERR',
      11,
      'The index in the response is not the index of the command.',
      w1c: w1c,
    ),
  ];

  HarborRegister resp(int i) => HarborRegister(
    'RESP$i',
    offset: 0x28 + 8 * i,
    description: i == 0
        ? 'Response bits 31:0. A short response puts its 32-bit payload here.'
        : 'Response bits ${32 * i + 31}:${32 * i}. A short response reads 0.',
    fields: [
      HarborField(
        'RESP',
        bit: 0,
        width: 32,
        access: ro,
        source: live,
        description: 'Bits of the last response.',
      ),
    ],
  );

  return HarborRegisterMap(
    name: 'sdio',
    description:
        'SD, SDIO and eMMC host controller with an ADMA memory master. The '
        'interrupt and ADMA error codes follow the SD Host Controller '
        'Simplified Specification. The register layout is the layout of this '
        'controller.',
    size: 0x1000,
    registers: [
      HarborRegister(
        'CTRL',
        offset: 0x00,
        description:
            'Control. A write that selects byte 0 changes ENABLE and '
            'BUS_WIDTH. A write that selects byte 1 changes the other fields.',
        fields: [
          const HarborField(
            'ENABLE',
            bit: 0,
            source: live,
            hook: write,
            description:
                'Turns on the SD clock. A write of 0 stops a command or a card '
                'write in progress.',
          ),
          HarborField(
            'BUS_WIDTH',
            bit: 4,
            width: 2,
            source: live,
            hook: write,
            description:
                'Data bus width. The controller uses at most $lanes lanes.',
            values: const [
              HarborFieldValue('ONE', 0, '1-bit bus.'),
              HarborFieldValue('FOUR', 1, '4-bit bus.'),
              HarborFieldValue('EIGHT', 2, '8-bit bus.'),
            ],
          ),
          HarborField(
            'SAMPLE_FALL',
            bit: 8,
            reset: fixedFall ? 1 : 0,
            access: fixedFall ? ro : HarborAccess.rw,
            source: live,
            hook: fixedFall ? HarborHook.none : write,
            description: fixedFall
                ? 'Reads 1. This build samples read data on the SD clock '
                      'falling edge.'
                : 'Samples read data on the SD clock falling edge. 0 samples '
                      'on the rising edge.',
          ),
          const HarborField(
            'DAT_RESET',
            bit: 9,
            access: wo,
            source: live,
            hook: write,
            description:
                'A write of 1 stops the data engine and the command, empties '
                'the RX FIFO and stops the ADMA. Memory accesses that are '
                'sent still finish, so wait for STATUS.BUSY to go to 0.',
          ),
          if (power) ...const [
            HarborField(
              'POWER_OFF',
              bit: 10,
              source: live,
              hook: write,
              description:
                  'Turns off the card power. 0 after reset, so the card has '
                  'power.',
            ),
            HarborField(
              'POWER_SWITCH',
              bit: 11,
              reset: 1,
              access: ro,
              source: live,
              description: 'Reads 1. The board has a card power switch.',
            ),
          ],
        ],
      ),
      const HarborRegister(
        'STATUS',
        offset: 0x08,
        description: 'Present state.',
        fields: [
          HarborField(
            'CARD_PRESENT',
            bit: 0,
            access: ro,
            source: live,
            description: 'A card is in the socket.',
          ),
          HarborField(
            'BUSY',
            bit: 8,
            access: ro,
            source: live,
            description:
                'A command, a transfer or an ADMA memory access is in '
                'progress. The controller ignores a CMD write while it is 1.',
          ),
          HarborField(
            'DATA_READY',
            bit: 9,
            access: ro,
            source: live,
            description:
                'On a card read, the RX FIFO has a word. On a card write, the '
                'data buffer is full.',
          ),
          HarborField(
            'DAT_STATE',
            bit: 12,
            width: 4,
            access: ro,
            source: live,
            description:
                'State of the data engine, 0 when idle. For diagnostics.',
          ),
        ],
      ),
      const HarborRegister(
        'CLK_DIV',
        offset: 0x10,
        description: 'SD clock divider.',
        fields: [
          HarborField(
            'DIV',
            bit: 0,
            width: 16,
            reset: 124,
            description:
                'The SD clock is the input clock divided by 2 times (DIV + 1). '
                'The reset value gives about 200 kHz from a 50 MHz clock.',
          ),
        ],
      ),
      HarborRegister(
        'CMD',
        offset: 0x18,
        description:
            'Command. A write that selects byte 0 or 1 sends the command with '
            'the argument in CMD_ARG. The controller ignores the write while '
            'STATUS.BUSY is 1.',
        fields: [
          const HarborField(
            'INDEX',
            bit: 0,
            width: 6,
            source: live,
            hook: write,
            description: 'Command index.',
          ),
          const HarborField(
            'RESP_TYPE',
            bit: 6,
            width: 2,
            source: live,
            hook: write,
            description: 'Response type.',
            values: [
              HarborFieldValue('NONE', 0, 'No response.'),
              HarborFieldValue('SHORT', 1, '48-bit response.'),
              HarborFieldValue('LONG', 2, '136-bit response (R2).'),
              HarborFieldValue(
                'SHORT_BUSY',
                3,
                '48-bit response with busy (R1b).',
              ),
            ],
          ),
          for (final (name, bit, what) in const [
            ('DATA_PRESENT', 8, 'The command has a data phase.'),
            (
              'DATA_READ',
              9,
              'The data phase is a card read. 0 is a card write.',
            ),
            ('DMA', 10, 'The ADMA moves the data.'),
            (
              'DESC_TABLE',
              11,
              'ADMA_ADDR is a table of 8-byte descriptors. 0 makes ADMA_ADDR '
                  'the buffer address, with BLK_COUNT times BLK_SIZE bytes.',
            ),
            ('NO_CRC', 12, 'The response has no CRC7, as in R3.'),
            ('NO_INDEX', 13, 'The response has no command index, as in R3.'),
          ])
            HarborField(
              name,
              bit: bit,
              access: wo,
              source: live,
              hook: write,
              description: what,
            ),
        ],
      ),
      const HarborRegister(
        'CMD_ARG',
        offset: 0x20,
        description: 'Command argument.',
        fields: [
          HarborField(
            'ARG',
            bit: 0,
            width: 32,
            description: 'The argument of the next command.',
          ),
        ],
      ),
      for (var i = 0; i < 4; i++) resp(i),
      const HarborRegister(
        'DATA',
        offset: 0x48,
        description: 'Buffer data port for PIO transfers.',
        fields: [
          HarborField(
            'DATA',
            bit: 0,
            width: 32,
            source: live,
            hook: HarborHook.both,
            description:
                'On a card read, a read gives the oldest RX FIFO word and '
                'removes it, or 0 when the FIFO is empty. On a card write, a '
                'write fills the data buffer and a read gives the buffer.',
          ),
        ],
      ),
      const HarborRegister(
        'BLK_SIZE',
        offset: 0x50,
        description: 'Block size.',
        fields: [
          HarborField(
            'SIZE',
            bit: 0,
            width: 12,
            reset: 512,
            description: 'Bytes in one block.',
          ),
        ],
      ),
      const HarborRegister(
        'BLK_COUNT',
        offset: 0x58,
        description: 'Block count.',
        fields: [
          HarborField(
            'COUNT',
            bit: 0,
            width: 16,
            reset: 1,
            description: 'Blocks in the transfer.',
          ),
        ],
      ),
      HarborRegister(
        'INT_STATUS',
        offset: 0x60,
        description:
            'Interrupt status. Write 1 to clear a bit. An event in the same '
            'clock as the clear sets the bit again.',
        fields: intBits(w1c: true),
      ),
      HarborRegister(
        'INT_ENABLE',
        offset: 0x68,
        description:
            'Interrupt enable. A bit set here and in INT_STATUS raises the '
            'interrupt.',
        fields: intBits(w1c: false),
      ),
      const HarborRegister(
        'ADMA_ADDR',
        offset: 0x70,
        description: 'ADMA address.',
        fields: [
          HarborField(
            'ADDR',
            bit: 0,
            width: 32,
            description:
                'The buffer address, or the descriptor table address when '
                'CMD.DESC_TABLE is 1. It must be a word multiple.',
          ),
        ],
      ),
      HarborRegister(
        'DATA_TIMEOUT',
        offset: 0x78,
        description: 'Data timeout.',
        fields: [
          const HarborField(
            'CLOCKS',
            bit: 0,
            width: 24,
            reset: HarborSdioController.defaultDataTimeout,
            description:
                'SD clocks a card read waits for a block start bit. 0 turns '
                'the timeout off.',
          ),
        ],
      ),
      const HarborRegister(
        'ADMA_ERR',
        offset: 0x80,
        description:
            'ADMA error state of the first ADMA error. A later error does not '
            'change it.',
        fields: [
          HarborField(
            'STATE',
            bit: 0,
            width: 2,
            access: ro,
            source: live,
            description: 'The ADMA step that failed.',
            values: [
              HarborFieldValue('NONE', 0, 'No error.'),
              HarborFieldValue('FETCH', 1, 'A descriptor fetch failed.'),
              HarborFieldValue('TRANSFER', 3, 'A data access failed.'),
            ],
          ),
        ],
      ),
      const HarborRegister(
        'ADMA_ERR_ADDR',
        offset: 0x88,
        description: 'ADMA error address of the first ADMA error.',
        fields: [
          HarborField(
            'ADDR',
            bit: 0,
            width: 32,
            access: ro,
            source: live,
            description:
                'The descriptor word address for FETCH, the data address for '
                'TRANSFER, or the start address of the write burst that failed.',
          ),
        ],
      ),
      HarborRegister(
        'DIAG',
        offset: 0x90,
        description: 'Raw SD bus. The sd_diag port gives the same value.',
        fields: [
          const HarborField(
            'CMD_IN',
            bit: 0,
            access: ro,
            source: live,
            description: 'CMD level at the pad input register.',
          ),
          const HarborField(
            'CMD_OE',
            bit: 1,
            access: ro,
            source: live,
            description: 'The controller drives CMD.',
          ),
          HarborField(
            'DAT_IN',
            bit: 4,
            width: lanes,
            access: ro,
            source: live,
            description:
                'DAT levels at the pad input registers, DAT0 in bit 4.',
          ),
          HarborField(
            'DAT_OE',
            bit: 16,
            width: lanes,
            access: ro,
            source: live,
            description: 'The controller drives the DAT line, DAT0 in bit 16.',
          ),
        ],
      ),
    ],
  );
}
