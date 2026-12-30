import 'dart:math' show pow;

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

/// A bus master of the SoC.
class HarborDocMaster {
  final String name;
  final String domain;

  /// True when the master port has a clock crossing to the fabric clock.
  final bool crossed;

  /// The ID of the hart that this master serves, or null for a master that no
  /// hart runs on.
  final int? hart;

  /// The other clock domains that the input ports of the master take.
  final List<String> otherDomains;

  const HarborDocMaster({
    required this.name,
    required this.domain,
    required this.crossed,
    this.hart,
    this.otherDomains = const [],
  });

  /// The bus domain first, then [otherDomains].
  List<String> get domains => [domain, ...otherDomains];
}

/// A hart of the SoC.
class HarborDocHart {
  final int id;
  final String isa;

  /// The product name, such as `River RC1.f`, or null.
  final String? model;

  /// The clock domain of the hart, or empty with no clock list.
  final String domain;

  /// The real rate of [domain] in Hz, or 0 when it is not known.
  final int frequency;

  /// The name of the master that runs the hart, or null.
  final String? master;

  const HarborDocHart({
    required this.id,
    required this.isa,
    this.model,
    this.domain = '',
    this.frequency = 0,
    this.master,
  });
}

/// A part of a peripheral page: a heading, a paragraph and a table.
class HarborDocSection {
  final String title;
  final String text;

  /// The (item, value) rows of the table. Empty gives no table.
  final List<(String, String)> rows;

  const HarborDocSection({
    required this.title,
    required this.text,
    this.rows = const [],
  });
}

/// A peripheral that adds parts to its manual page.
mixin HarborDocSectionProvider {
  /// The parts, in page order.
  List<HarborDocSection> get docSections;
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
  final bool fabricCrossed;

  /// The other clock domains that the input ports of the device take, such
  /// as the DDR clock of a memory controller.
  final List<String> otherDomains;

  /// `mem`, `irqc` or `dev`.
  final String kind;
  final List<int> irqs;

  /// Name of the interrupt controller of [irqs], or null.
  final String? controller;

  /// The main SVD entry first, then the extra ones.
  final List<HarborSvdPeripheral> svd;

  /// The `gpio-line-names` of a GPIO, else empty.
  final List<String> lineNames;

  /// The parts of the page that the peripheral adds.
  final List<HarborDocSection> sections;

  const HarborDocDevice({
    required this.name,
    required this.title,
    required this.description,
    required this.compatible,
    required this.base,
    required this.size,
    required this.domain,
    required this.fabricCrossed,
    this.otherDomains = const [],
    required this.kind,
    required this.irqs,
    required this.controller,
    required this.svd,
    this.lineNames = const [],
    this.sections = const [],
  });

  /// The bus domain first, then [otherDomains].
  List<String> get domains => [domain, ...otherDomains];

  /// True when the device has a clock crossing on its fabric port or inside.
  bool get crossed => fabricCrossed || otherDomains.isNotEmpty;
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

  /// Names of the devices on the domain in device order, then the names of
  /// the masters on it. A device or master is on each domain that it takes.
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

  /// The port direction of an FPGA pin, or the pad kind of an ASIC pad.
  final String type;

  /// The I/O standard of an FPGA pin, or the pad cell of an ASIC pad.
  final String standard;

  /// The I/O voltage, such as `3.3 V`, or empty when Harbor does not know it.
  final String voltage;

  /// The device port, GPIO line or supply on the pin, or empty.
  final String function;

  /// The GPIO line and its alternate functions, or empty with no alternate.
  final String label;

  /// The pin name that a `gpio-line-names` entry can use, or empty.
  final String pin;

  /// A note of the pad for the pin table, or empty.
  final String note;

  const HarborDocPad({
    required this.signal,
    required this.site,
    required this.type,
    required this.standard,
    required this.voltage,
    required this.function,
    required this.label,
    this.pin = '',
    this.note = '',
  });
}

/// The facts of a SoC that the generated manual pages print.
class HarborDocFacts {
  final String name;

  /// The name on the title page, such as `Stream V1`.
  final String title;
  final String fabricKind;

  /// The data width of the primary fabric channel, or null with no master.
  final int? fabricDataWidth;
  final String fabricDomain;

  /// The harts, by hart ID.
  final List<HarborDocHart> harts;
  final List<HarborDocMaster> masters;
  final List<HarborDocDevice> devices;
  final List<HarborDocMemoryRow> memoryMap;
  final List<HarborDocClock> clocks;
  final List<HarborDocIrq> interrupts;
  final List<HarborDocPad> pads;

  /// The rate in Hz of each PLL output that no clock domain owns, by its
  /// name in the other domains of a block, such as `ddr3clk_pll.CLKOUT0`.
  final Map<String, int> clockNets;

  /// The width of each status port of the SoC module, by its name.
  final Map<String, int> statusPorts;

  const HarborDocFacts({
    required this.name,
    required this.title,
    required this.fabricKind,
    required this.fabricDataWidth,
    required this.fabricDomain,
    required this.harts,
    required this.masters,
    required this.devices,
    required this.memoryMap,
    required this.clocks,
    required this.interrupts,
    required this.pads,
    this.clockNets = const {},
    this.statusPorts = const {},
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

/// The I/O voltage that the FPGA I/O standard [standard] names, such as
/// `3.3 V` for `LVCMOS33`. Empty when the name does not give the voltage.
String harborIoStandardVoltage(String standard) {
  String volts(String digits) =>
      harborVoltText(int.parse(digits) / pow(10, digits.length - 1));
  final s = standard.toUpperCase();
  if (s == 'LVTTL') return '3.3 V';
  final named = RegExp(
    r'^(?:LVCMOS|(?:DIFF_)?SSTL)(\d{2,3})(?:_|$)',
  ).firstMatch(s)?.group(1);
  if (named != null) return volts(named);
  final tail = RegExp(r'_(\d{2})$').firstMatch(s)?.group(1);
  if (tail != null) return volts(tail);
  final plain = RegExp(r'^(\d+(?:\.\d+)?)[- ]V\b').firstMatch(s)?.group(1);
  return plain == null ? '' : harborVoltText(double.parse(plain));
}

/// [volts] in the shortest form, such as `5 V`, `3.3 V` or `1.35 V`.
String harborVoltText(double volts) =>
    '${volts.toStringAsFixed(3).replaceFirst(RegExp(r'\.?0+$'), '')} V';
