import '../../soc/device_tree.dart';
import 'pcie_dma.dart';

/// A peripheral that appears in the device table of the PCIe INFO words.
mixin HarborDeviceTableProvider on HarborDeviceTreeNodeProvider {
  /// FourCC that names the kind of this device.
  int get deviceTableType;

  /// Kind specific parameter, or 0 when the device has none.
  int get deviceTableParam;
}

/// One device in the table.
class HarborDeviceTableEntry {
  /// FourCC of the device kind.
  final int type;

  /// Fabric address of the register window.
  final int base;

  /// Size of the register window in bytes.
  final int size;

  /// Index of the device among the devices of the same kind.
  final int instance;

  /// SoC interrupt line, or 0xFF for none.
  final int irq;

  /// Kind specific parameter.
  final int param;

  /// Creates an entry.
  const HarborDeviceTableEntry({
    required this.type,
    required this.base,
    required this.size,
    required this.instance,
    required this.irq,
    required this.param,
  });
}

/// Builds the words of the HDEV device table.
class HarborDeviceTable {
  HarborDeviceTable._();

  /// Magic word, "HDEV".
  static const int magic = 0x48444556;

  /// Table version.
  static const int version = 1;

  /// Words in the header.
  static const int headerWords = 5;

  /// Words in one entry.
  static const int entryWords = 6;

  /// IRQ field value for a device without an interrupt line.
  static const int noIrq = 0xFF;

  /// The highest interrupt line. HarborPcieDma has at most 7 irq_lines.
  static const int maxIrqLine = 6;

  /// FourCC of a GPIO controller.
  static const int fourccGpio = 0x4750494F;

  /// FourCC of an I2C controller.
  static const int fourccI2c = 0x49324320;

  /// FourCC of an SPI controller.
  static const int fourccSpi = 0x53504920;

  /// FourCC of a watchdog.
  static const int fourccWdt = 0x57445420;

  /// FourCC of a temperature sensor.
  static const int fourccTemp = 0x54454D50;

  /// The table words: a 5 word header and 6 words per entry.
  ///
  /// Throws [ArgumentError] when the table is longer than the INFO area.
  static List<int> words({
    required int windowBase,
    required List<HarborDeviceTableEntry> entries,
  }) {
    if (headerWords + entries.length * entryWords >
        HarborPcieDma.infoMaxWords) {
      throw ArgumentError.value(
        entries.length,
        'entries',
        'the table needs more than ${HarborPcieDma.infoMaxWords} words',
      );
    }
    return [
      magic,
      version,
      entries.length,
      windowBase & 0xFFFFFFFF,
      (windowBase >> 32) & 0xFFFFFFFF,
      for (final e in entries) ...[
        e.type,
        e.base & 0xFFFFFFFF,
        (e.base >> 32) & 0xFFFFFFFF,
        e.size,
        ((e.instance & 0xFF) << 8) | (e.irq & 0xFF),
        e.param,
      ],
    ];
  }

  /// Entries for [ps] in order. The instance counts devices of the same
  /// kind. [irqLine] maps a device to its index in the irq_lines of
  /// HarborPcieDma (0 to [maxIrqLine]), which is not a PLIC source. Throws
  /// [ArgumentError] when two devices share a line or a line is out of range.
  static List<HarborDeviceTableEntry> fromPeripherals(
    List<HarborDeviceTableProvider> ps,
    Map<HarborDeviceTableProvider, int> irqLine,
  ) {
    final seen = <int, int>{};
    final lineOwner = <int, HarborDeviceTableProvider>{};
    return [
      for (final p in ps)
        () {
          final type = p.deviceTableType;
          final instance = seen[type] ?? 0;
          seen[type] = instance + 1;
          final given = irqLine[p];
          if (given != null && (given < 0 || given > maxIrqLine)) {
            throw ArgumentError.value(
              given,
              'irqLine',
              'must be 0 to $maxIrqLine',
            );
          }
          final line = given ?? noIrq;
          if (line != noIrq) {
            final owner = lineOwner[line];
            if (owner != null && owner != p) {
              throw ArgumentError.value(
                line,
                'irqLine',
                'two devices use interrupt line $line',
              );
            }
            lineOwner[line] = p;
          }
          final reg = p.dtNode.reg;
          return HarborDeviceTableEntry(
            type: type,
            base: reg.start,
            size: reg.size,
            instance: instance,
            irq: line,
            param: p.deviceTableParam,
          );
        }(),
    ];
  }
}
