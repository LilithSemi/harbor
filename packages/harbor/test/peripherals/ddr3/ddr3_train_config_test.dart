import 'package:harbor/src/bus/port/register_waist.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_jedec.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_timers.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'ddr3_phy_xilinx_update.dart' show phyCases;
import 'ddr3_train_bench.dart';

Ddr3Train build({
  Ddr3Rtt rtt = Ddr3Rtt.off,
  HarborRegisterWaist? window,
  Ddr3TrainConfig train = const Ddr3TrainConfig(),
  int tPhyupdResp = 256,
  int? wrdataLead,
  int delayWidth = 8,
  int dlyAckMax = 0,
}) {
  final cfg = kc705Small;
  final dfi = Ddr3DfiConfig.fromConfig(
    cfg,
    writeLeveling: true,
    hasOdelay: true,
    gateTaps: 32,
    tPhyupdResp: tPhyupdResp,
    wrdataLead: wrdataLead,
    delayWidth: delayWidth,
    dlyAckMax: dlyAckMax,
  );
  final clk = Logic();
  final reset = Logic();
  final timers = Ddr3Timers(
    clk,
    reset,
    preset: cfg.timings.clocks(),
    geometry: Ddr3Geometry.fromConfig(cfg),
    maxGeometry: Ddr3Geometry.fromConfig(cfg),
    baseBits: 4,
  );
  return Ddr3Train(
    clk,
    reset,
    start: Logic(),
    geoRanks: timers.geo(Ddr3GeomField.ranks),
    timers: timers,
    rddata: Logic(width: 2 * dfi.dataWidth * dfi.ratio),
    rddataValid: Logic(width: dfi.ratio),
    wrlvlResp: Logic(width: dfi.lanes),
    wrlvlRespValid: Logic(),
    rdlvlResp: Logic(width: dfi.lanes),
    dlyAck: Logic(),
    phyupdReq: Logic(),
    tCkPs: cfg.tCkPs,
    preset: cfg.timings.clocks(),
    window: window,
    dfi: dfi,
    train: window == null
        ? train
        : const Ddr3TrainConfig(runtimeTrainable: true),
    rttNom: rtt,
  );
}

void main() {
  test('leveling takes only Rtt_Nom RZQ/2, /4 and /6', () {
    for (final r in [Ddr3Rtt.off, Ddr3Rtt.rzq2, Ddr3Rtt.rzq4, Ddr3Rtt.rzq6]) {
      build(rtt: r);
    }
    for (final r in [Ddr3Rtt.rzq8, Ddr3Rtt.rzq12]) {
      expect(() => build(rtt: r), throwsArgumentError);
    }
  });

  test('the window is 32-bit with at least 6 address bits', () {
    expect(
      () => build(window: HarborRegisterWaist(addressWidth: 6, dataWidth: 64)),
      throwsArgumentError,
    );
    expect(
      () => build(window: HarborRegisterWaist(addressWidth: 5, dataWidth: 32)),
      throwsArgumentError,
    );
    final a = build(
      window: HarborRegisterWaist(addressWidth: 6, dataWidth: 32),
    );
    final b = build(
      window: HarborRegisterWaist(addressWidth: 8, dataWidth: 32),
    );
    expect(a.definitionName, isNot(b.definitionName));
  });

  test('a primitive must end before tPhyupdResp', () {
    expect(() => build(tPhyupdResp: 100), throwsArgumentError);
    expect(
      () => build(train: const Ddr3TrainConfig(respTimeout: 4)),
      throwsArgumentError,
    );
  });

  test('the response timeout covers RL and the 2 read pipeline cycles', () {
    final dfi = build().dfi;
    final cl = kc705Small.timings.clocks().cl;
    final rl = (cl + dfi.tphyRdlat + dfi.ratio - 1) ~/ dfi.ratio + 4;
    expect(
      () => build(train: Ddr3TrainConfig(respTimeout: rl + 1)),
      throwsA(
        isA<ArgumentError>().having((e) => e.name, 'name', 'respTimeout'),
      ),
    );
    build(train: Ddr3TrainConfig(respTimeout: rl + 2));
  });

  test('the delay timeout is 8 cycles above the ack bound of the PHY', () {
    build(dlyAckMax: 24, train: const Ddr3TrainConfig(dlyTimeout: 32));
    expect(
      () => build(dlyAckMax: 25, train: const Ddr3TrainConfig(dlyTimeout: 32)),
      throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'dlyTimeout')),
    );
  });

  test('the default delay timeout covers the Xilinx PHY boards', () {
    for (final t in phyCases) {
      final dfi = Ddr3PhyXilinx.dfiFor(t.cfg, t.p);
      expect(dfi.dlyAckMax, Ddr3PhyXilinx.dlyAckMax(t.p, dfi.gateTaps));
      expect(
        const Ddr3TrainConfig().dlyTimeout,
        greaterThanOrEqualTo(dfi.dlyAckMax + 8),
        reason: t.name,
      );
    }
  });

  test('the watchdog bound holds the ack time of every delay request', () {
    // A primitive may take 2 x max(respTimeout, dlyTimeout) and more, and
    // the bound counts that for every primitive of a run. An ack inside
    // dlyAckMax is inside dlyTimeout, so it is inside the bound.
    for (final t in phyCases) {
      final dfi = Ddr3PhyXilinx.dfiFor(t.cfg, t.p);
      const train = Ddr3TrainConfig();
      final clocks = t.cfg.timings.clocks();
      expect(
        Ddr3Train.worstPrimitive(dfi, train, clocks),
        greaterThanOrEqualTo(2 * (dfi.dlyAckMax + 8)),
        reason: t.name,
      );
    }
  });

  test('write latency -1 needs the write data lead', () {
    // Leveling builds default to a lead of 1, with no command delay.
    final t = build();
    expect(t.dfi.wrdataLead, 1);
    expect(t.dfi.tphyWrlat, 0);
    expect(
      () => build(wrdataLead: 0),
      throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'wrdataLead')),
    );
    build(wrdataLead: 0, train: const Ddr3TrainConfig(writeLatSearch: false));
  });

  test('a WR on phase 0 gets write data in a later cycle', () {
    final c = Ddr3DfiConfig.fromConfig(
      kc705Small,
      ratio: 8,
      writeLeveling: true,
    );
    expect(c.wrdataLead, 1);
    expect(c.tphyWrlat, 4);
    expect(
      () => Ddr3DfiConfig.fromConfig(
        kc705Small,
        ratio: 8,
        writeLeveling: true,
        tphyWrlat: 3,
      ).validate(),
      throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'tphyWrlat')),
    );
  });

  test('a leveling sweep past the delay range needs the opt-in', () {
    final t = build();
    expect(t.wlTaps, 38);
    expect(
      () => build(delayWidth: 5),
      throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'delayWidth')),
    );
    final s = build(
      delayWidth: 5,
      train: const Ddr3TrainConfig(allowShortLeveling: true),
    );
    expect(s.wlTaps, 32);
  });

  test('quarter tCK in taps', () {
    const t = Ddr3TrainConfig();
    expect(t.quarterTaps(2500), 8);
    expect(t.quarterTaps(3000), 10);
    expect(const Ddr3TrainConfig(tapPs: 52).quarterTaps(2500), 12);
  });

  test('the ALU rejects ports of the wrong width and an n past tw', () {
    Ddr3TrainAlu alu({int minCWidth = 10, int n = 32}) => Ddr3TrainAlu(
      Logic(),
      Logic(),
      us: Logic(width: 5),
      cls: Logic(width: 3),
      col: Logic(width: 2),
      lo: Logic(width: 7),
      len: Logic(width: 7),
      laneMax: Logic(width: 7),
      minC: Logic(width: minCWidth),
      r: Logic(width: 10),
      n: n,
      tw: 7,
      dlw: 8,
      quarter: 8,
      patStep: 3,
    );
    // tw 7 and dlw 8 give a width of 10.
    expect(alu, returnsNormally);
    expect(() => alu(minCWidth: 9), throwsArgumentError);
    expect(() => alu(n: 128), throwsArgumentError);
  });
}
