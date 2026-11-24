import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _kintex = HarborFpgaTarget.kintex7(device: 'xc7k325t', package: 'ffg900');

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

/// The JEDEC times convert to clocks at the CK period the tree realises.
void main() {
  tearDown(Simulator.reset);

  test('the KC705 tree at 333.33 MHz sets the period of the build', () {
    final mhz = _realisedMhz(333333333);
    final ddr = _ddr(ddrCkMhz: mhz, fastSim: false);
    expect(ddr.ckPeriodPs, (1e6 / mhz).floor());
    expect(ddr.board.tCkPs, ddr.ckPeriodPs);
    expect(ddr.ddrCkMhz, mhz);
  });

  test('a CK above the request gives a shorter period', () {
    final mhz = _realisedMhz(303030303);
    final ddr = _ddr(ddrCkMhz: mhz);
    expect(mhz, greaterThanOrEqualTo(303.03));
    expect(ddr.ckPeriodPs, (1e6 / mhz).floor());
    expect(ddr.ckPeriodPs, lessThanOrEqualTo(3300));
  });

  test('a realised CK of 303.70 MHz times the parts at 3292 ps', () {
    final ddr = _ddr(ddrCkMhz: 303.70);
    expect(ddr.ckPeriodPs, 3292);
    final atRequest = Ddr3Timings.forPart(
      ddr.config.speedBin,
      ddr.config.density,
      3300,
      deviceWidth: 8,
    ).clocks(3300);
    final atRealised = Ddr3Timings.forPart(
      ddr.config.speedBin,
      ddr.config.density,
      ddr.ckPeriodPs,
      deviceWidth: 8,
    ).clocks(ddr.ckPeriodPs);
    // A shorter period never gives fewer clocks.
    expect(atRealised.tRfc, greaterThanOrEqualTo(atRequest.tRfc));
  });

  test('a period from the request that the tree does not give throws', () {
    expect(
      () => _ddr(ddrCkMhz: 303.70, ckPeriodPs: 3300),
      throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'ckPeriodPs')),
    );
    // A rounded period of the realised rate is accepted.
    expect(_ddr(ddrCkMhz: 303.70, ckPeriodPs: 3293).ckPeriodPs, 3292);
  });

  test('a board for another period throws', () {
    expect(
      () => HarborDdr3(
        board: HarborDdr3Board.kc705(),
        baseAddress: 0,
        clockHz: 83333333,
        target: _kintex,
        ddrCkMhz: 303.70,
        fastSim: true,
        useSpd: false,
      ),
      throwsArgumentError,
    );
  });
}
