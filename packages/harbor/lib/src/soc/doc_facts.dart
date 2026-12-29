import 'svd.dart';

/// Escapes [s] as one Typst string literal, quotes included.
String harborTypstString(String s) {
  final b = StringBuffer('"');
  for (final c in s.codeUnits) {
    switch (c) {
      case 0x5c:
        b.write(r'\\');
      case 0x22:
        b.write(r'\"');
      case 0x0a:
        b.write(r'\n');
      case 0x0d:
        b.write(r'\r');
      case 0x09:
        b.write(r'\t');
      default:
        if (c < 0x20 || c == 0x7f) {
          b.write('\\u{${c.toRadixString(16)}}');
        } else {
          b.writeCharCode(c);
        }
    }
  }
  b.write('"');
  return b.toString();
}

/// A bus master of the SoC, or a hart when the SoC has no master entry.
class HarborDocMaster {
  final String name;
  final String domain;

  /// True when the master port has a clock crossing to the fabric clock.
  final bool crossed;

  const HarborDocMaster({
    required this.name,
    required this.domain,
    required this.crossed,
  });
}

/// A peripheral of the SoC.
class HarborDocDevice {
  /// Instance name.
  final String name;

  /// The SVD name, or the instance name.
  final String title;
  final String description;

  /// The first device tree compatible, or null.
  final String? compatible;
  final int base;
  final int size;
  final String domain;

  /// True when the fabric port has a clock crossing.
  final bool crossed;

  /// `mem`, `irqc` or `dev`.
  final String kind;
  final List<int> irqs;

  /// Name of the interrupt controller of [irqs], or null.
  final String? controller;

  /// The main SVD entry first, then the extra ones.
  final List<HarborSvdPeripheral> svd;

  /// The `gpio-line-names` of a GPIO, else empty.
  final List<String> lineNames;

  const HarborDocDevice({
    required this.name,
    required this.title,
    required this.description,
    required this.compatible,
    required this.base,
    required this.size,
    required this.domain,
    required this.crossed,
    required this.kind,
    required this.irqs,
    required this.controller,
    required this.svd,
    this.lineNames = const [],
  });
}

/// One row of the memory map.
class HarborDocMemoryRow {
  final int base;
  final int size;
  final String name;
  final String kind;
  final String domain;

  /// The first device tree compatible, or `-`.
  final String compatible;

  const HarborDocMemoryRow({
    required this.base,
    required this.size,
    required this.name,
    required this.kind,
    required this.domain,
    required this.compatible,
  });
}

/// A clock domain of the SoC.
class HarborDocClock {
  final String name;
  final int frequency;

  /// Where the clock comes from, such as `pad clk_PAD` or `PLL EHXPLLL`.
  final String source;

  /// True when the clock comes from a top input port with no PLL or divider
  /// in the path. A simulator clock port is such a port.
  final bool primary;

  /// Names of the devices on the domain, in device order.
  final List<String> devices;

  const HarborDocClock({
    required this.name,
    required this.frequency,
    required this.source,
    required this.primary,
    required this.devices,
  });
}

/// One interrupt line.
class HarborDocIrq {
  final String controller;
  final int line;
  final String device;
  final String target;

  /// `sync` when the source domain is not the controller domain, else `none`.
  final String crossing;

  const HarborDocIrq({
    required this.controller,
    required this.line,
    required this.device,
    required this.target,
    required this.crossing,
  });
}

/// One pin of an FPGA board or one pad of an ASIC pad ring.
class HarborDocPad {
  final String signal;
  final String site;
  final String standard;
  final String label;

  /// The pin name that a `gpio-line-names` entry can use, or empty.
  final String pin;

  const HarborDocPad({
    required this.signal,
    required this.site,
    required this.standard,
    required this.label,
    this.pin = '',
  });
}

/// The facts of a SoC that the generated manual pages print.
class HarborDocFacts {
  final String name;
  final String fabricKind;

  /// The data width of the primary fabric channel, or null with no master.
  final int? fabricDataWidth;
  final String fabricDomain;
  final List<HarborDocMaster> masters;
  final List<HarborDocDevice> devices;
  final List<HarborDocMemoryRow> memoryMap;
  final List<HarborDocClock> clocks;
  final List<HarborDocIrq> interrupts;
  final List<HarborDocPad> pads;

  const HarborDocFacts({
    required this.name,
    required this.fabricKind,
    required this.fabricDataWidth,
    required this.fabricDomain,
    required this.masters,
    required this.devices,
    required this.memoryMap,
    required this.clocks,
    required this.interrupts,
    required this.pads,
  });
}

/// Compares [a] and [b] with the digit runs as numbers, so `gpio[2]` is before
/// `gpio[10]`.
int harborNaturalCompare(String a, String b) {
  final parts = RegExp(r'\d+|\D+');
  final x = parts.allMatches(a).map((m) => m.group(0)!).toList();
  final y = parts.allMatches(b).map((m) => m.group(0)!).toList();
  for (var i = 0; i < x.length && i < y.length; i++) {
    final nx = int.tryParse(x[i]);
    final ny = int.tryParse(y[i]);
    final c = nx != null && ny != null
        ? nx.compareTo(ny)
        : x[i].compareTo(y[i]);
    if (c != 0) return c;
  }
  return x.length.compareTo(y.length);
}
