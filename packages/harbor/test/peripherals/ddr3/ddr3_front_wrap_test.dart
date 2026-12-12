import 'dart:async';

import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_waist_driver.dart';

const _arty = HarborDdrConfig.artyS7();

Burst _wrap(int addr, int beats, {int size = 2, bool write = false}) => Burst(
  id: 0,
  write: write,
  addr: addr,
  len: beats - 1,
  size: size,
  burst: 2,
  data: write ? [for (var i = 0; i < beats; i++) 0x1000 + i] : const [],
  strb: write ? List.filled(beats, (1 << (1 << size)) - 1) : const [],
);

/// The first error the simulation stops with after [b] is sent.
Future<Object> _refused(String name, Burst b) {
  final err = Completer<Object>();
  runZonedGuarded(
    () async {
      final r = await Ddr3CoreRun.start(
        Ddr3CoreSetup(name, config: _arty, rawWaist: true),
      );
      unawaited(r.drive([(0, b)]).catchError((_) {}));
    },
    (e, _) {
      if (!err.isCompleted) err.complete(e);
    },
  );
  return err.future.timeout(const Duration(minutes: 5));
}

/// AXI WRAP requests on a waist of the front.
void main() {
  tearDown(() async => endAndReset());

  test('a 4 beat WRAP is served from the wrap bound', () async {
    final r = await Ddr3CoreRun.start(
      const Ddr3CoreSetup('wrap4', config: _arty, rawWaist: true),
    );
    // Start at the third word of a 16 byte window: words 2, 3, 0, 1.
    await r.drive([
      (0, _wrap(0x108, 4, write: true)),
      (0, _wrap(0x108, 4)),
      (0, _wrap(0x100, 4)),
    ]);
    await r.finish();
    expect(r.errors, isEmpty);
    final reads = r.req[0].readResp;
    expect(reads, hasLength(2));
    // The write put 0x1000 to 0x1003 at 0x108, 0x10c, 0x100, 0x104.
    expect([for (final b in reads[0]) b.$2], [0x1000, 0x1001, 0x1002, 0x1003]);
    expect([for (final b in reads[1]) b.$2], [0x1002, 0x1003, 0x1000, 0x1001]);
  });

  for (final beats in [3, 6]) {
    test('a $beats beat WRAP stops the simulation', () async {
      final e = await _refused('wrap$beats', _wrap(0x100, beats));
      expect('$e', contains('length $beats beats'));
    });
  }

  test('a WRAP beat above the bus stops the simulation', () async {
    final e = await _refused('wrapwide', _wrap(0x100, 4, size: 3));
    expect('$e', contains('above the bus'));
  });
}
