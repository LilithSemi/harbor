import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'harbor_ddr3_bench.dart';

Future<void> memtest(
  HarborFabricKind kind, {
  HarborDdrConfig config = const HarborDdrConfig.artyS7(),
  HarborDdr3Scheduler? scheduler,
}) async {
  final ddr = HarborDdr3(
    config: config,
    baseAddress: 0x80000000,
    clockHz: 100000000,
    protocol: kind,
    ckPeriodPs: 2500,
    fastSim: true,
    scheduler: scheduler,
  );
  final top = Ddr3MemtestTop(ddr);
  final run = await Ddr3TopRun.start(top, drive: {'start': 1});
  final done = await run.waitFabric(() => run.high('memtest_done'));
  final mism = run.out('memtest_mismatches');
  final errs = run.out('memtest_bus_errors');
  final calDone = run.high('cal_done');
  await run.stop();
  expect(done, isTrue, reason: 'the memory test never ended');
  expect(mism, 0);
  expect(errs, 0);
  expect(calDone, isTrue);
}

void main() {
  tearDown(Simulator.reset);

  for (final kind in HarborFabricKind.values) {
    for (final k in HarborDdr3Scheduler.values) {
      test(
        'fast sim memtest on ${kind.name}, ${k.name}',
        () => memtest(kind, scheduler: k),
      );
    }
  }
}
