import 'package:rohd/rohd.dart';

import '../bus/bus_slave_port.dart';
import 'register_block.dart';

/// How software reaches a field.
enum HarborAccess {
  /// Read and write.
  rw,

  /// Read only. A write has no effect.
  ro,

  /// Write only. A read gives 0.
  wo,

  /// A write of 1 clears the bit.
  w1c,

  /// A write of 1 sets the bit.
  w1s,

  /// A read gives the value and then clears it.
  rc,

  /// A read gives the value and then sets it.
  rs,

  /// A write clears the field. The data has no effect.
  wc,

  /// A write sets the field. The data has no effect.
  ws;

  bool get readable => this != HarborAccess.wo;

  bool get writable =>
      this != HarborAccess.ro &&
      this != HarborAccess.rc &&
      this != HarborAccess.rs;

  /// The text of the access in a table.
  String get label => switch (this) {
    HarborAccess.rc => 'ro, rc',
    HarborAccess.rs => 'ro, rs',
    _ => name,
  };

  String get svdAccess => switch (this) {
    HarborAccess.ro || HarborAccess.rc || HarborAccess.rs => 'read-only',
    HarborAccess.wo => 'write-only',
    _ => 'read-write',
  };

  String? get svdModifiedWriteValues => switch (this) {
    HarborAccess.w1c => 'oneToClear',
    HarborAccess.w1s => 'oneToSet',
    HarborAccess.wc => 'clear',
    HarborAccess.ws => 'set',
    _ => null,
  };
}

/// Where the value of a field comes from.
enum HarborFieldSource {
  /// The register block holds the value in a flop.
  storage,

  /// The device gives the value. The block holds no flop.
  live,

  /// The block holds the value and gives strobes to the device.
  hooked,
}

/// The accesses of a field that the device acts on.
enum HarborHook {
  none,
  read,
  write,
  both;

  bool get onRead => this == HarborHook.read || this == HarborHook.both;
  bool get onWrite => this == HarborHook.write || this == HarborHook.both;
}

/// One named value of a field.
class HarborFieldValue {
  final String name;
  final int value;
  final String description;

  const HarborFieldValue(this.name, this.value, this.description);
}

BigInt _ones(int bits) => (BigInt.one << bits) - BigInt.one;

/// A field of a register: a range of bits with one access.
class HarborField {
  final String name;

  /// Lowest bit of the field in its register.
  final int bit;
  final int width;

  /// Value after reset. For a live field this is the value the device gives
  /// after reset. A negative value is two's complement over [width] bits.
  final int reset;
  final String description;
  final HarborAccess access;
  final HarborFieldSource source;
  final HarborHook hook;
  final List<HarborFieldValue> values;

  const HarborField(
    this.name, {
    required this.bit,
    this.width = 1,
    this.reset = 0,
    required this.description,
    this.access = HarborAccess.rw,
    this.source = HarborFieldSource.storage,
    this.hook = HarborHook.none,
    this.values = const [],
  });

  int get msb => bit + width - 1;

  bool get hasStorage => source != HarborFieldSource.live;

  BigInt get mask => _ones(width) << bit;

  BigInt get resetBits => BigInt.from(reset).toUnsigned(width) << bit;

  /// The SVD readAction of the field, or null when a read has no side effect.
  String? get svdReadAction => hook.onRead
      ? 'modify'
      : switch (access) {
          HarborAccess.rc => 'clear',
          HarborAccess.rs => 'set',
          _ => null,
        };
}

/// A register, or an array of [count] registers [stride] bytes apart.
class HarborRegister {
  final String name;

  /// Byte offset of element 0 in the device window.
  final int offset;
  final String description;
  final List<HarborField> fields;

  /// Width in bits: 8, 16, 32 or 64. Null takes the word width of the map.
  final int? width;
  final int count;
  final int stride;

  /// The bank the register is in. Null puts it in every bank.
  final String? bank;

  const HarborRegister(
    this.name, {
    required this.offset,
    required this.description,
    required this.fields,
    this.width,
    this.count = 1,
    this.stride = 0,
    this.bank,
  });

  int offsetOf(int index) => offset + index * stride;

  bool get readable => fields.any((f) => f.access.readable);
  bool get writable => fields.any((f) => f.access.writable);
  bool get readHook => fields.any((f) => f.hook.onRead);
  bool get writeHook => fields.any((f) => f.hook.onWrite);
}

/// A bank: a set of registers that one field of another register selects.
class HarborRegisterBank {
  final String name;

  /// Path of the select field, for example 'LCR.DLAB'.
  final String select;

  /// Select value that makes this bank visible.
  final int value;
  final String description;

  const HarborRegisterBank(
    this.name, {
    required this.select,
    required this.value,
    required this.description,
  });
}

/// A range of the window that the device serves itself, such as a buffer.
class HarborRegisterWindow {
  final String name;
  final int offset;
  final int size;
  final String description;
  final HarborAccess access;

  const HarborRegisterWindow(
    this.name, {
    required this.offset,
    required this.size,
    required this.description,
    this.access = HarborAccess.rw,
  });
}

/// One problem that [HarborRegisterMap.check] found.
class HarborRegisterIssue {
  final String map;
  final String? register;
  final String? field;
  final String message;

  const HarborRegisterIssue(
    this.map,
    this.message, {
    this.register,
    this.field,
  });

  @override
  String toString() =>
      '${[map, if (register != null) register, if (field != null) field].join('.')}: $message';
}

final _mapName = RegExp(r'^[a-z][a-z0-9_]*$');
final _upperName = RegExp(r'^[A-Z][A-Z0-9_]*$');
final _path = RegExp(r'^([A-Z][A-Z0-9_]*)(?:\[(\d+)\])?\.([A-Z][A-Z0-9_]*)$');

/// The registers of one device window.
class HarborRegisterMap {
  /// Lowercase name, used in signal names.
  final String name;
  final String description;

  /// Window size in bytes, a power of two.
  final int size;

  /// Default register width in bits: 32 or 64.
  final int wordWidth;
  final List<HarborRegister> registers;
  final List<HarborRegisterBank> banks;
  final List<HarborRegisterWindow> windows;

  /// A write whose byte lanes reach more than one register changes nothing
  /// and ends with a bus error. The bus port needs an error output.
  final bool splitWriteError;

  const HarborRegisterMap({
    required this.name,
    required this.description,
    required this.size,
    this.wordWidth = 32,
    required this.registers,
    this.banks = const [],
    this.windows = const [],
    this.splitWriteError = false,
  });

  int widthOf(HarborRegister r) => r.width ?? wordWidth;

  int bytesOf(HarborRegister r) => widthOf(r) ~/ 8;

  String keyOf(HarborRegister r, int index) =>
      r.count > 1 ? '${r.name}[$index]' : r.name;

  int get span {
    var end = 0;
    for (final r in registers) {
      final e = r.offsetOf(r.count - 1) + bytesOf(r);
      if (e > end) end = e;
    }
    for (final w in windows) {
      if (w.offset + w.size > end) end = w.offset + w.size;
    }
    return end;
  }

  HarborRegister register(String name) =>
      registers.where((r) => r.name == name).firstOrNull ??
      (throw ArgumentError.value(
        name,
        'register',
        'is not in map ${this.name}',
      ));

  HarborRegisterBank bank(String name) =>
      banks.where((b) => b.name == name).firstOrNull ??
      (throw ArgumentError.value(name, 'bank', 'is not in map ${this.name}'));

  HarborRegisterWindow window(String name) =>
      windows.where((w) => w.name == name).firstOrNull ??
      (throw ArgumentError.value(name, 'window', 'is not in map ${this.name}'));

  ({HarborRegister register, HarborField field, int index}) resolve(
    String path,
  ) {
    final m = _path.firstMatch(path);
    if (m == null) {
      throw ArgumentError.value(
        path,
        'path',
        'is not REG.FIELD or REG[i].FIELD',
      );
    }
    final r = register(m[1]!);
    final index = m[2] == null ? 0 : int.parse(m[2]!);
    if (index >= r.count) {
      throw ArgumentError.value(
        path,
        'path',
        'index is past ${r.count} elements',
      );
    }
    final f =
        r.fields.where((f) => f.name == m[3]).firstOrNull ??
        (throw ArgumentError.value(
          path,
          'path',
          'names no field of ${r.name}',
        ));
    return (register: r, field: f, index: index);
  }

  BigInt resetOf(HarborRegister r) =>
      r.fields.fold(BigInt.zero, (v, f) => v | f.resetBits);

  BigInt maskOf(HarborRegister r, bool Function(HarborField f) test) =>
      r.fields.where(test).fold(BigInt.zero, (v, f) => v | f.mask);

  /// Builds the decode of this map behind [port]. [clk] and [reset] are the
  /// device clock and reset. [hwSet] and [hwClear] give, by field path, bits
  /// that the hardware sets or clears in a storage or hooked field.
  HarborRegisterBlock build(
    BusSlavePort port,
    Logic clk,
    Logic reset, {
    Map<String, Logic> hwSet = const {},
    Map<String, Logic> hwClear = const {},
  }) => HarborRegisterBlock.build(
    this,
    port,
    clk,
    reset,
    hwSet: hwSet,
    hwClear: hwClear,
  );

  List<HarborRegisterIssue> check() {
    final out = <HarborRegisterIssue>[];
    void add(String msg, {String? reg, String? field}) =>
        out.add(HarborRegisterIssue(name, msg, register: reg, field: field));
    String hex(int v) =>
        v < 0 ? '-0x${(-v).toRadixString(16)}' : '0x${v.toRadixString(16)}';

    if (!_mapName.hasMatch(name)) add('name is not [a-z][a-z0-9_]*');
    if (description.trim().isEmpty) add('empty description');
    if (size <= 0 || size & (size - 1) != 0)
      add('size ${hex(size)} is not a power of two');
    if (wordWidth != 32 && wordWidth != 64)
      add('word width $wordWidth is not 32 or 64');

    final regNames = <String>{};
    for (final r in registers) {
      if (!_upperName.hasMatch(r.name))
        add('name is not [A-Z][A-Z0-9_]*', reg: r.name);
      if (!regNames.add(r.name)) add('name is used twice', reg: r.name);
      if (r.description.trim().isEmpty) add('empty description', reg: r.name);
      final w = widthOf(r);
      if (![8, 16, 32, 64].contains(w))
        add('width $w is not 8, 16, 32 or 64', reg: r.name);
      final bytes = w ~/ 8;
      if (bytes > 0 && r.offset % bytes != 0) {
        add(
          'offset ${hex(r.offset)} is not aligned to its $bytes bytes',
          reg: r.name,
        );
      }
      if (r.count < 1) add('count ${r.count} is less than 1', reg: r.name);
      if (r.count > 1 &&
          bytes > 0 &&
          (r.stride < bytes || r.stride % bytes != 0)) {
        add('stride ${hex(r.stride)} does not hold $bytes bytes', reg: r.name);
      }
      final end = r.offsetOf(r.count - 1) + bytes;
      if (end > size)
        add(
          'ends at ${hex(end)}, past the device size ${hex(size)}',
          reg: r.name,
        );
      if (r.bank != null && !banks.any((b) => b.name == r.bank)) {
        add('bank ${r.bank} does not exist', reg: r.name);
      }
      if (r.fields.isEmpty) add('has no fields', reg: r.name);
      final fieldNames = <String>{};
      for (final (i, f) in r.fields.indexed) {
        void fadd(String msg) => add(msg, reg: r.name, field: f.name);
        if (!_upperName.hasMatch(f.name)) fadd('name is not [A-Z][A-Z0-9_]*');
        if (!fieldNames.add(f.name)) fadd('name is used twice');
        if (f.description.trim().isEmpty) fadd('empty description');
        final shaped = f.width >= 1 && f.bit >= 0;
        if (!shaped) {
          fadd(
            f.width < 1
                ? 'width ${f.width} is less than 1'
                : 'bit ${f.bit} is negative',
          );
        } else if (f.msb >= w) {
          fadd('bits ${f.msb}:${f.bit} are outside the $w-bit register');
        }
        final reset = BigInt.from(f.reset);
        if (shaped &&
            (reset < -(BigInt.one << (f.width - 1)) ||
                reset >= BigInt.one << f.width)) {
          fadd('reset ${hex(f.reset)} does not fit in ${f.width} bits');
        }
        for (final g in r.fields.take(i)) {
          if (shaped && f.bit <= g.msb && g.bit <= f.msb)
            fadd('overlaps field ${g.name}');
        }
        switch (f.source) {
          case HarborFieldSource.live:
            if (f.access.writable && !f.hook.onWrite) {
              fadd('live field with write access needs a write hook');
            }
            if ((f.access == HarborAccess.rc || f.access == HarborAccess.rs) &&
                !f.hook.onRead) {
              fadd('live field with a read side effect needs a read hook');
            }
          case HarborFieldSource.hooked:
            if (f.hook == HarborHook.none) fadd('hooked field has no hook');
          case HarborFieldSource.storage:
            if (f.hook != HarborHook.none)
              fadd('storage field has a hook, use the hooked source');
        }
        final valueNames = <String>{};
        for (final v in f.values) {
          if (!valueNames.add(v.name)) fadd('value ${v.name} is used twice');
          if (v.description.trim().isEmpty)
            fadd('value ${v.name} has an empty description');
          if (shaped &&
              (v.value < 0 || BigInt.from(v.value) > _ones(f.width))) {
            fadd('value ${v.name} does not fit in ${f.width} bits');
          }
        }
      }
    }

    // Byte ranges of every element, to find two registers on one byte. A
    // register with only readable fields and one with only writable fields
    // may share bytes, as RBR and THR do.
    final ranges = <(int, int, HarborRegister)>[
      for (final r in registers)
        for (var i = 0; i < r.count; i++)
          (r.offsetOf(i), r.offsetOf(i) + bytesOf(r), r),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    final reported = <String>{};
    for (var i = 0; i < ranges.length; i++) {
      for (
        var j = i + 1;
        j < ranges.length && ranges[j].$1 < ranges[i].$2;
        j++
      ) {
        final a = ranges[i].$3;
        final b = ranges[j].$3;
        if (identical(a, b)) continue;
        final sameBank = a.bank == null || b.bank == null || a.bank == b.bank;
        final pair =
            (!a.writable && !b.readable) || (!a.readable && !b.writable);
        final second = registers.indexOf(a) < registers.indexOf(b) ? b : a;
        final first = identical(second, a) ? b : a;
        if (sameBank && !pair && reported.add('${first.name}/${second.name}')) {
          add('shares bytes with ${first.name} in one bank', reg: second.name);
        }
      }
    }

    final bankNames = <String>{};
    for (final b in banks) {
      if (!_upperName.hasMatch(b.name))
        add('name is not [A-Z][A-Z0-9_]*', reg: b.name);
      if (!bankNames.add(b.name)) add('name is used twice', reg: b.name);
      if (b.description.trim().isEmpty) add('empty description', reg: b.name);
      try {
        final s = resolve(b.select);
        if (s.register.bank != null)
          add('select ${b.select} is in a bank', reg: b.name);
        if (s.register.count > 1)
          add('select ${b.select} is in an array', reg: b.name);
        if (b.value < 0 || BigInt.from(b.value) > _ones(s.field.width)) {
          add('value ${b.value} does not fit the select field', reg: b.name);
        }
      } on ArgumentError {
        final m = _path.firstMatch(b.select);
        final r = m == null
            ? null
            : registers.where((r) => r.name == m[1]).firstOrNull;
        if (r != null && m![2] != null && int.parse(m[2]!) >= r.count) {
          add('index ${m[2]} is out of range for ${r.name}', reg: b.name);
        } else {
          add('select ${b.select} names no field', reg: b.name);
        }
      }
    }

    final windowNames = <String>{};
    for (final w in windows) {
      if (!_upperName.hasMatch(w.name))
        add('name is not [A-Z][A-Z0-9_]*', reg: w.name);
      if (w.description.trim().isEmpty) add('empty description', reg: w.name);
      if (!windowNames.add(w.name)) add('name is used twice', reg: w.name);
      if (regNames.contains(w.name)) {
        add('name is also a register name', reg: w.name);
      }
      for (final o in windows) {
        if (windows.indexOf(o) < windows.indexOf(w) &&
            o.offset < w.offset + w.size &&
            w.offset < o.offset + o.size) {
          add('overlaps window ${o.name}', reg: w.name);
        }
      }
      if (w.offset + w.size > size) {
        add(
          'ends at ${hex(w.offset + w.size)}, past the device size ${hex(size)}',
          reg: w.name,
        );
      }
      for (final (start, end, r) in ranges) {
        if (start < w.offset + w.size &&
            w.offset < end &&
            reported.add('${w.name}/${r.name}')) {
          add('overlaps register ${r.name}', reg: w.name);
        }
      }
    }
    return out;
  }
}
