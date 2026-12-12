import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _cfg = HarborMemoryWaistConfig(addressWidth: 16, dataWidth: 64);
const _check = Ddr3ReadCheckConfig(bytes: 256, passes: 3);

/// Runs the check on a memory that flips the bits of [flip] (pass, word
/// index) in a read, and returns the check. [strbLog] gets the strobe of
/// each write beat. With [dropHigh], the second write of a burst keeps the
/// old value of the bits of DQ 4 to 7, as a memory that fails to take the
/// data of a masked write would.
Future<Ddr3ReadCheck> _run(
  BigInt Function(int pass, int word) flip, {
  Ddr3ReadCheckConfig check = _check,
  List<int>? strbLog,
  bool dropHigh = false,
  HarborMemoryWaistConfig cfg = _cfg,
}) async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic();
  final start = Logic();
  final w = HarborMemoryWaist(cfg);
  final wb = cfg.dataWidth ~/ 8;
  final chk = Ddr3ReadCheck(
    clk,
    reset,
    start: start,
    waist: w,
    dqWidth: 16,
    config: check,
  );
  await chk.build();
  final mem = <int, BigInt>{};
  // Responder state: 0 idle, 1 write data, 2 write response, 3 read data.
  var state = 0;
  var addr = 0;
  var beat = 0;
  var len = 0;
  var reads = 0;
  var writes = 0;
  var second = false;
  final reqsPerPass = 256 ~/ 16;
  void drive() {
    w.reqReady.inject(state == 0 ? 1 : 0);
    w.wdataReady.inject(state == 1 ? 1 : 0);
    w.wrespValid.inject(state == 2 ? 1 : 0);
    w.wrespErr.inject(0);
    w.wrespId.inject(0);
    w.wrespExOkay.inject(0);
    final a = addr + beat * wb;
    final pass = (reads - 1) ~/ reqsPerPass;
    w.rdataValid.inject(state == 3 ? 1 : 0);
    w.rdataData.inject(
      state == 3 ? (mem[a] ?? BigInt.zero) ^ flip(pass, a ~/ wb) : 0,
    );
    w.rdataLast.inject(state == 3 && beat == len ? 1 : 0);
    w.rdataErr.inject(0);
    w.rdataId.inject(0);
    w.rdataExOkay.inject(0);
  }

  bool high(Logic l) => l.value == LogicValue.one;
  // Each falling edge applies the transfer of the last rising edge, then
  // drives the inputs and finds the transfer of the next one.
  void Function()? pending;
  void Function()? find() {
    if (state == 0 && high(w.reqValid)) {
      final a = w.reqAddr.value.toInt();
      final n = w.reqLen.value.toInt();
      final wr = high(w.reqWrite);
      return () {
        addr = a;
        len = n;
        beat = 0;
        state = wr ? 1 : 3;
        if (wr) {
          writes++;
          second = writes.isEven;
        }
        if (!wr) reads++;
      };
    }
    if (state == 1 && high(w.wdataValid)) {
      final d = w.wdataData.value.toBigInt();
      final strb = w.wdataStrb.value.toInt();
      return () {
        strbLog?.add(strb);
        final old = mem[addr + beat * wb] ?? BigInt.zero;
        var keep = BigInt.zero;
        for (var i = 0; i < wb; i++) {
          if (strb >> i & 1 == 0) keep |= BigInt.from(0xFF) << (8 * i);
        }
        if (dropHigh && second) {
          for (var i = 0; i < cfg.dataWidth; i++) {
            if (i % 16 >= 4 && i % 16 < 8) keep |= BigInt.one << i;
          }
        }
        mem[addr + beat * wb] =
            (old & keep) |
            (d & ~keep & ((BigInt.one << cfg.dataWidth) - BigInt.one));
        if (beat == len) {
          state = 2;
        } else {
          beat++;
        }
      };
    }
    if (state == 2 && high(w.wrespReady)) return () => state = 0;
    if (state == 3 && high(w.rdataReady)) {
      return () {
        if (beat == len) {
          state = 0;
        } else {
          beat++;
        }
      };
    }
    return null;
  }

  clk.negedge.listen((_) {
    pending?.call();
    drive();
    pending = find();
  });
  reset.inject(1);
  start.inject(0);
  drive();
  Simulator.setMaxSimTime(200000);
  unawaited(Simulator.run());
  await clk.nextPosedge;
  await clk.nextPosedge;
  reset.inject(0);
  start.inject(1);
  while (chk.output('rdchk_done').value != LogicValue.one) {
    await clk.nextPosedge;
  }
  await Simulator.endSimulation();
  return chk;
}

int _dq(Ddr3ReadCheck c, String n, int d) =>
    (c.output(n).value.toBigInt() >> (16 * d) & BigInt.from(0xFFFF)).toInt();

void main() {
  tearDown(Simulator.reset);

  test('clean memory counts no wrong bit', () async {
    final c = await _run((_, _) => BigInt.zero);
    for (final n in ['rdchk_total', 'rdchk_min', 'rdchk_max']) {
      expect(c.output(n).value.toBigInt(), BigInt.zero, reason: n);
    }
    expect(c.output('rdchk_bus_err').value.toInt(), 0);
  });

  test('a bit wrong in every pass gives min equal to max', () async {
    // Word 3, bit 21: DQ 5.
    final c = await _run((_, w) => w == 3 ? BigInt.one << 21 : BigInt.zero);
    expect(_dq(c, 'rdchk_min', 5), 1);
    expect(_dq(c, 'rdchk_max', 5), 1);
    expect(_dq(c, 'rdchk_total', 5), _check.passes);
    expect(_dq(c, 'rdchk_total', 4), 0);
  });

  test('a bit wrong in one pass gives min below max', () async {
    final c = await _run(
      (p, w) => p == 1 && w == 7 ? BigInt.one << 4 : BigInt.zero,
    );
    expect(_dq(c, 'rdchk_min', 4), 0);
    expect(_dq(c, 'rdchk_max', 4), 1);
    expect(_dq(c, 'rdchk_total', 4), 1);
  });
  const masked = Ddr3ReadCheckConfig(bytes: 256, passes: 3, maskedWrites: true);

  const w128 = HarborMemoryWaistConfig(addressWidth: 16, dataWidth: 128);

  test('masked writes on a correct memory count no wrong bit', () async {
    for (final cfg in [_cfg, w128]) {
      final c = await _run((_, _) => BigInt.zero, check: masked, cfg: cfg);
      for (final n in ['rdchk_total', 'rdchk_min', 'rdchk_max']) {
        expect(c.output(n).value.toBigInt(), BigInt.zero, reason: n);
      }
      expect(c.output('rdchk_bus_err').value.toInt(), 0);
      expect(c.definitionName, endsWith('_m'));
      await Simulator.reset();
    }
  });

  test('a dropped second write shows on DQ 4 to 7 only', () async {
    for (final cfg in [_cfg, w128]) {
      final c = await _run(
        (_, _) => BigInt.zero,
        check: masked,
        dropHigh: true,
        cfg: cfg,
      );
      for (var d = 0; d < 16; d++) {
        final lo = _dq(c, 'rdchk_min', d);
        expect(lo, _dq(c, 'rdchk_max', d), reason: 'DQ $d');
        if (d >= 4 && d < 8) {
          expect(lo, greaterThan(0), reason: 'DQ $d');
        } else {
          expect(lo, 0, reason: 'DQ $d');
          expect(_dq(c, 'rdchk_total', d), 0, reason: 'DQ $d');
        }
      }
      await Simulator.reset();
    }
  });

  test('the write strobes are the halves of the burst', () async {
    final log = <int>[];
    await _run((_, _) => BigInt.zero, check: masked, strbLog: log);
    // 16 bursts of 2 words: word 0 only, then word 1 only.
    expect(log, [
      for (var r = 0; r < 16; r++) ...[0xFF, 0x00, 0x00, 0xFF],
    ]);
    await Simulator.reset();
    final wide = <int>[];
    await _run((_, _) => BigInt.zero, check: masked, strbLog: wide, cfg: w128);
    expect(wide, [
      for (var r = 0; r < 16; r++) ...[0x00FF, 0xFF00],
    ]);
    await Simulator.reset();
    final plain = <int>[];
    await _run((_, _) => BigInt.zero, strbLog: plain);
    expect(plain, everyElement(0xFF));
    expect(plain.length, 32);
  });

  test('a burst half that is not whole bytes is refused', () {
    expect(
      () => Ddr3ReadCheck(
        Logic(),
        Logic(),
        start: Logic(),
        waist: HarborMemoryWaist(
          const HarborMemoryWaistConfig(addressWidth: 16, dataWidth: 8),
        ),
        dqWidth: 1,
        config: const Ddr3ReadCheckConfig(
          bytes: 256,
          passes: 1,
          maskedWrites: true,
        ),
      ),
      throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'dqWidth')),
    );
  });

  test('the board size has wide enough counters', () async {
    final chk = Ddr3ReadCheck(
      Logic(),
      Logic(),
      start: Logic(),
      waist: HarborMemoryWaist(
        const HarborMemoryWaistConfig(addressWidth: 28, dataWidth: 64),
      ),
      dqWidth: 16,
      config: const Ddr3ReadCheckConfig(
        bytes: 2097152,
        passes: 4,
        maskedWrites: true,
      ),
    );
    await chk.build();
    final sv = SynthBuilder(
      chk,
      SystemVerilogSynthesizer(),
    ).getSynthFileContents().map((f) => f.contents).join();
    // 131072 bursts need 17 bits, 262144 words need 18.
    expect(sv, contains('logic [16:0] chk_req'));
    expect(sv, contains('logic [17:0] chk_word'));
  });

  BigInt flips(int pass, int w) => switch (w) {
    3 => BigInt.one << 21,
    9 => BigInt.from(3),
    _ => BigInt.zero,
  };

  test('blocks count the wrong bits of the first pass only', () async {
    const c4 = Ddr3ReadCheckConfig(bytes: 256, passes: 3, blocks: 4);
    final c = await _run(flips, check: c4);
    // 8 words in a block: word 3 is in block 0 and word 9 in block 1.
    final blk = c.output('rdchk_block').value.toBigInt();
    expect(
      [
        for (var b = 0; b < 4; b++)
          (blk >> (16 * b) & BigInt.from(0xFFFF)).toInt(),
      ],
      [1, 2, 0, 0],
    );
    expect(c.output('rdchk_block').width, 64);
    expect(c4.tag, endsWith('_b4'));
  });

  test('the first wrong word is kept', () async {
    const ff = Ddr3ReadCheckConfig(bytes: 256, passes: 3, firstFail: true);
    final c = await _run(flips, check: ff);
    expect(c.output('rdchk_ff_valid').value.toInt(), 1);
    expect(c.output('rdchk_ff_word').value.toInt(), 3);
    expect(c.output('rdchk_ff_xor').value.toBigInt(), BigInt.one << 21);
    await Simulator.reset();
    final clean = await _run((_, _) => BigInt.zero, check: ff);
    expect(clean.output('rdchk_ff_valid').value.toInt(), 0);
  });

  test('blocks and first fail with masked writes', () async {
    const both = Ddr3ReadCheckConfig(
      bytes: 256,
      passes: 3,
      maskedWrites: true,
      blocks: 2,
      firstFail: true,
    );
    final c = await _run((_, _) => BigInt.zero, check: both, dropHigh: true);
    final blk = c.output('rdchk_block').value.toBigInt();
    // Only the second word of a burst loses DQ 4 to 7 bits, in both blocks.
    expect(blk & BigInt.from(0xFFFF), greaterThan(BigInt.zero));
    expect(blk >> 16, greaterThan(BigInt.zero));
    expect(c.output('rdchk_ff_word').value.toInt().isOdd, isTrue);
    expect(
      c.output('rdchk_ff_xor').value.toBigInt() &
          ~(BigInt.from(0x00F0) * BigInt.parse('0x0001000100010001')),
      BigInt.zero,
    );
  });

  test('a bad block count is refused', () {
    for (final n in [0, 3, 128]) {
      expect(
        () => Ddr3ReadCheckConfig(blocks: n).validate(),
        throwsArgumentError,
      );
    }
  });
}
