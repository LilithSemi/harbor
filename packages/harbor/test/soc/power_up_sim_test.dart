// The release times in the power-up facts match the domain resets of a
// simulated SoC.

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../util/soc_fixtures.dart';

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('each domain reset releases at its printed time', () async {
    final soc = HarborSoC(
      name: 'PowerSimSoc',
      compatible: 'test,power-sim',
      softReset: true,
      target: const HarborSimTarget(frequency: 50000000),
      lockTimerCycles: 512,
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 50000000,
          sourceFrequency: 50000000,
          isPrimary: true,
        ),
        HarborClockConfig.fixed(
          name: 'periph',
          frequency: 25000000,
          sourceFrequency: 50000000,
        ),
      ],
    );
    soc.createPort('slow_clk', PortDirection.input);
    soc.addClockDomainFromNet(
      HarborClockConfig.fixed(name: 'slow', frequency: 25000000),
      soc.input('slow_clk'),
    );
    final cpu = soc.addMaster(DocCpu());
    soc.addResetController(HarborResetController(baseAddress: 0x10005000));
    cpu.pullUp(soc);
    soc.buildFabric();
    final p = soc.docFacts().powerUp!;
    final slow = p.domains.firstWhere((d) => d.domain == 'slow');
    expect(slow.timerCycles, 512);
    expect(slow.timerAfterReset, isTrue);
    // The timer ends after the soft reset, so it sets the release of slow.
    expect(slow.releaseNs, (2 + 512) * 20 + 2 * 40);
    expect(p.softReleaseNs, 2 * 20 + 257 * 20);

    await soc.build();
    for (final e in soc.inputs.entries) {
      if (e.key.startsWith('cpu_')) e.value.put(0);
    }
    final clk = SimpleClockGenerator(20).clk;
    final periph = SimpleClockGenerator(40).clk;
    final slowClk = SimpleClockGenerator(40).clk;
    soc.input('clk').srcConnection! <= clk;
    soc.input('periph_clk').srcConnection! <= periph;
    soc.input('slow_clk').srcConnection! <= slowClk;
    final reset = Logic(name: 'reset')..put(1);
    soc.input('reset').srcConnection! <= reset;

    const start = 105;
    final released = <String, int>{};
    final falls = <String>[];
    for (final d in p.domains) {
      final r = soc.clockDomain(d.domain)!.reset;
      r.changed.listen((e) {
        if (e.newValue != LogicValue.zero) return;
        // A reset that falls twice did not release once and for all.
        if (released.containsKey(d.domain)) {
          falls.add(d.domain);
        }
        released.putIfAbsent(d.domain, () => Simulator.time - start);
      });
    }
    Simulator.registerAction(start, () => reset.put(0));
    Simulator.setMaxSimTime(start + 14000);
    await Simulator.run();
    expect(falls, isEmpty);

    for (final d in p.domains) {
      final period = 1e9 / d.frequency;
      final at = released[d.domain];
      expect(at, isNotNull, reason: d.domain);
      // The printed time is the latest edge. Each crossing on the path, from
      // the reset port to clk and from clk to the domain, can take up to one
      // cycle less.
      expect(at, lessThanOrEqualTo(d.releaseNs!), reason: d.domain);
      expect(at, greaterThan(d.releaseNs! - period - 20), reason: d.domain);
    }
  });

  test('a short lock timer is refused off a sim target', () {
    final board = HarborBoard.get('kc705');
    expect(
      () => HarborSoC(
        name: 'ShortTimerSoc',
        compatible: 'test,short-timer',
        target: board.fpgaTarget(pins: ['clk']),
        lockTimerCycles: 512,
      ),
      throwsArgumentError,
    );
    expect(
      () => HarborClockGenerator(
        parent: BridgeModule('ShortTimerTop'),
        inputClk: Logic(),
        inputReset: Logic(),
        lockTimerCycles: 512,
      ),
      throwsArgumentError,
    );
    expect(
      HarborClockGenerator(
        parent: BridgeModule('SimTimerTop'),
        inputClk: Logic(),
        inputReset: Logic(),
        target: const HarborSimTarget(frequency: 50000000),
        lockTimerCycles: 512,
      ).lockTimerCycles,
      512,
    );
  });
}
