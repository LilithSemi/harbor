import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_ecp5.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_phy_ecp5_top.dart';

int count(String sv, String prim) => RegExp(
  '^\\s*$prim\\s+(#\\(|\\w+\\s*\\()',
  multiLine: true,
).allMatches(sv).length;

/// Parameter blocks of every [prim] instance.
List<String> params(String sv, String prim) => [
  for (final m in RegExp(
    '^\\s*$prim\\s+#\\((.*?)\\)\\s*\\w+\\s*\\(',
    multiLine: true,
    dotAll: true,
  ).allMatches(sv))
    m.group(1)!,
];

Ddr3PhyEcp5 standIn(
  Ddr3PhyEcp5Config p, {
  HarborDdrConfig ddr = const HarborDdrConfig.orangeCrab(),
  Ddr3PhyEcp5Fault fault = Ddr3PhyEcp5Fault.none,
}) => Ddr3PhyEcp5(
  Logic(),
  Logic(),
  dfi: Ddr3Dfi(Ddr3PhyEcp5.dfiFor(ddr, p)),
  config: p,
  standIn: true,
  fault: fault,
);

void main() {
  tearDown(() async => Simulator.reset());

  test('OrangeCrab: 16-bit, one rank, primitives and parameters', () async {
    const p = Ddr3PhyEcp5Config.orangeCrab();
    final top = Ddr3PhyEcp5Top(const HarborDdrConfig.orangeCrab(), p);
    await top.build();
    final sv = top.dumpSystemVerilog();
    const dq = 16, lanes = 2;
    // RESET#, CKE, ODT, RAS#, CAS#, WE#, BA 3, A 13.
    const cmd = 1 + 1 + 1 + 3 + 3 + 13;
    expect(count(sv, 'EHXPLLL'), 1);
    expect(count(sv, 'ECLKBRIDGECS'), 1);
    // Both bridge clock inputs come from the CK net, so the placer can route
    // each by dedicated edge clock routing.
    final bridge = RegExp(r'ECLKBRIDGECS[^;]*;').firstMatch(sv)!.group(0)!;
    final clk0 = RegExp(r'\.CLK0\((\w+)\)').firstMatch(bridge)!.group(1);
    expect(bridge, contains('.CLK1($clk0)'));
    expect(count(sv, 'ECLKSYNCB'), 1);
    expect(count(sv, 'CLKDIVF'), 1);
    expect(count(sv, 'DDRDLLA'), 1);
    expect(count(sv, 'DQSBUFM'), lanes);
    expect(count(sv, 'DELAYF'), dq);
    expect(count(sv, 'IDDRX2DQA'), dq);
    expect(count(sv, 'ODDRX2DQA'), dq + lanes);
    expect(count(sv, 'TSHX2DQA'), dq);
    expect(count(sv, 'ODDRX2DQSB'), lanes);
    expect(count(sv, 'TSHX2DQSA'), lanes);
    // CK and CK# each have an ODDRX2F.
    expect(count(sv, 'ODDRX2F'), 2);
    expect(sv, contains('ck_oddr'));
    expect(sv, contains('ckn_oddr'));
    expect(count(sv, 'ODDRX1F'), cmd);
    expect(count(sv, 'OSHX2A'), 1);
    expect(count(sv, 'BB'), dq + lanes);
    // CK, CK# and CS# leave through DELAYG in DQS_CMD_CLK mode (TN-02035
    // Figure 6.10).
    final dg = params(sv, 'DELAYG');
    expect(dg.length, 3);
    for (final s in dg) {
      expect(s, contains('.DEL_MODE("DQS_CMD_CLK")'));
    }
    for (final s in params(sv, 'DELAYF')) {
      expect(s, contains('.DEL_MODE("USER_DEFINED")'));
      expect(s, contains('.DEL_VALUE(0)'));
    }
    expect(params(sv, 'CLKDIVF').single, contains('.DIV("2.0")'));
    // DQSBUFM keeps the factory 90 degree delays.
    expect(sv, isNot(contains('DQS_LI_DEL')));
    expect(sv, isNot(contains('DQS_LO_DEL')));
    expect(sv, isNot(contains('IDELAYE2')));
    final phy = top.phy;
    expect(phy.output('ddr3_addr').width, 13);
    expect(phy.output('ddr3_ba').width, 3);
    expect(phy.output('ddr3_cs_n').width, 1);
    expect(phy.output('ddr3_dm').width, lanes);
    expect(phy.output('ddr3_ck').width, 1);
    expect(phy.output('ddr3_ck_n').width, 1);
    expect(phy.inOut('ddr3_dq').width, dq);
    expect(phy.inOut('ddr3_dqs').width, lanes);
    expect(phy.input('dfi_wrdata').width, 2 * dq * 4);
    expect(phy.input('dfi_dly_value').width, 8);
    expect(phy.output('phy_init_err').width, 2);
    expect(phy.dfiConfig.gateTaps, 32);
    expect(phy.dfiConfig.wrdataLead, 1);
    expect(phy.dfiConfig.tphyRdlat, Ddr3PhyEcp5.readLatencySlots(p));
    expect(phy.config.dmRemapping, [1, 0]);
  });

  test('definitionName differs per parameter set', () {
    const a = Ddr3PhyEcp5Config.orangeCrab();
    const b = Ddr3PhyEcp5Config(tCkPs: 2500, eclkBridge: true);
    const u = Ddr3PhyEcp5Config.orangeCrab();
    final names = {
      standIn(a).definitionName,
      standIn(b).definitionName,
      standIn(a, fault: Ddr3PhyEcp5Fault.noPause).definitionName,
      standIn(
        const Ddr3PhyEcp5Config(tCkPs: 2500, updateCycles: 4096),
      ).definitionName,
    };
    expect(names.length, 4);
    expect(standIn(u).definitionName, standIn(a).definitionName);
  });

  test('builds it cannot do throw', () {
    const p = Ddr3PhyEcp5Config.orangeCrab();
    const ddr = HarborDdrConfig.orangeCrab();
    Ddr3PhyEcp5 phy(Ddr3DfiConfig c) => Ddr3PhyEcp5(
      Logic(),
      Logic(),
      dfi: Ddr3Dfi(c),
      config: p,
      standIn: true,
    );
    final base = Ddr3PhyEcp5.dfiFor(ddr, p);
    Ddr3DfiConfig with8(Ddr3DfiConfig c, {int ratio = 4, int ranks = 1}) =>
        Ddr3DfiConfig(
          ratio: ratio,
          ranks: ranks,
          rowWidth: c.rowWidth,
          colWidth: c.colWidth,
          dataWidth: c.dataWidth,
          perBitRead: true,
          gateTaps: c.gateTaps,
          tphyWrlat: ratio == 8 ? 4 : 0,
          wrdataLead: 1,
          tphyRdlat: c.tphyRdlat,
          tPhyupdResp: c.tPhyupdResp,
          rdWrGap: c.rdWrGap,
          wrRdGap: c.wrRdGap,
        );
    Matcher says(String m) => throwsA(
      isA<ArgumentError>().having(
        (e) => '${e.message}',
        'message',
        contains(m),
      ),
    );
    expect(() => phy(with8(base, ratio: 8)), says('this PHY is 4:1 only'));
    expect(() => phy(with8(base, ranks: 2)), says('drives one rank'));
    // A build with primitives needs the PLL lock.
    expect(
      () => Ddr3PhyEcp5(
        Logic(),
        Logic(),
        dfi: Ddr3Dfi(base),
        config: p,
        clocks: Ddr3PhyEcp5Clocks(ck: Logic(), ckMhz: 400, ctrlMhz: 100),
        pads: Ddr3Ecp5Pads(dq: LogicNet(width: 16), dqs: LogicNet(width: 2)),
      ),
      says('PLL lock'),
    );
    expect(
      () => phy(Ddr3PhyEcp5.dfiFor(ddr, p, writeLeveling: true)),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('write leveling'),
        ),
      ),
    );
    expect(
      () => Ddr3PhyEcp5Config(tCkPs: 2500, maxRoundTripPs: 20000).validate(),
      throwsArgumentError,
    );
    expect(
      () =>
          const Ddr3PhyEcp5Config(tCkPs: 2500, dmRemapping: [0, 0]).validate(),
      throwsArgumentError,
    );
    // CK / 2 as the controller clock is not DFI ratio 4.
    expect(
      () => Ddr3PhyEcp5(
        Logic(),
        Logic(),
        dfi: Ddr3Dfi(base),
        config: p,
        standIn: true,
        clocks: Ddr3PhyEcp5Clocks(ck: Logic(), ckMhz: 400, ctrlMhz: 200),
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('CK / 4'),
        ),
      ),
    );
  });
}
