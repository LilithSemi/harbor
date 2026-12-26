import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_waist_driver.dart';

Future<String> _phySv(HarborDdr3Board b) async {
  final ddr = HarborDdr3(
    board: b,
    baseAddress: 0x80000000,
    clockHz: 83333333,
    protocol: HarborFabricKind.axi4,
    busDataWidth: 64,
    idWidth: 4,
  );
  await ddr.build();
  final sv = SynthBuilder(
    ddr,
    SystemVerilogSynthesizer(),
  ).getSynthFileContents().map((f) => f.contents).join('\n');
  final m = RegExp(
    r'module Ddr3PhyXilinx_\w+ \([\s\S]*?\nendmodule',
  ).firstMatch(sv);
  expect(m, isNotNull, reason: 'PHY module');
  return m!.group(0)!;
}

/// The always_ff blocks of [sv] on [edge] of clk, as their text.
List<String> _blocks(String sv, String edge) => [
  for (final p in sv.split('always_ff @(').skip(1))
    if (p.startsWith('$edge clk)')) p.split(RegExp(r'\n(//|assign|always)'))[0],
];

/// The names [expr] reads, with each `assign` net followed to the flops
/// and ports behind it.
Set<String> _leaves(String expr, Map<String, String> assigns) {
  final out = <String>{};
  final todo = [expr];
  final seen = <String>{};
  final id = RegExp(r"(?<!['\w])([A-Za-z_]\w*)");
  while (todo.isNotEmpty) {
    for (final m in id.allMatches(todo.removeLast())) {
      final n = m.group(1)!;
      if (!seen.add(n)) continue;
      final a = assigns[n];
      a == null ? out.add(n) : todo.add(a);
    }
  }
  return out;
}

/// The shift copies that [expr] reads, with each `assign` net followed but
/// the copies themselves not opened.
Set<String> _copies(String expr, Map<String, String> assigns) => {
  for (final n in _leaves(expr, {
    for (final e in assigns.entries)
      if (!e.key.startsWith('w_shift_q_')) e.key: e.value,
  }))
    if (n.startsWith('w_shift_q_')) n,
};

/// Checks the falling edge flops of the PHY in [sv]: [negFlops] blocks, each
/// one assignment with no reset, and a D that only reads rising edge flops.
/// With [plain] the D is one flop with no logic. The CLKDIV stage takes
/// each DQ and DM word straight from its falling edge flop.
void _check(String sv, int negFlops, {required bool plain}) {
  final pos = <String>{
    for (final b in _blocks(sv, 'posedge'))
      for (final m in RegExp(r'^\s*(\w+) <= ', multiLine: true).allMatches(b))
        m.group(1)!,
    for (final m in RegExp(
      r'Ddr3KeepFlop_i[01]\s+\w+\([^;]*\.q\((\w+)\)\);',
    ).allMatches(sv))
      m.group(1)!,
  };
  final assigns = {
    for (final m in RegExp(
      r'^assign (\w+) = ([^;]*);',
      multiLine: true,
    ).allMatches(sv))
      m.group(1)!: m.group(2)!,
  };
  final neg = _blocks(sv, 'negedge');
  expect(neg, hasLength(negFlops));
  for (final b in neg) {
    expect(b, isNot(contains('reset')), reason: b);
    expect(RegExp('<=').allMatches(b), hasLength(1), reason: b);
    final m = RegExp(r'^\s*(\w+) <= ([^;]*);', multiLine: true).firstMatch(b);
    expect(m, isNotNull, reason: b);
    final q = m!.group(1)!;
    final d = m.group(2)!;
    if (plain) {
      expect(pos, contains(d), reason: '$q D');
    } else {
      expect(pos, containsAll(_leaves(d, assigns)), reason: '$q D');
    }
    final l = RegExp(r'^d[qm]_d_(\d+)$').firstMatch(q)?.group(1);
    expect(l, isNotNull, reason: q);
    expect(sv, contains('${q.substring(0, 2)}_d90_$l <= $q;'));
  }
  final io = RegExp(
    r'Ddr3KeepFlop_i1_n\s+(\w+)\(\.clk\(clk\),\.reset\(([^)]*)\),\.d\((\w+)\)',
  ).allMatches(sv).toList();
  expect(io, isNotEmpty);
  for (final m in io) {
    expect(m.group(2), "1'h0", reason: '${m.group(1)} reset');
    expect(pos, contains(m.group(3)), reason: '${m.group(1)} D');
  }
}

void main() {
  tearDown(() async => endAndReset());

  test('Arty S7: each falling edge flop takes a rising edge flop', () async {
    final sv = await _phySv(HarborDdr3Board.artyS7());
    // dq_d and dm_d of each of the 2 lanes.
    _check(sv, 4, plain: true);
  });

  test('KC705: each falling edge flop reads the shift of its rank from a '
      'flop', () async {
    final sv = await _phySv(HarborDdr3Board.kc705());
    // dq_d and dm_d of each of 8 lanes.
    _check(sv, 8 * 2, plain: false);
    // Each pair of DQ pins and DM has its own kept copy of the shift of
    // the next rank.
    for (var l = 0; l < 8; l++) {
      expect(
        sv,
        contains(
          'assign w_shift_next_$l = '
          'w_srank_now_$l ? shift_${8 + l} : shift_$l;',
        ),
      );
      // DQ pins 2g and 2g+1 read the copy g, and DM reads the copy dm.
      final assigns = {
        for (final m in RegExp(
          r'^assign (\w+) = ([^;]*);',
          multiLine: true,
        ).allMatches(sv))
          m.group(1)!: m.group(2)!,
      };
      final dq = RegExp('dq_d_$l <= \\(\\{([\\s\\S]*?)\\}\\);').firstMatch(sv);
      expect(dq, isNotNull, reason: 'dq_d_$l');
      final parts = RegExp(
        r'(\w+)\[\d+:\d+\],?\s*/\*\s*(\d+):\s*(\d+)\s*\*/',
      ).allMatches(dq!.group(1)!).toList();
      var pins = 0;
      for (final m in parts) {
        for (
          var bit = int.parse(m.group(3)!);
          bit <= int.parse(m.group(2)!);
          bit++
        ) {
          expect(_copies(m.group(1)!, assigns), {
            'w_shift_q_${l}_${bit % 8 ~/ 2}',
          }, reason: 'lane $l dq_d bit $bit');
          pins++;
        }
      }
      expect(pins, 64, reason: 'lane $l dq_d bits');
      final dm = RegExp('dm_d_$l <= ([^;]*);').firstMatch(sv);
      expect(dm, isNotNull, reason: 'dm_d_$l');
      expect(_copies(dm!.group(1)!, assigns), {'w_shift_q_${l}_dm'});
      for (final g in ['0', '1', '2', '3', 'dm']) {
        for (var b = 0; b < 3; b++) {
          expect(
            sv,
            matches(
              RegExp(
                'Ddr3KeepFlop_i[01]\\s+w_shift_q_${l}_${g}_$b\\('
                '\\.clk\\(clk\\),\\.reset\\(reset\\),'
                '\\.d\\(\\(w_shift_next_$l\\[$b\\]\\)\\)',
              ),
            ),
            reason: 'lane $l copy $g bit $b',
          );
        }
      }
    }
  });
}
