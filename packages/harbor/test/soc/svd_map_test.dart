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
      HarborUnitId(baseAddress: 0x1000).registerMap,
    ]) {
      expect(m.check(), isEmpty, reason: m.name);
    }
  });
}
