import '../register_map.dart';

/// The registers of the 16550 UART. With [regShift] 0, register n is the
/// byte at offset n. With [regShift] 2, register n is the 32-bit word at
/// offset n * 4 and its value is in bits 7:0. [dataWidth] is the bus width.
HarborRegisterMap harborUartRegisters({
  required int regShift,
  required int dataWidth,
}) {
  final stride = 1 << regShift;
  final width = regShift == 2 ? 32 : 8;
  HarborRegister reg(
    String name,
    int index,
    String description,
    List<HarborField> fields, {
    String? bank,
  }) => HarborRegister(
    name,
    offset: index * stride,
    width: width,
    bank: bank,
    description: description,
    fields: fields,
  );
  const ro = HarborAccess.ro;
  const wo = HarborAccess.wo;
  const rc = HarborAccess.rc;
  const live = HarborFieldSource.live;
  const hooked = HarborFieldSource.hooked;
  const onRead = HarborHook.read;
  const onWrite = HarborHook.write;
  return HarborRegisterMap(
    name: 'uart',
    description:
        'The UART is compatible with the 16550A. It has a 16-byte TX FIFO and a '
        '16-byte RX FIFO. One bit lasts 16 times the divisor in UART clocks. The frame '
        'is always 8 data bits, no parity and 1 stop bit.',
    size: 0x1000,
    splitWriteError: regShift == 0 && dataWidth > 8,
    banks: const [
      HarborRegisterBank(
        'DATA',
        select: 'LCR.DLAB',
        value: 0,
        description:
            'When LCR DLAB is 0, offsets 0 and 1 select RBR, THR and IER.',
      ),
      HarborRegisterBank(
        'DIVISOR',
        select: 'LCR.DLAB',
        value: 1,
        description: 'When LCR DLAB is 1, offsets 0 and 1 select DLL and DLM.',
      ),
    ],
    registers: [
      reg('RBR', 0, 'Receive buffer.', bank: 'DATA', const [
        HarborField(
          'DATA',
          bit: 0,
          width: 8,
          access: ro,
          source: live,
          hook: onRead,
          description:
              'The byte at the head of the RX FIFO. A read removes the byte '
              'when the FIFO is not empty.',
        ),
      ]),
      reg('THR', 0, 'Transmit holding.', bank: 'DATA', const [
        HarborField(
          'DATA',
          bit: 0,
          width: 8,
          access: wo,
          source: hooked,
          hook: onWrite,
          description:
              'A write puts the byte into the TX FIFO. A write when the FIFO '
              'is full has no effect.',
        ),
      ]),
      reg('DLL', 0, 'Divisor, low byte.', bank: 'DIVISOR', const [
        HarborField(
          'DIV',
          bit: 0,
          width: 8,
          reset: 1,
          source: hooked,
          hook: onWrite,
          description:
              'Low byte of the divisor. A write loads the baud counter.',
        ),
      ]),
      reg('IER', 1, 'Interrupt enable.', bank: 'DATA', const [
        HarborField(
          'ERBFI',
          bit: 0,
          description:
              'Enables the interrupt for received data and for the RX timeout.',
        ),
        HarborField(
          'ETBEI',
          bit: 1,
          source: hooked,
          hook: onWrite,
          description:
              'Enables the interrupt when the TX FIFO is empty. A write that '
              'sets this bit while the TX FIFO is empty raises the interrupt.',
        ),
        HarborField(
          'ELSI',
          bit: 2,
          description: 'Enables the interrupt for an overrun.',
        ),
        HarborField(
          'EDSSI',
          bit: 3,
          description:
              'The UART keeps this bit. No modem status interrupt occurs.',
        ),
      ]),
      reg('DLM', 1, 'Divisor, high byte.', bank: 'DIVISOR', const [
        HarborField(
          'DIV',
          bit: 0,
          width: 8,
          source: hooked,
          hook: onWrite,
          description:
              'High byte of the divisor. A write loads the baud counter.',
        ),
      ]),
      reg('IIR', 2, 'Interrupt identification.', const [
        HarborField(
          'IID',
          bit: 0,
          width: 4,
          reset: 1,
          access: ro,
          source: live,
          hook: onRead,
          description:
              'The pending interrupt with the highest priority. A read that '
              'gives THRE clears the THRE interrupt.',
          values: [
            HarborFieldValue('NONE', 0x1, 'No interrupt is pending.'),
            HarborFieldValue('LINE', 0x6, 'An overrun occurred.'),
            HarborFieldValue('RX', 0x4, 'The RX FIFO is at the trigger level.'),
            HarborFieldValue('TIMEOUT', 0xc, 'The RX timeout occurred.'),
            HarborFieldValue('THRE', 0x2, 'The TX FIFO is empty.'),
          ],
        ),
        HarborField(
          'FIFOS',
          bit: 6,
          width: 2,
          access: ro,
          source: live,
          description: 'Both bits are 1 when FCR FIFOEN is 1.',
        ),
      ]),
      reg('FCR', 2, 'FIFO control.', const [
        HarborField(
          'FIFOEN',
          bit: 0,
          access: wo,
          description:
              'Enables the FIFOs. A change of this bit clears both FIFOs.',
        ),
        HarborField(
          'RXCLR',
          bit: 1,
          access: wo,
          source: live,
          hook: onWrite,
          description: 'Write 1 with FIFOEN 1 to clear the RX FIFO.',
        ),
        HarborField(
          'TXCLR',
          bit: 2,
          access: wo,
          source: live,
          hook: onWrite,
          description: 'Write 1 with FIFOEN 1 to clear the TX FIFO.',
        ),
        HarborField(
          'TRIG',
          bit: 6,
          width: 2,
          access: wo,
          description:
              'The RX FIFO level that raises the received data interrupt.',
          values: [
            HarborFieldValue('B1', 0, '1 byte.'),
            HarborFieldValue('B4', 1, '4 bytes.'),
            HarborFieldValue('B8', 2, '8 bytes.'),
            HarborFieldValue('B14', 3, '14 bytes.'),
          ],
        ),
      ]),
      reg('LCR', 3, 'Line control.', const [
        HarborField(
          'WLS',
          bit: 0,
          width: 2,
          reset: 3,
          description: 'Word length. The UART uses it only for the RX timeout.',
        ),
        HarborField(
          'STB',
          bit: 2,
          description: 'Stop bits. The UART uses it only for the RX timeout.',
        ),
        HarborField(
          'PEN',
          bit: 3,
          description:
              'Parity enable. The UART uses it only for the RX timeout.',
        ),
        HarborField(
          'EPS',
          bit: 4,
          description: 'The UART keeps this bit and does not use it.',
        ),
        HarborField(
          'SP',
          bit: 5,
          description: 'The UART keeps this bit and does not use it.',
        ),
        HarborField(
          'BC',
          bit: 6,
          description: 'The UART keeps this bit and does not use it.',
        ),
        HarborField(
          'DLAB',
          bit: 7,
          description:
              'Divisor latch access. When 1, offsets 0 and 1 select DLL and DLM.',
        ),
      ]),
      reg('MCR', 4, 'Modem control.', const [
        HarborField(
          'DTR',
          bit: 0,
          description: 'In loopback, MSR DSR shows this bit.',
        ),
        HarborField(
          'RTS',
          bit: 1,
          description: 'In loopback, MSR CTS shows this bit.',
        ),
        HarborField(
          'OUT1',
          bit: 2,
          description: 'In loopback, MSR RI shows this bit.',
        ),
        HarborField(
          'OUT2',
          bit: 3,
          description: 'In loopback, MSR DCD shows this bit.',
        ),
        HarborField(
          'LOOP',
          bit: 4,
          description:
              'Loopback. The tx pin stays high and the transmitter feeds the receiver.',
        ),
        HarborField(
          'SPARE',
          bit: 5,
          width: 3,
          description: 'The UART keeps these bits and does not use them.',
        ),
      ]),
      reg('LSR', 5, 'Line status.', const [
        HarborField(
          'DR',
          bit: 0,
          access: ro,
          source: live,
          description: 'Data ready. 1 when the RX FIFO holds a byte.',
        ),
        HarborField(
          'OE',
          bit: 1,
          access: rc,
          source: live,
          hook: onRead,
          description:
              'Overrun. 1 when a byte arrived with the RX FIFO full. A read of LSR clears it.',
        ),
        HarborField(
          'THRE',
          bit: 5,
          reset: 1,
          access: ro,
          source: live,
          description: '1 when the TX FIFO is empty.',
        ),
        HarborField(
          'TEMT',
          bit: 6,
          reset: 1,
          access: ro,
          source: live,
          description: '1 when the TX FIFO and the shift register are empty.',
        ),
      ]),
      reg('MSR', 6, 'Modem status. The UART has no modem pins.', const [
        HarborField(
          'CTS',
          bit: 4,
          reset: 1,
          access: ro,
          source: live,
          description: 'Reads 1. In loopback it shows MCR RTS.',
        ),
        HarborField(
          'DSR',
          bit: 5,
          reset: 1,
          access: ro,
          source: live,
          description: 'Reads 1. In loopback it shows MCR DTR.',
        ),
        HarborField(
          'RI',
          bit: 6,
          access: ro,
          source: live,
          description: 'Reads 0. In loopback it shows MCR OUT1.',
        ),
        HarborField(
          'DCD',
          bit: 7,
          reset: 1,
          access: ro,
          source: live,
          description: 'Reads 1. In loopback it shows MCR OUT2.',
        ),
      ]),
      reg('SCR', 7, 'Scratch.', const [
        HarborField(
          'DATA',
          bit: 0,
          width: 8,
          description: 'The UART keeps this byte and does not use it.',
        ),
      ]),
    ],
  );
}
