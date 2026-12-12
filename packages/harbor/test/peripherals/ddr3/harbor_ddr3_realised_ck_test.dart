import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _kintex = HarborFpgaTarget.kintex7(device: 'xc7k325t', package: 'ffg900');

/// A realised CK above 333.33 MHz whose period is not a whole ps.
const _synthMhz = 350.3;

/// The CK the KC705 tree realises for a request of [ckHz].
double _realisedMhz(int ckHz) {
  final board = HarborBoard.get('kc705');
  final soc = HarborSoC(
    name: 'RealisedCk',
    compatible: 'test,realised-ck',
    target: board.fpgaTarget(pins: ['clk', 'clk_n']),
    clocks: const [
      HarborClockConfig(
        name: 'core',
        rate: HarborFixedClockRate(50000000),
        sourceFrequency: 200000000,
        source: HarborClockSource.ddr3Core,
      ),
    ],
    xilinxDdr3Tree: XilinxDdr3TreeSpec.kc705(
      coreClkHz: 50000000,
      ddrCkHz: ckHz,
    ),
  );
  return soc.xilinxDdr3Clocks!.ddrCkMhz;
}

HarborDdr3 _ddr({double? ddrCkMhz, int? ckPeriodPs, bool fastSim = true}) =>
    HarborDdr3(
      config: const HarborDdrConfig.kc705(),
      baseAddress: 0x80000000,
      clockHz: 83333333,
      target: _kintex,
      ddrCkMhz: ddrCkMhz,
      ckPeriodPs: ckPeriodPs,
      fastSim: fastSim,
      phyStandIn: !fastSim,
      useSpd: false,
    );

Matcher _floor() => throwsA(
  isA<ArgumentError>().having(
    (e) => '${e.message}',
    'message',
    contains('333.33 MHz'),
  ),
);

/// The JEDEC times convert to clocks at the CK period the tree realises.
void main() {
  tearDown(Simulator.reset);

  test('the KC705 tree at 333.33 MHz sets the period of the build', () {
    final mhz = _realisedMhz(333333333);
    final ddr = _ddr(ddrCkMhz: mhz, fastSim: false);
    expect(ddr.ckPeriodPs, (1e6 / mhz).floor());
    expect(ddr.ckPeriodPs, lessThanOrEqualTo(3000));
    expect(ddr.board.tCkPs, ddr.ckPeriodPs);
    expect(ddr.ddrCkMhz, mhz);
  });

  test('a realised CK that is not a whole ps rounds the period down', () {
    final ddr = _ddr(ddrCkMhz: _synthMhz);
    // 1e6 / 350.3 is 2854.70 ps.
    expect(ddr.ckPeriodPs, 2854);
    final t = Ddr3Timings.forPart(
      ddr.config.speedBin,
      ddr.config.density,
      ddr.ckPeriodPs,
      deviceWidth: 8,
    );
    // The times round up at 2854 ps. tREFI rounds down at 2854.70 ps:
    // 7800000 / 2854.70 is 2732.3, where 2854 ps would give 2733.
    final preset = ddr.controller.timers.preset;
    expect(preset.tRefi, 2732);
    expect(preset.tRfc, t.clocks(ddr.ckPeriodPs).tRfc);
  });

  test('a CK below 333.33 MHz is refused', () {
    expect(() => _ddr(ddrCkMhz: _realisedMhz(303030303)), _floor());
    expect(() => _ddr(ddrCkMhz: 333.0), _floor());
    expect(() => _ddr(ckPeriodPs: 3300), _floor());
  });

  test('a period from the request that the tree does not give throws', () {
    expect(
      () => _ddr(ddrCkMhz: _synthMhz, ckPeriodPs: 3000),
      throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'ckPeriodPs')),
    );
    // A rounded period of the realised rate is accepted.
    expect(_ddr(ddrCkMhz: _synthMhz, ckPeriodPs: 2855).ckPeriodPs, 2854);
  });

  test('a board for another period throws', () {
    expect(
      () => HarborDdr3(
        board: HarborDdr3Board.kc705(),
        baseAddress: 0,
        clockHz: 83333333,
        target: _kintex,
        ddrCkMhz: _synthMhz,
        fastSim: true,
        useSpd: false,
      ),
      throwsArgumentError,
    );
  });
}
