// The arbiter grant of Ddr3MemoryPort has no reset or clear term.
import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

Ddr3MemoryPort _port() {
  final cfg = HarborMemoryWaistConfig(
    addressWidth: 32,
    dataWidth: 32,
    idWidth: 2,
    outstanding: 4,
  );
  return Ddr3MemoryPort(
    clk: Logic(name: 'clk'),
    reset: Logic(name: 'rst'),
    clear: Logic(name: 'clr'),
    waists: [HarborMemoryWaist(cfg), HarborMemoryWaist(cfg)],
    ctrlAddrWidth: 24,
    ctrlDataWidth: 256,
    ctrlStall: Logic(),
    ctrlAck: Logic(),
    ctrlAckAux: Logic(width: 4),
    ctrlData: Logic(width: 256),
    ctrlAckPipeDepth: 6,
  );
}

// The signals in the combinational cone of [roots]: the right sides of the
// continuous assigns, followed back to flops and ports.
Set<String> _cone(String sv, List<String> roots) {
  final assigns = <String, String>{};
  for (final m in RegExp(
    r'^assign\s+(\w+)\s*=\s*([^;]*);',
    multiLine: true,
  ).allMatches(sv)) {
    assigns[m.group(1)!] = m.group(2)!;
  }
  final seen = <String>{};
  final todo = [...roots];
  while (todo.isNotEmpty) {
    final n = todo.removeLast();
    if (!seen.add(n)) continue;
    final rhs = assigns[n]?.replaceAll(RegExp(r'/\*.*?\*/'), '');
    if (rhs == null) continue;
    final body = rhs.replaceAll(RegExp(r"\d+'[bhd][0-9a-fA-FxXzZ_]+"), '');
    todo.addAll(
      RegExp(r'[A-Za-z_]\w*').allMatches(body).map((m) => m.group(0)!),
    );
  }
  return seen;
}

void main() {
  test('the grant, issue and command enable have no reset term', () async {
    final dut = _port();
    await dut.build();
    final sv = dut.dumpSystemVerilog();
    final cone = _cone(sv, ['arb_grant', 'ch0_issue', 'ch1_issue', 'wq_take']);
    expect(cone, containsAll(['arb_grant', 'blocked', 'cmd_free']));
    expect(cone, isNot(contains('reset')));
    expect(cone, isNot(contains('clear')));
  });
}
