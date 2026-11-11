import 'package:harbor/src/bus/port/fabric_kind.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:test/test.dart';

import 'ddr3_core_bench.dart';
import 'ddr3_core_test.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  group('random traffic against a reference memory', () {
    test('tilelink, 1:4, two ranks', () async {
      await traffic(
        const Ddr3CoreSetup(
          'tl_x4_r2',
          config: arty2,
          kind: HarborFabricKind.tilelink,
          mirror: true,
        ),
        n: 100,
      );
    });

    test('tilelink, 1:8, one rank', () async {
      await traffic(
        const Ddr3CoreSetup(
          'tl_x8_r1',
          config: arty,
          kind: HarborFabricKind.tilelink,
          ratio: 8,
        ),
        n: 100,
      );
    });

    test('axi4 64-bit on the kc705 geometry, 1:4, two ranks', () async {
      await traffic(
        Ddr3CoreSetup(
          'axi_kc705',
          config: const HarborDdrConfig.kc705(),
          waistBits: 64,
          idWidth: 2,
          sizeBytes: 1 << 34,
          mirror: true,
          rttNom: Ddr3Rtt.rzq6,
        ),
        n: 100,
      );
    });
  });
}
