import '../register_map.dart';

/// The value of ID.BLOCK, "PS2" in ASCII.
const harborPs2BlockId = 0x505332;

/// The value of ID.VERSION.
const harborPs2Version = 1;

/// The registers of the PS/2 host. Each register is in its own 64-bit slot,
/// so a read of one register never reads a second register.
HarborRegisterMap harborPs2Registers() {
  const ro = HarborAccess.ro;
  const wo = HarborAccess.wo;
  const w1c = HarborAccess.w1c;
  const live = HarborFieldSource.live;
  const hooked = HarborFieldSource.hooked;
  HarborField error(String name, int bit, String what) => HarborField(
    name,
    bit: bit,
    access: w1c,
    description:
        '$what The bit stays 1 until software writes 1 to it. A write of 0 '
        'has no effect. When the hardware sets the bit in the same clock as '
        'the write, the bit stays 1.',
  );
  return HarborRegisterMap(
    name: 'ps2',
    description:
        'PS/2 host for one keyboard or mouse port. The device makes the clock '
        'at 10 kHz to 16.7 kHz. A frame is a start bit, 8 data bits LSB '
        'first, an odd parity bit and a stop bit. The host receives frames '
        'into an RX FIFO and sends one byte at a time with the request-to-send '
        'sequence. The CLK and DATA pins are open drain. The host drives a '
        'pin to 0 or releases it, and the board pull-up makes the released '
        'level 1. '
        'The timeouts are in real time: the clock rate of the block is fixed '
        'when the SoC is built. After EN goes to 1 or a frame error, the '
        'receiver waits for CLK to stay 1 for 100 us before it takes a start '
        'bit, so it never starts in the middle of a frame. After a send ends '
        'or INHIBIT goes to 0, the line is between frames, so the receiver '
        'takes the next start bit at once. A device can reply 50 us after a '
        'send. A bad frame stays in the RX FIFO with its error '
        'flags in RXDATA.',
    size: 0x1000,
    registers: [
      const HarborRegister(
        'ID',
        offset: 0x00,
        description: 'Identification.',
        fields: [
          HarborField(
            'VERSION',
            bit: 0,
            width: 8,
            access: ro,
            source: live,
            reset: harborPs2Version,
            description: 'The version of this register map. It is 1.',
          ),
          HarborField(
            'BLOCK',
            bit: 8,
            width: 24,
            access: ro,
            source: live,
            reset: harborPs2BlockId,
            description: 'The block ID 0x505332, "PS2" in ASCII.',
          ),
        ],
      ),
      const HarborRegister(
        'CTRL',
        offset: 0x08,
        description: 'Control.',
        fields: [
          HarborField(
            'EN',
            bit: 0,
            description:
                'Enables the host. When EN is 0, the receiver ignores the '
                'lines and a TXDATA write sets STATUS.TXREJECT. A write of 0 '
                'during a send stops the send, releases DATA and CLK and '
                'clears TXBUSY. CLK stays low while INHIBIT is 1. That send '
                'sets no status bit and no IRQ.TX. A write of 0 does not '
                'clear the RX FIFO.',
          ),
          HarborField(
            'RXIE',
            bit: 1,
            description:
                'Enables the interrupt while IRQ.RX is 1, that is while the '
                'RX FIFO holds a byte.',
          ),
          HarborField(
            'TXIE',
            bit: 2,
            description: 'Enables the interrupt while IRQ.TX is 1.',
          ),
          HarborField(
            'ERRIE',
            bit: 3,
            description: 'Enables the interrupt while IRQ.ERR is 1.',
          ),
          HarborField(
            'INHIBIT',
            bit: 4,
            description:
                'Holds the CLK line at 0 while no send runs, so the device '
                'keeps its data. The receiver ignores the lines while INHIBIT '
                'is 1, and a frame that was in progress is lost with no error. '
                'A send ignores INHIBIT. After the send ends, the host drives '
                'CLK to 0 again. INHIBIT works when EN is 0.',
          ),
        ],
      ),
      HarborRegister(
        'STATUS',
        offset: 0x10,
        description: 'Status.',
        fields: [
          const HarborField(
            'RXCOUNT',
            bit: 0,
            width: 9,
            access: ro,
            source: live,
            description:
                'The number of bytes in the RX FIFO, from 0 to the FIFO '
                'depth.',
          ),
          const HarborField(
            'TXBUSY',
            bit: 16,
            access: ro,
            source: live,
            description:
                'A send runs. It becomes 1 in the clock after an accepted '
                'TXDATA write and becomes 0 when the send ends with the ACK, '
                'a NAK or a timeout.',
          ),
          const HarborField(
            'CLK',
            bit: 20,
            access: ro,
            source: live,
            reset: 1,
            description:
                'The level of the CLK line after the synchronizer and the '
                'glitch filter.',
          ),
          const HarborField(
            'DATA',
            bit: 21,
            access: ro,
            source: live,
            reset: 1,
            description:
                'The level of the DATA line after the synchronizer and the '
                'glitch filter.',
          ),
          error(
            'RXOVF',
            24,
            'A frame came when the RX FIFO was full. The new byte is lost, and '
                'the FIFO keeps the old bytes.',
          ),
          error(
            'PARERR',
            25,
            'A frame came with a bad odd parity bit. The byte goes into the RX '
                'FIFO with RXDATA.PARERR set.',
          ),
          error(
            'FRMERR',
            26,
            'A frame came with a start bit of 1 or a stop bit of 0, or a '
                'frame did not end in 2 ms after its first falling CLK edge. '
                'The byte goes into the RX FIFO with RXDATA.FRMERR set. A cut '
                'frame goes in as 0x00 with RXDATA.FRMERR set. A frame with a '
                'bad start or stop bit sets only FRMERR, not PARERR. After a '
                'frame error, the receiver waits for CLK to stay 1 for 100 us '
                'before it takes a start bit.',
          ),
          error(
            'TXNAK',
            27,
            'The device did not ACK the last byte sent: DATA was 1 at the '
                'eleventh falling CLK edge.',
          ),
          error(
            'TXTIMEOUT',
            28,
            'A send stopped because the device did not start the clock in '
                '15 ms after the host released CLK, or the frame did not end '
                'in 2 ms after the first falling CLK edge. The ACK wait and '
                'the wait for both lines to go to 1 are in the 2 ms. The host '
                'releases DATA and CLK. CLK stays low while INHIBIT is 1.',
          ),
          error(
            'TXREJECT',
            29,
            'A TXDATA write came while TXBUSY was 1 or EN was 0. The host '
                'did not send that byte and the send that runs continues.',
          ),
        ],
      ),
      const HarborRegister(
        'RXDATA',
        offset: 0x18,
        description: 'Receive data.',
        fields: [
          HarborField(
            'DATA',
            bit: 0,
            width: 8,
            access: ro,
            source: live,
            hook: HarborHook.read,
            description:
                'The oldest byte in the RX FIFO. A read that selects byte 0 or '
                'byte 3 of RXDATA while VALID is 1 removes the byte from the '
                'FIFO. A read of only byte 1 or byte 2 has no effect. When the '
                'FIFO is empty, DATA is 0 and a read has no effect.',
          ),
          HarborField(
            'FRMERR',
            bit: 29,
            access: ro,
            source: live,
            hook: HarborHook.read,
            description:
                'This byte came in a frame with a start bit of 1, a stop bit '
                'of 0 or a 2 ms timeout. A cut frame gives DATA 0x00. Give the '
                'byte to the driver with a frame error, so the driver can ask '
                'the device to send it again.',
          ),
          HarborField(
            'PARERR',
            bit: 30,
            access: ro,
            source: live,
            hook: HarborHook.read,
            description:
                'This byte came with a bad odd parity bit. FRMERR and PARERR '
                'are never both 1.',
          ),
          HarborField(
            'VALID',
            bit: 31,
            access: ro,
            source: live,
            hook: HarborHook.read,
            description:
                'DATA, FRMERR and PARERR hold an entry. Read RXDATA once and '
                'use the other fields only when VALID is 1 in that same value.',
          ),
        ],
      ),
      const HarborRegister(
        'TXDATA',
        offset: 0x20,
        description: 'Transmit data.',
        fields: [
          HarborField(
            'DATA',
            bit: 0,
            width: 8,
            access: wo,
            source: hooked,
            hook: HarborHook.write,
            description:
                'A write that selects byte 0 starts a send of this byte when '
                'EN is 1 and TXBUSY is 0. The host holds CLK at 0 for 100 us, '
                'sets DATA to 0, holds both for 5 us more and then releases '
                'CLK. It puts each bit on DATA after a falling CLK edge from '
                'the device: 8 data bits LSB first, the odd parity bit and a '
                'stop bit of 1. At the eleventh falling edge it reads the ACK '
                'bit. When TXBUSY is 1 or EN is 0, the write sets '
                'STATUS.TXREJECT and the byte is not sent. A driver write does '
                'not wait for the end of the send: it waits a bounded time for '
                'TXBUSY to be 0, writes TXDATA and returns. The driver gets '
                'the result in the interrupt from IRQ.TX and STATUS.',
          ),
        ],
      ),
      const HarborRegister(
        'IRQ',
        offset: 0x28,
        description:
            'Interrupt pending. The interrupt output is 1 while a bit of this '
            'register is 1 and its enable in CTRL is 1. EN does not gate the '
            'interrupt.',
        fields: [
          HarborField(
            'RX',
            bit: 0,
            access: ro,
            source: live,
            description:
                'The RX FIFO holds a byte. It becomes 0 when reads of RXDATA '
                'empty the FIFO. A write has no effect.',
          ),
          HarborField(
            'TX',
            bit: 1,
            access: w1c,
            description:
                'A send ended with the ACK, a NAK or a timeout. Read STATUS '
                'TXNAK and TXTIMEOUT to know which. Write 1 to clear the bit. '
                'A send that CTRL.EN stops does not set it.',
          ),
          HarborField(
            'ERR',
            bit: 2,
            access: ro,
            source: live,
            description:
                'One or more of the STATUS bits RXOVF, PARERR, FRMERR, TXNAK, '
                'TXTIMEOUT and TXREJECT is 1. It becomes 0 when software '
                'clears those bits in STATUS. A write has no effect.',
          ),
        ],
      ),
    ],
  );
}
