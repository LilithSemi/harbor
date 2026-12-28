/// DDR3 SPD reader: reads the module SPD over I2C and loads the timers.
library;

import 'dart:math';

import 'package:rohd/rohd.dart';

import 'ddr3_config.dart';
import 'ddr3_i2c_master.dart';
import 'ddr3_jedec.dart';
import 'ddr3_timers.dart';

/// Values on the `status` output.
enum Ddr3SpdStatus {
  /// The SPD loaded into the timers.
  ok,

  /// The mux or the SPD did not answer, a stretch lasted too long or SDA
  /// stayed low.
  noAck,

  /// The CRC in bytes 126 and 127 does not match.
  badCrc,

  /// The module is not DDR3, or the build cannot run it: the clock, the CL,
  /// the geometry or a timing outside its field.
  unsupported,

  /// The read is not done. This is the value from reset until `done`.
  busy,
}

enum _Rs {
  hold0,
  hold1,
  clear,
  prog,
  abort,
  check,
  compute,
  validate,
  load,
  finish,
  end,
}

enum _Cs { prep, fine, base, div }

class _Job {
  final Logic count;
  final Logic? fine;

  /// Divisor in ps, 0 for a job with no division.
  final int den;
  final int addend;
  final int min;
  final Ddr3TimerField? dest;

  const _Job(
    this.count, {
    this.fine,
    required this.den,
    this.addend = 0,
    this.min = 0,
    this.dest,
  });
}

class _Step {
  final Ddr3I2cCmd cmd;
  final int data;
  final bool checkAck;

  const _Step(this.cmd, [this.data = 0, this.checkAck = false]);
}

/// Reads SPD bytes 0 to [lastByte] from the module after reset and loads the
/// results through the timer load port. It runs on its own, ahead of init.
///
/// Sequence: `mux_reset_n` low for [releaseNs] and then high (PCA9548A
/// reset), [releaseNs] more, a bus clear, the mux channel write when
/// [source] has a mux, a second bus clear (a device behind the channel can
/// hold SDA low only once the channel is on), and one random read: address
/// 0 written, then a repeated START and 146 sequential reads, a NACK on the
/// last. One sequential read takes 149 bytes on the bus, byte reads would
/// take about four times that.
///
/// The CRC covers the range byte 0 bit 7 selects (JESD21-C Annex K). The
/// reader converts the times to clocks at [tCkPs] with the rounding of
/// [Ddr3Timings.clocks], and picks the lowest CL that the module lists and
/// that meets tAA in the tCK band of [tCkPs] ([ddr3LowestLegalCl]). Only
/// the fields below change. The other timer fields depend on tCK alone and
/// keep the preset.
///
/// | SPD bytes                  | Timer field                              |
/// | 16, 35, 14, 15             | cl                                       |
/// | 18, 36                     | tRcd                                     |
/// | 20, 37                     | tRp                                      |
/// | 21 low nibble, 22          | tRas                                     |
/// | 21 high nibble, 23, 38     | tRc                                      |
/// | 19                         | tRrd (at least 4 clocks)                 |
/// | 28 low nibble, 29          | tFaw                                     |
/// | 17                         | tWr                                      |
/// | 26                         | tWtr (at least 4 clocks)                 |
/// | 27                         | tRtp (at least 4 clocks)                 |
/// | 24, 25                     | tRfc, and with 10 ns tXpr and tXs        |
/// | 12, 34                     | tCke, tCkesr, tXp, tWlo (tCKmin grade)   |
/// | 4, 5, 7, 8                 | geo_col_width, geo_row_width, geo_ranks, |
/// |                            | geo_size_mb                              |
/// | 63 bit 0                   | `mirror`                                 |
/// | 31 bit 0                   | checked on a build with [extendedTemp]   |
///
/// The module identity goes out with no check: `mfg_id` holds bytes 117
/// (bits 7:0) and 118, `serial` bytes 122 (bits 7:0) to 125, and `part`
/// the part number, bytes 128 (bits 7:0) to 145. `dev_code` is byte 7 bits
/// 2:0, the device width code. `module_type` is byte 3 bits 3:0, the module
/// type. It reads 0 until byte 3 is read.
///
/// The timebase must be 125 ps (bytes 10 and 11) and the fine timebase
/// divisor (byte 9) must not be 0. The module needs 8 banks, a bus width of
/// [dataWidth] and a geometry inside [maxGeometry].
///
/// A failure loads nothing. `status` holds a [Ddr3SpdStatus]: [Ddr3SpdStatus.busy]
/// from reset, then the result when `done` goes high. `done` goes high when
/// the loads are done or the failure is known.
class Ddr3SpdReader extends Module {
  final Ddr3SpdSource source;
  final int clockHz;
  final int busHz;
  final int tCkPs;
  final int dataWidth;
  final Ddr3Geometry maxGeometry;
  final int baseBits;
  final bool extendedTemp;
  final int stretchTimeoutUs;
  final int releaseNs;

  Logic get sclOe => output('scl_oe');
  Logic get sdaOe => output('sda_oe');
  Logic get muxResetN => output('mux_reset_n');
  Logic get load => output('load');
  Logic get loadIndex => output('load_index');
  Logic get loadValue => output('load_value');
  Logic get mirror => output('mirror');
  Logic get done => output('done');
  Logic get status => output('status');
  Logic get mfgId => output('mfg_id');
  Logic get serial => output('serial');
  Logic get part => output('part');
  Logic get devCode => output('dev_code');
  Logic get moduleType => output('module_type');

  /// The last SPD byte read, the end of the part number.
  static const int lastByte = 145;

  /// High from a bus error until the next bus command.
  Logic get busErr => output('bus_err');

  static int get statusWidth => (Ddr3SpdStatus.values.length - 1).bitLength;

  static int _ceilDiv(int a, int b) => (a + b - 1) ~/ b;

  /// Cycles from reset to `done` with one stretch of the full limit in every
  /// bus phase that can wait for SCL. A device that pulls SCL low again
  /// inside one high phase can go past it. The controller uses it as a time
  /// ceiling, so then init ends with `startTimeout` and nothing hangs.
  int get worstCaseCycles {
    final half = _ceilDiv(clockHz, 2 * busHz);
    final quarter = max(1, half ~/ 4);
    final limit = _ceilDiv(stretchTimeoutUs * clockHz, 1000000);
    final bit = quarter + 2 * half + 2 * limit + 8;
    final op = 4 * half + 3 * limit + 16;
    final release = max(2, _ceilDiv(releaseNs * clockHz, 1000000000));
    return 2 * release +
        (lastByte + 16) * 9 * bit +
        32 * op +
        2 * 9 * (2 * half + 2 * limit) +
        4096;
  }

  Ddr3SpdReader(
    Logic clk,
    Logic reset, {
    required Logic sclIn,
    required Logic sdaIn,
    required this.source,
    required this.clockHz,
    this.busHz = 100000,
    required this.tCkPs,
    required this.dataWidth,
    required this.maxGeometry,
    required this.baseBits,
    this.extendedTemp = false,
    this.stretchTimeoutUs = 1000,
    this.releaseNs = 1000,
    super.name = 'ddr3_spd_reader',
  }) : super(
         definitionName:
             'Ddr3SpdReader_a${source.i2cAddr}_m${source.muxAddr}'
             '_c${source.muxChannel}_f${clockHz}_b${busHz}_t${tCkPs}'
             '_w${dataWidth}_${maxGeometry.tag}_e$baseBits'
             '_h${extendedTemp ? 1 : 0}_s${stretchTimeoutUs}_r$releaseNs',
       ) {
    if ((source.muxAddr == null) != (source.muxChannel == null)) {
      throw ArgumentError('muxAddr and muxChannel are both set or both null');
    }
    final channel = source.muxChannel;
    if (channel != null && (channel < 0 || channel > 7)) {
      throw ArgumentError.value(channel, 'muxChannel', 'not 0 to 7');
    }
    for (final (n, a) in [
      ('i2cAddr', source.i2cAddr),
      ('muxAddr', source.muxAddr),
    ]) {
      if (a != null && (a < 0 || a > 0x7F)) {
        throw ArgumentError.value(a, n, 'not a 7 bit address');
      }
    }
    if (busHz < 1 || busHz > 100000) {
      throw ArgumentError.value(busHz, 'busHz', 'not 1 to 100000');
    }
    if (tCkPs < 938 || tCkPs > ddr3TckMax) {
      throw ArgumentError.value(tCkPs, 'tCkPs', 'outside 938 to 3300 ps');
    }
    if (dataWidth < 8 || dataWidth & (dataWidth - 1) != 0) {
      throw ArgumentError.value(dataWidth, 'dataWidth', 'not a power of 2');
    }
    if (maxGeometry.ranks > 2) {
      throw ArgumentError.value(maxGeometry.ranks, 'ranks', 'above 2');
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    sclIn = addInput('scl_in', sclIn);
    sdaIn = addInput('sda_in', sdaIn);

    final band = ddr3ClBand(tCkPs);
    if (band == null) {
      throw ArgumentError.value(tCkPs, 'tCkPs', 'outside the CL bands');
    }
    final (bandLow, maxCl) = band;
    int ck(int ps) => _ceilDiv(ps, tCkPs);

    final resets = <Conditional>[];
    Logic reg(String name, int width, [int init = 0]) {
      final r = Logic(name: name, width: width);
      resets.add(r < Const(init, width: width));
      return r;
    }

    // Bus master and its command lines.
    final mValid = Logic(name: 'm_valid');
    final mCmd = Logic(name: 'm_cmd', width: 3);
    final mData = Logic(name: 'm_data', width: 8);
    final mNack = Logic(name: 'm_nack');
    final master = Ddr3I2cMaster(
      clk,
      reset,
      sclIn: sclIn,
      sdaIn: sdaIn,
      cmdValid: mValid,
      cmd: mCmd,
      txData: mData,
      nack: mNack,
      clockHz: clockHz,
      busHz: busHz,
      stretchTimeoutUs: stretchTimeoutUs,
    );

    // Program of bus commands.
    final spdW = source.i2cAddr << 1;
    final steps = <_Step>[
      if (source.muxAddr != null) ...[
        const _Step(Ddr3I2cCmd.start),
        _Step(Ddr3I2cCmd.write, source.muxAddr! << 1, true),
        _Step(Ddr3I2cCmd.write, 1 << source.muxChannel!, true),
        const _Step(Ddr3I2cCmd.stop),
        const _Step(Ddr3I2cCmd.clear),
      ],
      const _Step(Ddr3I2cCmd.start),
      _Step(Ddr3I2cCmd.write, spdW, true),
      const _Step(Ddr3I2cCmd.write, 0, true),
      const _Step(Ddr3I2cCmd.start),
      _Step(Ddr3I2cCmd.write, spdW | 1, true),
      const _Step(Ddr3I2cCmd.read),
      const _Step(Ddr3I2cCmd.stop),
    ];
    final readPc = steps.length - 2;
    final pcw = (steps.length - 1).bitLength;

    // State.
    final rs = reg('rs', 4);
    final pc = reg('pc', pcw);
    final waitDone = reg('wait_done', 1);
    final holdW = max(2, _ceilDiv(releaseNs * clockHz, 1000000000)).bitLength;
    final holdCycles = max(2, _ceilDiv(releaseNs * clockHz, 1000000000));
    final hold = reg('hold', holdW, holdCycles - 1);
    final holdLoad = Const(holdCycles - 1, width: holdW);
    final muxQ = reg('mux_reset_q', 1);
    final doneQ = reg('done_q', 1);
    final statusQ = reg('status_q', statusWidth, Ddr3SpdStatus.busy.index);
    final bi = reg('byte_index', 8);
    final crc = reg('crc', 16);
    final crcLo = reg('crc_lo', 8);
    final crcOk = reg('crc_ok', 1);
    final b0hi = reg('b0_hi', 1);

    // Captured bytes.
    final typeOk = reg('type_ok', 1);
    final mtb10 = reg('mtb_10_ok', 1);
    final mtb11 = reg('mtb_11_ok', 1);
    final b3 = reg('b3', 4);
    final b4 = reg('b4', 7);
    final b5 = reg('b5', 6);
    final b7 = reg('b7', 6);
    final b8 = reg('b8', 3);
    final b9 = reg('b9', 8);
    final b12 = reg('b12', 8);
    final b14 = reg('b14', 8);
    final b15 = reg('b15', 3);
    final b16 = reg('b16', 8);
    final b17 = reg('b17', 8);
    final b18 = reg('b18', 8);
    final b19 = reg('b19', 8);
    final b20 = reg('b20', 8);
    final b21 = reg('b21', 8);
    final b22 = reg('b22', 8);
    final b23 = reg('b23', 8);
    final b24 = reg('b24', 8);
    final b25 = reg('b25', 8);
    final b26 = reg('b26', 8);
    final b27 = reg('b27', 8);
    final b28 = reg('b28', 4);
    final b29 = reg('b29', 8);
    final b31 = reg('b31', 1);
    final b34 = reg('b34', 8);
    final b35 = reg('b35', 8);
    final b36 = reg('b36', 8);
    final b37 = reg('b37', 8);
    final b38 = reg('b38', 8);
    final b63 = reg('b63', 1);
    final mfg = [
      for (final i in [117, 118]) (i, reg('b$i', 8)),
    ];
    final serial = [for (var i = 122; i <= 125; i++) (i, reg('b$i', 8))];
    final part = [for (var i = 128; i <= lastByte; i++) (i, reg('b$i', 8))];

    // Compute engine.
    final cs = reg('cs', 2);
    final job = reg('job', 4);
    final dq = reg('div_q', 24);
    final dr = reg('div_r', 13);
    final dd = reg('div_d', 13);
    final dc = reg('div_count', 5);
    final dBusy = reg('div_busy', 1);
    final fineNeg = reg('fine_neg', 1);
    final fineQ = reg('fine_q', 13);
    final needQ = reg('need_q', 8);
    final tckMinQ = reg('tck_min_q', 16);
    final badRange = reg('bad_range', 1);

    final fields = <Ddr3TimerField, Logic>{
      for (final f in [
        Ddr3TimerField.tRcd,
        Ddr3TimerField.tRp,
        Ddr3TimerField.tRas,
        Ddr3TimerField.tRc,
        Ddr3TimerField.tRrd,
        Ddr3TimerField.tFaw,
        Ddr3TimerField.tWr,
        Ddr3TimerField.tWtr,
        Ddr3TimerField.tRtp,
        Ddr3TimerField.tRfc,
        Ddr3TimerField.tXpr,
      ])
        f: reg('res_${f.portName}', f.width),
    };

    // Load.
    final li = reg('load_i', 5);
    final loadQ = reg('load_q', 1);
    final idxQ = reg('load_index_q', Ddr3Timers.indexWidth);
    final valQ = reg('load_value_q', Ddr3Timers.valueWidth);

    Const st(_Rs x) => Const(x.index, width: 4);
    Logic inRs(_Rs x) => rs.eq(st(x));

    // Bus program ROM.
    Logic pcPick(Logic Function(_Step) f, int width) {
      Logic r = Const(0, width: width);
      for (var i = steps.length - 1; i >= 0; i--) {
        r = mux<Logic>(pc.eq(Const(i, width: pcw)), f(steps[i]), r);
      }
      return r;
    }

    final stepCmd = pcPick((s) => Const(s.cmd.index, width: 3), 3);
    final stepData = pcPick((s) => Const(s.data, width: 8), 8);
    final stepAck = pcPick((s) => Const(s.checkAck ? 1 : 0), 1);
    final atRead = pc.eq(Const(readPc, width: pcw));
    final atLast = pc.eq(Const(steps.length - 1, width: pcw));
    final inClear = inRs(_Rs.clear);
    final inAbort = inRs(_Rs.abort);
    final issue = ((inRs(_Rs.prog) | inClear | inAbort) & ~waitDone).named(
      'issue',
    );
    mValid <= issue;
    mCmd <=
        mux<Logic>(
          inClear,
          Const(Ddr3I2cCmd.clear.index, width: 3),
          mux<Logic>(inAbort, Const(Ddr3I2cCmd.stop.index, width: 3), stepCmd),
        );
    mData <= stepData;
    mNack <= atRead & bi.eq(lastByte);

    final mDone = master.done;
    final mErr = master.err;
    final rx = master.rxData;
    final byteIn = (inRs(_Rs.prog) & waitDone & mDone & atRead & ~mErr).named(
      'byte_in',
    );

    // CRC over the covered range.
    Logic crcByte(Logic c, Logic b) {
      var v = c ^ (b.zeroExtend(16) << 8);
      for (var i = 0; i < 8; i++) {
        v = mux<Logic>(v[15], (v << 1) ^ Const(0x1021, width: 16), v << 1);
      }
      return v;
    }

    final covers = mux<Logic>(
      mux<Logic>(bi.eq(0), rx[7], b0hi),
      Const(117, width: 8),
      Const(126, width: 8),
    );
    final inCrc = (bi.eq(0) | bi.lt(covers)).named('in_crc');

    // Byte capture.
    List<Conditional> capture(int index, Logic r, [int lo = 0]) => [
      If(
        bi.eq(Const(index, width: 8)),
        then: [r < rx.getRange(lo, lo + r.width)],
      ),
    ];
    final captures = <Conditional>[
      ...capture(3, b3),
      ...capture(4, b4),
      ...capture(5, b5),
      ...capture(7, b7),
      ...capture(8, b8),
      ...capture(9, b9),
      ...capture(12, b12),
      ...capture(14, b14),
      ...capture(15, b15),
      ...capture(16, b16),
      ...capture(17, b17),
      ...capture(18, b18),
      ...capture(19, b19),
      ...capture(20, b20),
      ...capture(21, b21),
      ...capture(22, b22),
      ...capture(23, b23),
      ...capture(24, b24),
      ...capture(25, b25),
      ...capture(26, b26),
      ...capture(27, b27),
      ...capture(28, b28),
      ...capture(29, b29),
      ...capture(31, b31),
      ...capture(34, b34),
      ...capture(35, b35),
      ...capture(36, b36),
      ...capture(37, b37),
      ...capture(38, b38),
      ...capture(63, b63),
      for (final (i, r) in [...mfg, ...serial, ...part]) ...capture(i, r),
      If(bi.eq(0), then: [b0hi < rx[7]]),
      If(bi.eq(2), then: [typeOk < rx.eq(0x0B)]),
      If(bi.eq(10), then: [mtb10 < rx.eq(1)]),
      If(bi.eq(11), then: [mtb11 < rx.eq(8)]),
      If(bi.eq(126), then: [crcLo < rx]),
      If(
        bi.eq(127),
        then: [
          crcOk < [rx, crcLo].concat().eq(crc),
        ],
      ),
      If(inCrc, then: [crc < crcByte(crc, rx)]),
    ];

    // Job table: count, fine byte, divisor, addend, minimum, destination.
    final jobs = <_Job>[
      _Job(b16.zeroExtend(16), fine: b35, den: bandLow),
      _Job(b12.zeroExtend(16), fine: b34, den: 0),
      _Job(
        b18.zeroExtend(16),
        fine: b36,
        den: tCkPs,
        dest: Ddr3TimerField.tRcd,
      ),
      _Job(b20.zeroExtend(16), fine: b37, den: tCkPs, dest: Ddr3TimerField.tRp),
      _Job(
        [b21.getRange(0, 4), b22].concat().zeroExtend(16),
        den: tCkPs,
        dest: Ddr3TimerField.tRas,
      ),
      _Job(
        [b21.getRange(4, 8), b23].concat().zeroExtend(16),
        fine: b38,
        den: tCkPs,
        dest: Ddr3TimerField.tRc,
      ),
      _Job(b19.zeroExtend(16), den: tCkPs, min: 4, dest: Ddr3TimerField.tRrd),
      _Job(
        [b28, b29].concat().zeroExtend(16),
        den: tCkPs,
        dest: Ddr3TimerField.tFaw,
      ),
      _Job(b17.zeroExtend(16), den: tCkPs, dest: Ddr3TimerField.tWr),
      _Job(b26.zeroExtend(16), den: tCkPs, min: 4, dest: Ddr3TimerField.tWtr),
      _Job(b27.zeroExtend(16), den: tCkPs, min: 4, dest: Ddr3TimerField.tRtp),
      _Job([b25, b24].concat(), den: tCkPs, dest: Ddr3TimerField.tRfc),
      _Job(
        [b25, b24].concat(),
        den: tCkPs,
        addend: 10000,
        min: 5,
        dest: Ddr3TimerField.tXpr,
      ),
    ];
    final lastJob = jobs.length - 1;
    Logic jobPick(Logic Function(int) f, int width) {
      Logic r = Const(0, width: width);
      for (var i = jobs.length - 1; i >= 0; i--) {
        r = mux<Logic>(job.eq(Const(i, width: 4)), f(i), r);
      }
      return r;
    }

    final jCount = jobPick((i) => jobs[i].count, 16).named('job_count');
    final jFine = jobPick((i) => jobs[i].fine ?? Const(0, width: 8), 8);
    final jHasFine = jobPick((i) => Const(jobs[i].fine == null ? 0 : 1), 1);
    final jDen = jobPick((i) => Const(jobs[i].den, width: 13), 13);
    final jAdd = jobPick((i) => Const(jobs[i].addend, width: 25), 25);
    final jNoDiv = jobPick((i) => Const(jobs[i].den == 0 ? 1 : 0), 1);

    // Fine offset term: floor((2 * fine * dividend + divisor) / (2 * divisor)).
    final dividend = b9.getRange(4, 8).zeroExtend(13);
    final divisor = b9.getRange(0, 4);
    final fineN = (jFine.signExtend(13) * dividend).getRange(0, 13);
    final fineA = ((fineN << 1) + divisor.zeroExtend(13)).named('fine_a');
    final fineDen = [divisor, Const(0)].concat().zeroExtend(13);
    final fineU = mux<Logic>(
      fineA[12],
      (Const(0, width: 13) - fineA) + fineDen - Const(1, width: 13),
      fineA,
    ).named('fine_u');

    final sum =
        (jCount.zeroExtend(25) * Const(125, width: 25) +
                fineQ.signExtend(25) +
                jAdd)
            .named('ps_sum');
    final ps = mux<Logic>(sum[24], Const(0, width: 24), sum.getRange(0, 24));
    final baseNum = (ps + jDen.zeroExtend(24) - Const(1, width: 24)).named(
      'ceil_num',
    );

    // Divider step: restoring division of dq by dd.
    final dNext = [dr.getRange(0, 12), dq[23]].concat().named('div_next');
    final dGe = dNext.gte(dd);
    List<Conditional> divStart(Logic num, Logic den) => [
      dq < num,
      dr < 0,
      dd < den,
      dc < 24,
      dBusy < 1,
    ];
    final divStep = [
      If(
        dBusy,
        then: [
          dr < mux<Logic>(dGe, dNext - dd, dNext),
          dq < [dq.getRange(0, 23), dGe].concat(),
          dc < dc - 1,
          If(dc.eq(1), then: [dBusy < 0]),
        ],
      ),
    ];

    List<Conditional> nextJob() => [
      If(
        job.eq(Const(lastJob, width: 4)),
        then: [rs < st(_Rs.validate)],
        orElse: [job < job + 1, cs < Const(_Cs.prep.index, width: 2)],
      ),
    ];
    Const sCs(_Cs x) => Const(x.index, width: 2);

    final q = dq;
    final engine = <Conditional>[
      Case(cs, [
        CaseItem(sCs(_Cs.prep), [
          If(
            jHasFine,
            then: [
              ...divStart(fineU.zeroExtend(24), fineDen),
              fineNeg < fineA[12],
              cs < sCs(_Cs.fine),
            ],
            orElse: [fineQ < 0, cs < sCs(_Cs.base)],
          ),
        ]),
        CaseItem(sCs(_Cs.fine), [
          If(
            ~dBusy,
            then: [
              fineQ <
                  mux<Logic>(
                    fineNeg,
                    Const(0, width: 13) - q.getRange(0, 13),
                    q.getRange(0, 13),
                  ),
              cs < sCs(_Cs.base),
            ],
          ),
        ]),
        CaseItem(sCs(_Cs.base), [
          If(
            jNoDiv,
            then: [tckMinQ < ps.getRange(0, 16), ...nextJob()],
            orElse: [...divStart(baseNum, jDen), cs < sCs(_Cs.div)],
          ),
        ]),
        CaseItem(sCs(_Cs.div), [
          If(
            ~dBusy,
            then: [
              Case(job, [
                CaseItem(Const(0, width: 4), [
                  needQ <
                      mux<Logic>(
                        q.gt(255),
                        Const(255, width: 8),
                        q.getRange(0, 8),
                      ),
                ]),
                for (var i = 0; i < jobs.length; i++)
                  if (jobs[i].dest != null)
                    () {
                      final f = jobs[i].dest!;
                      final v = mux<Logic>(
                        q.lt(Const(jobs[i].min, width: 24)),
                        Const(jobs[i].min, width: 24),
                        q,
                      );
                      final limit = f == Ddr3TimerField.tWr ? 16 : f.maxValue;
                      return CaseItem(Const(i, width: 4), [
                        fields[f]! < v.getRange(0, f.width),
                        If(v.gt(Const(limit, width: 24)), then: [badRange < 1]),
                      ]);
                    }(),
              ]),
              ...nextJob(),
            ],
          ),
        ]),
      ]),
    ];

    // Decoded values and checks.
    final needEff = mux<Logic>(
      needQ.lt(5),
      Const(5, width: 8),
      needQ,
    ).named('need_cl');
    Logic clVal = Const(0, width: 4);
    Logic clHit = Const(0);
    for (var cl = maxCl; cl >= 5; cl--) {
      final bit = cl <= 11 ? b14[cl - 4] : b15[cl - 12];
      final hit = (bit & needEff.lte(Const(cl, width: 8))).named('cl_hit_$cl');
      clVal = mux<Logic>(hit, Const(cl, width: 4), clVal);
      clHit = clHit | hit;
    }
    clVal = clVal.named('cl_pick');

    final colW = (Const(9, width: 6) + b5.getRange(0, 3).zeroExtend(6)).named(
      'spd_col_width',
    );
    final rowW = (Const(12, width: 6) + b5.getRange(3, 6).zeroExtend(6)).named(
      'spd_row_width',
    );
    final rankCode = b7.getRange(3, 6);
    final ranks = (rankCode.zeroExtend(4) + Const(1, width: 4)).named(
      'spd_ranks',
    );
    final devCode = b7.getRange(0, 3);
    final densCode = b4.getRange(0, 4);
    final perDev = (Const(32, width: 24) << densCode).named('mb_per_device');
    final devW = _log2(dataWidth ~/ 4);
    final devOk = devCode.lte(Const(devW < 2 ? devW : 2, width: 3));
    final sizeMb = ((perDev << (Const(devW, width: 3) - devCode)) << rankCode)
        .named('spd_size_mb');

    int lo(Ddr3GeomField g) => g.range(maxGeometry).$1;
    int hi(Ddr3GeomField g) => g.range(maxGeometry).$2;
    final colOk =
        colW.gte(Const(lo(Ddr3GeomField.colWidth), width: 6)) &
        colW.lte(Const(hi(Ddr3GeomField.colWidth), width: 6));
    final rowOk =
        rowW.gte(Const(lo(Ddr3GeomField.rowWidth), width: 6)) &
        rowW.lte(Const(hi(Ddr3GeomField.rowWidth), width: 6));
    final ranksOk = rankCode.lte(Const(maxGeometry.ranks - 1, width: 3));
    final sizeLimit =
        hi(Ddr3GeomField.sizeMb) < (1 << Ddr3GeomField.sizeMb.width) - 1
        ? hi(Ddr3GeomField.sizeMb)
        : (1 << Ddr3GeomField.sizeMb.width) - 1;
    final sizeOk =
        sizeMb.gte(Const(1, width: 24)) &
        sizeMb.lte(Const(sizeLimit, width: 24));
    final capBits =
        (colW.zeroExtend(8) +
                rowW.zeroExtend(8) +
                rankCode.gt(0).zeroExtend(8) +
                Const(baseBits, width: 8))
            .named('cap_bits');
    final capOk =
        capBits.gte(Const(20, width: 8)) &
        capBits.lt(Const(40, width: 8)) &
        sizeMb.lte(
          Const(1, width: 24) << (capBits - Const(20, width: 8)).getRange(0, 5),
        );
    final busCode = _log2(dataWidth ~/ 8);
    final geoOk =
        (b4.getRange(4, 7).eq(0) &
                densCode.lte(6) &
                devOk &
                b8.eq(Const(busCode, width: 3)) &
                colOk &
                rowOk &
                ranksOk &
                sizeOk &
                capOk)
            .named('spd_geometry_ok');

    final timeOk =
        (typeOk &
                mtb10 &
                mtb11 &
                b9.getRange(0, 4).neq(0) &
                tckMinQ.lte(Const(tCkPs, width: 16)) &
                clHit &
                ~badRange &
                (extendedTemp ? b31 : Const(1)))
            .named('spd_time_ok');

    // Fields from the tCKmin grade.
    final g1500 = tckMinQ.lt(Const(1500, width: 16));
    final g1875 = tckMinQ.lt(Const(1875, width: 16));
    final g2500 = tckMinQ.lt(Const(2500, width: 16));
    int maxPs(int nck, int ps) => nck * tCkPs > ps ? nck * tCkPs : ps;
    Logic pick3(int fast, int mid, int slow, int width) => mux<Logic>(
      g1500,
      Const(fast, width: width),
      mux<Logic>(g2500, Const(mid, width: width), Const(slow, width: width)),
    );
    final tCke = pick3(
      ck(maxPs(3, 5000)),
      ck(maxPs(3, 5625)),
      ck(maxPs(3, 7500)),
      Ddr3TimerField.tCke.width,
    );
    final tCkesr = pick3(
      ck(maxPs(3, 5000)) + 1,
      ck(maxPs(3, 5625)) + 1,
      ck(maxPs(3, 7500)) + 1,
      Ddr3TimerField.tCkesr.width,
    );
    final tXp = mux<Logic>(
      g1875,
      Const(ck(maxPs(3, 6000)), width: Ddr3TimerField.tXp.width),
      Const(ck(maxPs(3, 7500)), width: Ddr3TimerField.tXp.width),
    );
    final tWlo = mux<Logic>(
      g1500,
      Const(ck(7500), width: Ddr3TimerField.tWlo.width),
      Const(ck(9000), width: Ddr3TimerField.tWlo.width),
    );
    for (final (f, v) in [
      (Ddr3TimerField.tCke, ck(maxPs(3, 7500))),
      (Ddr3TimerField.tCkesr, ck(maxPs(3, 7500)) + 1),
      (Ddr3TimerField.tXp, ck(maxPs(3, 7500))),
      (Ddr3TimerField.tWlo, ck(9000)),
    ]) {
      if (v > f.maxValue) {
        throw ArgumentError.value(tCkPs, 'tCkPs', '${f.name} above its field');
      }
    }

    // Load table: index, value.
    final loads = <(int, Logic)>[
      (Ddr3TimerField.cl.index, clVal),
      for (final f in [
        Ddr3TimerField.tRcd,
        Ddr3TimerField.tRp,
        Ddr3TimerField.tRas,
        Ddr3TimerField.tRc,
        Ddr3TimerField.tRrd,
        Ddr3TimerField.tFaw,
        Ddr3TimerField.tWr,
        Ddr3TimerField.tWtr,
        Ddr3TimerField.tRtp,
        Ddr3TimerField.tRfc,
        Ddr3TimerField.tXpr,
      ])
        (f.index, fields[f]!),
      (Ddr3TimerField.tXs.index, fields[Ddr3TimerField.tXpr]!),
      (Ddr3TimerField.tCke.index, tCke),
      (Ddr3TimerField.tCkesr.index, tCkesr),
      (Ddr3TimerField.tXp.index, tXp),
      (Ddr3TimerField.tWlo.index, tWlo),
      (Ddr3GeomField.colWidth.loadIndex, colW.getRange(0, 4)),
      (Ddr3GeomField.rowWidth.loadIndex, rowW.getRange(0, 5)),
      (Ddr3GeomField.ranks.loadIndex, ranks.getRange(0, 2)),
      (Ddr3GeomField.sizeMb.loadIndex, sizeMb.getRange(0, 16)),
    ];
    final liW = li.width;
    Logic loadPick(Logic Function((int, Logic)) f, int width) {
      Logic r = Const(0, width: width);
      for (var i = loads.length - 1; i >= 0; i--) {
        r = mux<Logic>(li.eq(Const(i, width: liW)), f(loads[i]), r);
      }
      return r;
    }

    final loadIdx = loadPick(
      (e) => Const(e.$1, width: Ddr3Timers.indexWidth),
      Ddr3Timers.indexWidth,
    );
    final loadVal = loadPick(
      (e) => e.$2.zeroExtend(Ddr3Timers.valueWidth),
      Ddr3Timers.valueWidth,
    );

    List<Conditional> failWith(Ddr3SpdStatus s) => [
      statusQ < Const(s.index, width: statusWidth),
      doneQ < 1,
      rs < Const(_Rs.end.index, width: 4),
    ];
    final progAdvance = [
      waitDone < 0,
      If(atLast, then: [rs < st(_Rs.check)], orElse: [pc < pc + 1]),
    ];

    Sequential(clk, [
      If(
        reset,
        then: resets,
        orElse: [
          ...divStep,
          Case(rs, [
            CaseItem(st(_Rs.hold0), [
              If(
                hold.eq(0),
                then: [muxQ < 1, hold < holdLoad, rs < st(_Rs.hold1)],
                orElse: [hold < hold - 1],
              ),
            ]),
            CaseItem(st(_Rs.hold1), [
              If(
                hold.eq(0),
                then: [rs < st(_Rs.clear)],
                orElse: [hold < hold - 1],
              ),
            ]),
            CaseItem(st(_Rs.clear), [
              If(
                ~waitDone & master.ready,
                then: [waitDone < 1],
                orElse: [
                  If(
                    waitDone & mDone,
                    then: [
                      waitDone < 0,
                      If(
                        mErr,
                        then: failWith(Ddr3SpdStatus.noAck),
                        orElse: [rs < st(_Rs.prog)],
                      ),
                    ],
                  ),
                ],
              ),
            ]),
            CaseItem(st(_Rs.prog), [
              If(
                ~waitDone & master.ready,
                then: [waitDone < 1],
                orElse: [
                  If(
                    waitDone & mDone,
                    then: [
                      If.block([
                        Iff(mErr, failWith(Ddr3SpdStatus.noAck)),
                        ElseIf(stepAck & master.sampled, [
                          waitDone < 0,
                          rs < st(_Rs.abort),
                        ]),
                        ElseIf(atRead, [
                          waitDone < 0,
                          If(
                            bi.eq(lastByte),
                            then: [pc < pc + 1],
                            orElse: [bi < bi + 1],
                          ),
                        ]),
                        Else(progAdvance),
                      ]),
                    ],
                  ),
                ],
              ),
            ]),
            CaseItem(st(_Rs.abort), [
              If(
                ~waitDone & master.ready,
                then: [waitDone < 1],
                orElse: [
                  If(
                    waitDone & mDone,
                    then: [waitDone < 0, ...failWith(Ddr3SpdStatus.noAck)],
                  ),
                ],
              ),
            ]),
            CaseItem(st(_Rs.check), [
              If(
                crcOk,
                then: [rs < st(_Rs.compute), job < 0, cs < sCs(_Cs.prep)],
                orElse: failWith(Ddr3SpdStatus.badCrc),
              ),
            ]),
            CaseItem(st(_Rs.compute), engine),
            CaseItem(st(_Rs.validate), [
              If(
                timeOk & geoOk,
                then: [rs < st(_Rs.load), li < 0],
                orElse: failWith(Ddr3SpdStatus.unsupported),
              ),
            ]),
            CaseItem(st(_Rs.load), [
              loadQ < 1,
              idxQ < loadIdx,
              valQ < loadVal,
              li < li + 1,
              If(
                li.eq(Const(loads.length - 1, width: liW)),
                then: [rs < st(_Rs.finish)],
              ),
            ]),
            CaseItem(st(_Rs.finish), [
              loadQ < 0,
              statusQ < Const(Ddr3SpdStatus.ok.index, width: statusWidth),
              doneQ < 1,
              rs < st(_Rs.end),
            ]),
          ]),
          If(byteIn, then: captures),
        ],
      ),
    ]);

    addOutput('scl_oe') <= master.sclOe;
    addOutput('sda_oe') <= master.sdaOe;
    addOutput('mux_reset_n') <= muxQ;
    addOutput('load') <= loadQ;
    addOutput('load_index', width: Ddr3Timers.indexWidth) <= idxQ;
    addOutput('load_value', width: Ddr3Timers.valueWidth) <= valQ;
    addOutput('mirror') <= b63;
    addOutput('done') <= doneQ;
    addOutput('status', width: statusWidth) <= statusQ;
    addOutput('bus_err') <= master.err;
    addOutput('mfg_id', width: 16) <= [for (final (_, r) in mfg) r].rconcat();
    addOutput('serial', width: 32) <=
        [for (final (_, r) in serial) r].rconcat();
    addOutput('part', width: 8 * part.length) <=
        [for (final (_, r) in part) r].rconcat();
    addOutput('dev_code', width: 3) <= b7.getRange(0, 3);
    addOutput('module_type', width: 4) <= b3;
  }

  static int _log2(int v) => v.bitLength - 1;
}
