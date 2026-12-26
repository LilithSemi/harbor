import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'harbor_ddr3_bench.dart';

HarborDdr3 _ddr({
  bool monitor = true,
  HarborFabricKind protocol = HarborFabricKind.axi4,
  HarborDdr3Scheduler scheduler = HarborDdr3Scheduler.full,
  HarborDeviceTarget? target,
  bool sameClock = true,
}) => HarborDdr3(
  config: const HarborDdrConfig.artyS7(),
  baseAddress: 0x80000000,
  clockHz: 100000000,
  ckPeriodPs: 2500,
  protocol: protocol,
  scheduler: scheduler,
  target: target,
  sameClock: sameClock,
  fastSim: true,
  useSpd: false,
  performanceMonitor: monitor,
);

String _sv(Module m) => SynthBuilder(
  m,
  SystemVerilogSynthesizer(),
).getSynthFileContents().map((f) => f.contents).join('\n');

void main() {
  tearDown(Simulator.reset);

  test('the monitor counts a known traffic pattern', () async {
    const bursts = 8;
    final ddr = _ddr();
    expect(ddr.performanceEvents.keys, contains('ch0_latency_lt16'));
    final top = Ddr3MemtestTop(ddr, bursts: bursts);
    final run = await Ddr3TopRun.start(top, drive: {'start': 1});
    final counts = <String, int>{};
    var invalid = 0;
    void sample() {
      for (final name in ddr.performanceEvents.keys) {
        if (top.output('perf_$name').value != LogicValue.one) continue;
        if (name.endsWith('_invalid_cycles')) {
          invalid++;
        } else {
          counts.update(name, (n) => n + 1, ifAbsent: () => 1);
        }
      }
    }

    final done = await run.waitFabric(() {
      sample();
      return run.high('memtest_done');
    });
    for (var i = 0; i < 40; i++) {
      await run.fabricClk.nextNegedge;
      sample();
    }
    await run.stop();
    expect(done, isTrue);
    expect(counts['ch0_write_requests'], bursts);
    expect(counts['ch0_read_requests'], bursts);
    // One DRAM burst for each bus burst: every one is accepted and every
    // read burst returns.
    expect(counts['controller_return'], bursts);
    expect(counts['controller_accept'], 2 * bursts);
    expect(counts['ch0_read_beats'], bursts * MemtestMaster.beats);
    expect(counts['ch0_write_beats'], bursts * MemtestMaster.beats);
    expect(counts['ch0_write_responses'], bursts);
    expect(invalid, 0);
    final bins = {
      for (final b in const ['lt16', '16_31', '32_63', 'ge64'])
        b: counts['ch0_latency_$b'] ?? 0,
    };
    final used = bins.entries.where((e) => e.value > 0).toList();
    expect(used.length, 1, reason: '$bins');
    expect(used.single.value, bursts);
    expect(used.single.key, 'lt16');
  });

  test('the monitor is refused where it cannot be built', () {
    expect(
      () => _ddr(protocol: HarborFabricKind.wishbone),
      throwsArgumentError,
    );
    expect(() => _ddr(sameClock: false), throwsArgumentError);
    expect(
      () => _ddr(scheduler: HarborDdr3Scheduler.compact),
      throwsArgumentError,
    );
    expect(
      () => _ddr(target: const HarborSimTarget(frequency: 100000000)),
      throwsArgumentError,
    );
  });

  test('with the monitor off the build has no monitor port', () async {
    final off = _ddr(monitor: false);
    expect(off.performanceEvents, isEmpty);
    expect(off.performanceClock, isNull);
    expect(off.tryOutput('perf_clk'), isNull);
    await off.build();
    expect(_sv(off), isNot(contains('perf_')));
  });
}
