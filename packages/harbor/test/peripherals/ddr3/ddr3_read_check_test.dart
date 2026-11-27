import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _cfg = HarborMemoryWaistConfig(addressWidth: 16, dataWidth: 64);
const _check = Ddr3ReadCheckConfig(bytes: 256, passes: 3);

/// Runs the check on a memory that flips the bits of [flip] (pass, word
/// index) in a read, and returns the check.
Future<Ddr3ReadCheck> _run(BigInt Function(int pass, int word) flip) async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic();
  final start = Logic();
  final w = HarborMemoryWaist(_cfg);
  final chk = Ddr3ReadCheck(
    clk,
    reset,
    start: start,
    waist: w,
    dqWidth: 16,
    config: _check,
  );
  await chk.build();
  final mem = <int, BigInt>{};
  // Responder state: 0 idle, 1 write data, 2 write response, 3 read data.
  var state = 0;
  var addr = 0;
  var beat = 0;
  var len = 0;
  var reads = 0;
  const reqsPerPass = 256 ~/ 16;
  void drive() {
    w.reqReady.inject(state == 0 ? 1 : 0);
    w.wdataReady.inject(state == 1 ? 1 : 0);
    w.wrespValid.inject(state == 2 ? 1 : 0);
    w.wrespErr.inject(0);
    w.wrespId.inject(0);
    w.wrespExOkay.inject(0);
    final a = addr + beat * 8;
    final pass = (reads - 1) ~/ reqsPerPass;
    w.rdataValid.inject(state == 3 ? 1 : 0);
    w.rdataData.inject(
      state == 3 ? (mem[a] ?? BigInt.zero) ^ flip(pass, a ~/ 8) : 0,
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
        if (!wr) reads++;
      };
    }
    if (state == 1 && high(w.wdataValid)) {
      final d = w.wdataData.value.toBigInt();
      return () {
        mem[addr + beat * 8] = d;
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
}
