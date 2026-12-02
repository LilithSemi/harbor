import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_scheduler.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

bool _inScheduler(Module cell) {
  for (Module? m = cell; m != null; m = m.parent) {
    if (m is Ddr3Scheduler) return true;
  }
  return false;
}

void main() {
  tearDown(Simulator.reset);

  // The KC705 has the widest scheduler: two ranks, sixteen bank machines.
  // The base had 13 levels, and the CAS pick went on into the rank timers.
  test('kc705 scheduler paths are at most 8 LUT levels', () async {
    final ddr = HarborDdr3(
      board: HarborDdr3Board.kc705(),
      baseAddress: 0x80000000,
      clockHz: 100000000,
      protocol: HarborFabricKind.axi4,
    );
    await ddr.build();
    final p = harborWorstDepth(ddr, endIn: _inScheduler);
    print(p);
    expect(p.levels, lessThanOrEqualTo(8), reason: '$p');
  });
}
