import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

class _P with HarborSvdPeripheralProvider {
  @override
  final HarborSvdPeripheral svdPeripheral;
  _P(this.svdPeripheral);
}

// Registers of one peripheral in the SVD text: name, offset, size, access,
// and per field: name, bit offset, width, access.
List<(String, int, int, String, List<(String, int, int, String)>)> svdRegisters(
  String svd,
) {
  int num(String s) =>
      s.startsWith('0x') ? int.parse(s.substring(2), radix: 16) : int.parse(s);
  String tag(String block, String t) =>
      RegExp('<$t>([^<]*)</$t>').firstMatch(block)![1]!;
  return [
    for (final m in RegExp(
      r'<register>(.*?)</register>',
      dotAll: true,
    ).allMatches(svd))
      (
        tag(m[1]!, 'name'),
        num(tag(m[1]!, 'addressOffset')),
        num(tag(m[1]!, 'size')),
        tag(m[1]!, 'access'),
        [
          for (final f in RegExp(
            r'<field>(.*?)</field>',
            dotAll: true,
          ).allMatches(m[1]!))
            (
              tag(f[1]!, 'name'),
              num(tag(f[1]!, 'bitOffset')),
              num(tag(f[1]!, 'bitWidth')),
              tag(f[1]!, 'access'),
            ),
        ],
      ),
  ];
}

void main() {
  test('the SVD and the UART map agree both ways', () {
    final map = harborUartRegisters(regShift: 2, dataWidth: 32);
    final svd = HarborSvdGenerator(
      vendor: 'v',
      name: 'n',
      peripherals: [
        _P(
          HarborSvdPeripheral(
            name: 'UART',
            baseAddress: 0,
            size: 0x1000,
            registers: map,
          ),
        ),
      ],
    ).generate();
    final regs = svdRegisters(svd);
    expect(
      regs.map((r) => r.$1),
      map.registers.map((r) => r.count > 1 ? '${r.name}[%s]' : r.name),
    );
    for (final (i, r) in map.registers.indexed) {
      final s = regs[i];
      expect((s.$2, s.$3), (r.offset, map.widthOf(r)), reason: r.name);
      expect(
        s.$5.map((f) => (f.$1, f.$2, f.$3, f.$4)),
        r.fields.map((f) => (f.name, f.bit, f.width, f.access.svdAccess)),
        reason: r.name,
      );
    }
    expect(svd, contains('<alternateRegister>RBR</alternateRegister>'));
    expect(svd, contains('<readAction>modify</readAction>'));
    expect(svd, contains('<enumeratedValue>'));
  });

  test('arrays, 64-bit registers and windows', () {
    final svd = HarborSvdGenerator(
      vendor: 'v',
      name: 'n',
      peripherals: [
        _P(
          HarborSvdPeripheral(
            name: 'CLINT',
            baseAddress: 0,
            size: 0x10000,
            registers: harborClintRegisters(hartCount: 2),
          ),
        ),
        _P(
          HarborSvdPeripheral(
            name: 'PORT',
            baseAddress: 0,
            size: 0x1000,
            registers: harborSpiFlashPortRegisters(),
          ),
        ),
      ],
    ).generate();
    expect(svd, contains('<dim>2</dim>'));
    expect(svd, contains('<name>MTIMECMP[%s]</name>'));
    expect(svd, contains('<resetValue>0xFFFFFFFFFFFFFFFF</resetValue>'));
    expect(svd, contains('<name>PAGE[%s]</name>'));
    expect(svd, contains('<dim>64</dim>'));
    expect(
      svd,
      contains('<modifiedWriteValues>oneToSet</modifiedWriteValues>'),
    );
  });

  test('every new map passes check', () {
    for (final m in [
      harborUartRegisters(regShift: 0, dataWidth: 8),
      harborUartRegisters(regShift: 0, dataWidth: 32),
      harborUartRegisters(regShift: 2, dataWidth: 64),
      harborClintRegisters(hartCount: 1),
      harborClintRegisters(hartCount: 4),
      harborSpiFlashPortRegisters(),
      harborJtagUartRegisters(regShift: 0),
      harborJtagUartRegisters(regShift: 2),
      HarborUnitId(baseAddress: 0x1000).registerMap,
    ]) {
      expect(m.check(), isEmpty, reason: m.name);
    }
  });

  test('the JTAG UART map follows its RTL', () {
    for (final shift in [0, 2]) {
      final map = harborJtagUartRegisters(regShift: shift);
      final svd = HarborSvdGenerator(
        vendor: 'v',
        name: 'n',
        peripherals: [
          _P(
            HarborSvdPeripheral(
              name: 'JU',
              baseAddress: 0,
              size: 0x1000,
              registers: map,
            ),
          ),
        ],
      ).generate();
      final lsr = map.register('LSR');
      expect(lsr.fields.map((f) => f.name), ['DR', 'THRE', 'TEMT']);
      expect(map.resolve('IIR.IID').field.values.map((v) => v.name), [
        'NONE',
        'RX',
        'THRE',
      ]);
      expect(map.resetOf(map.register('MSR')), BigInt.from(0x90));
      expect(map.register('FCR').fields.map((f) => f.name), ['FIFOEN', 'TRIG']);
      expect(svd, isNot(contains('<name>OE</name>')));
      expect(svd, contains('<readAction>modify</readAction>'));
    }
  });

  test('CLAIM resets to 1 and registers carry their access', () {
    final map = harborSpiFlashPortRegisters();
    expect(map.resetOf(map.register('CLAIM')), BigInt.one);
    final svd = HarborSvdGenerator(
      vendor: 'v',
      name: 'n',
      peripherals: [
        _P(
          HarborSvdPeripheral(
            name: 'PORT',
            baseAddress: 0,
            size: 0x1000,
            registers: map,
          ),
        ),
        _P(
          HarborSvdPeripheral(
            name: 'UART',
            baseAddress: 0,
            size: 0x1000,
            registers: harborUartRegisters(regShift: 0, dataWidth: 8),
          ),
        ),
      ],
    ).generate();
    final regs = {for (final r in svdRegisters(svd)) r.$1: r};
    expect(regs['CLAIM']!.$4, 'read-write');
    expect(regs['MSR']!.$4, 'read-only');
    expect(regs['THR']!.$4, 'write-only');
    expect(svd, contains('<readAction>modify</readAction>'));
  });

  group('every peripheral SVD entry comes from its register map', () {
    void check(
      String label,
      HarborSvdPeripheralProvider dut,
      HarborRegisterMap map,
    ) {
      test(label, () {
        final svd = dut.svdPeripheral;
        expect(svd.registers, isNotNull);
        expect(map.registers, isNotEmpty);
        expect(
          svd.registers!.registers.map((r) => (r.name, r.offset)),
          map.registers.map((r) => (r.name, r.offset)),
        );
      });
    }

    check(
      'gpio',
      HarborGpio(baseAddress: 0, pinCount: 8),
      harborGpioRegisters(pinCount: 8),
    );
    check(
      'i2c',
      HarborI2cController(baseAddress: 0, arbitrated: true),
      harborI2cRegisters(arbitrated: true),
    );
    check(
      'spi',
      HarborSpiController(baseAddress: 0, csCount: 2),
      harborSpiRegisters(
        csCount: 2,
        spiDataWidth: 8,
        dma: false,
        dmaAddressWidth: 32,
      ),
    );
    check(
      'watchdog',
      HarborWatchdog(baseAddress: 0, counterWidth: 24),
      harborWatchdogRegisters(counterWidth: 24),
    );
    check(
      'plic',
      HarborPlic(baseAddress: 0, sources: 40, contexts: 2),
      harborPlicRegisters(sources: 40, contexts: 2, priorityBits: 3),
    );
    check(
      'reset controller',
      HarborResetController(baseAddress: 0, domainCount: 3, minHoldCycles: 4),
      harborResetControllerRegisters(domainCount: 3, minHoldCycles: 4),
    );
    check(
      'trng',
      HarborTrng(target: null, testNoise: true),
      harborTrngRegisters,
    );
    check(
      'ethernet',
      HarborEthernetMac(
        baseAddress: 0,
        config: HarborEthernetConfig.full(phy: HarborEthPhy.gmii),
        fabricKind: HarborFabricKind.wishbone,
        target: const HarborSimTarget(),
        dmaAddressWidth: 40,
      ),
      harborEthernetRegisters(
        config: HarborEthernetConfig.full(phy: HarborEthPhy.gmii),
        dmaAddressWidth: 40,
        phyResetHold: true,
        idelayCalibrates: false,
      ),
    );

    check(
      'sdio',
      HarborSdioController(
        baseAddress: 0,
        config: const HarborSdioConfig(
          maxSpeed: HarborSdioSpeed.defaultSpeed,
          sampleReadOnFall: true,
          cardPowerSwitch: true,
        ),
      ),
      harborSdioRegisters(
        config: const HarborSdioConfig(
          maxSpeed: HarborSdioSpeed.defaultSpeed,
          sampleReadOnFall: true,
          cardPowerSwitch: true,
        ),
      ),
    );

    test('a GPIO with banks lists the FUNC registers', () {
      final banks = [
        const HarborPinmuxBank(
          4,
          functions: [HarborPinFunction.output(0, 'uart1.tx')],
        ),
      ];
      final svd = HarborGpio(
        baseAddress: 0,
        pinCount: 4,
        banks: banks,
      ).svdPeripheral;
      final names = svd.registers!.registers.map((r) => r.name);
      expect(names, contains('FUNC0'));
      expect(
        svd.registers!.registers.firstWhere((r) => r.name == 'FUNC0').offset,
        harborGpioFuncOffset,
      );
    });
  });
}
