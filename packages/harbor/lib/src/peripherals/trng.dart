import 'package:harbor_formal/harbor_formal.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../clock/cdc.dart' show harborMarkSync;
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import '../soc/target.dart';
import 'noise_health.dart';
import 'noise_ring.dart';
import 'registers/trng_registers.dart';

/// Gives raw samples of four ring oscillators, after health tests.
///
/// The samples are not conditioned. Software must condition many of them, for
/// example with a hash, before it uses them as keys. The register map is
/// [harborTrngRegisters]. No word comes before each ring has a full window of
/// good samples, and a failure stops the data until the next reset.
///
/// With [testNoise] the block has no rings and takes the samples from the
/// 4-bit input `noise`. This is for simulation only.
class HarborTrng extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborSvdPeripheralProvider,
        HarborNarrowSlaveOk {
  static const int size = 0x10;
  static const int startCode = 0xA;
  static const int stopCode = 0x5;

  /// Different lengths, so that the rings do not follow each other.
  static const List<int> ringCells = [5, 7, 9, 11];
  static const int _samplesInWord = 8;

  final int baseAddress;
  final int interval;
  final bool testNoise;
  late final BusSlavePort bus;

  /// Takes one sample of each ring every [interval] cycles. Throws
  /// [ArgumentError] when [target] has no ring cells and [testNoise] is off.
  HarborTrng({
    required HarborDeviceTarget? target,
    this.interval = 256,
    HarborNoiseLimits? limits,
    this.testNoise = false,
    this.baseAddress = 0,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    int? busAddressWidth,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborTrng', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: busAddressWidth ?? 12,
             dataWidth: 32,
           ),
           'i$interval',
           if (limits != null)
             'h${limits.repetition}_${limits.window}_${limits.proportion}',
           if (testNoise) 'tn',
         ]),
         name: name ?? 'trng',
       ) {
    if (interval < 1) {
      throw ArgumentError.value(interval, 'interval', 'must be 1 or more');
    }
    if (!testNoise && !HarborNoiseRing.supports(target)) {
      throw ArgumentError.value(
        target,
        'target',
        'has no ring cells, only Xilinx 7-series, GF180MCU and Sky130 have '
            'them',
      );
    }
    final tests = limits ?? HarborNoiseLimits.of();
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final clk = input('clk');
    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: clk,
      reset: input('reset'),
      addressWidth: busAddressWidth ?? 12,
      dataWidth: 32,
    );
    final reset = bus.reset;
    final rings = ringCells.length;
    final isOn = Logic(name: 'is_on');

    final Logic noise;
    if (testNoise) {
      createPort('noise', PortDirection.input, width: rings);
      noise = input('noise');
    } else {
      noise = [
        for (final cells in ringCells)
          HarborNoiseRing(
            isOn,
            cells: cells,
            target: target,
            name: 'ring_$cells',
          ).out,
      ].rconcat();
    }
    // The rings do not follow the clock.
    final sync = Logic(name: 'noise_sync', width: rings);
    final samples = Logic(name: 'samples', width: rings);
    Sequential(clk, [sync < noise, samples < sync]);
    harborMarkSync(sync);
    harborMarkSync(samples);

    final timer = Logic(name: 'timer', width: (interval - 1).bitLength + 1);
    final takes = (isOn & timer.eq(interval - 1)).named('takes');
    final tested = [
      for (var i = 0; i < rings; i++)
        HarborNoiseHealth(
          clk: clk,
          reset: reset,
          enable: isOn,
          valid: takes,
          sample: samples[i],
          limits: tests,
          name: 'health_$i',
        ),
    ];
    final ringFailed = [
      for (final test in tested) test.failed,
    ].rconcat().named('ring_failed');
    final failed = ringFailed.or().named('failed');
    final passed = [
      for (final test in tested) test.done,
    ].rconcat().named('passed');
    final ready = passed.and().named('ready');

    final waits = Logic(name: 'waits');
    final data = Logic(name: 'data', width: 32);
    final parts = Logic(name: 'parts', width: 32 - rings);
    final count = Logic(name: 'count', width: _samplesInWord.bitLength - 1);
    final fills = (takes & count.eq(_samplesInWord - 1) & ~waits).named(
      'fills',
    );
    final open = (waits & ~failed & isOn).named('open');

    final regs = harborTrngRegisters.build(bus, clk, reset);
    regs.live('STATUS.WAITS') <= open;
    regs.live('STATUS.FAILED') <= failed;
    regs.live('STATUS.PASSED') <= ready;
    regs.live('STATUS.RING_FAILED') <= ringFailed;
    regs.live('DATA.VALUE') <= mux(open, data, Const(0, width: 32));
    regs.checkDriven();
    final takesWord = regs.readStrobe('DATA');
    final fullWrite = [
      for (var k = 0; k < 4; k++) regs.writeLane('CONTROL', k),
    ].reduce((a, b) => a & b);
    final code = regs.writeRaw('CONTROL');

    Sequential(clk, reset: reset, [
      If(fullWrite & code.eq(startCode), then: [isOn < 1]),
      If(fullWrite & code.eq(stopCode), then: [isOn < 0]),
      timer <
          mux<Logic>(isOn & ~takes, timer + 1, Const(0, width: timer.width)),
      If.block([
        Iff(~isOn | ~ready, [count < 0, parts < 0]),
        ElseIf(takes, [
          count < count + 1,
          parts < [parts, samples].concat().getRange(0, parts.width),
        ]),
      ]),
      If.block([
        Iff(~isOn | failed | takesWord, [waits < 0, data < 0]),
        ElseIf(fills, [
          waits < 1,
          data < [parts, samples].concat(),
        ]),
      ]),
    ]);

    if (HarborFormal.enabled) {
      HarborTrngChecker(
        clk,
        reset,
        isOn: isOn,
        takes: takes,
        passed: passed,
        count: count,
        ringFailed: ringFailed,
        waits: waits,
        data: data,
        bus: (
          stb: bus.stb,
          we: bus.we,
          sel: bus.sel,
          word: bus.windowAddr(size).getRange(2, 4),
          dataIn: bus.dataIn,
          ack: bus.ack,
          dataOut: bus.dataOut,
        ),
      );
    }
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['harbor,trng-noise'],
    reg: BusAddressRange(baseAddress, size),
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'TRNG',
    groupName: 'TRNG',
    description: 'Ring oscillator noise source',
    baseAddress: baseAddress,
    size: size,
    registers: harborTrngRegisters,
  );
}

/// Checks that a [HarborTrng] gives each word one time, and only from rings
/// that passed their tests.
class HarborTrngChecker extends FormalChecker {
  HarborTrngChecker(
    super.clk,
    super.reset, {
    required Logic isOn,
    required Logic takes,
    required Logic passed,
    required Logic count,
    required Logic ringFailed,
    required Logic waits,
    required Logic data,
    required ({
      Logic stb,
      Logic we,
      Logic sel,
      Logic word,
      Logic dataIn,
      Logic ack,
      Logic dataOut,
    })
    bus,
    super.name = 'trng_check',
  }) : super(definitionName: 'HarborTrngChecker') {
    isOn = probe(isOn, 'is_on');
    takes = probe(takes, 'takes');
    final ready = probe(passed, 'passed').and().named('all_passed');
    count = probe(count, 'count');
    ringFailed = probe(ringFailed, 'ring_failed');
    waits = probe(waits, 'waits');
    data = probe(data, 'data');
    final stb = probe(bus.stb, 'stb');
    final we = probe(bus.we, 'we');
    final sel = probe(bus.sel, 'sel');
    final word = probe(bus.word, 'word');
    final dataIn = probe(bus.dataIn, 'data_in');
    final ack = probe(bus.ack, 'ack');
    final dataOut = probe(bus.dataOut, 'data_out');

    Logic given(Logic when, Logic then) => ~when | then;
    Logic before(Logic when) => pastValid & past(when);
    final starts = (stb & ~ack).named('starts');
    final readsData = (starts & ~we & word.eq(1)).named('reads_data');
    final readsStatus = (starts & ~we & word.eq(0)).named('reads_status');
    // A read with no byte lane gives the word but does not take it.
    final takesWord = (readsData & sel.or()).named('takes_word');
    final failed = ringFailed.or().named('any_failed');
    assume(
      given(before(starts), stb & stable([we, sel, word, dataIn].concat())),
      'request_held',
    );
    Logic writes(int code) =>
        starts & we & word.eq(2) & sel.and() & dataIn.eq(code);

    assertAlways(ack.eq(before(starts)), 'each_access_ends_in_the_next_cycle');
    assertAlways(pastValid | ~isOn, 'the_rings_are_off_after_reset');
    assertAlways(
      given(
        pastValid & isOn.neq(past(isOn)),
        mux<Logic>(
          isOn,
          past(writes(HarborTrng.startCode)),
          past(writes(HarborTrng.stopCode)),
        ),
      ),
      'only_a_code_starts_or_stops',
    );
    // The samples since each ring passed, up to a full word.
    final good = Logic(name: 'good', width: 4);
    good <=
        flop(
          clk,
          mux<Logic>(
            isOn & ready,
            mux<Logic>(takes & good.lt(8), good + 1, good),
            Const(0, width: 4),
          ),
          reset: reset,
        );
    assertAlways(
      given(waits & ~failed & isOn, ready),
      'no_word_before_the_first_window',
    );
    assertAlways(
      given(waits & ~before(waits), good.eq(8)),
      'a_word_has_only_samples_after_the_first_window',
    );
    assertAlways(
      good.lte(8) & given(good.lt(8), count.zeroExtend(4).eq(good)),
      'the_count_of_a_word',
    );
    assertAlways(given(~waits, ~data.or()), 'no_data_without_a_word');
    assertAlways(given(before(takesWord), ~waits), 'a_read_takes_the_word');
    assertAlways(
      given(
        ack & dataOut.or(),
        past(readsStatus) | past(readsData & waits & isOn & ~failed),
      ),
      'data_only_from_good_rings',
    );
    assertAlways(
      given(before(readsData & waits & isOn & ~failed), dataOut.eq(past(data))),
      'a_read_gives_the_word',
    );
    assertAlways(
      given(
        before(readsStatus),
        dataOut.getRange(4, 8).eq(past(ringFailed)) &
            dataOut[1].eq(past(failed)) &
            dataOut[0].eq(past(waits & isOn & ~failed)),
      ),
      'the_status_is_true',
    );
    assertAlways(
      given(before(failed), failed & ~waits),
      'a_failure_stays_and_clears_the_word',
    );
    assertAlways(given(~ack, ~dataOut.or()), 'no_data_without_an_answer');
    cover(before(readsData & waits & ~failed) & dataOut.or(), 'a_word');
    cover(before(waits) & failed, 'a_failure_with_a_word');
    cover(before(readsStatus & failed), 'the_status_of_a_failure');
  }
}
