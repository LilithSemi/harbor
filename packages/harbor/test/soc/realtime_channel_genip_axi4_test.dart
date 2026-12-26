// The genip shaped SoC on a Axi4 fabric: the display read stays under the
// summed channel and converge bound.

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'realtime_channel_genip_harness.dart';

void main() {
  tearDown(() async => Simulator.reset());
  test('genip axi4: the display read stays under the summed bound', () async {
    await runGenip(HarborFabricKind.axi4);
  });
  for (final channels in HarborLinkSliceChannels.values) {
    test('genip axi4: the bound holds with ${channels.name} link '
        'slices', () async {
      await runGenip(HarborFabricKind.axi4, slice: channels);
    });
  }
  for (final fabrics in [
    {'fabric_primary'},
    {'fabric_primary', 'converge_mem'},
  ]) {
    test('genip axi4: the bound holds with registered responses in '
        '${fabrics.join(' and ')}', () async {
      await runGenip(HarborFabricKind.axi4, registerResponses: fabrics);
    });
  }
  test('genip axi4: the bound holds with registered responses and response '
      'link slices', () async {
    await runGenip(
      HarborFabricKind.axi4,
      slice: HarborLinkSliceChannels.responses,
      registerResponses: {'fabric_primary'},
    );
  });
}
