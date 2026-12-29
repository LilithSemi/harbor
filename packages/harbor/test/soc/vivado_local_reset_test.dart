import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

void main() {
  tearDown(() async => Simulator.reset());

  test(
    'a Vivado KC705 SoC with a local reset keeps each branch flop',
    () async {
      final board = HarborBoard.get('kc705:toolchain=vivado');
      final soc = HarborSoC(
        name: 'LocalResetSoc',
        compatible: 'test,local-reset',
        target: board.fpgaTarget(pins: ['clk', 'clk_n']),
        localResetDomains: const {'bus'},
        clocks: [
          HarborClockConfig.fixed(
            name: 'sys',
            frequency: 100000000,
            sourceFrequency: 200000000,
          ),
          HarborClockConfig.fixed(
            name: 'bus',
            frequency: 50000000,
            sourceFrequency: 200000000,
          ),
        ],
      );
      soc.addPeripheral(
        HarborSram(baseAddress: 0x80000000, size: 0x1000, busAddressWidth: 32),
        clockDomainName: 'bus',
      );
      final dir = Directory.systemTemp.createTempSync('harbor_vivado_reset_');
      try {
        await soc.generateAll(dir, docs: false);
        final branch = dir
            .listSync(recursive: true)
            .whereType<File>()
            .where(
              (f) => RegExp(
                r'HarborRegisteredResetBranch.*\.sv$',
              ).hasMatch(f.path),
            )
            .toList();
        expect(branch, isNotEmpty);
        for (final f in branch) {
          expect(
            f.readAsStringSync(),
            contains(RegExp(r'\(\* DONT_TOUCH = "TRUE" \*\) logic reset_q;')),
          );
        }
      } finally {
        dir.deleteSync(recursive: true);
      }
    },
  );

  test('an openXC7 build does not get the attribute', () async {
    final soc = HarborSoC(
      name: 'LocalResetOpen',
      compatible: 'test,local-reset',
      target: HarborBoard.get('kc705').fpgaTarget(pins: ['clk', 'clk_n']),
      localResetDomains: const {'bus'},
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 100000000,
          sourceFrequency: 200000000,
        ),
        HarborClockConfig.fixed(
          name: 'bus',
          frequency: 50000000,
          sourceFrequency: 200000000,
        ),
      ],
    );
    soc.addPeripheral(
      HarborSram(baseAddress: 0x80000000, size: 0x1000, busAddressWidth: 32),
      clockDomainName: 'bus',
    );
    final dir = Directory.systemTemp.createTempSync('harbor_open_reset_');
    try {
      await soc.generateAll(dir, docs: false);
      final all = dir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.sv'))
          .map((f) => f.readAsStringSync())
          .join('\n');
      expect(all, isNot(contains('DONT_TOUCH')));
      expect(all, contains('reset_q'));
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  test('a reset request goes through a two flop synchronizer', () async {
    final request = Logic(name: 'request');
    final soc = HarborSoC(
      name: 'RequestSoc',
      compatible: 'test,request',
      resetRequest: request,
      target: HarborBoard.get(
        'kc705:toolchain=vivado',
      ).fpgaTarget(pins: ['clk', 'clk_n'], extraPins: {'go': 'Y21 LVCMOS25'}),
      clocks: [
        HarborClockConfig.fixed(
          name: 'sys',
          frequency: 100000000,
          sourceFrequency: 200000000,
        ),
      ],
    );
    soc.createPort('go', PortDirection.input);
    request <= soc.input('go');
    soc.addPeripheral(
      HarborSram(baseAddress: 0x80000000, size: 0x1000, busAddressWidth: 32),
    );
    final dir = Directory.systemTemp.createTempSync('harbor_vivado_req_');
    try {
      await soc.generateAll(dir, docs: false);
      final top = File('${dir.path}/rtl/RequestSoc.sv').readAsStringSync();
      expect(top, contains('resetRequestSync'));
      expect(top, isNot(contains('resetRequestQ')));
      expect(File('${dir.path}/rtl/HarborCdcSync.sv').existsSync(), isTrue);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });
}
