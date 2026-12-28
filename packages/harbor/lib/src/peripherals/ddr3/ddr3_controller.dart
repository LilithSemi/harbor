/// DDR3 controller core: timers, init, front end and scheduler on a DFI.
library;

import 'package:meta/meta.dart';
import 'package:rohd/rohd.dart';

import '../../bus/port/memory_waist.dart';
import '../../bus/port/register_waist.dart';
import 'ddr3_bank_machine.dart' show ddr3AndOr;
import 'ddr3_compact.dart';
import 'ddr3_config.dart';
import 'ddr3_dfi.dart';
import 'ddr3_front.dart';
import 'ddr3_init.dart';
import 'ddr3_jedec.dart';
import 'ddr3_read_check.dart';
import 'ddr3_scheduler.dart';
import 'ddr3_spd_info.dart';
import 'ddr3_spd_reader.dart';
import 'ddr3_timers.dart';
import 'ddr3_train.dart';

/// The controller side of a [Ddr3Dfi], with memory slave waists in front.
///
/// [Ddr3Init] drives the DFI until `init_done`, then [Ddr3Scheduler] does.
/// With [kind] [HarborDdr3Scheduler.compact], [Ddr3Compact] takes the place
/// of [Ddr3Front] and [Ddr3Scheduler]. Then `queue_count` is 1 bit and
/// `age_cap` does nothing.
/// [Ddr3AddrMirror] sits at the command output, with `mirror` from the SPD
/// or the board. With no [train] the DFI training signals stay low.
///
/// With [train] given, [Ddr3Train] owns the DFI from `init_done` until it
/// releases the bus, and the scheduler starts then. Training refreshes the
/// ranks and answers `dfi_phyupd_req` while it runs. Its status ports are
/// `cal_done`, `cal_failed`, `cal_state` ([Ddr3CalState]), `cal_attempts`,
/// `cal_phyupd_ignored`, `cal_fail_code` ([Ddr3CalFail]), `cal_fail_lane`,
/// `cal_fail_rank`,
/// `cal_lane_pass`, `cal_lane_done`, `cal_lane_code`, `cal_lane_wlat`,
/// `cal_lane_taps`, `cal_lane_deskew_pass` and `cal_lane_wphase_both` (rank 0
/// lanes first), the lane write sweep debug `cal_wlane_lo`, `cal_wlane_len`
/// (per lane, 3 latency tries of [Ddr3Train]) and `cal_wlane_bits`, and
/// `train_refresh_debt`. With
/// [Ddr3TrainConfig.runtimeTrainable] the register window is the
/// `cal_win_*` register waist. `phy_init_timeout_in` and
/// `phy_idelay_rdy_in`, when given, go to the window status.
///
/// The waists take no request until the scheduler runs. After a failed
/// hardware calibration (`cal_failed`, until reset) every request gets an
/// error response and sends no DRAM command. This does not set the address
/// error bit of `sched_err_cause`.
///
/// [geometry] is the address map at reset. With no SPD load it stays.
///
/// Status outputs: `init_done`, `init_failed`, `refresh_debt` (4 bits per
/// rank), `queue_count` (requests in the bank queues), `mode_write` (the
/// scheduler drains writes), `urgent` (a request is past `age_cap`), and the
/// sticky `sched_err` with its causes in `sched_err_cause`: the
/// [Ddr3SchedErr] bits, then a burst address past the size in the top bit.
/// With [spd] given, a [Ddr3SpdReader] runs after reset, reads the module SPD
/// over the I2C lines and loads the timers and the geometry before `start`
/// takes effect. `start` waits for `spd_done`. `spd_status` holds a
/// [Ddr3SpdStatus]. A failure keeps the preset and the controller starts,
/// unless [spdRequired] is set: then `start` stays low and `load_err` goes
/// high. SPD byte 63 bit 0 replaces `mirror` once the SPD loaded. The ports
/// are `i2c_scl_in`, `i2c_sda_in`, `i2c_scl_oe` and `i2c_sda_oe` (open drain,
/// high pulls low), `mux_reset_n`, `spd_done` and `spd_status`. [load] and
/// [spd] exclude each other.
///
/// A `startTimeout` init failure with `load_err` set means a required SPD
/// read failed: read `spd_status` for the reason.
///
/// [spdWindow] needs [spd]. It is the register waist of a [Ddr3SpdInfo],
/// the SPD results for firmware. [deviceWidth] is the device width the
/// `geometry` word gives when the SPD did not load.
///
/// `load_err` sets when a load comes after `start`, a load names a missing
/// field or a value outside its range, `start` comes while `geo_ok` is low,
/// or [spdRequired] holds a failed SPD. Only `reset` clears it.
///
/// `geo_ok` is low while the geometry size is past its capacity, and then
/// `start` does nothing. `load_err` is the sticky error of the timer and
/// geometry load port (`load`, `load_index`, `load_value`), which is there
/// only when [load] is given.
/// With [perfTaps], the outputs `tap_enq_valid`, `tap_enq_null`,
/// `tap_enq_write`, `tap_enq_ready`, `tap_enq_waist`, `tap_ret_valid` and
/// `tap_ret_waist` show the burst handshake into the scheduler and the read
/// data return of [Ddr3Front]. They are plain taps and need the full request
/// path.
/// `age_cap` sets the request age, in cycles, at which a request wins over
/// row hits.
class Ddr3Controller extends Module {
  final Ddr3DfiConfig dfiConfig;
  final Ddr3Geometry geometry;

  /// Where the SPD sits, or null for a build with no SPD reader.
  final Ddr3SpdSource? spd;

  /// Simulation only, and needs `fastInit`. A controller clock in Hz for the
  /// I2C timing, below the real one, so a test reads the SPD in few cycles.
  /// The bus runs faster than 100 kHz on hardware with it. A SoC wrapper
  /// forwards it from its own simulation flag, never as a parameter of its
  /// own. Null uses the real clock, the DFI clock divided by the ratio.
  final int? spdSimClockHz;

  /// Adds the `tap_*` outputs.
  final bool perfTaps;

  /// A failed SPD read holds `start` low.
  final bool spdRequired;
  final bool extendedTemp;

  late final Ddr3Timers timers;
  late final Ddr3Init init;

  /// The request path, [Ddr3Front] and [Ddr3Scheduler] or [Ddr3Compact].
  final HarborDdr3Scheduler kind;

  /// Set when [kind] is [HarborDdr3Scheduler.full].
  late final Ddr3Front front;
  late final Ddr3Scheduler scheduler;

  /// Set when [kind] is [HarborDdr3Scheduler.compact].
  Ddr3Compact? compact;
  Ddr3Train? trainer;

  /// Training steps to leave out. Only a test subclass changes it.
  @protected
  @visibleForTesting
  Set<Ddr3CalState> get trainSkip => const {};

  /// The write data lead check of [Ddr3Train]. Only a test subclass turns
  /// it off, to show a PHY with no lead fails.
  @protected
  @visibleForTesting
  bool get trainLeadCheck => true;

  @override
  String get definitionName {
    final skip = trainSkip;
    return '${super.definitionName}'
        '${skip.isEmpty ? '' : '_s${skip.map((s) => s.index).join('_')}'}'
        '${trainLeadCheck ? '' : '_nolead'}';
  }

  /// Width of `sched_err_cause`.
  static int get errWidth => Ddr3SchedErr.values.length + 1;

  /// The status outputs: every output that is not a DFI seam signal
  /// (`dfi_*`) or a waist signal (`w<k>_*`).
  Map<String, Logic> get statusOutputs => {
    for (final e in outputs.entries)
      if (!e.key.startsWith('dfi_') &&
          !e.key.startsWith('tap_') &&
          !RegExp(r'^w\d+_').hasMatch(e.key))
        e.key: e.value,
  };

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
    this.kind = HarborDdr3Scheduler.full,
    Logic? load,
    Logic? loadIndex,
    Logic? loadValue,
    this.spd,
    this.spdSimClockHz,
    Logic? sclIn,
    Logic? sdaIn,
    this.spdRequired = false,
    this.extendedTemp = false,
    Ddr3TrainConfig? train,
    HarborRegisterWaist? trainWindow,
    HarborRegisterWaist? spdWindow,
    int deviceWidth = 16,
    int initReadyTimeout = 1 << 24,
    Logic? phyInitTimeout,
    Logic? phyIdelayRdy,
    Ddr3ReadCheckConfig? readCheck,
    int? zqPeriodMs,
    this.perfTaps = false,
    super.name = 'ddr3_controller',
  }) : dfiConfig = dfi.config,
       super(
         definitionName: ddr3DefinitionName(
           'Ddr3Controller',
           '${dfi.config.tag}_w${waists.length}'
               '_${waists.first.config}_${geometry.tag}'
               '_t${tCkPs}_f${fastInit ? 1 : 0}_n${rttNom.bits}'
               '_r${rttWr.bits}_d${drive.bits}_${sched.tag}_${frontConfig.tag}'
               '_p${Ddr3Timers.presetTag(preset)}${load == null ? '' : '_ld'}'
               '${spd == null ? '' : '_spd${spd.i2cAddr}_${spd.muxAddr}_${spd.muxChannel}_c${spdSimClockHz}_p${spd.muxResetPin}_q${spdRequired ? 1 : 0}'}'
               '_e${extendedTemp ? 1 : 0}'
               '${train == null ? '' : '_tr${train.tag}'}'
               '${spdWindow == null ? '' : '_si$deviceWidth'}'
               '${initReadyTimeout == 1 << 24 ? '' : '_o$initReadyTimeout'}'
               '${kind == HarborDdr3Scheduler.compact ? '_cmp' : ''}'
               '${readCheck == null ? '' : '_${readCheck.tag}'}'
               '${zqPeriodMs == null ? '' : '_zqms$zqPeriodMs'}'
               '${perfTaps ? '_tap' : ''}',
         ),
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
    if (spd != null && load != null) {
      throw ArgumentError('spd and a load port exclude each other');
    }
    final spdClockHz = 1000000000000 ~/ (tCkPs * dfi.config.ratio);
    if (spdSimClockHz != null && !fastInit) {
      throw ArgumentError.value(
        spdSimClockHz,
        'spdSimClockHz',
        'needs fastInit, it is for simulation only',
      );
    }
    if (spdSimClockHz != null &&
        (spd == null || spdSimClockHz! < 1 || spdSimClockHz! > spdClockHz)) {
      throw ArgumentError.value(
        spdSimClockHz,
        'spdSimClockHz',
        'needs spd and a value up to $spdClockHz Hz',
      );
    }
    if (spdWindow != null && spd == null) {
      throw ArgumentError('spdWindow needs spd');
    }
    if (spd != null && (sclIn == null || sdaIn == null)) {
      throw ArgumentError('spd needs sclIn and sdaIn');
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

    final maxGeometry = Ddr3Geometry(
      colWidth: c.colWidth,
      rowWidth: c.rowWidth,
      ranks: c.ranks,
      sizeMb: (c.dataWidth << Ddr3AddressMap(c).burstAddrBits) >> 20,
    );
    final baseBits = c.bankWidth + (c.dataWidth ~/ 8).bitLength - 1;
    var startEff = start;
    var mirrorEff = mirror;
    Ddr3SpdReader? reader;
    Logic? holdInit;
    Logic? spdFailed;
    if (spd != null) {
      reader = Ddr3SpdReader(
        clk,
        reset,
        sclIn: addInput('i2c_scl_in', sclIn!),
        sdaIn: addInput('i2c_sda_in', sdaIn!),
        source: spd!,
        clockHz: spdSimClockHz ?? spdClockHz,
        tCkPs: tCkPs,
        dataWidth: c.dataWidth,
        maxGeometry: maxGeometry,
        baseBits: baseBits,
        extendedTemp: extendedTemp,
      );
      final ok = reader.status.eq(0);
      final good = (reader.done & ok).named('spd_loaded');
      spdFailed = (reader.done & ~ok & Const(spdRequired ? 1 : 0)).named(
        'spd_required_failed',
      );
      startEff = (start & reader.done & ~spdFailed).named('start_spd');
      mirrorEff = mux<Logic>(good, reader.mirror, mirror).named('mirror_spd');
      // The wait for start pauses while the SPD read runs, for at most the
      // worst case read time.
      final ceiling = reader.worstCaseCycles;
      final waited = Logic(name: 'spd_wait', width: ceiling.bitLength);
      final under = waited.lt(Const(ceiling, width: waited.width));
      Sequential(clk, [
        If(
          reset,
          then: [waited < 0],
          orElse: [
            If(under, then: [waited < waited + 1]),
          ],
        ),
      ]);
      holdInit = ~reader.done & under;
      load = reader.load;
      loadIndex = reader.loadIndex;
      loadValue = reader.loadValue;
      addOutput('i2c_scl_oe') <= reader.sclOe;
      addOutput('i2c_sda_oe') <= reader.sdaOe;
      addOutput('spd_done') <= reader.done;
      addOutput('spd_status', width: Ddr3SpdReader.statusWidth) <=
          reader.status;
      addOutput('spd_bus_err') <= reader.busErr;
      if (spd!.muxResetPin != null) {
        addOutput('mux_reset_n') <= reader.muxResetN;
      }
    }
    timers = Ddr3Timers(
      clk,
      reset,
      preset: preset,
      geometry: geometry,
      maxGeometry: maxGeometry,
      baseBits: baseBits,
      start: load == null ? null : startEff,
      load: load,
      loadIndex: loadIndex,
      loadValue: loadValue,
    );
    if (reader != null && spdWindow != null) {
      final loaded = (reader.done & reader.status.eq(0)).named('spd_ok');
      Ddr3SpdInfo(
        clk,
        reset,
        window: spdWindow.clone()
          ..connectIO(
            this,
            spdWindow,
            inputTags: {PairDirection.fromProvider},
            outputTags: {PairDirection.fromConsumer},
            uniquify: (n) => 'spd_win_$n',
          ),
        done: reader.done,
        status: reader.status,
        colWidth: timers.geo(Ddr3GeomField.colWidth),
        rowWidth: timers.geo(Ddr3GeomField.rowWidth),
        ranks: timers.geo(Ddr3GeomField.ranks),
        sizeMb: timers.geo(Ddr3GeomField.sizeMb),
        deviceWidth: mux<Logic>(
          loaded,
          Const(4, width: 8) << reader.devCode,
          Const(deviceWidth, width: 8),
        ),
        moduleType: reader.moduleType,
        mfgId: reader.mfgId,
        serial: reader.serial,
        part: reader.part,
      );
    }
    // A geometry whose size is past its capacity does not start.
    init = Ddr3Init(
      clk,
      reset,
      start: startEff & timers.geoOk,
      phyReady: d.initComplete,
      geoRanks: timers.geo(Ddr3GeomField.ranks),
      hold: holdInit,
      timers: timers,
      dfi: c,
      tCkPs: tCkPs,
      fastInit: fastInit,
      readyTimeout: initReadyTimeout,
      drive: drive,
      rttNom: rttNom,
      rttWr: rttWr,
      extendedTemp: extendedTemp,
    );

    final full = kind == HarborDdr3Scheduler.full;
    if (perfTaps && !full) {
      throw ArgumentError('perfTaps needs the full scheduler');
    }
    // A waist that waits for a free slot takes no beats and holds off
    // `wr_flush`, so the slots must reach the drain mark.
    if (full && frontConfig.writeSlots < sched.drainHigh) {
      throw ArgumentError(
        'writeSlots ${frontConfig.writeSlots} is below drainHigh '
        '${sched.drainHigh}',
      );
    }
    // The waists take requests only once the bus is released. After a failed
    // calibration the size is 0, so every burst answers with an error and
    // sends no command.
    final open = Logic(name: 'bus_open');
    final calBad = Logic(name: 'cal_bad');
    final sizeMb = mux<Logic>(
      calBad,
      Const(0, width: Ddr3GeomField.sizeMb.width),
      timers.geo(Ddr3GeomField.sizeMb),
    ).named('size_mb_used');
    // With a read check, the check has the first waist, the only one that
    // writes, until it is done or calibration failed. It has no request in
    // flight when it is done.
    final chkWaist = readCheck == null
        ? null
        : HarborMemoryWaist(ws.first.config);
    final chkDone = readCheck == null ? null : Logic(name: 'rdchk_done_w');
    final gw = [for (final w in ws) _gate(w, open)];
    if (chkWaist != null) {
      // A flop picks the side, so the pick is one mux of two flop sides.
      final owns = Logic(name: 'rdchk_owns_q');
      Sequential(
        clk,
        reset: reset,
        resetValues: {owns: 1},
        [owns < ~(chkDone! | calBad)],
      );
      gw[0] = _pick(gw[0], chkWaist, owns);
    }
    final tagW = Ddr3Front.tagWidthFor(ws.length, frontConfig);
    late final Logic enqReady;
    late final Logic fetchTag;
    late final Logic wrFree;
    late final Logic wrFreeTag;
    late final Logic retValid;
    late final Logic retTag;
    late final Logic retData;
    late final Logic retNext;
    late final Logic retNextTag;
    if (full) {
      enqReady = Logic(name: 'enq_ready');
      fetchTag = Logic(name: 'wr_fetch_tag', width: tagW);
      wrFree = Logic(name: 'wr_free');
      wrFreeTag = Logic(name: 'wr_free_tag', width: tagW);
      retValid = Logic(name: 'rd_ret_valid');
      retTag = Logic(name: 'rd_ret_tag', width: tagW);
      retData = Logic(name: 'rd_ret_data', width: 8 * c.dataWidth);
      retNext = Logic(name: 'rd_ret_next');
      retNextTag = Logic(name: 'rd_ret_next_tag', width: tagW);
      front = Ddr3Front(
        clk,
        reset,
        waist: gw,
        enqReady: enqReady,
        wrFetchTag: fetchTag,
        wrFree: wrFree,
        wrFreeTag: wrFreeTag,
        rdRetValid: retValid,
        rdRetTag: retTag,
        rdRetData: retData,
        rdRetNext: retNext,
        rdRetNextTag: retNextTag,
        geoColWidth: timers.geo(Ddr3GeomField.colWidth),
        geoRowWidth: timers.geo(Ddr3GeomField.rowWidth),
        geoRanks: timers.geo(Ddr3GeomField.ranks),
        geoSizeMb: sizeMb,
        dfi: c,
        front: frontConfig,
      );
    }
    final odt = rttNom != Ddr3Rtt.off || rttWr != Ddr3RttWr.off;
    if (train != null) {
      trainer = Ddr3Train(
        clk,
        reset,
        start: init.done,
        geoRanks: timers.geo(Ddr3GeomField.ranks),
        timers: timers,
        rddata: d.rddata,
        rddataValid: d.rddataValid,
        wrlvlResp: d.wrlvlResp,
        wrlvlRespValid: d.wrlvlRespValid,
        rdlvlResp: d.rdlvlResp,
        dlyAck: d.dlyAck,
        phyupdReq: d.phyupdReq,
        initFailed: init.failed,
        phyInitTimeout: phyInitTimeout == null
            ? null
            : addInput('phy_init_timeout_in', phyInitTimeout),
        phyIdelayRdy: phyIdelayRdy == null
            ? null
            : addInput('phy_idelay_rdy_in', phyIdelayRdy),
        tCkPs: tCkPs,
        preset: preset,
        window: trainWindow == null
            ? null
            : (trainWindow.clone()..connectIO(
                this,
                trainWindow,
                inputTags: {PairDirection.fromProvider},
                outputTags: {PairDirection.fromConsumer},
                uniquify: (n) => 'cal_win_$n',
              )),
        dfi: c,
        train: train,
        drive: drive,
        rttNom: rttNom,
        odtWrite: odt,
        skip: trainSkip,
        leadCheck: trainLeadCheck,
      );
    } else if (trainWindow != null) {
      throw ArgumentError('trainWindow needs train');
    }
    final tr = trainer;
    final run = tr == null ? init.done : tr.released;
    open <= run;
    final ev = readCheck?.events ?? false;
    final evPulse = [
      for (final n in const ['ref', 'zq', 'upd', 'prea'])
        if (ev) Logic(name: 'rdchk_ev_${n}_w'),
    ];
    if (readCheck != null) {
      final chk = Ddr3ReadCheck(
        clk,
        reset,
        start: open & ~calBad,
        waist: chkWaist!,
        dqWidth: c.dataWidth,
        config: readCheck,
        evRef: ev ? evPulse[0] : null,
        evZq: ev ? evPulse[1] : null,
        evUpd: ev ? evPulse[2] : null,
        evPrea: ev ? evPulse[3] : null,
      );
      chkDone! <= chk.output('rdchk_done');
      for (final n in const [
        'rdchk_done',
        'rdchk_bus_err',
        'rdchk_total',
        'rdchk_min',
        'rdchk_max',
        'rdchk_block',
        'rdchk_ff_word',
        'rdchk_ff_xor',
        'rdchk_ff_valid',
        'rdchk_ev_ref_count',
        'rdchk_ev_zq_n',
        'rdchk_ev_zq_word',
        'rdchk_ev_upd_n',
        'rdchk_ev_upd_word',
        'rdchk_ev_pre_n',
        'rdchk_ev_pre_word',
      ]) {
        if (!chk.outputs.containsKey(n)) continue;
        addOutput(n, width: chk.output(n).width) <= chk.output(n);
      }
    }
    calBad <= (tr == null ? Const(0) : tr.output('cal_failed'));
    // Training reads are not the scheduler's.
    final rdValid = tr == null
        ? d.rddataValid
        : (d.rddataValid & run.replicate(c.ratio)).named('sched_rd_valid');
    final resolved = sched.resolved(
      odt: odt,
      zqPeriod: (zqPeriodMs ?? 128) * 1000000000 ~/ (tCkPs * c.ratio),
    );
    final Module s;
    if (full) {
      scheduler = Ddr3Scheduler(
        clk,
        reset,
        enable: run,
        ageCap: ageCap,
        timers: timers,
        enqValid: front.enqValid,
        enqNull: front.enqNull,
        enqWrite: front.enqWrite,
        enqRank: front.enqRank,
        enqBank: front.enqBank,
        enqOh: front.enqOh,
        enqRow: front.enqRow,
        enqCol: front.enqCol,
        enqTag: front.enqTag,
        wrData: front.wrData,
        wrMask: front.wrMask,
        rddata: d.rddata,
        rddataValid: rdValid,
        ctrlupdAck: d.ctrlupdAck,
        phyupdReq: d.phyupdReq,
        wrFlush: front.wrFlush,
        geoRanks: timers.geo(Ddr3GeomField.ranks),
        dfi: c,
        tagWidth: tagW,
        sched: resolved,
        events: ev,
      );
      s = scheduler;
      enqReady <= scheduler.enqReady;
      fetchTag <= scheduler.wrFetchTag;
      wrFree <= scheduler.wrFree;
      wrFreeTag <= scheduler.wrFreeTag;
      retValid <= scheduler.rdRetValid;
      retTag <= scheduler.rdRetTag;
      retData <= scheduler.rdRetData;
      retNext <= scheduler.rdRetNext;
      retNextTag <= scheduler.rdRetNextTag;
    } else {
      s = compact = Ddr3Compact(
        clk,
        reset,
        enable: run,
        timers: timers,
        waist: gw,
        geoSizeMb: sizeMb,
        rddata: d.rddata,
        rddataValid: rdValid,
        ctrlupdAck: d.ctrlupdAck,
        phyupdReq: d.phyupdReq,
        dfi: c,
        sched: resolved,
        events: ev,
      );
    }
    if (ev) {
      for (final (i, n) in const [
        'ev_ref',
        'ev_zq',
        'ev_upd',
        'ev_prea',
      ].indexed) {
        evPulse[i] <= s.output(n);
      }
    }

    if (perfTaps) {
      addOutput('tap_enq_valid') <= front.enqValid;
      addOutput('tap_enq_null') <= front.enqNull;
      addOutput('tap_enq_write') <= front.enqWrite;
      addOutput('tap_enq_ready') <= enqReady;
      addOutput('tap_ret_valid') <= retValid;
      final enqWaist = Ddr3Front.tagWaist(front.enqTag, ws.length, frontConfig);
      final retWaist = Ddr3Front.tagWaist(retTag, ws.length, frontConfig);
      addOutput('tap_enq_waist', width: enqWaist.width) <= enqWaist;
      addOutput('tap_ret_waist', width: retWaist.width) <= retWaist;
    }

    Logic rep(Logic x) => [for (var p = 0; p < c.ratio; p++) x].rconcat();
    Logic phase0(Logic x, Logic idle) =>
        [x, for (var p = 1; p < c.ratio; p++) idle].rconcat();
    Const ones(int w) => Const((1 << w) - 1, width: w);

    // Before the scheduler runs: init, then training after init_done.
    Logic pre(Logic Function(Ddr3Train t) f, Logic fromInit) =>
        tr == null ? fromInit : mux<Logic>(init.done, f(tr), fromInit);
    Logic cmd(String n, Logic Function(Ddr3Train t) f, Logic fromInit) =>
        mux<Logic>(run, s.output(n), pre(f, fromInit));
    final csN = cmd(
      'cs_n',
      (t) => phase0(t.csN, ones(c.ranks)),
      phase0(init.csN, ones(c.ranks)),
    ).named('cmd_cs_n');
    final m = Ddr3AddrMirror(
      csN: csN,
      bank: cmd(
        'bank',
        (t) => phase0(t.bank, Const(0, width: c.bankWidth)),
        phase0(init.bank, Const(0, width: c.bankWidth)),
      ),
      address: cmd(
        'address',
        (t) => phase0(t.address, Const(0, width: c.addressWidth)),
        phase0(init.address, Const(0, width: c.addressWidth)),
      ),
      mirror: mirrorEff,
      config: c,
    );
    d.resetN <= init.resetN;
    d.cke <= rep(init.cke.replicate(c.ranks));
    d.csN <= csN;
    d.odt <= cmd('odt', (t) => rep(t.odt), rep(init.odt));
    d.rasN <=
        cmd(
          'ras_n',
          (t) => phase0(t.rasN, Const(1)),
          phase0(init.rasN, Const(1)),
        );
    d.casN <=
        cmd(
          'cas_n',
          (t) => phase0(t.casN, Const(1)),
          phase0(init.casN, Const(1)),
        );
    d.weN <=
        cmd('we_n', (t) => phase0(t.weN, Const(1)), phase0(init.weN, Const(1)));
    d.bank <= m.bankOut;
    d.address <= m.addressOut;
    Logic data(String n) =>
        tr == null ? s.output(n) : mux<Logic>(run, s.output(n), tr.output(n));
    d.wrdataEn <=
        (tr == null
            ? s.output('wrdata_en')
            : mux<Logic>(
                tr.releasedWr,
                s.output('wrdata_en'),
                tr.output('wrdata_en'),
              ));
    d.wrdata <= data('wrdata');
    d.wrdataMask <= data('wrdata_mask');
    d.rddataEn <= data('rddata_en');
    d.rddataCs <= data('rddata_cs');
    d.ctrlupdReq <= s.output('ctrlupd_req');
    d.phyupdAck <= data('phyupd_ack');
    d.initStart <= init.initStart;
    final trainOut = {
      d.wrlvlEn: 'wrlvl_en',
      d.wrlvlStrobe: 'wrlvl_strobe',
      d.rdlvlGateEn: 'rdlvl_gate_en',
      d.dlyReq: 'dly_req',
      d.dlyRank: 'dly_rank',
      d.dlyLane: 'dly_lane',
      d.dlyBit: 'dly_bit',
      d.dlySel: 'dly_sel',
      d.dlyOp: 'dly_op',
      d.dlyValue: 'dly_value',
    };
    for (final MapEntry(key: l, value: n) in trainOut.entries) {
      l <= (tr == null ? Const(0, width: l.width) : tr.output(n));
    }

    // Debug at the DFI command output: the last value written to each mode
    // register (rank 1 as mirrored), and the RD and WR commands sent.
    final mrQ = [
      for (var i = 0; i < 4; i++)
        Logic(name: 'mr${i}_q', width: c.addressWidth),
    ];
    final rdCnt = Logic(name: 'rd_cmd_count', width: 16);
    final wrCnt = Logic(name: 'wr_cmd_count', width: 16);
    final mrWr = <Conditional>[];
    Logic nRd = Const(0, width: 16);
    Logic nWr = Const(0, width: 16);
    for (var p = 0; p < c.ratio; p++) {
      final cs = ~d.csN.getRange(p * c.ranks, (p + 1) * c.ranks).and();
      final ras = d.rasN[p];
      final cas = d.casN[p];
      final we = d.weN[p];
      final ba = d.bank.getRange(p * c.bankWidth, (p + 1) * c.bankWidth);
      final ad = d.address.getRange(
        p * c.addressWidth,
        (p + 1) * c.addressWidth,
      );
      final mrs = cs & ~ras & ~cas & ~we;
      for (var i = 0; i < 4; i++) {
        mrWr.add(If(mrs & ba.eq(i), then: [mrQ[i] < ad]));
      }
      nRd = nRd + (cs & ras & ~cas & we).zeroExtend(16);
      nWr = nWr + (cs & ras & ~cas & ~we).zeroExtend(16);
    }
    Sequential(clk, [
      If(
        reset,
        then: [for (final q in mrQ) q < 0, rdCnt < 0, wrCnt < 0],
        orElse: [...mrWr, rdCnt < rdCnt + nRd, wrCnt < wrCnt + nWr],
      ),
    ]);
    for (var i = 0; i < 4; i++) {
      addOutput('mr$i', width: c.addressWidth) <= mrQ[i];
    }
    addOutput('rd_cmd_count', width: 16) <= rdCnt;
    addOutput('wr_cmd_count', width: 16) <= wrCnt;

    // Debug: the whole command group (cs_n, ras_n, cas_n, we_n, bank and
    // address of every phase) of the first ACT and the first RD after
    // init_done, and a sticky flag for a RD or WR to a bank with no open
    // row, from a bank state tracker at the DFI command output. A read in
    // MPR mode needs no row.
    final cmdBits = [
      d.csN,
      d.rasN,
      d.casN,
      d.weN,
      d.bank,
      d.address,
    ].rconcat().named('dbg_cmd_bits');
    final firstAct = Logic(name: 'dbg_first_act_q', width: cmdBits.width);
    final firstRd = Logic(name: 'dbg_first_rd_q', width: cmdBits.width);
    final gotAct = Logic(name: 'dbg_got_act');
    final gotRd = Logic(name: 'dbg_got_rd');
    final openQ = Logic(name: 'dbg_open', width: c.ranks * c.banks);
    final noRow = Logic(name: 'dbg_cas_no_row');
    // MPR reads need no open row: MR3 A2 turns MPR mode on.
    final mprQ = Logic(name: 'dbg_mpr');
    Logic mpr = mprQ;
    Logic anyAct = Const(0);
    Logic anyRd = Const(0);
    Logic opn = openQ;
    Logic bad = Const(0);
    for (var p = 0; p < c.ratio; p++) {
      final ras = d.rasN[p];
      final cas = d.casN[p];
      final we = d.weN[p];
      final ba = d.bank.getRange(p * c.bankWidth, (p + 1) * c.bankWidth);
      final a10 = d.address[p * c.addressWidth + 10];
      final act = ~ras & cas & we;
      final pre = ~ras & cas & ~we;
      final col = ras & ~cas;
      final mrs = ~ras & ~cas & ~we;
      final pAll = ~d.csN.getRange(p * c.ranks, (p + 1) * c.ranks).and();
      final mprNow = mux<Logic>(
        pAll & mrs & ba.eq(3),
        d.address[p * c.addressWidth + 2],
        mpr,
      );
      for (var r = 0; r < c.ranks; r++) {
        final cs = ~d.csN[p * c.ranks + r];
        final bits = [for (var b = 0; b < c.banks; b++) opn[r * c.banks + b]];
        final hitB = [for (var b = 0; b < c.banks; b++) ba.eq(b)];
        bad = bad | (cs & col & ~mpr & ~ddr3AndOr(hitB, bits));
        final next = [
          for (var b = 0; b < c.banks; b++)
            mux<Logic>(
              cs & act & hitB[b],
              Const(1),
              mux<Logic>(cs & pre & (a10 | hitB[b]), Const(0), bits[b]),
            ),
        ];
        opn = [
          for (var i = 0; i < c.ranks * c.banks; i++)
            i ~/ c.banks == r ? next[i % c.banks] : opn[i],
        ].rconcat();
        anyAct = anyAct | (cs & act);
        anyRd = anyRd | (cs & col & we);
      }
      mpr = mprNow;
    }
    Sequential(clk, [
      If(
        reset,
        then: [
          gotAct < 0,
          gotRd < 0,
          openQ < 0,
          noRow < 0,
          mprQ < 0,
          firstAct < 0,
          firstRd < 0,
        ],
        orElse: [
          If(
            init.done & anyAct & ~gotAct,
            then: [firstAct < cmdBits, gotAct < 1],
          ),
          If(init.done & anyRd & ~gotRd, then: [firstRd < cmdBits, gotRd < 1]),
          openQ < opn,
          mprQ < mpr,
          If(init.done & bad, then: [noRow < 1]),
        ],
      ),
    ]);
    addOutput('dbg_first_act', width: cmdBits.width) <= firstAct;
    addOutput('dbg_first_rd', width: cmdBits.width) <= firstRd;
    addOutput('dbg_cas_no_row') <= noRow;

    final addrErr = Logic(name: 'addr_err_q');
    Sequential(clk, [
      If(
        reset,
        then: [addrErr < 0],
        orElse: [
          If(
            (full ? front.addrErr : s.output('addr_err')) & ~calBad,
            then: [addrErr < 1],
          ),
        ],
      ),
    ]);
    final cause = [s.output('err'), addrErr].rconcat();
    addOutput('init_done') <= init.done;
    addOutput('init_failed') <= init.failed;
    addOutput('geo_ok') <= timers.geoOk;
    addOutput('load_err') <=
        (spdFailed == null ? timers.loadErr : timers.loadErr | spdFailed);
    for (final n in ['refresh_debt', 'queue_count']) {
      addOutput(n, width: s.output(n).width) <= s.output(n);
    }
    addOutput('sched_err_cause', width: errWidth) <= cause;
    addOutput('sched_err') <= cause.or();
    addOutput('mode_write') <= s.output('mode_write');
    addOutput('urgent') <= s.output('urgent');
    if (tr != null) {
      for (final n in [
        'cal_done',
        'cal_failed',
        'cal_state',
        'cal_attempts',
        'cal_phyupd_ignored',
        'cal_fail_code',
        'cal_fail_lane',
        'cal_fail_rank',
        'cal_lane_pass',
        'cal_lane_done',
        'cal_lane_code',
        'cal_lane_wlat',
        'cal_lane_taps',
        'cal_lane_deskew_pass',
        'cal_lane_wphase_both',
        'cal_wlane_lo',
        'cal_wlane_len',
        'cal_wlane_bits',
        'cal_wlane_word',
        'cal_rd_valid_count',
        'cal_wlane_rd_count',
        if (train!.deskewDump) 'cal_desk_eye',
        if (train.deskewDump && train.readBeatSearch) 'cal_desk_beat',
        if (train.stressReads > 0) 'cal_stress_pass',
      ]) {
        addOutput(n, width: tr.output(n).width) <= tr.output(n);
      }
      addOutput('train_refresh_debt', width: tr.output('refresh_debt').width) <=
          tr.output('refresh_debt');
    }
  }

  /// [a] while [selB] is low, else [b]. The side that is not picked sees
  /// no VALID and no READY.
  static HarborMemoryWaist _pick(
    HarborMemoryWaist a,
    HarborMemoryWaist b,
    Logic selB,
  ) {
    final g = HarborMemoryWaist(a.config);
    bool hs(String n) => n.endsWith('_VALID') || n.endsWith('_READY');
    for (final MapEntry(:key, :value) in a.getPorts({
      PairDirection.fromProvider,
    }).entries) {
      g.port(key) <= mux<Logic>(selB, b.port(key), value);
    }
    for (final MapEntry(:key, :value) in a.getPorts({
      PairDirection.fromConsumer,
    }).entries) {
      value <= (hs(key) ? g.port(key) & ~selB : g.port(key));
      b.port(key) <= (hs(key) ? g.port(key) & selB : g.port(key));
    }
    return g;
  }

  /// [w] with the request handshake held off while [open] is low.
  static HarborMemoryWaist _gate(HarborMemoryWaist w, Logic open) {
    final g = HarborMemoryWaist(w.config);
    for (final MapEntry(:key, :value) in w.getPorts({
      PairDirection.fromProvider,
    }).entries) {
      g.port(key) <= (identical(value, w.reqValid) ? value & open : value);
    }
    for (final MapEntry(:key, :value) in w.getPorts({
      PairDirection.fromConsumer,
    }).entries) {
      value <=
          (identical(value, w.reqReady) ? g.port(key) & open : g.port(key));
    }
    return g;
  }
}
