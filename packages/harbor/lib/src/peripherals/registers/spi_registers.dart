import '../register_map.dart';

/// The registers of the SPI controller. Each register is in its own 64-bit
/// slot. [dma] adds the DMA registers and the DMA status bits. [dataWidth] is
/// the bus width. The DMA address field is at most that wide.
HarborRegisterMap harborSpiRegisters({
  required int csCount,
  required int spiDataWidth,
  required int dataWidth,
  required bool dma,
  required int dmaAddressWidth,
}) {
  const ro = HarborAccess.ro;
  const live = HarborFieldSource.live;
  final addressBits = dmaAddressWidth < dataWidth ? dmaAddressWidth : dataWidth;
  int? wide(int bits) => bits > 32 ? 64 : null;
  return HarborRegisterMap(
    name: 'spi',
    description:
        'SPI controller with $csCount chip selects and $spiDataWidth-bit '
        'transfers.',
    size: 0x1000,
    registers: [
      const HarborRegister(
        'CTRL',
        offset: 0x00,
        description: 'Control.',
        fields: [
          HarborField('EN', bit: 0, description: 'Enables the controller.'),
          HarborField(
            'CPOL',
            bit: 1,
            description: 'Clock polarity. 1 makes SCK high when idle.',
          ),
          HarborField(
            'CPHA',
            bit: 2,
            description: 'Clock phase. 1 samples on the second edge.',
          ),
          HarborField(
            'LOOPBACK',
            bit: 3,
            description: 'Connects MOSI to MISO inside the controller.',
          ),
        ],
      ),
      HarborRegister(
        'STATUS',
        offset: 0x08,
        description: 'Status.',
        fields: [
          const HarborField(
            'BUSY',
            bit: 0,
            access: ro,
            source: live,
            description: 'A transfer runs.',
          ),
          const HarborField(
            'TX_EMPTY',
            bit: 1,
            access: ro,
            source: live,
            description:
                'TXDATA can take a new word. This is 1 while no transfer runs.',
          ),
          const HarborField(
            'RX_READY',
            bit: 2,
            access: ro,
            source: live,
            description:
                'RXDATA holds a received word. A read of RXDATA clears it.',
          ),
          if (dma) ...const [
            HarborField(
              'DMA_BUSY',
              bit: 3,
              access: ro,
              source: live,
              description: 'A DMA transfer runs.',
            ),
            HarborField(
              'DMA_DONE',
              bit: 4,
              access: HarborAccess.w1c,
              source: live,
              hook: HarborHook.write,
              description:
                  'The DMA transfer is complete. Write 1 to clear it. A start '
                  'also clears it.',
            ),
          ],
        ],
      ),
      HarborRegister(
        'RXDATA',
        offset: 0x10,
        width: wide(spiDataWidth),
        description: 'Receive data.',
        fields: [
          HarborField(
            'DATA',
            bit: 0,
            width: spiDataWidth,
            access: ro,
            source: live,
            hook: HarborHook.read,
            description:
                'The last received word. A read clears STATUS RX_READY.',
          ),
        ],
      ),
      HarborRegister(
        'TXDATA',
        offset: 0x10,
        width: wide(spiDataWidth),
        description: 'Transmit data.',
        fields: [
          HarborField(
            'DATA',
            bit: 0,
            width: spiDataWidth,
            access: HarborAccess.wo,
            source: HarborFieldSource.hooked,
            hook: HarborHook.write,
            description: 'A write starts a transfer of this word.',
          ),
        ],
      ),
      const HarborRegister(
        'DIVIDER',
        offset: 0x18,
        description: 'Clock divider.',
        fields: [
          HarborField(
            'DIV',
            bit: 0,
            width: 16,
            reset: 1,
            description:
                'SCK is the controller clock divided by 2 * (DIV + 1).',
          ),
        ],
      ),
      HarborRegister(
        'CS',
        offset: 0x20,
        width: wide(csCount),
        description: 'Chip select.',
        fields: [
          HarborField(
            'CS',
            bit: 0,
            width: csCount,
            description: 'The value of each chip select output.',
          ),
        ],
      ),
      if (dma) ...[
        HarborRegister(
          'DMA_ADDR',
          offset: 0x28,
          width: wide(addressBits),
          description: 'DMA address.',
          fields: [
            HarborField(
              'ADDR',
              bit: 0,
              width: addressBits,
              source: live,
              hook: HarborHook.write,
              description:
                  'Memory address of the DMA transfer. It must be word aligned. '
                  'It moves up with each word.',
            ),
          ],
        ),
        const HarborRegister(
          'DMA_LEN',
          offset: 0x30,
          description: 'DMA length.',
          fields: [
            HarborField(
              'LEN',
              bit: 0,
              width: 32,
              source: live,
              hook: HarborHook.write,
              description:
                  'Byte count. It must be a multiple of 4. It counts down '
                  'during the transfer.',
            ),
          ],
        ),
        const HarborRegister(
          'DMA_STATUS',
          offset: 0x38,
          description: 'DMA status.',
          fields: [
            HarborField(
              'BUSY',
              bit: 0,
              access: ro,
              source: live,
              description: 'A DMA transfer runs.',
            ),
            HarborField(
              'DONE',
              bit: 1,
              access: ro,
              source: live,
              description: 'The DMA transfer is complete.',
            ),
            HarborField(
              'ERROR',
              bit: 2,
              access: ro,
              source: live,
              description:
                  'A write response gave an error. The next start clears it.',
            ),
          ],
        ),
        const HarborRegister(
          'DMA_CTRL',
          offset: 0x38,
          description: 'DMA control.',
          fields: [
            HarborField(
              'START',
              bit: 0,
              access: HarborAccess.wo,
              source: live,
              hook: HarborHook.write,
              description:
                  'Write 1 to start a transfer. A start while BUSY is 1 has '
                  'no effect.',
            ),
            HarborField(
              'DIR',
              bit: 1,
              access: HarborAccess.wo,
              source: live,
              hook: HarborHook.write,
              description:
                  'The direction request. The engine always moves data from the '
                  'device to memory.',
            ),
          ],
        ),
      ],
      HarborRegister(
        'IRQ_EN',
        offset: 0x40,
        description: 'Interrupt enable.',
        fields: [
          const HarborField(
            'TX_EMPTY',
            bit: 1,
            description: 'Enables the interrupt for STATUS TX_EMPTY.',
          ),
          const HarborField(
            'RX_READY',
            bit: 2,
            reset: 1,
            description: 'Enables the interrupt for STATUS RX_READY.',
          ),
          if (dma)
            const HarborField(
              'DMA_DONE',
              bit: 4,
              reset: 1,
              description: 'Enables the interrupt for STATUS DMA_DONE.',
            ),
        ],
      ),
    ],
  );
}
