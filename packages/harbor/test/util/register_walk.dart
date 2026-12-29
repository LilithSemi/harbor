import 'dart:async';
import 'dart:math' as math;

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'reg_bus.dart';

typedef _Elem = ({HarborRegister reg, int index, int offset, String key});

BigInt _ones(int bits) => (BigInt.one << bits) - BigInt.one;

String _hex(BigInt v) => '0x${v.toRadixString(16)}';

/// Walks the registers of a map over a [RegBus] and compares the device with
/// the map: reset values, storage access, byte lanes and unused words. It
/// records the clocks of each access, so a test can compare the latency of
/// two builds of one device.
///
/// The walk does not cover w1c, rc and rs fields or hooked side effects.
/// Each block task covers them with its own test.
class RegisterWalk {
  final HarborRegisterMap map;
  final RegBus bus;
  final Logic clk;
  final Map<String, int> liveReset;
  final Set<String> skip;
  final int holeLimit;
  final bool lanes;

  /// Clocks of each read and write access, by register key. Accesses to
  /// unused words use the key `hole`.
  final Map<String, Set<int>> readLatencies = {};
  final Map<String, Set<int>> writeLatencies = {};

  /// The err flag of each read and write access, by register key.
  final Map<String, Set<bool>> readErrors = {};
  final Map<String, Set<bool>> writeErrors = {};
  int _cycles = 0;
  String? _bank;

  RegisterWalk(
    this.map,
    this.bus, {
    required this.clk,
    this.liveReset = const {},
    this.skip = const {},
    this.holeLimit = 256,
    this.lanes = true,
  }) {
    clk.posedge.listen((_) => _cycles++);
  }

  int get _bytes => bus.dataWidth ~/ 8;

  List<_Elem> get _elems => [
    for (final r in map.registers)
      if (!skip.contains(r.name))
        for (var i = 0; i < r.count; i++)
          (reg: r, index: i, offset: r.offsetOf(i), key: map.keyOf(r, i)),
  ];

  _Elem _elem(String register, int index) {
    final r = map.register(register);
    return (
      reg: r,
      index: index,
      offset: r.offsetOf(index),
      key: map.keyOf(r, index),
    );
  }

  Future<void> start(
    Logic reset, {
    int cycles = 2,
    int maxSimTime = 50000000,
  }) async {
    reset.inject(1);
    bus.idle();
    Simulator.setMaxSimTime(maxSimTime);
    unawaited(Simulator.run());
    for (var i = 0; i < cycles; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    await clk.nextPosedge;
    for (final b in map.banks) {
      final s = map.resolve(b.select);
      if (s.field.reset == b.value) _bank = b.name;
    }
  }

  // The bus words of register bytes [o, o + n): word address, first lane,
  // first register byte and byte count.
  List<(int, int, int, int)> _chunks(int o, int n) {
    final out = <(int, int, int, int)>[];
    var k = 0;
    while (k < n) {
      final a = o + k;
      final lane = a % _bytes;
      final count = math.min(n - k, _bytes - lane);
      out.add((a - lane, lane, k, count));
      k += count;
    }
    return out;
  }

  Future<void> _selectBank(String? bank) async {
    if (bank == null || bank == _bank) return;
    final b = map.bank(bank);
    final s = map.resolve(b.select);
    final se = _elem(s.register.name, 0);
    final cur = await _readElem(se);
    var bytes = 0;
    for (var k = s.field.bit ~/ 8; k <= s.field.msb ~/ 8; k++) {
      bytes |= 1 << k;
    }
    await _writeElem(
      se,
      (cur & ~s.field.mask) | (BigInt.from(b.value) << s.field.bit),
      byteMask: bytes,
    );
  }

  Future<BigInt> _readElem(_Elem e) async {
    await _selectBank(e.reg.bank);
    var v = BigInt.zero;
    for (final (word, lane, k, n) in _chunks(e.offset, map.bytesOf(e.reg))) {
      if (!clk.value.toBool()) await clk.nextPosedge;
      final t = _cycles;
      final r = await bus.accessWide(
        word,
        sel: ((1 << n) - 1) << lane,
        write: false,
      );
      readLatencies.putIfAbsent(e.key, () => {}).add(_cycles - t);
      readErrors.putIfAbsent(e.key, () => {}).add(r.err);
      if (r.data < BigInt.zero) fail('${e.key}: the read gives X');
      v |= ((r.data >> (lane * 8)) & _ones(n * 8)) << (k * 8);
    }
    return v;
  }

  Future<void> _writeElem(_Elem e, BigInt value, {int? byteMask}) async {
    await _selectBank(e.reg.bank);
    final all = (1 << map.bytesOf(e.reg)) - 1;
    final mask = byteMask ?? all;
    for (final (word, lane, k, n) in _chunks(e.offset, map.bytesOf(e.reg))) {
      final m = (mask >> k) & ((1 << n) - 1);
      if (m == 0) continue;
      if (!clk.value.toBool()) await clk.nextPosedge;
      final t = _cycles;
      final r = await bus.accessWide(
        word,
        data: ((value >> (k * 8)) & _ones(n * 8)) << (lane * 8),
        sel: m << lane,
        write: true,
      );
      writeLatencies.putIfAbsent(e.key, () => {}).add(_cycles - t);
      writeErrors.putIfAbsent(e.key, () => {}).add(r.err);
    }
    for (final b in map.banks) {
      final s = map.resolve(b.select);
      if (!identical(s.register, e.reg)) continue;
      if ((mask >> (s.field.bit ~/ 8)) & 1 == 0) continue;
      final v = ((value >> s.field.bit) & _ones(s.field.width)).toInt();
      _bank = map.banks
          .where((x) => x.select == b.select && x.value == v)
          .firstOrNull
          ?.name;
      break;
    }
  }

  Future<BigInt> read(String register, {int index = 0}) =>
      _readElem(_elem(register, index));

  Future<void> write(
    String register,
    BigInt value, {
    int index = 0,
    int? byteMask,
  }) => _writeElem(_elem(register, index), value, byteMask: byteMask);

  Future<void> checkReset() async {
    for (final e in _elems.where((e) => e.reg.readable)) {
      var want = BigInt.zero;
      var care = _ones(map.widthOf(e.reg));
      for (final f in e.reg.fields.where((f) => f.access.readable)) {
        if (f.source == HarborFieldSource.live) {
          final v = liveReset['${e.key}.${f.name}'];
          if (v == null) {
            care &= ~f.mask;
            continue;
          }
          want |= BigInt.from(v).toUnsigned(f.width) << f.bit;
        } else {
          want |= f.resetBits;
        }
      }
      // A read of a banked register can change a bank select, so put the
      // select back to its reset bank first.
      for (final b in map.banks) {
        final s = map.resolve(b.select);
        if (identical(s.register, e.reg) && s.field.reset == b.value) {
          await _selectBank(b.name);
        }
      }
      final got = await _readElem(e);
      expect(
        _hex(got & care),
        _hex(want & care),
        reason: '${e.key} after reset',
      );
    }
  }

  bool _plain(HarborField f) => f.hasStorage && f.access == HarborAccess.rw;

  bool _held(HarborField f) => f.hasStorage && f.access == HarborAccess.ro;

  // A value with byte k equal to seed + k.
  BigInt _distinct(int width, int seed, {bool invert = false}) {
    var v = BigInt.zero;
    for (var k = 0; k < width ~/ 8; k++) {
      v |= BigInt.from((seed + k) & 0xff) << (8 * k);
    }
    return invert ? v ^ _ones(width) : v;
  }

  Future<void> checkAccess() async {
    for (final e in _elems) {
      final width = map.widthOf(e.reg);
      final ones = _ones(width);
      final rw = map.maskOf(e.reg, _plain);
      final held = map.maskOf(e.reg, _held);
      final zero =
          (ones & ~map.maskOf(e.reg, (f) => true)) |
          map.maskOf(e.reg, (f) => f.access == HarborAccess.wo);
      if (!e.reg.readable) {
        for (final p in [ones, _distinct(width, 1)]) {
          await _writeElem(e, p);
          expect(
            _hex(await _readElem(e)),
            '0x0',
            reason: '${e.key} reads after a write of ${_hex(p)}',
          );
        }
        continue;
      }
      final before = await _readElem(e);
      final alt = BigInt.parse(List.filled(width ~/ 8, '55').join(), radix: 16);
      for (final p in [
        ones,
        BigInt.zero,
        alt,
        ones ^ alt,
        _distinct(width, 1),
        _distinct(width, 1, invert: true),
      ]) {
        await _writeElem(e, p);
        final got = await _readElem(e);
        final why = '${e.key} after a write of ${_hex(p)}';
        expect(_hex(got & rw), _hex(p & rw), reason: why);
        expect(_hex(got & zero), '0x0', reason: '$why, reserved or wo bits');
        expect(_hex(got & held), _hex(before & held), reason: '$why, ro bits');
      }
      if (rw == BigInt.zero) continue;
      for (var k = 0; lanes && k < width ~/ 8; k++) {
        await _writeElem(e, ones);
        await _writeElem(e, BigInt.zero, byteMask: 1 << k);
        final want = rw & ~(BigInt.from(0xff) << (8 * k));
        expect(
          _hex(await _readElem(e) & rw),
          _hex(want),
          reason: '${e.key} byte $k written alone',
        );
      }
      await _writeElem(e, map.resetOf(e.reg) & rw);
    }
    for (final e in _elems) {
      for (final f in e.reg.fields.where(
        (f) => f.hasStorage && f.access.readable,
      )) {
        final BigInt want;
        switch (f.access) {
          case HarborAccess.w1s:
            await _writeElem(e, f.mask);
            expect(
              _hex(await _readElem(e) & f.mask),
              _hex(f.mask),
              reason: '${e.key}.${f.name} w1s',
            );
            await _writeElem(e, BigInt.zero);
            want = f.mask;
          case HarborAccess.ws:
            await _writeElem(e, BigInt.zero);
            want = f.mask;
          case HarborAccess.wc:
            await _writeElem(e, f.mask);
            want = BigInt.zero;
          default:
            continue;
        }
        expect(
          _hex(await _readElem(e) & f.mask),
          _hex(want),
          reason: '${e.key}.${f.name} ${f.access.name}',
        );
      }
    }
    await _checkAlias();
  }

  // Every rw register gets its own value, then all are read back.
  Future<void> _checkAlias() async {
    final stored = [
      for (final e in _elems)
        if (map.maskOf(e.reg, _plain) != BigInt.zero) e,
    ];
    final wrote = <BigInt>[];
    for (var j = 0; j < stored.length; j++) {
      final v = _distinct(map.widthOf(stored[j].reg), 1 + 11 * j);
      await _writeElem(stored[j], v);
      wrote.add(v);
    }
    for (var j = 0; j < stored.length; j++) {
      final e = stored[j];
      var cmp = map.maskOf(e.reg, _plain);
      for (final b in map.banks) {
        final s = map.resolve(b.select);
        if (identical(s.register, e.reg)) cmp &= ~s.field.mask;
      }
      expect(
        _hex(await _readElem(e) & cmp),
        _hex(wrote[j] & cmp),
        reason: '${e.key} after a write to every register',
      );
    }
  }

  Future<BigInt> _holeAccess(int w, {BigInt? data}) async {
    if (!clk.value.toBool()) await clk.nextPosedge;
    final t = _cycles;
    final r = await bus.accessWide(w, data: data, write: data != null);
    final lat = data == null ? readLatencies : writeLatencies;
    final err = data == null ? readErrors : writeErrors;
    lat.putIfAbsent('hole', () => {}).add(_cycles - t);
    err.putIfAbsent('hole', () => {}).add(r.err);
    return r.data;
  }

  Future<void> checkHoles() async {
    final used = <int>{
      for (final r in map.registers)
        for (var i = 0; i < r.count; i++)
          for (final (w, _, _, _) in _chunks(r.offsetOf(i), map.bytesOf(r))) w,
    };
    bool inWindow(int w) =>
        map.windows.any((x) => w + _bytes > x.offset && w < x.offset + x.size);
    final holes = <int>[];
    void hole(int w) {
      if (w >= 0 &&
          w < map.size &&
          !used.contains(w) &&
          !inWindow(w) &&
          !holes.contains(w)) {
        holes.add(w);
      }
    }

    for (final w in used) {
      hole(w - _bytes);
      hole(w + _bytes);
    }
    for (var w = 0; w < map.size && holes.length < holeLimit; w += _bytes) {
      hole(w);
    }
    final kept = [
      for (final e in _elems)
        if (e.reg.readable && map.maskOf(e.reg, _plain) != BigInt.zero)
          (e, map.maskOf(e.reg, _plain), await _readElem(e)),
    ];
    for (final data in [_ones(_bytes * 8), BigInt.zero]) {
      for (final w in holes.take(holeLimit)) {
        final got = await _holeAccess(w);
        expect(
          _hex(got),
          '0x0',
          reason: 'unused word 0x${w.toRadixString(16)}',
        );
        await _holeAccess(w, data: data);
      }
      for (final (e, rw, before) in kept) {
        expect(
          _hex(await _readElem(e) & rw),
          _hex(before & rw),
          reason: 'a write to an unused word changed ${e.key}',
        );
      }
    }
  }

  Future<void> run() async {
    await checkReset();
    await checkAccess();
    await checkHoles();
  }
}
