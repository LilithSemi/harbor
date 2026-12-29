import '../register_map.dart';

/// The registers of the JTAG UART. The layout follows the 16550, but the
/// device has no overrun, no RX timeout and no modem loopback. With
/// [regShift] 0, register n is the byte at offset n. With [regShift] 2,
/// register n is the 32-bit word at offset n * 4 and its value is in bits 7:0.
HarborRegisterMap harborJtagUartRegisters({required int regShift}) {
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
  const live = HarborFieldSource.live;
  const hooked = HarborFieldSource.hooked;
  const onRead = HarborHook.read;
  const onWrite = HarborHook.write;
  return HarborRegisterMap(
    name: 'jtag_uart',
    description:
        'The JTAG UART has the registers of a 16550A. It has a 16-byte TX '
        'FIFO and a 16-byte RX FIFO. A host moves one byte each way in each '
        'scan of a user register of the JTAG port.',
    size: 0x1000,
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
              'A write puts the byte into the TX FIFO. The device drops the '
              'byte when the host is absent.',
        ),
      ]),
      reg('DLL', 0, 'Divisor, low byte.', bank: 'DIVISOR', const [
        HarborField(
          'DIV',
          bit: 0,
          width: 8,
          reset: 1,
          description:
              'Low byte of the divisor. The device keeps it and does not use it.',
        ),
      ]),
      reg('IER', 1, 'Interrupt enable.', bank: 'DATA', const [
        HarborField(
          'ERBFI',
          bit: 0,
          description: 'Enables the interrupt for received data.',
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
          description: 'The device keeps this bit and does not use it.',
        ),
        HarborField(
          'EDSSI',
          bit: 3,
          description: 'The device keeps this bit and does not use it.',
        ),
      ]),
      reg('DLM', 1, 'Divisor, high byte.', bank: 'DIVISOR', const [
        HarborField(
          'DIV',
          bit: 0,
          width: 8,
          description:
              'High byte of the divisor. The device keeps it and does not use it.',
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
            HarborFieldValue('RX', 0x4, 'The RX FIFO holds a byte.'),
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
          description: 'Enables the FIFOs.',
        ),
        HarborField(
          'TRIG',
          bit: 6,
          width: 2,
          access: wo,
          description: 'The device keeps these bits and does not use them.',
        ),
      ]),
      reg('LCR', 3, 'Line control.', const [
        HarborField(
          'WLS',
          bit: 0,
          width: 2,
          reset: 3,
          description: 'The device keeps these bits and does not use them.',
        ),
        HarborField(
          'LINE',
          bit: 2,
          width: 5,
          description: 'The device keeps these bits and does not use them.',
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
          'CTRL',
          bit: 0,
          width: 8,
          description: 'The device keeps this byte and does not use it.',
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
          description: '1 when the TX FIFO is empty.',
        ),
      ]),
      reg('MSR', 6, 'Modem status. The device has no modem pins.', const [
        HarborField(
          'CTS',
          bit: 4,
          reset: 1,
          access: ro,
          source: live,
          description: 'Reads 1.',
        ),
        HarborField(
          'DSR',
          bit: 5,
          access: ro,
          source: live,
          description: 'Reads 1 while the JTAG host is present.',
        ),
        HarborField(
          'DCD',
          bit: 7,
          reset: 1,
          access: ro,
          source: live,
          description: 'Reads 1.',
        ),
      ]),
      reg('SCR', 7, 'Scratch.', const [
        HarborField(
          'DATA',
          bit: 0,
          width: 8,
          description: 'The device keeps this byte and does not use it.',
        ),
      ]),
    ],
  );
}
