import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _idle = 0xA5;

/// Counters on both sides of a [Ddr3Ecp5Gearbox]. The controller word is
/// its count n with the half in bit 7, the SCLK word its count m.
class _GearTop extends Module {
  _GearTop(Logic clk, Logic sclk, Logic reset) : super(name: 'gear_top') {
    clk = addInput('clk', clk);
    sclk = addInput('sclk', sclk);
    reset = addInput('reset', reset);
    final n = Logic(name: 'n', width: 7);
    Sequential(clk, reset: reset, [n < n + 1]);
    final m = Logic(name: 'm', width: 8);
    Sequential(sclk, reset: reset, asyncReset: true, [m < m + 1]);
    final g = Ddr3Ecp5Gearbox(
      clk,
      sclk,
      reset,
      reset,
      outWide: [
        [Const(0), n].rconcat(),
        [Const(1), n].rconcat(),
      ].rconcat(),
      inNarrow: m,
      outIdle: BigInt.from(_idle),
    );
    addOutput('o', width: 8) <= g.outNarrow;
    addOutput('q', width: 16) <= g.inWide;
  }
}

/// Least times in one run, in time units: write to read and read to the
/// next write of the same entry, per direction.
class _Margins {
  int ageIn = 1 << 30;
  int rewriteIn = 1 << 30;
  int ageOut = 1 << 30;
  int rewriteOut = 1 << 30;
  final List<String> order = [];

  @override
  String toString() =>
      'in $ageIn/$rewriteIn out $ageOut/$rewriteOut ${order.take(3)}';
}

/// One tCK is 10 time units: the controller clock rises at 20 + 40 k. SCLK
/// runs in reset, stops before the reset falls and starts again at
/// [start]. With [reinit], the reset comes again at 1500 with SCLK stopped,
/// and SCLK starts again at [start] + 1500 + [shift].
Future<_Margins> _run(int start, {bool reinit = false, int shift = 0}) async {
  final clk = Logic(name: 'clk');
  final sclk = Logic(name: 'sclk');
  final reset = Logic(name: 'reset');
  final top = _GearTop(clk, sclk, reset);
  await top.build();
  const end = 3200;
  final clkEdges = <int>[];
  final sEdges = <int>[];
  void ck(int t, int v) => Simulator.registerAction(t, () {
    clk.put(v);
    if (t < end) ck(t + 20, 1 - v);
  });
  Simulator.registerAction(0, () {
    clk.put(0);
    sclk.put(0);
    reset.put(1);
  });
  ck(20, 1);
  for (var t = 10; t < 80; t += 10) {
    final v = (t ~/ 10) % 2;
    Simulator.registerAction(t, () => sclk.put(v));
  }
  Simulator.registerAction(80, () => sclk.put(0));
  Simulator.registerAction(110, () => reset.put(0));
  var stopAt = end;
  if (reinit) {
    stopAt = 1500;
    Simulator.registerAction(1510, () {
      reset.put(1);
      clkEdges.clear();
      sEdges.clear();
    });
    Simulator.registerAction(1610, () => reset.put(0));
  }
  void sk(int t, int v) => Simulator.registerAction(t, () {
    if (t >= stopAt && t < 1500 + start + shift) {
      sclk.put(0);
      return;
    }
    sclk.put(v);
    if (t < end) sk(t + 10, 1 - v);
  });
  sk(start, 1);
  if (reinit) sk(1500 + start + shift, 1);
  final m = _Margins();
  final first = reinit ? 1500 : 0;
  clk.posedge.listen((_) {
    if (reset.value == LogicValue.zero) clkEdges.add(Simulator.time);
  });
  sclk.posedge.listen((_) {
    if (reset.value == LogicValue.zero) sEdges.add(Simulator.time);
  });
  const life = Ddr3Ecp5Gearbox.depth * 40;
  int? lastIn;
  int? lastOut;
  top.output('q').changed.listen((_) {
    final v = top.output('q').value;
    final r = Simulator.time;
    if (!v.isValid || reset.value != LogicValue.zero || r > end - 200) return;
    final lo = v.getRange(0, 8).toInt();
    final hi = v.getRange(8, 16).toInt();
    if (hi == 0) return;
    if (r > first + 600) {
      if (hi != (lo + 1) & 0xFF) m.order.add('q $lo $hi at $r');
      if (lastIn != null && lo != (lastIn! + 1) & 0xFF) {
        m.order.add('q after $lastIn: $lo at $r');
      }
    }
    lastIn = hi;
    // m is hi after the SCLK edge hi - 1 of this epoch, and the RAM takes
    // the word on the edge after that.
    if (hi >= sEdges.length) return;
    final w = sEdges[hi];
    if (r > first + 400) {
      m.ageIn = r - w < m.ageIn ? r - w : m.ageIn;
      final rw = w + life - r;
      m.rewriteIn = rw < m.rewriteIn ? rw : m.rewriteIn;
    }
  });
  top.output('o').changed.listen((_) {
    final v = top.output('o').value;
    final r = Simulator.time;
    if (!v.isValid || reset.value != LogicValue.zero || r > end - 200) return;
    final word = v.toInt();
    if (r > first + 600 && lastOut != null && word != (lastOut! + 1) & 0xFF) {
      m.order.add('o after $lastOut: $word at $r');
    }
    lastOut = word;
    final j = word >> 1;
    // n is j after the controller edge j - 1, and the RAM takes it on the
    // edge after that.
    if (j >= clkEdges.length) return;
    final w = clkEdges[j];
    if (r > first + 400) {
      m.ageOut = r - w < m.ageOut ? r - w : m.ageOut;
      final rw = w + life - r;
      m.rewriteOut = rw < m.rewriteOut ? rw : m.rewriteOut;
    }
  });
  Simulator.setMaxSimTime(end + 100);
  await Simulator.run();
  await Simulator.reset();
  return m;
}

void _expect(_Margins m, String at) {
  // One controller cycle, 40 time units, each way.
  expect(m.order, isEmpty, reason: at);
  expect(m.ageIn, greaterThanOrEqualTo(40), reason: '$at: $m');
  expect(m.rewriteIn, greaterThanOrEqualTo(40), reason: '$at: $m');
  expect(m.ageOut, greaterThanOrEqualTo(40), reason: '$at: $m');
  expect(m.rewriteOut, greaterThanOrEqualTo(40), reason: '$at: $m');
}

void main() {
  tearDown(() async => Simulator.reset());

  // SCLK comes from ECLKSYNCB and CLKDIVF, the controller clock from the
  // PLL: their edges are apart by an unknown offset, so the SCLK start
  // sweeps a whole controller cycle in steps of 0.1 tCK.
  test('SCLK starts at every 0.1 tCK of a controller cycle', () async {
    final worst = _Margins();
    for (var t = 120; t < 160; t++) {
      final m = await _run(t);
      _expect(m, 'start $t');
      worst
        ..ageIn = m.ageIn < worst.ageIn ? m.ageIn : worst.ageIn
        ..rewriteIn = m.rewriteIn < worst.rewriteIn
            ? m.rewriteIn
            : worst.rewriteIn
        ..ageOut = m.ageOut < worst.ageOut ? m.ageOut : worst.ageOut
        ..rewriteOut = m.rewriteOut < worst.rewriteOut
            ? m.rewriteOut
            : worst.rewriteOut;
    }
    print('least margins, time units of 0.1 tCK: $worst');
  });

  test('a second reset with SCLK stopped starts the gearbox again', () async {
    for (final (t, sh) in [(123, 7), (131, 18), (152, 29)]) {
      _expect(await _run(t, reinit: true, shift: sh), 'start $t shift $sh');
    }
  });

  test(
    'the narrow output shows the idle word in reset, with no SCLK',
    () async {
      final clk = Logic(name: 'clk');
      final sclk = Logic(name: 'sclk');
      final reset = Logic(name: 'reset');
      final top = _GearTop(clk, sclk, reset);
      await top.build();
      Simulator.registerAction(0, () {
        clk.put(0);
        sclk.put(0);
        reset.put(0);
      });
      Simulator.registerAction(10, () => reset.put(1));
      Simulator.setMaxSimTime(50);
      await Simulator.run();
      expect(top.output('o').value.toInt(), _idle);
      await Simulator.reset();
    },
  );
}
