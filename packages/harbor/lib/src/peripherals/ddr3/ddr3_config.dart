import '../../util/pretty_string.dart';
import 'ddr3_jedec.dart';

/// SDRAM memory type.
enum HarborDdrType {
  /// DDR SDRAM (double data rate, first generation).
  ddr,

  /// DDR2 SDRAM.
  ddr2,

  /// DDR3 SDRAM (e.g., OrangeCrab).
  ddr3,

  /// DDR3L (low-voltage DDR3, e.g., Arty S7).
  ddr3l,

  /// DDR4 SDRAM.
  ddr4,

  /// DDR5 SDRAM.
  ddr5,

  /// LPDDR4 (low-power).
  lpddr4,

  /// LPDDR5 (low-power).
  lpddr5,
}

/// Where the controller reads the module SPD over I2C.
class Ddr3SpdSource {
  /// SPD EEPROM address on the I2C bus, 7 bit.
  final int i2cAddr;

  /// I2C mux address, or null when the SPD sits on the main bus.
  final int? muxAddr;

  /// Mux channel that carries the SPD bus, null when there is no mux.
  final int? muxChannel;

  /// FPGA pin of the active low mux reset, or null when the board has none.
  /// The SPD reader drives it low and then high before the first transfer.
  final String? muxResetPin;

  const Ddr3SpdSource({
    required this.i2cAddr,
    this.muxAddr,
    this.muxChannel,
    this.muxResetPin,
  }) : assert((muxAddr == null) == (muxChannel == null));

  @override
  bool operator ==(Object other) =>
      other is Ddr3SpdSource &&
      other.i2cAddr == i2cAddr &&
      other.muxAddr == muxAddr &&
      other.muxChannel == muxChannel &&
      other.muxResetPin == muxResetPin;

  @override
  int get hashCode => Object.hash(i2cAddr, muxAddr, muxChannel, muxResetPin);
}

/// SDRAM memory configuration.
class HarborDdrConfig with HarborPrettyString {
  /// Memory type.
  final HarborDdrType type;

  /// Total memory size in bytes.
  final int size;

  /// Data bus width in bits (typically 8, 16, or 32).
  final int dataWidth;

  /// Clock frequency in Hz.
  final int frequency;

  /// Number of ranks.
  final int ranks;

  /// Number of bank groups (DDR4/5) or banks (SDR/DDR/DDR2/DDR3).
  final int banks;

  /// Row address width.
  final int rowWidth;

  /// Column address width.
  final int colWidth;

  /// CAS latency.
  final int casLatency;

  /// Device density. It sets tRFC.
  final DdrDensity density;

  /// Board DM wiring: DM pad `l` (in DQS group `l`) carries the mask of byte
  /// lane `dmRemapping[l]`. Null means pad `l` carries lane `l`.
  final List<int>? dmRemapping;

  /// SPD source. When set, the controller loads timings from the module.
  final Ddr3SpdSource? spd;

  /// JEDEC speed bin of the parts. It sets the build-time timings.
  final Ddr3SpeedBin speedBin;

  /// DQ bits per DRAM part, 4, 8 or 16. It sets the page size.
  final int deviceWidth;

  /// Case temperature above 85 C. It halves tREFI and sets MR2 SRT.
  final bool extendedTemp;

  /// Rank 1 address lines are mirrored (SPD byte 63 bit 0): A3/A4, A5/A6,
  /// A7/A8 and BA0/BA1 swap. The SPD reader can change it at run time.
  final bool rank1Mirrored;

  /// The memory is a module in a socket. The board zon file marks it as a
  /// SO-DIMM and leaves the fitted size to the SPD read at run time.
  final bool socketed;

  /// The memory has a chip select pin. A board with one part and no chip
  /// select wires the pin of the part low, so [ranks] must be 1.
  final bool chipSelect;

  const HarborDdrConfig({
    required this.type,
    required this.size,
    this.dataWidth = 16,
    required this.frequency,
    this.ranks = 1,
    this.banks = 8,
    this.rowWidth = 15,
    this.colWidth = 10,
    this.casLatency = 6,
    this.density = DdrDensity.gb2,
    this.dmRemapping,
    this.spd,
    required this.speedBin,
    this.deviceWidth = 16,
    this.extendedTemp = false,
    this.rank1Mirrored = false,
    this.socketed = false,
    this.chipSelect = true,
  }) : assert(
         chipSelect || ranks == 1,
         'a memory with no chip select has one rank',
       ),
       assert(
         size <=
             banks *
                 (1 << rowWidth) *
                 (1 << colWidth) *
                 (dataWidth ~/ 8) *
                 ranks,
         'size exceeds the addressable geometry',
       );

  /// OrangeCrab r0.2 DDR3 config: Micron MT41K64M16TW-107, 1 Gb (128MB,
  /// 16-bit, 400 MHz). 8K rows, 1K columns, 8 banks (litedram `MT41K64M16`).
  /// The DM pads are crossed: litex-boards `gsd_orangecrab.py` (commit
  /// 8215d8d, line 181) sets `dm_remapping = {0:1, 1:0}`. The -107 marking
  /// is DDR3-1866. It also meets the 1600K bin, and the board runs at 400 MHz,
  /// so [speedBin] is [Ddr3SpeedBin.s1600k].
  const HarborDdrConfig.orangeCrab({
    Ddr3SpeedBin speedBin = Ddr3SpeedBin.s1600k,
  }) : this(
         speedBin: speedBin,
         deviceWidth: 16,
         type: HarborDdrType.ddr3,
         size: 128 * 1024 * 1024,
         dataWidth: 16,
         frequency: 400000000,
         ranks: 1,
         banks: 8,
         rowWidth: 13,
         colWidth: 10,
         casLatency: 6,
         density: DdrDensity.gb1,
         dmRemapping: const [1, 0],
         spd: null,
       );

  /// Arty S7 DDR3L config: Micron MT41K128M16JT-125, 2 Gb (256MB, 16-bit,
  /// 333 MHz). 16K rows, 1K columns, 8 banks. The -125 marking is
  /// DDR3-1600K.
  const HarborDdrConfig.artyS7({Ddr3SpeedBin speedBin = Ddr3SpeedBin.s1600k})
    : this(
        speedBin: speedBin,
        deviceWidth: 16,
        type: HarborDdrType.ddr3l,
        size: 256 * 1024 * 1024,
        dataWidth: 16,
        frequency: 333333333,
        ranks: 1,
        banks: 8,
        rowWidth: 14,
        colWidth: 10,
        casLatency: 5,
        density: DdrDensity.gb2,
        dmRemapping: null,
        spd: null,
      );

  /// Alinx AX7203 DDR3 config: two Micron MT41J256M16HA-125 (4 Gb x16 each)
  /// on a 32-bit bus, 1 GB, 400 MHz (800 MT/s, AX7203 manual p.6 and p.12).
  /// Each part is 8 banks, 32K rows (A[14:0]) and 1K columns. The two parts
  /// share address and command.
  ///
  /// The controller uses CL 6 and CWL 5 at tCK 2.5 ns. The part is a 1600K
  /// bin, so [Ddr3Timings.forPart] gives its AC timings. tRFC for 4 Gb is 260
  /// ns (JESD79-3F), the value in [DdrDensity.gb4].
  /// The -125 marking is DDR3-1600 CL 11 (Micron 4Gb DDR3L data sheet,
  /// Table 1), the 1600K bin.
  const HarborDdrConfig.ax7203()
    : this(
        speedBin: Ddr3SpeedBin.s1600k,
        type: HarborDdrType.ddr3,
        size: 1024 * 1024 * 1024,
        dataWidth: 32,
        frequency: 400000000,
        ranks: 1,
        banks: 8,
        rowWidth: 15,
        colWidth: 10,
        casLatency: 6,
        density: DdrDensity.gb4,
        dmRemapping: null,
        spd: null,
      );

  /// Digilent Nexys Video DDR3 config: one Micron MT41K256M16HA-125, 4 Gb
  /// (512MB, 16-bit), run at 333.33 MHz (tCK 3000 ps, CL 5) at 1.5 V. The
  /// part is 8 banks, 32K rows (A[14:0]) and 1K columns, with no chip select
  /// pin. The -125 marking is DDR3-1600 CL 11, the 1600K bin, and tRFC of 4
  /// Gb is 260 ns. 400 MHz is a later step through the tCK of
  /// `HarborDdr3Board.nexysVideo`.
  const HarborDdrConfig.nexysVideo({
    Ddr3SpeedBin speedBin = Ddr3SpeedBin.s1600k,
  }) : this(
         speedBin: speedBin,
         deviceWidth: 16,
         type: HarborDdrType.ddr3,
         size: 512 * 1024 * 1024,
         dataWidth: 16,
         frequency: 333333333,
         ranks: 1,
         banks: 8,
         rowWidth: 15,
         colWidth: 10,
         casLatency: 5,
         density: DdrDensity.gb4,
         dmRemapping: null,
         spd: null,
         chipSelect: false,
       );

  /// Micron MT8JTF12864HZ-1G6 SODIMM on the KC705: 1 GB, 64-bit, one rank,
  /// run at 333.33 MHz (tCK 3000 ps, CL 5). 400 MHz is a later step through
  /// the tCK of `HarborDdr3Board.kc705`. Geometry and density are the worst
  /// case the socket allows, so the SPD can select any module that fits. A15
  /// and a second rank (S1, CKE1, ODT1) are routed, giving 16 row bits and 2
  /// ranks. The widest 64-bit
  /// module uses 8 Gb x8 devices: 64K rows, 2K columns (A[11, 9:0]) and 8
  /// banks (Micron 8Gb DDR3L Table 2), so density is [DdrDensity.gb8]. [size]
  /// is the fitted module. The SPD is at 0x50 behind the PCA9548 at 0x74,
  /// channel 6 (UG810 v1.9 Figure 1-22 and the I2C devices table). The mux
  /// reset IIC_MUX_RESET_B is on pin P23 (UG810, I2C Bus Switch).
  /// The module is MT8JTF12864HZ-1G6G1 (UG810 v1.9, J1): -1G6 is DDR3-1600,
  /// the 1600K bin, with x8 parts.
  /// [ranks] is 2 for the preset. A one rank module sets it to 1.
  const HarborDdrConfig.kc705({int ranks = 2})
    : this(
        speedBin: Ddr3SpeedBin.s1600k,
        deviceWidth: 8,
        type: HarborDdrType.ddr3,
        size: 1024 * 1024 * 1024,
        dataWidth: 64,
        frequency: 333333333,
        ranks: ranks,
        socketed: true,
        banks: 8,
        rowWidth: 16,
        colWidth: 11,
        casLatency: 5,
        density: DdrDensity.gb8,
        dmRemapping: null,
        spd: const Ddr3SpdSource(
          i2cAddr: 0x50,
          muxAddr: 0x74,
          muxChannel: 6,
          muxResetPin: 'P23',
        ),
      );

  @override
  bool operator ==(Object other) =>
      other is HarborDdrConfig &&
      other.type == type &&
      other.size == size &&
      other.dataWidth == dataWidth &&
      other.frequency == frequency &&
      other.ranks == ranks &&
      other.banks == banks &&
      other.rowWidth == rowWidth &&
      other.colWidth == colWidth &&
      other.casLatency == casLatency &&
      other.density == density &&
      _sameList(other.dmRemapping, dmRemapping) &&
      other.spd == spd &&
      other.speedBin == speedBin &&
      other.deviceWidth == deviceWidth &&
      other.extendedTemp == extendedTemp &&
      other.rank1Mirrored == rank1Mirrored &&
      other.socketed == socketed &&
      other.chipSelect == chipSelect;

  @override
  int get hashCode => Object.hash(
    type,
    size,
    dataWidth,
    frequency,
    ranks,
    banks,
    rowWidth,
    colWidth,
    casLatency,
    density,
    Object.hashAll(dmRemapping ?? const []),
    spd,
    speedBin,
    deviceWidth,
    extendedTemp,
    rank1Mirrored,
    socketed,
    chipSelect,
  );

  static bool _sameList(List<int>? a, List<int>? b) {
    if (a == null || b == null) return a == b;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Build-time timings of the parts at [tCkPs].
  Ddr3Timings get timings => Ddr3Timings.forPart(
    speedBin,
    density,
    tCkPs,
    deviceWidth: deviceWidth,
    extendedTemp: extendedTemp,
  );

  /// Clock period in ps.
  int get tCkPs => (1e12 / frequency).round();

  /// Frequency in MHz.
  double get frequencyMhz => frequency / 1e6;

  /// Data rate in MT/s (ddr transfers on both clock edges).
  int get dataRate => frequency * 2;

  /// Bandwidth in MB/s.
  double get bandwidthMBs => dataRate * dataWidth / 8 / 1e6;

  @override
  String toString() =>
      'HarborDdrConfig(${type.name}, ${size ~/ (1024 * 1024)} MB, '
      '${frequencyMhz.toStringAsFixed(0)} MHz)';

  @override
  String toPrettyString([
    HarborPrettyStringOptions options = const HarborPrettyStringOptions(),
  ]) {
    final p = options.prefix;
    final c = options.childPrefix;
    final buf = StringBuffer('${p}HarborDdrConfig(\n');
    buf.writeln('${c}type: ${type.name},');
    buf.writeln('${c}size: ${size ~/ (1024 * 1024)} MB,');
    buf.writeln('${c}dataWidth: $dataWidth bits,');
    buf.writeln(
      '${c}frequency: ${frequencyMhz.toStringAsFixed(0)} MHz (${dataRate ~/ 1000000} MT/s),',
    );
    buf.writeln('${c}bandwidth: ${bandwidthMBs.toStringAsFixed(0)} MB/s,');
    buf.writeln('${c}CL: $casLatency,');
    buf.writeln('${c}banks: $banks, rows: $rowWidth, cols: $colWidth,');
    buf.write('$p)');
    return buf.toString();
  }
}
