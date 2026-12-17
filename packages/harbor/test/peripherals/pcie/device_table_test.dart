import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

void main() {
  final gpio = HarborGpio(baseAddress: 0x10001000, pinCount: 8);
  final i2c = HarborI2cController(
    baseAddress: 0x10002000,
    clockFrequency: 50000000,
  );
  final spi = HarborSpiController(
    baseAddress: 0x10003000,
    clockFrequency: 50000000,
  );
  final wdt = HarborWatchdog(baseAddress: 0x10004000, clockFrequency: 50000000);
  final temp = HarborTemperatureSensor(baseAddress: 0x10005000);
  final all = <HarborDeviceTableProvider>[gpio, i2c, spi, wdt, temp];
  final lines = <HarborDeviceTableProvider, int>{
    gpio: 0,
    i2c: 1,
    spi: 2,
    wdt: 3,
  };

  test('words carry the header and the entries', () {
    final entries = HarborDeviceTable.fromPeripherals(all, lines);
    final words = HarborDeviceTable.words(
      windowBase: 0x1_1000_0000,
      entries: entries,
    );
    expect(words, [
      0x48444556,
      1,
      5,
      0x10000000,
      0x1,
      0x4750494F,
      0x10001000,
      0,
      0x1000,
      0x0000,
      8,
      0x49324320,
      0x10002000,
      0,
      0x1000,
      0x0001,
      50000000,
      0x53504920,
      0x10003000,
      0,
      0x1000,
      0x0002,
      50000000,
      0x57445420,
      0x10004000,
      0,
      0x1000,
      0x0003,
      50000000,
      0x54454D50,
      0x10005000,
      0,
      0x1000,
      0x00FF,
      0,
    ]);
  });

  test('entries follow the device tree node', () {
    final entries = HarborDeviceTable.fromPeripherals(all, lines);
    expect(entries, hasLength(all.length));
    for (var i = 0; i < all.length; i++) {
      final p = all[i] as HarborDeviceTreeNodeProvider;
      final props = p.dtNode.properties;
      expect(entries[i].base, p.dtNode.reg.start);
      expect(entries[i].size, p.dtNode.reg.size);
      expect(entries[i].irq, lines[all[i]] ?? 0xFF);
      final param =
          props['ngpios'] ??
          props['harbor,input-clock-hz'] ??
          props['clock-frequency'] ??
          0;
      expect(entries[i].param, param);
    }
  });

  test('a zero clock gives a zero parameter', () {
    final bare = HarborI2cController(baseAddress: 0x10006000);
    final entries = HarborDeviceTable.fromPeripherals([bare], {});
    expect(entries.single.param, 0);
    expect(entries.single.irq, 0xFF);
  });

  test('two gpios get instances 0 and 1', () {
    final second = HarborGpio(baseAddress: 0x10007000, pinCount: 4);
    final entries = HarborDeviceTable.fromPeripherals([gpio, second, i2c], {});
    expect(entries.map((e) => e.instance), [0, 1, 0]);
  });

  test('two devices on one interrupt line throw', () {
    expect(
      () => HarborDeviceTable.fromPeripherals([gpio, i2c], {gpio: 4, i2c: 4}),
      throwsArgumentError,
    );
  });

  test('a line outside 0 to 6 throws', () {
    for (final line in [-1, 7, 0xFF, 0x104]) {
      expect(
        () => HarborDeviceTable.fromPeripherals([gpio], {gpio: line}),
        throwsArgumentError,
      );
    }
  });

  test('devices with no line may repeat', () {
    final entries = HarborDeviceTable.fromPeripherals([gpio, i2c], {});
    expect(entries.map((e) => e.irq), [0xFF, 0xFF]);
  });

  test('159 entries fit and 160 throw', () {
    HarborDeviceTableEntry entry(int i) => HarborDeviceTableEntry(
      type: HarborDeviceTable.fourccGpio,
      base: 0x10000000 + i * 0x1000,
      size: 0x1000,
      instance: i & 0xFF,
      irq: 0xFF,
      param: 1,
    );
    final fit = HarborDeviceTable.words(
      windowBase: 0,
      entries: [for (var i = 0; i < 159; i++) entry(i)],
    );
    expect(fit.length, 5 + 159 * 6);
    expect(
      () => HarborDeviceTable.words(
        windowBase: 0,
        entries: [for (var i = 0; i < 160; i++) entry(i)],
      ),
      throwsArgumentError,
    );
  });
}
