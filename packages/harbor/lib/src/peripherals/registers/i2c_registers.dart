import '../register_map.dart';

/// The registers of the I2C master. Each register is in its own 64-bit slot.
/// [arbitrated] adds the hold bit, the grant status bits and ARB_STATUS.
HarborRegisterMap harborI2cRegisters({required bool arbitrated}) {
  const ro = HarborAccess.ro;
  const wo = HarborAccess.wo;
  const live = HarborFieldSource.live;
  const w1c = HarborAccess.w1c;
  const write = HarborHook.write;
  return HarborRegisterMap(
    name: 'i2c',
    description:
        'I2C master for 100 kHz, 400 kHz and 1 MHz. A command runs START, one '
        'byte and STOP as one sequence.',
    size: 0x1000,
    registers: [
      HarborRegister(
        'CTRL',
        offset: 0x00,
        description: 'Control.',
        fields: [
          const HarborField(
            'EN',
            bit: 0,
            description:
                'Enables the controller. 0 stops the command, clears BUSY and '
                'releases SCL and SDA.',
          ),
          const HarborField(
            'IE',
            bit: 1,
            description: 'Enables the interrupt for CMD_DONE and ABORT_DONE.',
          ),
          if (arbitrated)
            const HarborField(
              'HOLD',
              bit: 2,
              description: 'Keeps the bus request on between two transactions.',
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
            description: 'A command runs.',
          ),
          const HarborField(
            'ACK',
            bit: 1,
            access: ro,
            source: live,
            description:
                'The ACK bit of the last byte sent, the address byte included.',
          ),
          const HarborField(
            'ARB_LOST',
            bit: 2,
            access: ro,
            source: live,
            description: 'The controller lost the bus to a different master.',
          ),
          const HarborField(
            'RX_READY',
            bit: 4,
            access: ro,
            source: live,
            description: 'RXDATA holds a received byte.',
          ),
          const HarborField(
            'CMD_DONE',
            bit: 5,
            access: HarborAccess.wc,
            source: live,
            hook: write,
            description:
                'The command is complete. A write to the low byte clears it.',
          ),
          const HarborField(
            'CMD_REJECTED',
            bit: 6,
            access: HarborAccess.wc,
            source: live,
            hook: write,
            description:
                'A CMD write came while BUSY was 1 or EN was 0, and the '
                'controller ignored it. A write to the low byte clears it.',
          ),
          const HarborField(
            'ABORT_DONE',
            bit: 7,
            access: w1c,
            source: live,
            hook: write,
            description: 'The abort is complete. Write 1 to clear it.',
          ),
          const HarborField(
            'BUS_STUCK',
            bit: 8,
            access: w1c,
            source: live,
            hook: write,
            description: 'The abort did not free the bus. Write 1 to clear it.',
          ),
          if (arbitrated) ...const [
            HarborField(
              'GRANT_WAIT',
              bit: 9,
              access: ro,
              source: live,
              description: 'The controller requests the bus and has no grant.',
            ),
            HarborField(
              'GRANTED',
              bit: 10,
              access: ro,
              source: live,
              description: 'The controller requests the bus and has the grant.',
            ),
          ],
        ],
      ),
      const HarborRegister(
        'RXDATA',
        offset: 0x10,
        description: 'Receive data.',
        fields: [
          HarborField(
            'DATA',
            bit: 0,
            width: 8,
            access: ro,
            source: live,
            hook: HarborHook.read,
            description: 'The last received byte. A read clears RX_READY.',
          ),
        ],
      ),
      const HarborRegister(
        'TXDATA',
        offset: 0x10,
        description: 'Transmit data.',
        fields: [
          HarborField(
            'DATA',
            bit: 0,
            width: 8,
            access: wo,
            description: 'The byte that WRITE sends.',
          ),
        ],
      ),
      const HarborRegister(
        'ADDR',
        offset: 0x18,
        description: 'Own address. The master does not use it.',
        fields: [
          HarborField(
            'ADDR',
            bit: 0,
            width: 7,
            description: 'The controller keeps this value.',
          ),
        ],
      ),
      const HarborRegister(
        'PRESCALE',
        offset: 0x20,
        description: 'SCL timing.',
        fields: [
          HarborField(
            'PRESCALE',
            bit: 0,
            width: 16,
            reset: 24,
            description:
                'SCL low is 2 times (PRESCALE + 1) clocks. SCL high is 3 '
                'clocks more.',
          ),
        ],
      ),
      const HarborRegister(
        'CMD',
        offset: 0x28,
        description: 'Command.',
        fields: [
          HarborField(
            'START',
            bit: 0,
            access: wo,
            source: live,
            hook: write,
            description:
                'Sends a START, or a repeated START in an open transaction.',
          ),
          HarborField(
            'STOP',
            bit: 1,
            access: wo,
            source: live,
            hook: write,
            description: 'Sends a STOP after the byte.',
          ),
          HarborField(
            'WRITE',
            bit: 2,
            access: wo,
            source: live,
            hook: write,
            description: 'Sends the byte in TXDATA.',
          ),
          HarborField(
            'READ',
            bit: 3,
            access: wo,
            source: live,
            hook: write,
            description: 'Receives a byte into RXDATA.',
          ),
          HarborField(
            'NACK',
            bit: 4,
            access: wo,
            source: live,
            hook: write,
            description:
                'With READ, 1 sends NACK after the byte and 0 sends ACK.',
          ),
          HarborField(
            'ABORT',
            bit: 5,
            access: wo,
            source: live,
            hook: write,
            description:
                'Stops the command and frees the bus with SCL pulses and a '
                'STOP.',
          ),
        ],
      ),
      if (arbitrated)
        const HarborRegister(
          'ARB_STATUS',
          offset: 0x30,
          description: 'Arbiter status.',
          fields: [
            HarborField(
              'STATUS',
              bit: 0,
              width: 16,
              access: ro,
              source: live,
              description: 'The status word of the arbiter.',
            ),
          ],
        ),
    ],
  );
}
