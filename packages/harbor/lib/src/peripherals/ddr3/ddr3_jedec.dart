/// JEDEC DDR3 (JESD79-3) speed bins, density table, timing sets and mode
/// register encoders. All times are in picoseconds unless a name says clocks.
library;

/// DDR3 device density with its tRFC (JESD79-3F, Micron 4Gb DDR3L Table 58).
enum DdrDensity {
  /// 512 Mb.
  mb512(512, 90000, 1),

  /// 1 Gb.
  gb1(1024, 110000, 2),

  /// 2 Gb.
  gb2(2048, 160000, 3),

  /// 4 Gb.
  gb4(4096, 260000, 4),

  /// 8 Gb.
  gb8(8192, 350000, 5);

  const DdrDensity(this.megabits, this.tRfc, this.spdCode);

  /// Device size in megabits.
  final int megabits;

  /// Minimum refresh cycle time in ps.
  final int tRfc;

  /// Density code in SPD byte 4 bits 3:0.
  final int spdCode;

  /// tRFC in ns.
  double get tRfcNs => tRfc / 1000;

  /// The density for an SPD byte 4 code, or null when no DDR3 part has it.
  static DdrDensity? fromSpdCode(int code) {
    for (final d in values) {
      if (d.spdCode == code) return d;
    }
    return null;
  }
}

/// JESD79-3 speed bins up to DDR3-1600.
enum Ddr3SpeedBin {
  /// DDR3-800D, CL 5.
  s800d('800D', 800, 2500, 5, 37500),

  /// DDR3-800E, CL 6.
  s800e('800E', 800, 2500, 6, 37500),

  /// DDR3-1066E, CL 6.
  s1066e('1066E', 1066, 1875, 6, 37500),

  /// DDR3-1066F, CL 7.
  s1066f('1066F', 1066, 1875, 7, 37500),

  /// DDR3-1066G, CL 8.
  s1066g('1066G', 1066, 1875, 8, 37500),

  /// DDR3-1333F, CL 7.
  s1333f('1333F', 1333, 1500, 7, 36000),

  /// DDR3-1333G, CL 8.
  s1333g('1333G', 1333, 1500, 8, 36000),

  /// DDR3-1333H, CL 9.
  s1333h('1333H', 1333, 1500, 9, 36000),

  /// DDR3-1333J, CL 10.
  s1333j('1333J', 1333, 1500, 10, 36000),

  /// DDR3-1600G, CL 8.
  s1600g('1600G', 1600, 1250, 8, 35000),

  /// DDR3-1600H, CL 9.
  s1600h('1600H', 1600, 1250, 9, 35000),

  /// DDR3-1600J, CL 10.
  s1600j('1600J', 1600, 1250, 10, 35000),

  /// DDR3-1600K, CL 11.
  s1600k('1600K', 1600, 1250, 11, 35000);

  const Ddr3SpeedBin(
    this.label,
    this.dataRate,
    this.tCkMin,
    this.cl,
    this.tRas,
  );

  /// Name used in the standard, for example `1600K`.
  final String label;

  /// Data rate in MT/s.
  final int dataRate;

  /// Minimum tCK(avg) in ps.
  final int tCkMin;

  /// CAS latency of the bin in clocks at [tCkMin].
  final int cl;

  /// Minimum row active time in ps.
  final int tRas;

  /// Minimum read command to first data time in ps.
  int get tAa => cl * tCkMin;

  /// Minimum activate to read or write delay in ps.
  int get tRcd => cl * tCkMin;

  /// CL values the bin supports when it is narrower than the tCK windows,
  /// or null (Micron 4Gb DDR3L Tables 53 and 54).
  List<int>? get supportedCl => switch (this) {
    s1066g => const [5, 6, 8],
    s1333j => const [5, 6, 8, 10],
    _ => null,
  };

  /// Minimum precharge time in ps.
  int get tRp => cl * tCkMin;

  /// Minimum activate to activate time in the same bank in ps.
  int get tRc => tRas + tRp;
}

/// Largest tCK(avg) JESD79-3 allows with the DLL on, in ps.
const int ddr3TckMax = 3300;

/// CAS write latency for a clock period (JESD79-3 CWL table). Throws
/// [ArgumentError] below 938 ps.
int ddr3CwlForTck(int tCkPs) {
  if (tCkPs >= 2500) return 5;
  if (tCkPs >= 1875) return 6;
  if (tCkPs >= 1500) return 7;
  if (tCkPs >= 1250) return 8;
  if (tCkPs >= 1071) return 9;
  if (tCkPs >= 938) return 10;
  throw ArgumentError.value(tCkPs, 'tCkPs', 'below 938 ps');
}

/// Standard tCK bands: low end in ps and the highest CL the band holds
/// (JESD79-3 speed bin tables). Each band has one CWL. A band holds tCK from
/// its low end up to the next band, the first band up to 3300 ps.
const List<(int, int)> _clBands = [
  (3000, 6),
  (2500, 6),
  (1875, 8),
  (1500, 10),
  (1250, 11),
  (1071, 13),
  (938, 14),
];

/// The tCK band that holds [tCkPs] as its low end in ps and the highest CL
/// of the band, or null when [tCkPs] is outside the bands.
(int, int)? ddr3ClBand(int tCkPs) {
  if (tCkPs > ddr3TckMax) return null;
  for (final band in _clBands) {
    if (tCkPs >= band.$1) return band;
  }
  return null;
}

/// Lowest CL for [tCkPs] that meets [tAaPs] at the low end of the tCK band
/// holding [tCkPs]. When [allowed] is given, only those CL values count. Returns
/// null when [tCkPs] is outside the bands or no CL fits the band.
int? ddr3LowestLegalCl(int tCkPs, int tAaPs, [Iterable<int>? allowed]) {
  final band = ddr3ClBand(tCkPs);
  if (band == null) return null;
  final (low, maxCl) = band;
  final need = _ceilDiv(tAaPs, low);
  for (var cl = need < 5 ? 5 : need; cl <= maxCl; cl++) {
    if (allowed != null && !allowed.contains(cl)) continue;
    return cl;
  }
  return null;
}

/// Smallest write recovery value an MR0 can hold that is at least [clocks].
int ddr3WrForMr(int clocks) {
  for (final wr in _wrCodes.keys) {
    if (wr >= clocks) return wr;
  }
  throw ArgumentError.value(clocks, 'clocks', 'write recovery above 16');
}

int _ceilDiv(int a, int b) => (a + b - 1) ~/ b;

int _maxPs(int nck, int tCk, int ps) => nck * tCk > ps ? nck * tCk : ps;

/// tCKE in ps for a speed grade given by its minimum clock period.
int _tckeFor(int tCkMinPs, int tCk) {
  final ns = tCkMinPs < 1500 ? 5000 : (tCkMinPs < 2500 ? 5625 : 7500);
  return _maxPs(3, tCk, ns);
}

/// Timing set in ps at one clock period.
class Ddr3Timings {
  /// Clock period.
  final int tCk;

  /// CAS latency in clocks.
  final int cl;

  /// CAS write latency in clocks.
  final int cwl;

  /// Additive latency in clocks.
  final int al;

  /// Activate to read or write.
  final int tRcd;

  /// Precharge time.
  final int tRp;

  /// Row active time.
  final int tRas;

  /// Activate to activate in one bank.
  final int tRc;

  /// Activate to activate in different banks.
  final int tRrd;

  /// Four activate window.
  final int tFaw;

  /// Write recovery.
  final int tWr;

  /// Write to read delay.
  final int tWtr;

  /// Read to precharge.
  final int tRtp;

  /// Refresh cycle time.
  final int tRfc;

  /// Average refresh interval.
  final int tRefi;

  /// Exit reset to first command, after CKE high.
  final int tXpr;

  /// Mode register set to any command.
  final int tMod;

  /// Mode register set to mode register set.
  final int tMrd;

  /// ZQ calibration at initialization.
  final int tZqInit;

  /// ZQ calibration long.
  final int tZqOper;

  /// ZQ calibration short.
  final int tZqCs;

  /// CKE minimum pulse width.
  final int tCke;

  /// Self refresh exit to a command that needs no locked DLL.
  final int tXs;

  /// DLL lock time.
  final int tDllk;

  /// Power-down exit with the DLL on to any command.
  final int tXp;

  /// Precharge power-down exit with the DLL off to a command that needs
  /// the DLL.
  final int tXpdll;

  /// CKE low time from self refresh entry to exit.
  final int tCkesr;

  /// Valid clocks after self refresh or power-down entry.
  final int tCksre;

  /// Valid clocks before self refresh, power-down or reset exit.
  final int tCksrx;

  /// Write leveling MRS to the first DQS rising edge.
  final int tWlmrd;

  /// Write leveling MRS to DQS driven low.
  final int tWldqsen;

  /// Write leveling output delay, maximum.
  final int tWlo;

  /// Write leveling output error, maximum.
  final int tWloe;

  /// Asynchronous Rtt turn-on delay in power-down, maximum.
  final int tAonpd;

  const Ddr3Timings({
    required this.tCk,
    required this.cl,
    required this.cwl,
    this.al = 0,
    required this.tRcd,
    required this.tRp,
    required this.tRas,
    required this.tRc,
    required this.tRrd,
    required this.tFaw,
    required this.tWr,
    required this.tWtr,
    required this.tRtp,
    required this.tRfc,
    required this.tRefi,
    required this.tXpr,
    required this.tMod,
    required this.tMrd,
    required this.tZqInit,
    required this.tZqOper,
    required this.tZqCs,
    required this.tCke,
    required this.tXs,
    required this.tDllk,
    required this.tXp,
    required this.tXpdll,
    required this.tCkesr,
    required this.tCksre,
    required this.tCksrx,
    required this.tWlmrd,
    required this.tWldqsen,
    required this.tWlo,
    required this.tWloe,
    required this.tAonpd,
  });

  /// Builds a set from part values. Times with a clock minimum in the
  /// standard are raised to that minimum at [tCk].
  factory Ddr3Timings.derive({
    required int tCk,
    required int cl,
    required int tRcd,
    required int tRp,
    required int tRas,
    required int tRc,
    required int tRrd,
    required int tFaw,
    required int tWr,
    required int tWtr,
    required int tRtp,
    required int tRfc,
    required int tCkeMinGrade,
    bool extendedTemp = false,
  }) {
    if (tCk > ddr3TckMax) {
      throw ArgumentError.value(tCk, 'tCk', 'above $ddr3TckMax ps');
    }
    if (cl < 5 || cl > 14) {
      throw ArgumentError.value(cl, 'cl', 'outside 5 to 14');
    }
    final tXpr = _maxPs(5, tCk, tRfc + 10000);
    return Ddr3Timings(
      tCk: tCk,
      cl: cl,
      cwl: ddr3CwlForTck(tCk),
      tRcd: tRcd,
      tRp: tRp,
      tRas: tRas,
      tRc: tRc,
      tRrd: _maxPs(4, tCk, tRrd),
      tFaw: tFaw,
      tWr: tWr,
      tWtr: _maxPs(4, tCk, tWtr),
      tRtp: _maxPs(4, tCk, tRtp),
      tRfc: tRfc,
      tRefi: extendedTemp ? 3900000 : 7800000,
      tXpr: tXpr,
      tMod: _maxPs(12, tCk, 15000),
      tMrd: 4 * tCk,
      tZqInit: _maxPs(512, tCk, 640000),
      tZqOper: _maxPs(256, tCk, 320000),
      tZqCs: _maxPs(64, tCk, 80000),
      tCke: _tckeFor(tCkeMinGrade, tCk),
      tXs: tXpr,
      tDllk: 512 * tCk,
      tXp: _maxPs(3, tCk, tCkeMinGrade < 1875 ? 6000 : 7500),
      tXpdll: _maxPs(10, tCk, 24000),
      tCkesr: _tckeFor(tCkeMinGrade, tCk) + tCk,
      tCksre: _maxPs(5, tCk, 10000),
      tCksrx: _maxPs(5, tCk, 10000),
      tWlmrd: 40 * tCk,
      tWldqsen: 25 * tCk,
      tWlo: tCkeMinGrade < 1500 ? 7500 : 9000,
      tWloe: 2000,
      tAonpd: 8500,
    );
  }

  /// Timings of a part in [bin] with [density] at clock period [tCkPs].
  ///
  /// [deviceWidth] 4 or 8 selects the 1 KB page values for tRRD and tFAW,
  /// 16 selects the 2 KB page values. 8 Gb parts always have a 2 KB page.
  /// Throws [ArgumentError] when no CL is legal at [tCkPs].
  factory Ddr3Timings.forPart(
    Ddr3SpeedBin bin,
    DdrDensity density,
    int tCkPs, {
    int deviceWidth = 16,
    bool extendedTemp = false,
  }) {
    if (tCkPs < bin.tCkMin) {
      throw ArgumentError.value(
        tCkPs,
        'tCkPs',
        'faster than ${bin.label} minimum ${bin.tCkMin} ps',
      );
    }
    if (deviceWidth != 4 && deviceWidth != 8 && deviceWidth != 16) {
      throw ArgumentError.value(deviceWidth, 'deviceWidth', 'not 4, 8 or 16');
    }
    // A x16 part or an 8 Gb part has a 2 KB page.
    final wide = deviceWidth == 16 || density == DdrDensity.gb8;
    final cl = ddr3LowestLegalCl(tCkPs, bin.tAa, bin.supportedCl);
    if (cl == null) {
      throw ArgumentError.value(
        tCkPs,
        'tCkPs',
        'no legal CL for ${bin.label} at this tCK',
      );
    }
    final (int rrd, int faw) = switch (bin.dataRate) {
      800 => (10000, wide ? 50000 : 40000),
      1066 => (wide ? 10000 : 7500, wide ? 50000 : 37500),
      1333 => (wide ? 7500 : 6000, wide ? 45000 : 30000),
      _ => (wide ? 7500 : 6000, wide ? 40000 : 30000),
    };
    return Ddr3Timings.derive(
      tCk: tCkPs,
      cl: cl,
      tRcd: bin.tRcd,
      tRp: bin.tRp,
      tRas: bin.tRas,
      tRc: bin.tRc,
      tRrd: rrd,
      tFaw: faw,
      tWr: 15000,
      tWtr: 7500,
      tRtp: 7500,
      tRfc: density.tRfc,
      tCkeMinGrade: bin.tCkMin,
      extendedTemp: extendedTemp,
    );
  }

  /// A copy with the given fields changed.
  Ddr3Timings copyWith({
    int? tCk,
    int? cl,
    int? cwl,
    int? al,
    int? tRcd,
    int? tRp,
    int? tRas,
    int? tRc,
    int? tRrd,
    int? tFaw,
    int? tWr,
    int? tWtr,
    int? tRtp,
    int? tRfc,
    int? tRefi,
    int? tXpr,
    int? tMod,
    int? tMrd,
    int? tZqInit,
    int? tZqOper,
    int? tZqCs,
    int? tCke,
    int? tXs,
    int? tDllk,
    int? tXp,
    int? tXpdll,
    int? tCkesr,
    int? tCksre,
    int? tCksrx,
    int? tWlmrd,
    int? tWldqsen,
    int? tWlo,
    int? tWloe,
    int? tAonpd,
  }) => Ddr3Timings(
    tCk: tCk ?? this.tCk,
    cl: cl ?? this.cl,
    cwl: cwl ?? this.cwl,
    al: al ?? this.al,
    tRcd: tRcd ?? this.tRcd,
    tRp: tRp ?? this.tRp,
    tRas: tRas ?? this.tRas,
    tRc: tRc ?? this.tRc,
    tRrd: tRrd ?? this.tRrd,
    tFaw: tFaw ?? this.tFaw,
    tWr: tWr ?? this.tWr,
    tWtr: tWtr ?? this.tWtr,
    tRtp: tRtp ?? this.tRtp,
    tRfc: tRfc ?? this.tRfc,
    tRefi: tRefi ?? this.tRefi,
    tXpr: tXpr ?? this.tXpr,
    tMod: tMod ?? this.tMod,
    tMrd: tMrd ?? this.tMrd,
    tZqInit: tZqInit ?? this.tZqInit,
    tZqOper: tZqOper ?? this.tZqOper,
    tZqCs: tZqCs ?? this.tZqCs,
    tCke: tCke ?? this.tCke,
    tXs: tXs ?? this.tXs,
    tDllk: tDllk ?? this.tDllk,
    tXp: tXp ?? this.tXp,
    tXpdll: tXpdll ?? this.tXpdll,
    tCkesr: tCkesr ?? this.tCkesr,
    tCksre: tCksre ?? this.tCksre,
    tCksrx: tCksrx ?? this.tCksrx,
    tWlmrd: tWlmrd ?? this.tWlmrd,
    tWldqsen: tWldqsen ?? this.tWldqsen,
    tWlo: tWlo ?? this.tWlo,
    tWloe: tWloe ?? this.tWloe,
    tAonpd: tAonpd ?? this.tAonpd,
  );

  /// The set in clocks. [tCkPs] defaults to [tCk]. Times round up, except
  /// tREFI which rounds down so the interval is never exceeded. [exactPs] is
  /// the real period when [tCkPs] is that period rounded down. tREFI then
  /// rounds down at [exactPs], since a shorter period gives more clocks.
  Ddr3Clocks clocks([int? tCkPs, double? exactPs]) {
    final p = tCkPs ?? tCk;
    int c(int ps) => _ceilDiv(ps, p);
    return Ddr3Clocks(
      tCk: p,
      cl: cl,
      cwl: cwl,
      al: al,
      tRcd: c(tRcd),
      tRp: c(tRp),
      tRas: c(tRas),
      tRc: c(tRc),
      tRrd: c(tRrd),
      tFaw: c(tFaw),
      tWr: c(tWr),
      tWtr: c(tWtr),
      tRtp: c(tRtp),
      tRfc: c(tRfc),
      tRefi: exactPs == null ? tRefi ~/ p : (tRefi / exactPs).floor(),
      tXpr: c(tXpr),
      tMod: c(tMod),
      tMrd: c(tMrd),
      tZqInit: c(tZqInit),
      tZqOper: c(tZqOper),
      tZqCs: c(tZqCs),
      tCke: c(tCke),
      tXs: c(tXs),
      tDllk: c(tDllk),
      tXp: c(tXp),
      tXpdll: c(tXpdll),
      tCkesr: c(tCkesr),
      tCksre: c(tCksre),
      tCksrx: c(tCksrx),
      tWlmrd: c(tWlmrd),
      tWldqsen: c(tWldqsen),
      tWlo: c(tWlo),
      tWloe: c(tWloe),
      tAonpd: c(tAonpd),
    );
  }

  List<int> get _fields => [
    tCk,
    cl,
    cwl,
    al,
    tRcd,
    tRp,
    tRas,
    tRc,
    tRrd,
    tFaw,
    tWr,
    tWtr,
    tRtp,
    tRfc,
    tRefi,
    tXpr,
    tMod,
    tMrd,
    tZqInit,
    tZqOper,
    tZqCs,
    tCke,
    tXs,
    tDllk,
    tXp,
    tXpdll,
    tCkesr,
    tCksre,
    tCksrx,
    tWlmrd,
    tWldqsen,
    tWlo,
    tWloe,
    tAonpd,
  ];

  @override
  bool operator ==(Object other) {
    if (other is! Ddr3Timings) return false;
    final a = _fields;
    final b = other._fields;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(_fields);

  @override
  String toString() => 'Ddr3Timings(tCK $tCk ps, CL $cl, CWL $cwl)';
}

/// Timing set in clocks. Field names match [Ddr3Timings].
class Ddr3Clocks {
  /// Clock period in ps.
  final int tCk;
  final int cl;
  final int cwl;
  final int al;
  final int tRcd;
  final int tRp;
  final int tRas;
  final int tRc;
  final int tRrd;
  final int tFaw;
  final int tWr;
  final int tWtr;
  final int tRtp;
  final int tRfc;
  final int tRefi;
  final int tXpr;
  final int tMod;
  final int tMrd;
  final int tZqInit;
  final int tZqOper;
  final int tZqCs;
  final int tCke;
  final int tXs;
  final int tDllk;
  final int tXp;
  final int tXpdll;
  final int tCkesr;
  final int tCksre;
  final int tCksrx;
  final int tWlmrd;
  final int tWldqsen;
  final int tWlo;
  final int tWloe;
  final int tAonpd;

  const Ddr3Clocks({
    required this.tCk,
    required this.cl,
    required this.cwl,
    required this.al,
    required this.tRcd,
    required this.tRp,
    required this.tRas,
    required this.tRc,
    required this.tRrd,
    required this.tFaw,
    required this.tWr,
    required this.tWtr,
    required this.tRtp,
    required this.tRfc,
    required this.tRefi,
    required this.tXpr,
    required this.tMod,
    required this.tMrd,
    required this.tZqInit,
    required this.tZqOper,
    required this.tZqCs,
    required this.tCke,
    required this.tXs,
    required this.tDllk,
    required this.tXp,
    required this.tXpdll,
    required this.tCkesr,
    required this.tCksre,
    required this.tCksrx,
    required this.tWlmrd,
    required this.tWldqsen,
    required this.tWlo,
    required this.tWloe,
    required this.tAonpd,
  });

  /// Read latency, AL + CL.
  int get rl => al + cl;

  /// Write latency, AL + CWL.
  int get wl => al + cwl;
}

/// MR0 burst length selection, A1 and A0.
enum Ddr3Burst {
  /// Fixed BL8.
  fixedBl8(0),

  /// BC4 or BL8 chosen on the fly.
  onTheFly(1),

  /// Fixed BC4.
  fixedBc4(2);

  const Ddr3Burst(this.bits);
  final int bits;
}

/// MR1 output drive strength, A5 and A1.
enum Ddr3Drive {
  /// RZQ/6, 40 ohm.
  rzq6(0),

  /// RZQ/7, 34 ohm.
  rzq7(1);

  const Ddr3Drive(this.bits);
  final int bits;
}

/// MR1 Rtt_Nom, A9 A6 A2.
enum Ddr3Rtt {
  /// Disabled.
  off(0),

  /// RZQ/4, 60 ohm.
  rzq4(1),

  /// RZQ/2, 120 ohm.
  rzq2(2),

  /// RZQ/6, 40 ohm.
  rzq6(3),

  /// RZQ/12, 20 ohm.
  rzq12(4),

  /// RZQ/8, 30 ohm.
  rzq8(5);

  const Ddr3Rtt(this.bits);
  final int bits;
}

/// MR1 additive latency, A4 A3.
enum Ddr3Al {
  /// AL disabled.
  disabled(0),

  /// AL is CL-1.
  clMinus1(1),

  /// AL is CL-2.
  clMinus2(2);

  const Ddr3Al(this.bits);
  final int bits;
}

/// MR2 dynamic ODT Rtt_WR, A10 A9.
enum Ddr3RttWr {
  /// Dynamic ODT off.
  off(0),

  /// RZQ/4, 60 ohm.
  rzq4(1),

  /// RZQ/2, 120 ohm.
  rzq2(2);

  const Ddr3RttWr(this.bits);
  final int bits;
}

/// MR0 write recovery encodings, A11 A10 A9, keyed by clocks.
const Map<int, int> _wrCodes = {
  5: 1, 6: 2, 7: 3, 8: 4, 10: 5, 12: 6, 14: 7, 16: 0, //
};

/// MR0 CL encodings, A6 A5 A4 A2 packed as bits 3 to 0.
const Map<int, int> _clCodes = {
  5: 2, 6: 4, 7: 6, 8: 8, 9: 10, 10: 12, 11: 14, 12: 1, 13: 3, 14: 5, //
};

/// Value for MR0 on A12 to A0.
int encodeMr0({
  required int cl,
  required int wr,
  Ddr3Burst burst = Ddr3Burst.fixedBl8,
  bool interleaved = false,
  bool dllReset = true,
  bool fastExit = false,
}) {
  final clCode = _clCodes[cl];
  if (clCode == null) throw ArgumentError.value(cl, 'cl', 'outside 5 to 14');
  final wrCode = _wrCodes[wr];
  if (wrCode == null) {
    throw ArgumentError.value(wr, 'wr', 'not 5, 6, 7, 8, 10, 12, 14 or 16');
  }
  return burst.bits |
      (interleaved ? 1 << 3 : 0) |
      ((clCode >> 1) & 0x7) << 4 |
      (clCode & 1) << 2 |
      (dllReset ? 1 << 8 : 0) |
      wrCode << 9 |
      (fastExit ? 1 << 12 : 0);
}

/// Value for MR1 on A12 to A0.
int encodeMr1({
  bool dllEnable = true,
  Ddr3Drive drive = Ddr3Drive.rzq6,
  Ddr3Rtt rttNom = Ddr3Rtt.off,
  Ddr3Al al = Ddr3Al.disabled,
  bool writeLeveling = false,
  bool tdqs = false,
  bool qoff = false,
}) {
  final rtt = rttNom.bits;
  return (dllEnable ? 0 : 1) |
      (drive.bits & 1) << 1 |
      (rtt & 1) << 2 |
      al.bits << 3 |
      (rtt >> 1 & 1) << 6 |
      (writeLeveling ? 1 << 7 : 0) |
      (rtt >> 2 & 1) << 9 |
      (tdqs ? 1 << 11 : 0) |
      (qoff ? 1 << 12 : 0);
}

/// Value for MR2 on A12 to A0.
int encodeMr2({
  required int cwl,
  Ddr3RttWr rttWr = Ddr3RttWr.off,
  int pasr = 0,
  bool asr = false,
  bool srtExtended = false,
}) {
  if (cwl < 5 || cwl > 10) {
    throw ArgumentError.value(cwl, 'cwl', 'outside 5 to 10');
  }
  if (pasr < 0 || pasr > 7) {
    throw ArgumentError.value(pasr, 'pasr', 'outside 0 to 7');
  }
  return pasr |
      (cwl - 5) << 3 |
      (asr ? 1 << 6 : 0) |
      (srtExtended ? 1 << 7 : 0) |
      rttWr.bits << 9;
}

/// Value for MR3 on A12 to A0.
int encodeMr3({bool mprEnable = false, int mprLocation = 0}) {
  if (mprLocation < 0 || mprLocation > 3) {
    throw ArgumentError.value(mprLocation, 'mprLocation', 'outside 0 to 3');
  }
  return mprLocation | (mprEnable ? 1 << 2 : 0);
}
