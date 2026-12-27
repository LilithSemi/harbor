import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

HarborSdioController _sdio(HarborSdioConfig config) =>
    HarborSdioController(baseAddress: 0x60000000, config: config);

String _dts(HarborSdioController sdio) => HarborDeviceTreeGenerator(
  model: 'test',
  compatible: 'test,soc',
  cpus: [HarborCpu(hartId: 0, isa: 'rv64imac', mmu: 'riscv,sv39')],
  peripherals: [sdio],
).generate();

String _asl(HarborSdioController sdio) => HarborAcpiGenerator(
  oemId: 'MDSTLL',
  oemTableId: 'CREEKV1',
  cpus: [HarborCpu(hartId: 0, isa: 'rv64imac', mmu: 'riscv,sv39')],
  peripherals: [sdio],
).generate();

void main() {
  const broken = HarborSdioConfig(cardDetectBroken: true);

  group('HarborSdioConfig cardDetectBroken', () {
    test('device tree has broken-cd only when set', () {
      expect(
        _dts(_sdio(const HarborSdioConfig.sd())),
        isNot(contains('broken-cd')),
      );
      expect(_dts(_sdio(broken)), contains('broken-cd;'));
    });

    test('ACPI has the broken-cd property only when set', () {
      expect(
        _asl(_sdio(const HarborSdioConfig.sd())),
        isNot(contains('broken-cd')),
      );
      expect(_asl(_sdio(broken)), contains('Package () { "broken-cd", One }'));
    });

    test('module definition name does not change', () {
      expect(
        _sdio(broken).definitionName,
        _sdio(const HarborSdioConfig()).definitionName,
      );
    });
  });
}
