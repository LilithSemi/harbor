// The real-time read wait under the bound with the real-time reads moved
// against the long bursts of the other masters. The wait depends on how
// many pieces the slave holds ahead of the read, so each start phase is a
// case of its own.

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'axi4_fabric_harness.dart';
import 'realtime_qos_axi4_harness.dart';

void main() {
  tearDown(() async => Simulator.reset());

  forEachPipeline((p) {
    for (final t in HarborFabricTopology.values) {
      test(
        'axi4 ${t.name}, a real-time master reads an AXI4-Lite slave',
        () async {
          await rtTiming(t, rtMasters, rtLiteSlaves, rtCap);
        },
      );
    }
    for (final t in HarborFabricTopology.values) {
      // The slave keeps one slave ID for the real-time masters.
      test('axi4 ${t.name}, a slave with fewer IDs than requests', () async {
        await rtTiming(t, rtMasters, rtFewIdSlaves, rtCap);
      });
      test('axi4 ${t.name}, two real-time masters share the kept slave '
          'ID', () async {
        await rtTiming(t, rtMasters2, rtFewIdSlaves, rtCap);
      });
      // The bound assumes one ID in flight per real-time master at a slave
      // with a kept slave ID. This case sends two and checks the bound
      // anyway.
      test('axi4 ${t.name}, a real-time master with two IDs in flight at '
          'a kept slave ID', () async {
        await rtTiming(t, rtMasters, rtFewIdSlaves, rtCap, rtIds: 2);
      });
    }
    for (var shift = 1; shift <= 6; shift++) {
      test('axi4 shared, 2 slaves, reads moved by $shift cycles', () async {
        await rtTiming(
          HarborFabricTopology.shared,
          rtMasters,
          rtTwoSlaves,
          rtCap,
          shift: shift,
        );
      });
    }
  });
}
