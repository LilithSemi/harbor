import 'package:harbor/src/peripherals/ddr3/ddr3_config.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_phy_xilinx_top.dart';

int count(String sv, String prim) => RegExp(
  '^\\s*$prim\\s+(#\\(|\\w+\\s*\\()',
  multiLine: true,
).allMatches(sv).length;

/// Instances with the IODELAY_GROUP of the PHY.
int groups(String sv) =>
    RegExp(r'\(\* IODELAY_GROUP = "ddr3_iodelay" \*\)').allMatches(sv).length;

/// Parameter blocks of every [prim] instance.
List<String> params(String sv, String prim) => [
  for (final m in RegExp(
    '^\\s*$prim\\s+#\\((.*?)\\)\\s*\\w+\\s*\\(',
    multiLine: true,
    dotAll: true,
  ).allMatches(sv))
    m.group(1)!,
];

void main() {
  tearDown(() async => Simulator.reset());

  test('AX7203: HR bank, 32-bit, no ODELAYE2', () async {
    final top = Ddr3PhyXilinxTop(const HarborDdrConfig.ax7203(), ax7203Phy);
    await top.build();
    final sv = top.dumpSystemVerilog();
    const dq = 32, lanes = 4;
    // CK, RESET#, CKE, CS#, ODT, RAS#, CAS#, WE#, BA 3, A 15.
    const cmd = 1 + 1 + 1 + 1 + 1 + 3 + 3 + 15;
    expect(count(sv, 'IDELAYE2'), dq + lanes);
    expect(count(sv, 'ODELAYE2'), 0);
    expect(count(sv, 'ISERDESE2'), dq + lanes);
    expect(count(sv, 'OSERDESE2'), dq + 2 * lanes + cmd);
    expect(count(sv, 'IDELAYCTRL'), 1);
    expect(groups(sv), dq + lanes + 1);
    expect(count(sv, 'IOBUF'), dq);
    expect(count(sv, 'IOBUFDS'), lanes);
    expect(count(sv, 'OBUFDS'), 1);
    expect(count(sv, 'OBUF'), cmd - 1 + lanes);
    for (final p in params(sv, 'IDELAYE2')) {
      expect(p, contains('.IDELAY_TYPE("VAR_LOAD")'));
      expect(p, contains('.REFCLK_FREQUENCY(200.0)'));
    }
    final ser = params(sv, 'ISERDESE2');
    for (final p in ser) {
      expect(p, contains('.DATA_RATE("DDR")'));
      expect(p, contains('.DATA_WIDTH(8)'));
      expect(p, contains('.INTERFACE_TYPE("NETWORKING")'));
      expect(p, contains('.SERDES_MODE("MASTER")'));
    }
    final oser = params(sv, 'OSERDESE2');
    expect(oser.where((p) => p.contains('.DATA_WIDTH(4)')).length, cmd - 1);
    expect(
      oser.where((p) => p.contains('.DATA_RATE_TQ("BUF")')).length,
      oser.length,
    );
    for (final p in oser.where((p) => p.contains('.DATA_WIDTH(8)'))) {
      expect(p, contains('.DATA_RATE_OQ("DDR")'));
      expect(p, contains('.TRISTATE_WIDTH(1)'));
      expect(p, contains('.SERDES_MODE("MASTER")'));
    }
    expect(top.phy.output('ddr3_addr').width, 15);
    expect(top.phy.output('ddr3_dm').width, lanes);
    expect(top.phy.inOut('ddr3_dq').width, dq);
    expect(top.phy.input('dfi_wrdata').width, 2 * dq * 4);
  });

  test('a PHY with no IDELAYCTRL takes RDY and gives RST', () async {
    final top = Ddr3PhyXilinxTop(
      const HarborDdrConfig.ax7203(),
      ax7203Phy,
      idelayCtrl: false,
    );
    await top.build();
    final sv = top.dumpSystemVerilog();
    const dq = 32, lanes = 4;
    expect(count(sv, 'IDELAYCTRL'), 0);
    expect(groups(sv), 0);
    expect(
      RegExp(r'\(\* IODELAY_GROUP = "harbor_iodelay" \*\)').allMatches(sv),
      hasLength(dq + lanes),
    );
    expect(top.phy.inputs, isNot(contains('ref_clk')));
    expect(top.phy.inputs, contains('idelayctrl_rdy'));
    expect(top.phy.outputs, contains('idelayctrl_rst'));
    expect(
      () => Ddr3PhyXilinxTop(
        const HarborDdrConfig.kc705(),
        kc705Phy,
        idelayCtrl: false,
        name: 'top3',
      ),
      throwsArgumentError,
    );
  });

  test(
    'KC705: HP bank, 64-bit, two ranks, ODELAYE2 on DQ, DM and DQS',
    () async {
      final top = Ddr3PhyXilinxTop(const HarborDdrConfig.kc705(), kc705Phy);
      await top.build();
      final sv = top.dumpSystemVerilog();
      const dq = 64, lanes = 8;
      // CK 2, RESET#, CKE 2, CS# 2, ODT 2, RAS#, CAS#, WE#, BA 3, A 16.
      const cmd = 2 + 1 + 2 + 2 + 2 + 3 + 3 + 16;
      expect(count(sv, 'IDELAYE2'), dq + lanes);
      expect(count(sv, 'ODELAYE2'), dq + 2 * lanes);
      expect(count(sv, 'ISERDESE2'), dq + lanes);
      expect(count(sv, 'OSERDESE2'), dq + 2 * lanes + cmd);
      expect(count(sv, 'IDELAYCTRL'), 3);
      expect(count(sv, 'OBUFDS'), 2, reason: 'one CK pair for each rank');
      expect(top.phy.output('ddr3_ck_p').width, 2);
      expect(groups(sv), dq + lanes + dq + 2 * lanes + 3);
      for (final p in params(sv, 'ODELAYE2')) {
        expect(p, contains('.ODELAY_TYPE("VAR_LOAD")'));
        expect(p, contains('.REFCLK_FREQUENCY(200.0)'));
        expect(p, isNot(contains('.CLKIN(')), reason: 'CLKIN stays open');
      }
      expect(top.phy.output('ddr3_cs_n').width, 2);
      expect(top.phy.output('ddr3_addr').width, 16);
      expect(top.phy.inOut('ddr3_dqs_p').width, lanes);
      expect(top.phy.input('dfi_cs_n').width, 2 * 4);
    },
  );

  test('definition names differ per config, and bad seams throw', () {
    const ax = HarborDdrConfig.ax7203();
    const kc = HarborDdrConfig.kc705();
    String name(HarborDdrConfig c, Ddr3PhyXilinxConfig p, {bool s = false}) {
      final d = Ddr3Dfi(Ddr3PhyXilinx.dfiFor(c, p));
      return Ddr3PhyXilinx(
        Logic(),
        Logic(),
        dfi: d,
        config: p,
        standIn: true,
      ).definitionName;
    }

    final names = {
      name(ax, ax7203Phy),
      name(kc, kc705Phy),
      name(kc, const Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hp, tCkPs: 1875)),
    };
    expect(names.length, 3);

    Ddr3PhyXilinx build(Ddr3DfiConfig c, Ddr3PhyXilinxConfig p) =>
        Ddr3PhyXilinx(
          Logic(),
          Logic(),
          dfi: Ddr3Dfi(c),
          config: p,
          standIn: true,
        );
    final good = Ddr3PhyXilinx.dfiFor(kc, kc705Phy);
    Ddr3DfiConfig withRatio(int r) => Ddr3DfiConfig.fromConfig(
      kc,
      ratio: r,
      writeLeveling: true,
      hasOdelay: true,
      perBitRead: true,
      perBitWrite: true,
      gateTaps: 96,
      tphyRdlat: 64,
      rankGap: good.rankGap,
      rdWrGap: good.rdWrGap,
      wrRdGap: good.wrRdGap,
    );
    expect(
      () => build(withRatio(8), kc705Phy),
      throwsA(
        isA<ArgumentError>().having((e) => '$e', 'msg', contains('4:1 only')),
      ),
    );
    expect(build(withRatio(4), kc705Phy), isNotNull);
    // Too small a rank gap or read latency, or an ODELAY seam on HR.
    expect(
      () => build(
        Ddr3DfiConfig.fromConfig(
          kc,
          writeLeveling: true,
          hasOdelay: true,
          perBitRead: true,
          perBitWrite: true,
          gateTaps: 96,
          tphyRdlat: good.tphyRdlat,
          rdWrGap: good.rdWrGap,
          wrRdGap: good.wrRdGap,
        ),
        kc705Phy,
      ),
      throwsArgumentError,
    );
    expect(
      () => build(
        Ddr3DfiConfig.fromConfig(
          kc,
          hasOdelay: true,
          perBitRead: true,
          perBitWrite: true,
          gateTaps: 96,
          rankGap: good.rankGap,
          rdWrGap: good.rdWrGap,
          wrRdGap: good.wrRdGap,
        ),
        kc705Phy,
      ),
      throwsArgumentError,
    );
    expect(
      () => build(Ddr3PhyXilinx.dfiFor(kc, kc705Phy), ax7203Phy),
      throwsArgumentError,
    );
    Ddr3DfiConfig gaps(int rw, int wr) => Ddr3DfiConfig.fromConfig(
      kc,
      writeLeveling: true,
      hasOdelay: true,
      perBitRead: true,
      perBitWrite: true,
      gateTaps: 96,
      tphyRdlat: good.tphyRdlat,
      rankGap: good.rankGap,
      rdWrGap: rw,
      wrRdGap: wr,
    );
    expect(
      () => build(gaps(good.rdWrGap - 1, good.wrRdGap), kc705Phy),
      throwsArgumentError,
    );
    expect(
      () => build(gaps(good.rdWrGap, good.wrRdGap - 1), kc705Phy),
      throwsArgumentError,
    );
    // A round trip the gate range cannot cover.
    expect(
      () => build(
        good,
        const Ddr3PhyXilinxConfig(
          bank: Ddr3XilinxBank.hp,
          tCkPs: 2500,
          maxRoundTripPs: 20000,
        ),
      ),
      throwsArgumentError,
    );
    // At 300 MHz a fine step is 3 taps and 11 of them pass the 31 taps of
    // the DQS IDELAYE2. At 333 MHz they fit.
    expect(
      () => const Ddr3PhyXilinxConfig(
        bank: Ddr3XilinxBank.hp,
        tCkPs: 3333,
      ).validate(),
      throwsArgumentError,
    );
    const Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hr, tCkPs: 3000).validate();
    expect(good.rankGap, 17);
    expect(good.rdWrGap, 11);
    expect(good.wrRdGap, 11);
    expect(good.tphyRdlat, 40);
    // One word of read slack: 8 more half tCK of gate on each side, a cycle
    // more latency and larger gaps.
    const slack = Ddr3PhyXilinxConfig(
      bank: Ddr3XilinxBank.hp,
      tCkPs: 2500,
      idelayBanks: 3,
      readSlack: 1,
    );
    final s1 = Ddr3PhyXilinx.dfiFor(kc, slack);
    expect(s1.gateTaps, 288);
    expect(s1.tphyRdlat, 44);
    expect(s1.rdWrGap, 15);
    expect(s1.wrRdGap, 15);
    expect(s1.rankGap, 25);
    expect(build(s1, slack), isNotNull);
    expect(() => build(good, slack), throwsArgumentError);
  });
}
