/// DDR3 controller core: timers, init, front end and scheduler on a DFI.
library;

import 'package:rohd/rohd.dart';

import '../../bus/port/memory_waist.dart';
import 'ddr3_dfi.dart';
import 'ddr3_front.dart';
import 'ddr3_init.dart';
import 'ddr3_jedec.dart';
import 'ddr3_scheduler.dart';
import 'ddr3_timers.dart';

/// The controller side of a [Ddr3Dfi], with memory slave waists in front.
///
/// [Ddr3Init] drives the DFI until `init_done`, then [Ddr3Scheduler] does.
/// [Ddr3AddrMirror] sits at the command output, with `mirror` from the SPD
/// or the board. The DFI training signals stay low.
///
/// [geometry] is the address map at reset. With no SPD load it stays.
///
/// Status outputs: `init_done`, `init_failed`, `refresh_debt` (4 bits per
/// rank), `queue_count` (requests in the bank queues), `mode_write` (the
/// scheduler drains writes), `urgent` (a request is past `age_cap`), and the
/// sticky `sched_err` with its causes in `sched_err_cause`: the
/// [Ddr3SchedErr] bits, then a burst address past the size in the top bit.
/// `geo_ok` is low while the geometry size is past its capacity, and then
/// `start` does nothing. `load_err` is the sticky error of the timer and
/// geometry load port (`load`, `load_index`, `load_value`), which is there
/// only when [load] is given.
/// `age_cap` sets the request age, in cycles, at which a request wins over
/// row hits.
class Ddr3Controller extends Module {
  final Ddr3DfiConfig dfiConfig;
  final Ddr3Geometry geometry;

  late final Ddr3Timers timers;
  late final Ddr3Init init;
  late final Ddr3Front front;
  late final Ddr3Scheduler scheduler;

  /// Width of `sched_err_cause`.
  static int get errWidth => Ddr3SchedErr.values.length + 1;

  Ddr3Controller(
    Logic clk,
    Logic reset, {
    required Logic start,
    required Logic mirror,
    required Logic ageCap,
    required Ddr3Dfi dfi,
    required List<HarborMemoryWaist> waists,
    required Ddr3Clocks preset,
    required int tCkPs,
    required this.geometry,
    bool fastInit = false,
    Ddr3Rtt rttNom = Ddr3Rtt.off,
    Ddr3RttWr rttWr = Ddr3RttWr.off,
    Ddr3Drive drive = Ddr3Drive.rzq6,
    Ddr3SchedConfig sched = const Ddr3SchedConfig(),
    Ddr3FrontConfig frontConfig = const Ddr3FrontConfig(),
    Logic? load,
    Logic? loadIndex,
    Logic? loadValue,
    super.name = 'ddr3_controller',
  }) : dfiConfig = dfi.config,
       super(
         definitionName:
             'Ddr3Controller_${dfi.config.tag}_w${waists.length}'
             '_${waists.first.config}_${geometry.tag}'
             '_t${tCkPs}_f${fastInit ? 1 : 0}_n${rttNom.bits}'
             '_r${rttWr.bits}_d${drive.bits}_${sched.tag}_${frontConfig.tag}'
             '_p${Ddr3Timers.presetTag(preset)}${load == null ? '' : '_ld'}',
       ) {
    final c = dfi.config;
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    start = addInput('start', start);
    mirror = addInput('mirror', mirror);
    ageCap = addInput('age_cap', ageCap, width: sched.ageWidth);
    if ((load == null) != (loadIndex == null) ||
        (load == null) != (loadValue == null)) {
      throw ArgumentError('give load, loadIndex and loadValue together');
    }
    if (load != null) {
      load = addInput('load', load);
      loadIndex = addInput(
        'load_index',
        loadIndex!,
        width: Ddr3Timers.indexWidth,
      );
      loadValue = addInput(
        'load_value',
        loadValue!,
        width: Ddr3Timers.valueWidth,
      );
    }
    final d = dfi.clone()
      ..connectIO(
        this,
        dfi,
        inputTags: {PairDirection.fromProvider},
        outputTags: {PairDirection.fromConsumer},
      );
    final ws = [
      for (var k = 0; k < waists.length; k++)
        HarborMemoryWaist(waists[k].config)..connectIO(
          this,
          waists[k],
          inputTags: {PairDirection.fromProvider},
          outputTags: {PairDirection.fromConsumer},
          uniquify: (n) => 'w${k}_$n',
        ),
    ];

    timers = Ddr3Timers(
      clk,
      reset,
      preset: preset,
      geometry: geometry,
      maxGeometry: Ddr3Geometry(
        colWidth: c.colWidth,
        rowWidth: c.rowWidth,
        ranks: c.ranks,
        sizeMb: (c.dataWidth << Ddr3AddressMap(c).burstAddrBits) >> 20,
      ),
      baseBits: c.bankWidth + (c.dataWidth ~/ 8).bitLength - 1,
      start: load == null ? null : start,
      load: load,
      loadIndex: loadIndex,
      loadValue: loadValue,
    );
    // A geometry whose size is past its capacity does not start.
    init = Ddr3Init(
      clk,
      reset,
      start: start & timers.geoOk,
      phyReady: d.initComplete,
      timers: timers,
      dfi: c,
      tCkPs: tCkPs,
      fastInit: fastInit,
      drive: drive,
      rttNom: rttNom,
      rttWr: rttWr,
    );

    final tagW = Ddr3Front.tagWidthFor(ws.length, frontConfig);
    final enqReady = Logic(name: 'enq_ready');
    final fetchTag = Logic(name: 'wr_fetch_tag', width: tagW);
    final wrFree = Logic(name: 'wr_free');
    final wrFreeTag = Logic(name: 'wr_free_tag', width: tagW);
    final retValid = Logic(name: 'rd_ret_valid');
    final retTag = Logic(name: 'rd_ret_tag', width: tagW);
    final retData = Logic(name: 'rd_ret_data', width: 8 * c.dataWidth);
    front = Ddr3Front(
      clk,
      reset,
      waist: ws,
      enqReady: enqReady,
      wrFetchTag: fetchTag,
      wrFree: wrFree,
      wrFreeTag: wrFreeTag,
      rdRetValid: retValid,
      rdRetTag: retTag,
      rdRetData: retData,
      geoColWidth: timers.geo(Ddr3GeomField.colWidth),
      geoRowWidth: timers.geo(Ddr3GeomField.rowWidth),
      geoRanks: timers.geo(Ddr3GeomField.ranks),
      geoSizeMb: timers.geo(Ddr3GeomField.sizeMb),
      dfi: c,
      front: frontConfig,
    );
    final odt = rttNom != Ddr3Rtt.off || rttWr != Ddr3RttWr.off;
    scheduler = Ddr3Scheduler(
      clk,
      reset,
      enable: init.done,
      ageCap: ageCap,
      timers: timers,
      enqValid: front.enqValid,
      enqNull: front.enqNull,
      enqWrite: front.enqWrite,
      enqRank: front.enqRank,
      enqBank: front.enqBank,
      enqRow: front.enqRow,
      enqCol: front.enqCol,
      enqTag: front.enqTag,
      wrData: front.wrData,
      wrMask: front.wrMask,
      rddata: d.rddata,
      rddataValid: d.rddataValid,
      ctrlupdAck: d.ctrlupdAck,
      phyupdReq: d.phyupdReq,
      dfi: c,
      tagWidth: tagW,
      sched: sched.resolved(
        odt: odt,
        zqPeriod: 128000000000 ~/ (tCkPs * c.ratio),
      ),
    );
    final s = scheduler;
    enqReady <= s.enqReady;
    fetchTag <= s.wrFetchTag;
    wrFree <= s.wrFree;
    wrFreeTag <= s.wrFreeTag;
    retValid <= s.rdRetValid;
    retTag <= s.rdRetTag;
    retData <= s.rdRetData;

    final run = init.done;
    Logic rep(Logic x) => [for (var p = 0; p < c.ratio; p++) x].rconcat();
    Logic phase0(Logic x, Logic idle) =>
        [x, for (var p = 1; p < c.ratio; p++) idle].rconcat();
    Const ones(int w) => Const((1 << w) - 1, width: w);

    final csN = mux<Logic>(
      run,
      s.output('cs_n'),
      phase0(init.csN, ones(c.ranks)),
    ).named('cmd_cs_n');
    final m = Ddr3AddrMirror(
      csN: csN,
      bank: mux<Logic>(
        run,
        s.output('bank'),
        phase0(init.bank, Const(0, width: c.bankWidth)),
      ),
      address: mux<Logic>(
        run,
        s.output('address'),
        phase0(init.address, Const(0, width: c.addressWidth)),
      ),
      mirror: mirror,
      config: c,
    );
    d.resetN <= init.resetN;
    d.cke <= rep(init.cke.replicate(c.ranks));
    d.csN <= csN;
    d.odt <= mux<Logic>(run, s.output('odt'), rep(init.odt));
    d.rasN <= mux<Logic>(run, s.output('ras_n'), phase0(init.rasN, Const(1)));
    d.casN <= mux<Logic>(run, s.output('cas_n'), phase0(init.casN, Const(1)));
    d.weN <= mux<Logic>(run, s.output('we_n'), phase0(init.weN, Const(1)));
    d.bank <= m.bankOut;
    d.address <= m.addressOut;
    d.wrdataEn <= s.output('wrdata_en');
    d.wrdata <= s.output('wrdata');
    d.wrdataMask <= s.output('wrdata_mask');
    d.rddataEn <= s.output('rddata_en');
    d.rddataCs <= s.output('rddata_cs');
    d.ctrlupdReq <= s.output('ctrlupd_req');
    d.phyupdAck <= s.output('phyupd_ack');
    d.initStart <= init.initStart;
    for (final l in [
      d.wrlvlEn,
      d.wrlvlStrobe,
      d.rdlvlGateEn,
      d.dlyReq,
      d.dlyRank,
      d.dlyLane,
      d.dlyBit,
      d.dlySel,
      d.dlyOp,
      d.dlyValue,
    ]) {
      l <= Const(0, width: l.width);
    }

    final addrErr = Logic(name: 'addr_err_q');
    Sequential(clk, [
      If(
        reset,
        then: [addrErr < 0],
        orElse: [
          If(front.addrErr, then: [addrErr < 1]),
        ],
      ),
    ]);
    final cause = [s.err, addrErr].rconcat();
    addOutput('init_done') <= init.done;
    addOutput('init_failed') <= init.failed;
    addOutput('geo_ok') <= timers.geoOk;
    addOutput('load_err') <= timers.loadErr;
    addOutput('refresh_debt', width: s.refreshDebt.width) <= s.refreshDebt;
    addOutput('queue_count', width: s.queueCount.width) <= s.queueCount;
    addOutput('sched_err_cause', width: errWidth) <= cause;
    addOutput('sched_err') <= cause.or();
    addOutput('mode_write') <= s.output('mode_write');
    addOutput('urgent') <= s.output('urgent');
  }
}
