import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'sdio_adma_bench.dart';

const _ctrlSampleFall = 1 << 8;
const _intDataCrc = 0x8;

/// Reads 2 blocks with CMD18 at CLK_DIV 0, one system clock per SD half
/// period. The card launches each bit on the rising edge when [hs] is true
/// (High Speed) and on the falling edge when false (Default Speed). Bit n
/// reaches the host pads [delayOf] (n) system clocks, 0 or half a period,
/// after its launch edge.
Future<({int intStatus, int bad})> _read({
  required bool hs,
  required bool sampleFall,
  required int Function(int) delayOf,
}) async {
  final b = AdmaBench(
    HarborFabricKind.axi4,
    64,
    burstBeats: 1,
    errBase: 0x1000000,
  );
  await b.start();
  Simulator.setMaxSimTime(400000000);
  await b.wr(admaCtrl, 0x01 | (1 << 4) | (sampleFall ? _ctrlSampleFall : 0));
  final blocks = [
    for (var k = 0; k < 2; k++)
      [for (var i = 0; i < 128; i++) (k << 20) + 0x10000 + i * 0x101],
  ];
  await b.wr(admaBlkSize, 512);
  await b.wr(0x58, blocks.length);
  await b.wr(admaAdmaAddr, 0x10000);
  await b.wr(admaCmd, 18 | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10));
  await b.cardReadBlocks(blocks, launchOnRise: hs, delayOf: delayOf);
  var bad = 0;
  for (var k = 0; k < blocks.length; k++) {
    for (var i = 0; i < 128; i++) {
      if (b.read32(0x10000 + k * 512 + i * 4) != blocks[k][i]) bad++;
    }
  }
  final st = await b.rd(admaIntStatus);
  await Simulator.endSimulation();
  return (intStatus: st, bad: bad);
}

void main() {
  group('fixed fall sample guard', () {
    HarborSdioController sdio(
      HarborSdioConfig config, {
      int clockFrequency = 0,
    }) => HarborSdioController(
      baseAddress: 0x60000000,
      config: config,
      clockFrequency: clockFrequency,
    );

    test('refuses High Speed with a 25 MHz SD clock', () {
      expect(
        () => sdio(
          const HarborSdioConfig(sampleReadOnFall: true),
          clockFrequency: 50000000,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('sampleReadOnFall'),
          ),
        ),
      );
    });

    test('refuses UHS above 12.5 MHz', () {
      expect(
        () => sdio(
          const HarborSdioConfig(
            maxSpeed: HarborSdioSpeed.sdr25,
            sampleReadOnFall: true,
          ),
          clockFrequency: 26000000,
        ),
        throwsArgumentError,
      );
    });

    test('takes High Speed when the SD clock stays at 12.5 MHz', () {
      expect(
        sdio(
          const HarborSdioConfig(sampleReadOnFall: true),
          clockFrequency: 25000000,
        ).maxSdClockHz,
        12500000,
      );
      expect(
        sdio(
          const HarborSdioConfig(
            sampleReadOnFall: true,
            maxFrequency: 12500000,
          ),
          clockFrequency: 100000000,
        ).maxSdClockHz,
        12500000,
      );
    });

    test('takes Default Speed at any SD clock', () {
      sdio(
        const HarborSdioConfig(
          maxSpeed: HarborSdioSpeed.defaultSpeed,
          sampleReadOnFall: true,
        ),
        clockFrequency: 100000000,
      );
    });

    test('takes High Speed when the edge is not fixed', () {
      sdio(const HarborSdioConfig(), clockFrequency: 100000000);
    });

    test('refuses at build when the clock rate comes late', () async {
      final s = sdio(const HarborSdioConfig(sampleReadOnFall: true))
        ..provideInputClockHz(50000000);
      await expectLater(s.build(), throwsArgumentError);
    });

    test('refuses at build from max-frequency without a clock rate', () async {
      final s = sdio(const HarborSdioConfig(sampleReadOnFall: true));
      await expectLater(s.build(), throwsArgumentError);
    });
  });

  group('read sample edge against the card launch edge', () {
    tearDown(() async => Simulator.reset());
    const t = Timeout(Duration(minutes: 20));

    // A delay of 0 or 1 system clock spans half an SD period at CLK_DIV 0.
    int early(int _) => 0;
    int late(int _) => 1;
    int sweep(int n) => (n * 7 + (n >> 3)) % 5 < 2 ? 1 : 0;
    final delays = {'an early': early, 'a late': late, 'a swept': sweep};

    for (final (mode, hs, fall) in [
      ('High Speed, rise sample', true, false),
      ('Default Speed, fall sample', false, true),
    ]) {
      for (final MapEntry(key: name, value: d) in delays.entries) {
        test('$mode passes with $name delay', () async {
          final r = await _read(hs: hs, sampleFall: fall, delayOf: d);
          expect(r.intStatus & _intDataCrc, 0);
          expect(r.bad, 0);
        }, timeout: t);
      }
    }

    for (final (mode, hs, fall) in [
      ('High Speed, fall sample', true, true),
      ('Default Speed, rise sample', false, false),
    ]) {
      test('$mode fails with a swept delay', () async {
        final r = await _read(hs: hs, sampleFall: fall, delayOf: sweep);
        expect(r.intStatus & _intDataCrc, _intDataCrc);
        expect(r.bad, greaterThan(0));
      }, timeout: t);
    }
  });
}
