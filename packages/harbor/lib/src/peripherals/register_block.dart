import 'dart:math' as math;

import 'package:rohd/rohd.dart';

import '../bus/bus_slave_port.dart';
import 'register_map.dart';

typedef _Elem = ({HarborRegister reg, int index, int offset, String key});

/// The register decode of one device, built from its [HarborRegisterMap].
///
/// The block owns the address decode, the read mux, the storage flops, the
/// byte lane writes and the side effects of storage fields. It ends each
/// access one clock after the request, with the read data from a flop. A
/// write takes effect in the clock of its ack.
///
/// A register byte goes to the bus lane of its byte address. A register can
/// be narrower or wider than the bus. A storage byte changes only when its
/// lane is selected. A strobe fires only when a selected lane holds a field
/// bit of its register, so a side effect never reaches a second register.
/// The hardware set and clear of a field act first, and a bus write in the
/// same clock acts on their result.
class HarborRegisterBlock {
  final HarborRegisterMap map;
  final BusSlavePort port;

  late final Logic anyRead;
  late final Logic anyWrite;

  final Map<String, Logic> _q = {};
  final Map<String, Logic> _live = {};
  final Map<String, Logic> _value = {};
  final Map<String, Logic> _read = {};
  final Map<String, Logic> _readExact = {};
  final Map<String, Logic> _write = {};
  final Map<String, List<Logic>> _lanes = {};
  final Map<String, Logic> _raw = {};
  final Map<String, Logic> _winRead = {};
  final Map<String, Logic> _winWrite = {};
  final Map<String, Logic> _winData = {};

  HarborRegisterBlock._(this.map, this.port);

  factory HarborRegisterBlock.build(
    HarborRegisterMap map,
    BusSlavePort port,
    Logic clk,
    Logic reset, {
    Map<String, Logic> hwSet = const {},
    Map<String, Logic> hwClear = const {},
  }) {
    final issues = map.check();
    if (issues.isNotEmpty) {
      throw ArgumentError(
        'register map ${map.name} has issues:\n${issues.join('\n')}',
      );
    }
    if (map.splitWriteError && port.err == null) {
      throw ArgumentError(
        'register map ${map.name} needs a bus port with an error output',
      );
    }
    for (final e in [...hwSet.entries, ...hwClear.entries]) {
      final f = map.resolve(e.key).field;
      if (!f.hasStorage) {
        throw ArgumentError.value(e.key, 'hwSet', 'is a live field');
      }
      if (e.value.width != f.width) {
        throw ArgumentError.value(
          e.key,
          'hwSet',
          'is ${e.value.width} bits, the field has ${f.width}',
        );
      }
    }
    return HarborRegisterBlock._(map, port).._build(clk, reset, hwSet, hwClear);
  }

  String _sig(String s) =>
      '${map.name}_$s'.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_]'), '_');

  static String _fkey(String key, HarborField f) => '$key.${f.name}';

  static Logic _const(BigInt v, int width) =>
      Const(v.toUnsigned(width), width: width);

  void _build(
    Logic clk,
    Logic reset,
    Map<String, Logic> hwSet,
    Map<String, Logic> hwClear,
  ) {
    final bytes = port.dataIn.width ~/ 8;
    final off = port.windowAddr(map.size);
    final access = (port.stb & ~port.ack).named(_sig('access'));
    final rd = (access & ~port.we).named(_sig('rd'));
    final wr = (access & port.we).named(_sig('wr'));
    final hits = <int, Logic>{};
    Logic hit(int word) => hits.putIfAbsent(
      word,
      () => off
          .eq(Const(word, width: off.width))
          .named(_sig('hit_${word.toRadixString(16)}')),
    );

    final elems = <_Elem>[
      for (final r in map.registers)
        for (var i = 0; i < r.count; i++)
          (reg: r, index: i, offset: r.offsetOf(i), key: map.keyOf(r, i)),
    ];
    int wordOf(_Elem e, int k) => (e.offset + k) - (e.offset + k) % bytes;
    int laneOf(_Elem e, int k) => (e.offset + k) % bytes;

    // Flops and live inputs first, so a bank select can read them.
    for (final e in elems) {
      for (final f in e.reg.fields) {
        final k = _fkey(e.key, f);
        if (f.hasStorage) {
          _q[k] = Logic(name: _sig('${e.key}_${f.name}'), width: f.width);
        } else if (f.access.readable) {
          _live[k] = Logic(
            name: _sig('${e.key}_${f.name}_live'),
            width: f.width,
          );
        }
      }
    }
    Logic fieldValue(String k, HarborField f) =>
        _q[k] ?? _live[k] ?? Const(0, width: f.width);
    final bankOk = <String, Logic>{};
    for (final b in map.banks) {
      final s = map.resolve(b.select);
      final k = _fkey(map.keyOf(s.register, 0), s.field);
      bankOk[b.name] = fieldValue(
        k,
        s.field,
      ).eq(Const(b.value, width: s.field.width)).named(_sig('bank_${b.name}'));
    }
    Logic inBank(HarborRegister r) =>
        r.bank == null ? Const(1) : bankOk[r.bank]!;

    // Read value of each element, in register bit order.
    for (final e in elems) {
      final width = map.widthOf(e.reg);
      final parts = <Logic>[];
      var bit = 0;
      for (final f in [
        ...e.reg.fields,
      ]..sort((a, b) => a.bit.compareTo(b.bit))) {
        if (f.bit > bit) parts.add(Const(0, width: f.bit - bit));
        parts.add(
          f.access.readable
              ? fieldValue(_fkey(e.key, f), f)
              : Const(0, width: f.width),
        );
        bit = f.msb + 1;
      }
      if (bit < width) parts.add(Const(0, width: width - bit));
      _value[e.key] = parts.rconcat().named(_sig('${e.key}_value'));
    }

    // Bytes of an element that hold a field bit with [test].
    Set<int> fieldBytes(_Elem e, bool Function(HarborField f) test) => {
      for (final f in e.reg.fields.where(test))
        for (var k = f.bit ~/ 8; k <= f.msb ~/ 8; k++) k,
    };

    // The split error: two or more elements with selected lanes in one word.
    Logic split = Const(0);
    if (map.splitWriteError) {
      final byWord = <int, List<Logic>>{};
      for (final e in elems) {
        final perWord = <int, List<Logic>>{};
        for (var k = 0; k < map.bytesOf(e.reg); k++) {
          perWord
              .putIfAbsent(wordOf(e, k), () => [])
              .add(port.sel[laneOf(e, k)]);
        }
        perWord.forEach(
          (w, lanes) => byWord
              .putIfAbsent(w, () => [])
              .add(lanes.reduce((a, b) => a | b)),
        );
      }
      final terms = <Logic>[];
      byWord.forEach((w, picks) {
        for (var i = 0; i < picks.length; i++) {
          for (var j = i + 1; j < picks.length; j++) {
            terms.add(hit(w) & picks[i] & picks[j]);
          }
        }
      });
      if (terms.isNotEmpty)
        split = terms.reduce((a, b) => a | b).named(_sig('split'));
    }
    final wrOk = (wr & ~split).named(_sig('wr_ok'));

    for (final e in elems) {
      final n = map.bytesOf(e.reg);
      final ok = inBank(e.reg);
      final lanes = [
        for (var k = 0; k < n; k++)
          (wrOk & hit(wordOf(e, k)) & port.sel[laneOf(e, k)] & ok).named(
            _sig('${e.key}_wl$k'),
          ),
      ];
      _lanes[e.key] = lanes;
      _raw[e.key] = [
        for (var k = 0; k < n; k++)
          port.dataIn.getRange(laneOf(e, k) * 8, laneOf(e, k) * 8 + 8),
      ].rconcat().named(_sig('${e.key}_raw'));
      final rBytes = fieldBytes(e, (f) => f.access.readable);
      final wBytes = fieldBytes(e, (f) => f.access.writable);
      final words = {for (var k = 0; k < n; k++) wordOf(e, k)};
      Logic readIn(int w) => [
        for (final k in rBytes)
          if (wordOf(e, k) == w) port.sel[laneOf(e, k)],
        Const(0),
      ].reduce((a, b) => a | b);
      _read[e.key] = [
        for (final w in words) rd & hit(w) & ok & readIn(w),
      ].reduce((a, b) => a | b).named(_sig('${e.key}_rs'));
      _readExact[e.key] = [
        for (final w in words)
          rd &
              hit(w) &
              ok &
              port.sel.eq(
                Const(
                  [
                    for (var k = 0; k < n; k++)
                      if (wordOf(e, k) == w) 1 << laneOf(e, k),
                  ].fold(0, (a, b) => a | b),
                  width: bytes,
                ),
              ),
      ].reduce((a, b) => a | b).named(_sig('${e.key}_rx'));
      _write[e.key] = [
        for (final k in wBytes) lanes[k],
        Const(0),
      ].reduce((a, b) => a | b).named(_sig('${e.key}_ws'));
    }

    // Read mux: each word puts each readable element byte in its lane.
    final wordLanes = <int, List<Logic?>>{};
    for (final e in elems.where((e) => e.reg.readable)) {
      final v = _value[e.key]!;
      final ok = inBank(e.reg);
      for (var k = 0; k < map.bytesOf(e.reg); k++) {
        final lanes = wordLanes.putIfAbsent(
          wordOf(e, k),
          () => List.filled(bytes, null),
        );
        final b = mux(ok, v.getRange(k * 8, k * 8 + 8), Const(0, width: 8));
        final l = laneOf(e, k);
        lanes[l] = lanes[l] == null ? b : (lanes[l]! | b);
      }
    }
    final readTerms = <Logic>[
      for (final MapEntry(key: w, value: lanes) in wordLanes.entries)
        mux(
          hit(w),
          [for (final l in lanes) l ?? Const(0, width: 8)].rconcat(),
          Const(0, width: port.dataOut.width),
        ),
    ];
    for (final win in map.windows) {
      final end = win.offset + win.size;
      final above = off.gte(Const(win.offset, width: off.width));
      final inWin =
          (end >= map.size
                  ? above
                  : above & off.lt(Const(end, width: off.width)))
              .named(_sig('win_${win.name}'));
      _winRead[win.name] = (rd & inWin).named(_sig('win_${win.name}_rd'));
      _winWrite[win.name] = (wr & inWin).named(_sig('win_${win.name}_wr'));
      final data = Logic(
        name: _sig('win_${win.name}_data'),
        width: port.dataOut.width,
      );
      _winData[win.name] = data;
      if (win.access.readable) {
        readTerms.add(mux(inWin, data, Const(0, width: port.dataOut.width)));
      }
    }
    final readNext = readTerms.isEmpty
        ? Const(0, width: port.dataOut.width)
        : readTerms.reduce((a, b) => a | b).named(_sig('read_next'));
    final inSpan = port.inSpan(map.span, map.size);
    anyRead = (rd & inSpan).named(_sig('any_read'));
    anyWrite = (wr & inSpan).named(_sig('any_write'));

    // Next value of each flop.
    final resets = <Conditional>[];
    final nexts = <Conditional>[];
    for (final e in elems) {
      for (final f in e.reg.fields.where((f) => f.hasStorage)) {
        final k = _fkey(e.key, f);
        final q = _q[k]!;
        final path = e.reg.count > 1
            ? '${e.reg.name}[${e.index}].${f.name}'
            : '${e.reg.name}.${f.name}';
        var next = q;
        if (hwSet[path] case final s?) next = next | s;
        if (hwClear[path] case final c?) next = next & ~c;
        if (f.access == HarborAccess.rc) {
          next = mux(_read[e.key]!, Const(0, width: f.width), next);
        } else if (f.access == HarborAccess.rs) {
          next = mux(_read[e.key]!, Const(1, width: f.width, fill: true), next);
        }
        if (f.access.writable) {
          final raw = _raw[e.key]!;
          final chunks = <Logic>[];
          for (var lo = f.bit; lo <= f.msb; lo = (lo ~/ 8 + 1) * 8) {
            final hi = math.min(f.msb + 1, (lo ~/ 8 + 1) * 8);
            final cur = next.getRange(lo - f.bit, hi - f.bit);
            final d = raw.getRange(lo, hi);
            final w = hi - lo;
            final written = switch (f.access) {
              HarborAccess.w1c => cur & ~d,
              HarborAccess.w1s => cur | d,
              HarborAccess.wc => Const(0, width: w),
              HarborAccess.ws => Const(1, width: w, fill: true),
              _ => d,
            };
            chunks.add(mux(_lanes[e.key]![lo ~/ 8], written, cur));
          }
          next = chunks.rconcat();
        }
        resets.add(q < _const(BigInt.from(f.reset), f.width));
        nexts.add(q < next);
      }
    }

    final err = port.err;
    Sequential(clk, [
      If(
        reset,
        then: [
          port.ack < Const(0),
          port.dataOut < Const(0, width: port.dataOut.width),
          if (err != null) err < Const(0),
          ...resets,
        ],
        orElse: [
          port.ack < access,
          port.dataOut < mux(rd, readNext, Const(0, width: port.dataOut.width)),
          if (err != null) err < (wr & split),
          ...nexts,
        ],
      ),
    ]);
  }

  String _hookKey(String register, int index, bool read) {
    final r = map.register(register);
    if (read ? !r.readHook : !r.writeHook) {
      throw ArgumentError.value(
        register,
        'register',
        'has no ${read ? 'read' : 'write'} hook',
      );
    }
    return map.keyOf(r, index);
  }

  Logic field(String path, {int index = 0}) {
    final r = map.resolve(path);
    final q = _q[_fkey(map.keyOf(r.register, index), r.field)];
    if (q == null)
      throw ArgumentError.value(
        path,
        'path',
        'is not a storage or hooked field',
      );
    return q;
  }

  Logic live(String path, {int index = 0}) {
    final r = map.resolve(path);
    final l = _live[_fkey(map.keyOf(r.register, index), r.field)];
    if (l == null)
      throw ArgumentError.value(path, 'path', 'is not a readable live field');
    return l;
  }

  Logic readStrobe(String register, {int index = 0}) =>
      _read[_hookKey(register, index, true)]!;

  Logic readExact(String register, {int index = 0}) =>
      _readExact[_hookKey(register, index, true)]!;

  Logic writeStrobe(String register, {int index = 0}) =>
      _write[_hookKey(register, index, false)]!;

  Logic writeLane(String register, int byte, {int index = 0}) =>
      _lanes[_hookKey(register, index, false)]![byte];

  Logic writeRaw(String register, {int index = 0}) =>
      _raw[_hookKey(register, index, false)]!;

  Logic writeData(String register, {int index = 0, Logic? base}) {
    final key = _hookKey(register, index, false);
    final value = _value[key]!;
    final b = base == null ? value : base.zeroExtend(value.width);
    final raw = _raw[key]!;
    return [
      for (var k = 0; k < value.width ~/ 8; k++)
        mux(
          _lanes[key]![k],
          raw.getRange(k * 8, k * 8 + 8),
          b.getRange(k * 8, k * 8 + 8),
        ),
    ].rconcat();
  }

  Logic windowRead(String window) => _winRead[map.window(window).name]!;

  Logic windowWrite(String window) => _winWrite[map.window(window).name]!;

  Logic windowData(String window) => _winData[map.window(window).name]!;

  void checkDriven() {
    final open = [
      for (final e in _live.entries)
        if (e.value.srcConnection == null) e.key,
      for (final e in _winData.entries)
        if (e.value.srcConnection == null) 'window ${e.key}',
    ];
    if (open.isNotEmpty) {
      throw StateError(
        'register map ${map.name}: no driver for ${open.join(', ')}',
      );
    }
  }
}
