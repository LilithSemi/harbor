import '../bus/fabric.dart' show HarborFabricPipeline;
import '../bus/port/fabric_kind.dart' show HarborFabricKind;
import '../debug/jtag_remote.dart' show JtagRemote;
import '../pdk/fab_slot.dart';
import '../pdk/io_ring.dart';
import '../pdk/klayout.dart';
import '../pdk/pad_library.dart';
import '../pdk/pad_plan.dart';
import '../pdk/pdk_provider.dart';
import '../pdk/sky130.dart';
import '../pdk/standard_cell_library.dart';
import 'xilinx_hp_sites.dart';

/// Marks a module whose registers must stay separate after flattening.
///
/// The module must reserve its definition name, so that the name in the
/// output is the name the script uses. The FPGA synthesis script keeps its
/// flops. The module stays portable ROHD.
abstract interface class HarborPreserveRegisters {}

/// A module with more reset inputs than `reset`. The SoC drives each input
/// in [resetCopyInputs] with its own copy of the module reset, from the same
/// branch as `reset`, so all copies release on the same edge.
abstract interface class HarborResetCopyInputs {
  List<String> get resetCopyInputs;
}

/// A module with inputs that only the system reset drives, never a local
/// reset of the module. The SoC drives each input in [systemResetInputs]
/// with the hard reset of the clock domain of the module.
abstract interface class HarborSystemResetInputs {
  List<String> get systemResetInputs;
}

/// Marks a module whose FDRE instances must stay in the netlist, also with
/// no load on their output.
///
/// A placement constraint names each such FDRE, so the constraint list and
/// the netlist agree. The module must reserve its definition name.
abstract interface class HarborKeepFdre {}

/// A memory whose read register can go into target block RAM.
///
/// The register can be in the consumer. The module must reserve its
/// definition name, so that the name in the output is the name the script
/// uses, and contain only memories that accept a synchronous read.
/// This is a synthesis preference. It does not change the simulated timing.
abstract interface class HarborPreferBlockRam {
  bool get preferBlockRam;
}

/// Build target describing whether the SoC targets an FPGA or ASIC,
/// and which vendor/PDK to use.
///
/// The target controls what synthesis and place-and-route scripts
/// are generated when calling [HarborSoC.generateAll].
sealed class HarborDeviceTarget {
  /// Human-readable name for this target.
  String get name;

  /// The dual-clock block RAM primitive of this target, or null when the
  /// target has none.
  ///
  /// A block that can keep a `depth x width` storage array off the flop budget
  /// (for example `HarborCdcFifo` with `blockRam: true`) asks the target here.
  /// A null answer means the block must build the array from flops instead.
  /// Every target answers, so a new family only has to add its own case.
  HarborBlockRam? get blockRam => null;

  /// The default outstanding limit of a memory port on a fabric of [kind].
  /// Wishbone is 1. AXI4 and TileLink are 2 on a small part (Spartan-7, ECP5,
  /// iCE40) and 8 on every other target. An explicit `outstanding:` wins.
  int defaultOutstanding(HarborFabricKind kind) =>
      kind == HarborFabricKind.wishbone ? 1 : (smallPart ? 2 : 8);

  /// The default AXI4 fabric pipeline level: compact on a small part, balanced
  /// on every other target. An explicit `axi4Pipeline:` wins.
  HarborFabricPipeline get defaultAxi4Pipeline =>
      smallPart ? HarborFabricPipeline.compact : HarborFabricPipeline.balanced;

  /// True for a part where the area of a deep outstanding queue does not fit.
  bool get smallPart => false;

  const HarborDeviceTarget();

  static const _forms =
      'ecp5:device:package[:speed=6|7|8|:nofsm], ice40:device:package[:nofsm|:dff], '
      'spartan7|artix7|kintex7:device:package[:speed=1|2|3|:lut6cost=N (Spartan-7 parts only)|:nofsm], '
      'verilator[:trace][:threads=N]';

  /// Parses a target string. The forms are `ecp5:device:package` with an
  /// optional `speed=6|7|8` or `nofsm`, `ice40:device:package` with an
  /// optional `nofsm` or `dff` (see [HarborFpgaTarget.ice40Dff]), and
  /// `spartan7|artix7|kintex7:device:package` with an optional `speed=1|2|3`
  /// `lut6cost=N` (Spartan-7 only) or `nofsm`, each at most once. The `spartan7` keyword takes any
  /// 7-series part and the family comes from the part prefix. Also
  /// `verilator` or `sim` with optional `trace` and `threads=N`.
  ///
  /// An FPGA target has no pins and takes [frequency], default 0. Throws
  /// [ArgumentError] with the accepted forms on any other text.
  static HarborDeviceTarget parse(String text, {int? frequency}) {
    ArgumentError bad(String why) =>
        ArgumentError.value(text, 'target', '$why. Accepted forms: $_forms');
    final parts = text.split(':');
    final keyword = parts.first;
    if (keyword == 'verilator' || keyword == 'sim') {
      var trace = false;
      int? threads;
      for (final option in parts.skip(1)) {
        if (option == 'trace' && !trace) {
          trace = true;
        } else if (option.startsWith('threads=') && threads == null) {
          threads = int.tryParse(option.substring('threads='.length));
          if (threads == null || threads < 1) {
            throw bad('threads must be a positive integer');
          }
        } else {
          throw bad('unknown simulation option "$option"');
        }
      }
      return HarborSimTarget(
        frequency: frequency ?? 100000000,
        trace: trace,
        threads: threads ?? 1,
      );
    }
    const fpgaKeywords = {'ecp5', 'ice40', 'spartan7', 'artix7', 'kintex7'};
    if (!fpgaKeywords.contains(keyword)) throw bad('unknown target');
    if (parts.length < 3 || parts.length > 6) {
      throw bad('want vendor:device:package');
    }
    final device = parts[1];
    final package = parts[2];
    if (device.isEmpty || package.isEmpty) {
      throw bad('the device and the package must not be empty');
    }
    String? speed;
    int? lut6Cost;
    var noFsm = false;
    var dff = false;
    for (final option in parts.skip(3)) {
      if (option.startsWith('speed=') && speed == null) {
        speed = option.substring('speed='.length);
        final grades = keyword == 'ecp5'
            ? const ['6', '7', '8']
            : const ['1', '2', '3'];
        if (!grades.contains(speed)) {
          throw bad('speed must be ${grades.join(', ')}');
        }
      } else if (option.startsWith('lut6cost=') &&
          keyword != 'ecp5' &&
          lut6Cost == null) {
        lut6Cost = int.tryParse(option.substring('lut6cost='.length));
        if (lut6Cost == null || lut6Cost <= 0) {
          throw bad('lut6cost must be a positive integer');
        }
      } else if (option == 'nofsm' && !noFsm) {
        noFsm = true;
      } else if (option == 'dff' && keyword == 'ice40' && !dff) {
        dff = true;
      } else {
        throw bad('unknown FPGA option "$option"');
      }
    }
    switch (keyword) {
      case 'ecp5':
        return HarborFpgaTarget.ecp5(
          device: device,
          package: package,
          speedGrade: speed ?? '6',
          frequency: frequency ?? 0,
          noFsm: noFsm,
        );
      case 'ice40':
        return HarborFpgaTarget.ice40(
          device: device,
          package: package,
          frequency: frequency ?? 0,
          noFsm: noFsm,
          ice40Dff: dff,
        );
    }
    final prefix = device.toLowerCase();
    final family = prefix.startsWith('xc7s')
        ? 'spartan7'
        : prefix.startsWith('xc7a')
        ? 'artix7'
        : prefix.startsWith('xc7k')
        ? 'kintex7'
        : throw bad('the part must start with xc7s, xc7a or xc7k');
    if (keyword != 'spartan7' && keyword != family) {
      throw bad('the part $device is not a $keyword part');
    }
    if (lut6Cost != null && family != 'spartan7') {
      throw bad('lut6cost is for Spartan-7 parts only');
    }
    return switch (family) {
      'spartan7' => HarborFpgaTarget.spartan7(
        device: device,
        package: package,
        speedGrade: speed ?? '1',
        frequency: frequency ?? 0,
        useOpenXc7: true,
        useHimbaechel: true,
        xilinxLut6Cost: lut6Cost,
        noFsm: noFsm,
      ),
      'artix7' => HarborFpgaTarget.artix7(
        device: device,
        package: package,
        speedGrade: speed ?? '1',
        frequency: frequency ?? 0,
        useOpenXc7: true,
        noFsm: noFsm,
        useHimbaechel: true,
      ),
      _ => HarborFpgaTarget.kintex7(
        device: device,
        package: package,
        speedGrade: speed ?? '1',
        frequency: frequency ?? 0,
        useOpenXc7: true,
        useHimbaechel: true,
        noFsm: noFsm,
      ),
    };
  }
}

/// The dual-clock block RAM primitive of a device family.
///
/// Each value names the vendor cell that the family maps a dual-clock
/// `depth x width` memory onto. Harbor does not instantiate the cell by hand:
/// it emits the inference template that the family's synthesis tool maps onto
/// this cell. The name here says which cell to expect in the netlist, and which
/// cell to count when you check the fit.
enum HarborBlockRam {
  /// Lattice ECP5 EBR: `DP16KD`, 18 kbit, one clock for each of the two ports.
  dp16kd,

  /// Lattice iCE40 EBR: `SB_RAM40_4K`, 4 kbit, separate `RCLK` and `WCLK`.
  sbRam40_4k,

  /// Xilinx 7-series block RAM: `RAMB18E1`/`RAMB36E1`, one clock for each of
  /// the two ports.
  ramb,

  /// Cyclone IV E M9K: 9 kbit, 1024 words of 9 bits, one read and one write
  /// port on a shared clock. Harbor emits the inference template, because
  /// nextpnr takes the memory from synthesis.
  m9k,
}

/// The FTDI channel and the GPIO layout that reach the config JTAG of a board.
///
/// The default is channel A with the layout of the Digilent boards that put
/// JTAG on the first channel. A board whose JTAG is on channel B sets its own.
class HarborFtdiJtag {
  /// FTDI channel index, 0 for A and 1 for B.
  final int channel;

  /// Initial value of the FTDI GPIO data lines.
  final int layoutData;

  /// Initial direction of the FTDI GPIO data lines.
  final int layoutDirection;

  const HarborFtdiJtag({
    this.channel = 0,
    this.layoutData = 0x0088,
    this.layoutDirection = 0x008b,
  });
}

/// Implemented by a bus master that exposes a debug module over the FPGA
/// config-JTAG BSCAN tunnel (e.g. a RISC-V DM). When a SoC has such a master
/// and an FPGA target, [HarborSoC.generateAll] auto-emits an `openocd.cfg` via
/// [HarborFpgaTarget.generateOpenocdConfig].
abstract interface class HarborJtagDebug {
  /// Inner debug-module IR width in bits for the nested BSCAN tunnel.
  int get jtagInnerIrWidth;

  /// The debug module's JTAG IDCODE, or null if unknown.
  int? get jtagDmIdcode;
}

/// Xilinx 7-series family for the Vivado/openXC7 vendors.
///
/// Set once by each Xilinx constructor. [HarborFpgaTarget._prjxrayFamily]
/// reads this instead of parsing [HarborFpgaTarget.name], so the prjxray-db
/// directory name a target maps to never depends on the `name` string.
enum _XilinxFamily {
  /// prjxray-db directory `spartan7`.
  spartan7,

  /// prjxray-db directory `artix7`.
  artix7,

  /// prjxray-db directory `kintex7`.
  kintex7,
}

/// Bits that a [HarborBitstreamPatch] sets in one word of a frame.
class HarborFramePatch {
  /// Frame address.
  final int frame;

  /// Index of the 32-bit word in the frame.
  final int word;

  /// Bits that are set in the word. The other bits do not change.
  final int orMask;

  const HarborFramePatch({
    required this.frame,
    required this.word,
    required this.orMask,
  });

  /// The frame address as the text of a frame file.
  String get frameText =>
      '0x${frame.toRadixString(16).toUpperCase().padLeft(8, '0')}';

  /// The mask as 8 hex digits.
  String get maskText =>
      '0x${orMask.toRadixString(16).toUpperCase().padLeft(8, '0')}';
}

/// Edits that a board needs in the bitstream, which the tools do not make.
///
/// The openXC7 Makefile appends [fasmLines] to the FASM after nextpnr, and
/// sets the bits of [frames] after fasm2frames. The Makefile has the patch
/// only when the design uses [whenPin] of the board catalog.
class HarborBitstreamPatch {
  /// Name of the pin of the board catalog that needs the patch.
  final String whenPin;

  /// FASM lines to append.
  final List<String> fasmLines;

  /// Frame bits to set.
  final List<HarborFramePatch> frames;

  const HarborBitstreamPatch({
    required this.whenPin,
    this.fasmLines = const [],
    this.frames = const [],
  });

  /// Throws an [ArgumentError] when a FASM line has a character that the
  /// Makefile quoting does not take: a quote, a dollar sign or a line break.
  void check() {
    for (final line in fasmLines) {
      if (line.contains(RegExp("['\\\$\\n\\r]"))) {
        throw ArgumentError.value(
          line,
          'fasmLines',
          "has ', \$ or a line break",
        );
      }
    }
  }
}

/// FPGA target with vendor-specific toolchain configuration.
///
/// ```dart
/// final target = HarborFpgaTarget.ice40(
///   device: 'up5k',
///   package: 'sg48',
///   frequency: 48000000,
///   pinMap: {'uart_tx': 'P1', 'uart_rx': 'P2'},
/// );
/// ```
class HarborFpgaTarget extends HarborDeviceTarget {
  @override
  final String name;

  /// FPGA vendor.
  final HarborFpgaVendor vendor;

  /// Uses nextpnr's Himbächel Xilinx backend for the openXC7 flow. It is true
  /// by default on an openXC7 target. False selects the legacy nextpnr-xilinx
  /// flow. This flag is for Xilinx only, so the Cyclone IV flow uses
  /// Himbächel when it is false.
  final bool useHimbaechel;

  final HarborPlacer? _placer;

  /// The nextpnr placer the openXC7 Makefile uses by default. It is static
  /// with Himbächel and heap with nextpnr-xilinx, which has no static placer.
  /// The `PLACER` Make variable overrides it.
  HarborPlacer get placer =>
      _placer ??
      (useHimbaechel || vendor == HarborFpgaVendor.cyclone4
          ? HarborPlacer.static_
          : HarborPlacer.heap);

  /// Device part number (e.g., `'up5k'`, `'lfe5u-45f'`, `'xc7s50'`).
  final String device;

  /// Package (e.g., `'sg48'`, `'CABGA381'`, `'ftgb196'`).
  final String package;

  /// Target clock frequency in Hz.
  final int frequency;

  /// Pin constraints: signal name → pin identifier.
  final Map<String, String> pinMap;

  /// Extra constraint lines, written into the generated file without a change.
  ///
  /// The key is a label only. The value is one full line of the constraint
  /// language of this target's family, with its own terminator (an LPF
  /// statement ends with `;`, a PCF or XDC line does not). The lines go at the
  /// end of the file, between `# BEGIN extraConstraints` and
  /// `# END extraConstraints`.
  ///
  /// Every family has its own language: iCE40 writes PCF, ECP5 writes LPF, and
  /// Xilinx writes XDC. Harbor does not translate between them and does not
  /// check the syntax, so a line that is correct for one family goes to the
  /// place-and-route tool of another family as written, and that tool rejects
  /// it. Keep one map for each family.
  ///
  /// These lines are added to the [pinMap] constraints, they do not replace
  /// them. In LPF, a second `IOBUF PORT` statement for a pin that [pinMap] also
  /// constrains adds its attributes to the first one. In PCF, a second `set_io`
  /// for the same pin is an error ("duplicate pin constraint").
  ///
  /// nextpnr uses only the IO attributes that it knows. `syn_useioff` in an LPF
  /// `IOBUF PORT` line gives "attribute 'syn_useioff' is not recognised" and
  /// does nothing. To pack a flop into an ECP5 IO cell, put the `syn_useioff`
  /// attribute on the flop in the RTL, which nextpnr-ecp5 does obey.
  final Map<String, String> extraConstraints;

  /// Name of the top-level clock input port, used for the timing constraint in
  /// the generated constraint file. Defaults to `'clk'`.
  ///
  /// For a differential board clock this is the P side.
  final String clockPortName;

  /// Name of the N side port of a differential board clock, or null for a
  /// single-ended clock. When set, the SoC adds this input port and joins the
  /// pair through an input buffer (IBUFDS on Xilinx).
  final String? clockNPortName;

  /// Net name of the IBUFDS output for a differential board clock.
  ///
  /// nextpnr-xilinx does not carry a `create_clock` on the P port through the
  /// IBUFDS, so the XDC also constrains this net.
  static const differentialClockNet = 'sysclk_diff';

  /// Speed grade of the part.
  ///
  /// Xilinx: `'1'`, `'2'`, `'2L'`, `'3'`. It completes the part name that the
  /// openXC7 flow gives to prjxray, for example `xc7a200tfbg484-2`.
  /// ECP5: `'6'`, `'7'` or `'8'`, passed to nextpnr-ecp5 as `--speed`.
  /// Cyclone IV E: `'8'`, the commercial grade in the device string
  /// `EP4CE40F23C8`. nextpnr loads the C8 timing only.
  /// iCE40 has no grade. See [checkSpeedGrade].
  final String speedGrade;

  /// The speed grade that a vendor uses when a target gives none.
  static String defaultSpeedGrade(HarborFpgaVendor vendor) => switch (vendor) {
    HarborFpgaVendor.ecp5 => '6',
    HarborFpgaVendor.cyclone4 => '8',
    _ => '1',
  };

  /// Throws an [ArgumentError] if [grade] is not valid for [vendor].
  static void checkSpeedGrade(HarborFpgaVendor vendor, String grade) {
    final ok = switch (vendor) {
      HarborFpgaVendor.ecp5 => const {'6', '7', '8'}.contains(grade),
      HarborFpgaVendor.ice40 => grade == '1',
      HarborFpgaVendor.vivado ||
      HarborFpgaVendor.openXc7 => RegExp(r'^[1-3][A-Z]*$').hasMatch(grade),
      HarborFpgaVendor.cyclone4 => grade == '8',
    };
    if (!ok) {
      throw ArgumentError.value(
        grade,
        'speedGrade',
        'is not a valid speed grade for ${vendor.name}',
      );
    }
  }

  /// Edits that the openXC7 Makefile makes to the FASM and the frames of a
  /// design. A patch is in the Makefile only when [pinMap] has its pin.
  final List<HarborBitstreamPatch> bitstreamPatches;

  /// Optional bitstream programming command for a `prog` Makefile target
  /// (e.g. `'openFPGALoader -b ulx3s \$(TOP).bit'`). When null, no `prog`
  /// target is emitted.
  final String? progCommand;

  /// FTDI channel and layout that [generateOpenocdConfig] writes for Xilinx.
  final HarborFtdiJtag ftdiJtag;

  /// The Xilinx 7-series family, or null for a non-Xilinx vendor.
  ///
  /// Set by the constructor, not derived from [vendor] or [name], so a new
  /// Xilinx family only has to set this field.
  final _XilinxFamily? _xilinxFamily;

  @override
  bool get smallPart =>
      vendor == HarborFpgaVendor.ecp5 ||
      vendor == HarborFpgaVendor.ice40 ||
      vendor == HarborFpgaVendor.cyclone4 ||
      _xilinxFamily == _XilinxFamily.spartan7;

  /// Runs the full `synth_ecp5`, including its `autoname` pass. Other
  /// vendors ignore it.
  final bool ecp5Autoname;

  /// Optional cost for the open-XC7 Xilinx LUT6 cells during ABC9 mapping.
  ///
  /// When set, Yosys maps the design into 6-input LUTs without MUXF7/MUXF8
  /// cells, and this positive value overrides the LUT6 area cost used by
  /// ABC9. Null keeps the standard `synth_xilinx` flow unchanged.
  final int? xilinxLut6Cost;

  /// Sets `fsm_encoding` to `none` on every wire before the `synth_xilinx` or
  /// `synth_ecp5` or `synth_ice40` call that runs FSM extraction, so Yosys keeps the state
  /// registers as they are. Vivado and Cyclone IV ignore it.
  final bool noFsm;

  /// Runs `synth_ice40 -dff`, so ABC9 maps the flops together with their
  /// logic. ABC9 can then merge or remove flops. Only an iCE40 target takes it.
  final bool ice40Dff;

  /// Whether this FPGA supports eFuse OTP storage.
  ///
  /// ECP5 and Xilinx 7-series have eFuse support for user data and
  /// security keys. iCE40 does not.
  bool get hasEfuse => switch (vendor) {
    HarborFpgaVendor.ice40 => false,
    HarborFpgaVendor.ecp5 => true,
    HarborFpgaVendor.vivado => true,
    HarborFpgaVendor.openXc7 => true,
    HarborFpgaVendor.cyclone4 => false,
  };

  /// The dual-clock block RAM primitive of this FPGA family.
  ///
  /// Every supported family has one, so this is never null for an FPGA.
  @override
  HarborBlockRam get blockRam => switch (vendor) {
    HarborFpgaVendor.ice40 => HarborBlockRam.sbRam40_4k,
    HarborFpgaVendor.ecp5 => HarborBlockRam.dp16kd,
    HarborFpgaVendor.vivado => HarborBlockRam.ramb,
    HarborFpgaVendor.openXc7 => HarborBlockRam.ramb,
    HarborFpgaVendor.cyclone4 => HarborBlockRam.m9k,
  };

  /// The IO standard of a pin that gives none, as it is in the constraint file.
  ///
  /// Cyclone IV names a standard in double quotes. The LPF and PCF writers
  /// have their own default.
  String get defaultIoStandard => switch (vendor) {
    HarborFpgaVendor.cyclone4 => '"2.5 V"',
    _ => 'LVCMOS33',
  };

  /// Whether this FPGA has a built-in temperature sensor primitive.
  ///
  /// ECP5 has DTR, Xilinx 7-series has XADC. iCE40 does not.
  bool get hasTemperatureSensor => switch (vendor) {
    HarborFpgaVendor.ice40 => false,
    HarborFpgaVendor.ecp5 => true,
    HarborFpgaVendor.vivado => true,
    HarborFpgaVendor.openXc7 => true,
    HarborFpgaVendor.cyclone4 => false,
  };

  /// File extension for the constraint file (e.g., `'pcf'`, `'lpf'`, `'xdc'`).
  String get constraintExtension => switch (vendor) {
    HarborFpgaVendor.ice40 => 'pcf',
    HarborFpgaVendor.ecp5 => 'lpf',
    HarborFpgaVendor.vivado => 'xdc',
    HarborFpgaVendor.openXc7 => 'xdc',
    HarborFpgaVendor.cyclone4 => 'xdc',
  };

  const HarborFpgaTarget({
    required this.name,
    required this.vendor,
    required this.device,
    required this.package,
    this.frequency = 0,
    this.pinMap = const {},
    this.extraConstraints = const {},
    this.clockPortName = 'clk',
    this.clockNPortName,
    String? speedGrade,
    this.progCommand,
    this.ecp5Autoname = false,
    this.xilinxLut6Cost,
    this.noFsm = false,
    this.ice40Dff = false,
    bool? useHimbaechel,
    HarborPlacer? placer,
    this.bitstreamPatches = const [],
    this.ftdiJtag = const HarborFtdiJtag(),
  }) : _placer = placer,
       useHimbaechel = useHimbaechel ?? vendor == HarborFpgaVendor.openXc7,
       speedGrade =
           speedGrade ??
           (vendor == HarborFpgaVendor.ecp5
               ? '6'
               : vendor == HarborFpgaVendor.cyclone4
               ? '8'
               : '1'),
       assert(xilinxLut6Cost == null || xilinxLut6Cost > 0),
       assert(!(useHimbaechel ?? false) || vendor == HarborFpgaVendor.openXc7),
       assert(!ice40Dff || vendor == HarborFpgaVendor.ice40),
       _xilinxFamily = null;

  /// iCE40 UP5K target using Yosys + nextpnr-ice40.
  const HarborFpgaTarget.ice40({
    required this.device,
    required this.package,
    this.frequency = 0,
    this.pinMap = const {},
    this.extraConstraints = const {},
    this.clockPortName = 'clk',
    this.progCommand,
    this.noFsm = false,
    this.ice40Dff = false,
  }) : bitstreamPatches = const [],
       name = 'ice40-$device',
       ftdiJtag = const HarborFtdiJtag(),
       vendor = HarborFpgaVendor.ice40,
       _xilinxFamily = null,
       clockNPortName = null,
       speedGrade = '1',
       useHimbaechel = false,
       _placer = null,
       ecp5Autoname = false,
       xilinxLut6Cost = null;

  /// Lattice ECP5 target using Yosys + nextpnr-ecp5.
  const HarborFpgaTarget.ecp5({
    required this.device,
    required this.package,
    this.frequency = 0,
    this.pinMap = const {},
    this.extraConstraints = const {},
    this.clockPortName = 'clk',
    this.speedGrade = '6',
    this.progCommand,
    this.ecp5Autoname = false,
    this.noFsm = false,
  }) : bitstreamPatches = const [],
       name = 'ecp5-$device',
       ftdiJtag = const HarborFtdiJtag(),
       vendor = HarborFpgaVendor.ecp5,
       clockNPortName = null,
       useHimbaechel = false,
       _placer = null,
       _xilinxFamily = null,
       ice40Dff = false,
       xilinxLut6Cost = null;

  /// Xilinx Spartan-7 target using Vivado or openXC7.
  ///
  /// The default flow is Vivado. With useOpenXc7: true the target runs on
  /// openXC7 with nextpnr-himbaechel. useHimbaechel: false selects the legacy
  /// nextpnr-xilinx flow.
  const HarborFpgaTarget.spartan7({
    required this.device,
    required this.package,
    this.frequency = 0,
    this.pinMap = const {},
    this.extraConstraints = const {},
    this.clockPortName = 'clk',
    this.clockNPortName,
    this.speedGrade = '1',
    this.progCommand,
    bool useOpenXc7 = false,
    bool? useHimbaechel,
    HarborPlacer? placer,
    this.xilinxLut6Cost,
    this.noFsm = false,
    this.bitstreamPatches = const [],
  }) : _placer = placer,
       useHimbaechel = useHimbaechel ?? useOpenXc7,
       name = 'spartan7-$device',
       vendor = useOpenXc7 || (useHimbaechel ?? false)
           ? HarborFpgaVendor.openXc7
           : HarborFpgaVendor.vivado,
       _xilinxFamily = _XilinxFamily.spartan7,
       ftdiJtag = const HarborFtdiJtag(),
       ecp5Autoname = false,
       ice40Dff = false,
       assert(xilinxLut6Cost == null || xilinxLut6Cost > 0);

  /// Xilinx Artix-7 target using Vivado or openXC7.
  ///
  /// The default flow is Vivado. With useOpenXc7: true the target runs on
  /// openXC7 with nextpnr-himbaechel. useHimbaechel: false selects the legacy
  /// nextpnr-xilinx flow.
  const HarborFpgaTarget.artix7({
    required this.device,
    required this.package,
    this.frequency = 0,
    this.pinMap = const {},
    this.extraConstraints = const {},
    this.clockPortName = 'clk',
    this.clockNPortName,
    this.speedGrade = '1',
    this.progCommand,
    bool useOpenXc7 = false,
    bool? useHimbaechel,
    HarborPlacer? placer,
    this.noFsm = false,
    this.bitstreamPatches = const [],
  }) : _placer = placer,
       useHimbaechel = useHimbaechel ?? useOpenXc7,
       name = 'artix7-$device',
       vendor = useOpenXc7 || (useHimbaechel ?? false)
           ? HarborFpgaVendor.openXc7
           : HarborFpgaVendor.vivado,
       _xilinxFamily = _XilinxFamily.artix7,
       ftdiJtag = const HarborFtdiJtag(),
       ecp5Autoname = false,
       ice40Dff = false,
       xilinxLut6Cost = null;

  /// Xilinx Kintex-7 target using Vivado or openXC7.
  ///
  /// The default flow is Vivado. With useOpenXc7: true the target runs on
  /// openXC7 with nextpnr-himbaechel. useHimbaechel: false selects the legacy
  /// nextpnr-xilinx flow.
  const HarborFpgaTarget.kintex7({
    required this.device,
    required this.package,
    this.frequency = 0,
    this.pinMap = const {},
    this.extraConstraints = const {},
    this.clockPortName = 'clk',
    this.clockNPortName,
    this.speedGrade = '1',
    this.progCommand,
    bool useOpenXc7 = false,
    bool? useHimbaechel,
    HarborPlacer? placer,
    this.noFsm = false,
    this.bitstreamPatches = const [],
  }) : _placer = placer,
       useHimbaechel = useHimbaechel ?? useOpenXc7,
       name = 'kintex7-$device',
       vendor = useOpenXc7 || (useHimbaechel ?? false)
           ? HarborFpgaVendor.openXc7
           : HarborFpgaVendor.vivado,
       _xilinxFamily = _XilinxFamily.kintex7,
       ftdiJtag = const HarborFtdiJtag(),
       ecp5Autoname = false,
       ice40Dff = false,
       xilinxLut6Cost = null;

  /// Intel Cyclone IV E target using Yosys, nextpnr-himbaechel and strata.
  ///
  /// [device] is the family part without package and grade (`ep4ce40`). The
  /// nextpnr device string is [cyclone4Part].
  const HarborFpgaTarget.cyclone4e({
    this.device = 'ep4ce40',
    this.package = 'f23',
    this.frequency = 0,
    this.pinMap = const {},
    this.extraConstraints = const {},
    this.clockPortName = 'clk',
    this.speedGrade = '8',
    this.progCommand,
    HarborPlacer? placer,
  }) : _placer = placer,
       bitstreamPatches = const [],
       name = 'cyclone4-$device',
       ftdiJtag = const HarborFtdiJtag(),
       vendor = HarborFpgaVendor.cyclone4,
       clockNPortName = null,
       useHimbaechel = false,
       _xilinxFamily = null,
       ecp5Autoname = false,
       ice40Dff = false,
       xilinxLut6Cost = null,
       noFsm = false;

  /// The nextpnr device string of a Cyclone IV E target, for example
  /// `EP4CE40F23C8`.
  String get cyclone4Part {
    if (vendor != HarborFpgaVendor.cyclone4) {
      throw StateError('$name is not a Cyclone IV target.');
    }
    if (device.toLowerCase() != 'ep4ce40' || package.toLowerCase() != 'f23') {
      throw ArgumentError(
        'nextpnr cyclone4 supports EP4CE40F23C8 only, not '
        '${device.toUpperCase()}${package.toUpperCase()}C$speedGrade.',
      );
    }
    checkSpeedGrade(vendor, speedGrade);
    return 'EP4CE40F23C8';
  }

  /// The number of M9K blocks of a Cyclone IV E [device].
  int get cyclone4M9kBlocks {
    if (vendor != HarborFpgaVendor.cyclone4) {
      throw StateError('$name is not a Cyclone IV target.');
    }
    return switch (device.toLowerCase()) {
      'ep4ce40' => 126,
      _ => throw ArgumentError(
        'No M9K count for Cyclone IV device ${device.toUpperCase()}.',
      ),
    };
  }

  /// Yosys synthesis target string for this FPGA family.
  String get _yosysSynthTarget => switch (vendor) {
    HarborFpgaVendor.ice40 => 'ice40',
    HarborFpgaVendor.ecp5 => 'ecp5',
    HarborFpgaVendor.vivado => 'xilinx',
    HarborFpgaVendor.openXc7 => 'xilinx',
    HarborFpgaVendor.cyclone4 => 'cyclone4',
  };

  /// Bitstream output extension.
  String get bitstreamExtension => switch (vendor) {
    HarborFpgaVendor.ice40 => 'bin',
    HarborFpgaVendor.ecp5 => 'bit',
    HarborFpgaVendor.vivado => 'bit',
    HarborFpgaVendor.openXc7 => 'bit',
    HarborFpgaVendor.cyclone4 => 'rbf',
  };

  /// prjxray architecture family string for the openXC7 flow.
  ///
  /// Used as the `fasm2frames --db-root $(XRAY_DB)/<family>` segment and the
  /// `xc7frames2bit --part_file $(XRAY_DB)/<family>/<part>/part.yaml` path.
  /// Matches a prjxray-db top-level directory name (`spartan7`, `artix7`,
  /// `kintex7`). Empty for a non-Xilinx vendor.
  ///
  /// [_xilinxFamily] is null for a target built through the plain
  /// [HarborFpgaTarget] constructor (for example [HarborBoard.fpgaTarget]),
  /// which has no family-specific constructor to set it. For a Xilinx vendor
  /// this falls back to the [device] part prefix rather than returning an
  /// empty string, so a target built this way still gets a real prjxray
  /// path instead of a silently broken one; an unrecognised prefix throws,
  /// since a wrong guess here is worse than a loud failure.
  String get _prjxrayFamily {
    final family = _xilinxFamily;
    if (family != null) {
      return switch (family) {
        _XilinxFamily.spartan7 => 'spartan7',
        _XilinxFamily.artix7 => 'artix7',
        _XilinxFamily.kintex7 => 'kintex7',
      };
    }
    switch (vendor) {
      case HarborFpgaVendor.ice40:
      case HarborFpgaVendor.ecp5:
      case HarborFpgaVendor.cyclone4:
        return '';
      case HarborFpgaVendor.vivado:
      case HarborFpgaVendor.openXc7:
        final lower = device.toLowerCase();
        if (lower.startsWith('xc7s')) return 'spartan7';
        if (lower.startsWith('xc7a')) return 'artix7';
        if (lower.startsWith('xc7k')) return 'kintex7';
        throw StateError(
          'Cannot infer the prjxray family for Xilinx device "$device". '
          'Build this target with HarborFpgaTarget.spartan7, .artix7 or '
          '.kintex7 instead of the plain constructor.',
        );
    }
  }

  /// Generates a Yosys synthesis TCL script for this FPGA target.
  ///
  /// Produces a JSON netlist for nextpnr (iCE40/ECP5) or a
  /// Verilog netlist for Vivado/openXC7.
  ///
  /// [blockRamModules], [preserveRegisterModules] and [keepFdreModules] are
  /// definition names of [HarborPreferBlockRam], [HarborPreserveRegisters]
  /// and [HarborKeepFdre] modules.
  String generateYosysTcl(
    String topCell, {
    List<String> svFiles = const [],
    List<String> preserveRegisterModules = const [],
    List<String> blockRamModules = const [],
    List<String> keepFdreModules = const [],
  }) {
    final buf = StringBuffer();
    buf.writeln('# Auto-generated Yosys synthesis for $name');
    buf.writeln('# Target: ${_yosysSynthTarget} ($device)');
    buf.writeln();
    if (svFiles.isNotEmpty) {
      for (final sv in svFiles) {
        buf.writeln('read_verilog -sv $sv');
      }
    } else {
      buf.writeln('read_verilog -sv rtl/*.sv');
    }
    buf.writeln('hierarchy -top $topCell');

    // Set the attributes before flatten removes the module names. Yosys
    // then moves the read register into the block RAM.
    final ident = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
    for (final module in blockRamModules.toSet()) {
      if (!ident.hasMatch(module)) {
        throw ArgumentError.value(module, 'blockRamModules');
      }
      buf.writeln('select -assert-any $module/m:*');
      buf.writeln('setattr -set ram_style "block" $module/m:*');
    }
    for (final module in preserveRegisterModules.toSet()) {
      if (!ident.hasMatch(module)) {
        throw ArgumentError.value(module, 'preserveRegisterModules');
      }
      // opt_merge reads the keep flag of the cell, not of its output wire.
      buf.writeln('select -assert-any $module');
      buf.writeln('proc $module');
      buf.writeln('select -assert-any $module/t:\$*ff*');
      buf.writeln('setattr -set keep 1 $module/t:\$*ff*');
    }
    for (final module in keepFdreModules.toSet()) {
      if (!ident.hasMatch(module)) {
        throw ArgumentError.value(module, 'keepFdreModules');
      }
      buf.writeln('select -assert-any $module/t:FDRE');
      buf.writeln('setattr -set keep 1 $module/t:FDRE');
    }

    switch (vendor) {
      case HarborFpgaVendor.ice40:
        // Yosys 0.72 has no -abc2 or -relut. Its default abc9 mapping is the
        // closest flow, so no extra mapping option is given.
        if (noFsm) buf.writeln('setattr -set fsm_encoding "none" w:*');
        final dff = ice40Dff ? ' -dff' : '';
        buf.writeln('synth_ice40 -top $topCell$dff -json $topCell.json');
      case HarborFpgaVendor.ecp5:
        if (noFsm) buf.writeln('setattr -set fsm_encoding "none" w:*');
        if (ecp5Autoname) {
          buf.writeln('synth_ecp5 -top $topCell -json $topCell.json');
        } else {
          // autoname can cost more than all of synthesis on a large design.
          // Stop before the check step and run its other steps here.
          buf.writeln('synth_ecp5 -top $topCell -run begin:check');
          buf.writeln('hierarchy -check');
          buf.writeln('stat');
          buf.writeln('check -noinit');
          buf.writeln('blackbox =A:whitebox');
          buf.writeln('write_json $topCell.json');
        }
      case HarborFpgaVendor.cyclone4:
        // The Makefile runs the synthesis script after this file.
        buf.writeln('setattr -mod -set top 1 $topCell');
      case HarborFpgaVendor.vivado:
      case HarborFpgaVendor.openXc7:
        // NOTE: -nowidelut (wide muxes as LUT trees, not MUXF7/8 carry chains)
        // de-congests the ddr_clk 8-bank select mux (s2_bank -> MUXF7/MUXF8 tree
        // -> command flop, the 56 MHz path while ddr_clk is driven at 75), but it
        // has caused unrelated issues before, so it is NOT used here. De-congest
        // that path a targeted way instead (register-duplicate s2_bank with a
        // synth-flow keep, or floorplan the controller).
        final lut6Cost = xilinxLut6Cost;
        if (vendor == HarborFpgaVendor.openXc7 && noFsm) {
          buf.writeln('setattr -set fsm_encoding "none" w:*');
        }
        if (lut6Cost == null) {
          buf.writeln('synth_xilinx -top $topCell -flatten');
        } else {
          // This staged flow lets ABC9 run before Xilinx LUT mapping. The
          // abc9_lut cell attribute supplies the custom LUT6 cost. Keep the
          // `=LUT6` selector on setattr: ordinary selection patterns exclude
          // library modules and would leave their mapping cost unchanged.
          buf.writeln(
            'synth_xilinx -top $topCell -flatten -run begin:map_luts',
          );
          buf.writeln('select -assert-any =LUT6');
          buf.writeln('setattr -mod -set abc9_lut $lut6Cost =LUT6');
          buf.writeln('select -assert-any =LUT6 =A:abc9_lut=$lut6Cost %i');
          buf.writeln('opt_expr -mux_undef -noclkinv');
          buf.writeln('abc9 -maxlut 6');
          buf.writeln('clean');
          buf.writeln('xilinx_srl -fixed -minlen 3');
          buf.writeln(
            'techmap -map +/xilinx/lut_map.v -map +/xilinx/cells_map.v '
            '-D LUT_WIDTH=6',
          );
          buf.writeln('xilinx_dffopt');
          buf.writeln('opt_lut_ins -tech xilinx');
          buf.writeln('synth_xilinx -top $topCell -run finalize:');
        }
        buf.writeln('write_json $topCell.json');
    }

    if (vendor != HarborFpgaVendor.cyclone4) buf.writeln('stat');
    return buf.toString();
  }

  /// Maps an ECP5 device part to its nextpnr size suffix (e.g. `45k`).
  static String _ecp5DeviceSize(String device) {
    final lower = device.toLowerCase();
    if (lower.contains('12')) return '12k';
    if (lower.contains('25')) return '25k';
    if (lower.contains('45')) return '45k';
    if (lower.contains('85')) return '85k';
    return device;
  }

  /// Generates a nextpnr command for place-and-route (iCE40/ECP5).
  ///
  /// Returns null for Vivado targets (which use their own flow).
  String? generateNextpnrCommand(String topCell) {
    switch (vendor) {
      case HarborFpgaVendor.ice40:
        return 'nextpnr-ice40 --$device --package $package '
            '--json $topCell.json '
            '--pcf $topCell.pcf '
            '--asc $topCell.asc'
            '${frequency > 0 ? " --freq ${(frequency / 1e6).toStringAsFixed(0)}" : ""}';
      case HarborFpgaVendor.ecp5:
        checkSpeedGrade(vendor, speedGrade);
        final ecp5Size = _ecp5DeviceSize(device);
        return 'nextpnr-ecp5 --$ecp5Size --package $package '
            '--speed $speedGrade '
            '--json $topCell.json '
            '--lpf $topCell.lpf '
            '--textcfg $topCell.config'
            '${frequency > 0 ? " --freq ${(frequency / 1e6).toStringAsFixed(0)}" : ""}';
      case HarborFpgaVendor.cyclone4:
        checkSpeedGrade(vendor, speedGrade);
        return '\$(NEXTPNR) --device \$(PART) --json $topCell.json '
            '-o xdc=$topCell.xdc -o fasm=$topCell.fasm '
            '--write ${topCell}_routed.json --placer \$(PLACER) '
            '--router \$(ROUTER) --report ${topCell}_report.json';
      case HarborFpgaVendor.vivado:
      case HarborFpgaVendor.openXc7:
        return null; // Vivado/openXC7 use their own PnR
    }
  }

  /// Generates a bitstream packing command (iCE40/ECP5).
  ///
  /// Returns null for Vivado targets.
  String? generatePackCommand(String topCell) {
    switch (vendor) {
      case HarborFpgaVendor.ice40:
        return 'icepack $topCell.asc $topCell.bin';
      case HarborFpgaVendor.ecp5:
        return 'ecppack --input $topCell.config --bit $topCell.bit';
      case HarborFpgaVendor.cyclone4:
        return '\$(STRATA) pack cyclone4 \$(CYCLONE4_DB) $topCell.fasm '
            '-o $topCell.rbf';
      case HarborFpgaVendor.vivado:
      case HarborFpgaVendor.openXc7:
        return null;
    }
  }

  /// Boundary-scan TAP IR length for this FPGA family.
  ///
  /// Every 7-series part (Spartan-7, Artix-7, Kintex-7) shares the same
  /// 6-bit instruction register, per UG470 (7 Series FPGAs Configuration
  /// User Guide) chapter 6, JTAG Boundary-Scan. Cyclone IV has a 10-bit
  /// instruction register.
  int get jtagIrLength => switch (vendor) {
    HarborFpgaVendor.vivado || HarborFpgaVendor.openXc7 => 6, // Xilinx 7-series
    HarborFpgaVendor.ecp5 => 8,
    HarborFpgaVendor.ice40 => 8,
    HarborFpgaVendor.cyclone4 => 10,
  };

  /// The config-JTAG user-register instruction a debug BSCAN tunnel rides.
  /// Xilinx 7-series USER4 = 0x23 (riscv-openocd's bscan tunnel hardcodes USER4
  /// for tunneled DMI scans, so the DM must sit on it). ECP5 ER1 = 0x32.
  /// Cyclone IV USER1 = 0x0e (USER0 is 0x0c).
  int get jtagUserInstruction => switch (vendor) {
    HarborFpgaVendor.vivado || HarborFpgaVendor.openXc7 => 0x23,
    HarborFpgaVendor.ecp5 => 0x32,
    HarborFpgaVendor.ice40 => 0x00,
    HarborFpgaVendor.cyclone4 => 0x0e,
  };

  /// Known boundary-scan IDCODE for this device, or null to accept any.
  /// The generated config masks the version nibble in bits 31:28.
  int? get jtagIdcode => switch (device.toLowerCase()) {
    'xc7s50' => 0x0362F093,
    'xc7s25' => 0x0362D093,
    'xc7a200t' => 0x13636093,
    'xc7k325t' => 0x03651093,
    'lfe5u-25f' => 0x41111043,
    'lfe5u-45f' => 0x41112043,
    'lfe5u-85f' => 0x41113043,
    'ep4ce40' => 0x020F40DD,
    _ => null,
  };

  /// Generates an OpenOCD config to reach a RISC-V debug module that is
  /// tunneled through this FPGA's config JTAG (Xilinx BSCANE2, ECP5 JTAGG ER1,
  /// Cyclone IV cycloneive_jtag USER1) with a SiFive nested-tap BSCAN tunnel.
  /// The adapter and outer TAP come from
  /// this target; [innerIrWidth] and [dmIdcode] describe the inner DM (River's
  /// DM is irWidth 5, idcode 0x10000001). The FTDI adapter defaults to the
  /// Digilent Arty FT2232H layout on Xilinx; override for another board.
  /// Cyclone IV uses an Altera USB-Blaster and needs an OpenOCD with
  /// `riscv set_bscan_tunnel_ir`. [adapterSerial] picks one adapter by its
  /// USB serial number. The USB-Blaster driver opens by vendor and product ID
  /// and ignores the serial number, so Cyclone IV gets no serial line. It also
  /// ignores `adapter speed`, so the Cyclone IV config has no speed line unless
  /// [adapterSpeedKHz] is set.
  String generateOpenocdConfig({
    required int innerIrWidth,
    int? dmIdcode,
    int? adapterSpeedKHz,
    String targetName = 'cpu',
    String? adapterSerial,
  }) {
    String hex(int v, int width) =>
        '0x${v.toRadixString(16).padLeft(width, '0')}';

    final buf = StringBuffer();
    buf.writeln(
      '# Auto-generated by Harbor. OpenOCD for a RISC-V debug module',
    );
    buf.writeln(
      '# tunneled through the $name config JTAG (BSCAN tunnel on the',
    );
    buf.writeln('# ${vendor.name} TAP). Launch: openocd -f openocd.cfg');
    buf.writeln();

    // Adapter: the config-JTAG entry point.
    switch (vendor) {
      case HarborFpgaVendor.vivado:
      case HarborFpgaVendor.openXc7:
        buf.writeln('adapter driver ftdi');
        buf.writeln('ftdi vid_pid 0x0403 0x6010');
        buf.writeln('ftdi channel ${ftdiJtag.channel}');
        buf.writeln(
          'ftdi layout_init ${hex(ftdiJtag.layoutData, 4)} '
          '${hex(ftdiJtag.layoutDirection, 4)}',
        );
      case HarborFpgaVendor.ecp5:
        buf.writeln('adapter driver dirtyjtag');
      case HarborFpgaVendor.ice40:
        buf.writeln('adapter driver ftdi');
      case HarborFpgaVendor.cyclone4:
        buf.writeln('adapter driver usb_blaster');
        buf.writeln('usb_blaster lowlevel_driver ftdi');
    }
    if (adapterSerial != null && vendor != HarborFpgaVendor.cyclone4) {
      buf.writeln('adapter serial $adapterSerial');
    }
    buf.writeln('transport select jtag');
    // The usb_blaster driver has no speed handler, so Cyclone IV gets no
    // speed line unless the caller asks for one.
    final speed =
        adapterSpeedKHz ?? (vendor == HarborFpgaVendor.cyclone4 ? null : 1000);
    if (speed != null) buf.writeln('adapter speed $speed');
    buf.writeln();

    // Outer FPGA TAP.
    buf.writeln('set _CHIPNAME ${device.toLowerCase()}');
    final fid = jtagIdcode;
    buf.writeln(
      'jtag newtap \$_CHIPNAME tap -irlen $jtagIrLength '
      '-expected-id ${fid != null ? hex(fid, 8) : hex(0, 8)}'
      '${fid != null ? ' -ignore-version' : ''}',
    );
    buf.writeln();

    // RISC-V target on the outer TAP. Create it BEFORE any `riscv` subcommand:
    // the `riscv` command group only registers once a riscv target exists.
    buf.writeln('set _TARGETNAME \$_CHIPNAME.$targetName');
    buf.writeln(
      'target create \$_TARGETNAME riscv -chain-position \$_CHIPNAME.tap',
    );
    if (dmIdcode != null) {
      buf.writeln('# inner DM IDCODE ${hex(dmIdcode, 8)}');
    }
    buf.writeln();

    // OpenOCD picks USER4 (0x23) for the tunnel, so no irscan follows init.
    // Enable the nested-tap BSCAN tunnel before init so examination reaches the
    // inner DM through it (hardware-proven: OpenOCD examines the RISC-V DM and
    // reads DDR over SBA through this). Then prefer System Bus Access so memory
    // (e.g. DDR) reads/writes without halting the core.
    buf.writeln(
      '# SiFive nested-tap BSCAN tunnel, inner DM IR width $innerIrWidth.',
    );
    if (vendor == HarborFpgaVendor.cyclone4) {
      buf.writeln('riscv set_bscan_tunnel_ir ${hex(jtagUserInstruction, 3)}');
    }
    buf.writeln('riscv use_bscan_tunnel $innerIrWidth 0');
    buf.writeln('riscv set_mem_access sysbus progbuf abstract');
    buf.writeln();

    buf.writeln('init');
    buf.writeln('targets');
    return buf.toString();
  }

  /// Per-device DDR train-SERDES pre-place sites for the openXC7 flow.
  ///
  /// The DDR PHY's bitslip-reference train SERDES of lane `l` goes to the
  /// OLOGIC/ILOGIC site `sites[l]`. Each lane's OSERDESE2/ISERDESE2 pair
  /// shares the same site index (they loop back via OFB). A `_SING` tile has
  /// missing prjxray PIPs, which makes its capture dead, so no site is on one.
  ///
  /// Keyed by the lower-case device part. Add an entry per verified part.
  static const Map<String, _DdrPreplaceGeom> _ddrPreplaceGeom = {
    // Verified on the Arty S7 (xc7s50), 2 lanes. Dead _SING -> X0Y149.
    'xc7s50': _DdrPreplaceGeom(sites: ['X0Y145', 'X0Y141'], deadSite: 'X0Y149'),
    // AX7203 (xc7a200t fbg484), from the prjxray-db package_pins.csv and
    // tilegrid.json. All DQ groups are in bank 35 (Y150-199, one clock
    // region). Each site is the one IOB of its lane's byte group that the
    // DDR3 pads do not use, on a plain RIOI3 tile: lane 1 G4 (Y175), lane 2
    // K4 (Y174), lane 3 N3 (Y161, a VREF ball). The T0 group has no free
    // plain tile, so lane 0 takes E3 (Y187, a VREF ball on a RIOI3_TBYTETERM
    // tile). The pads stay unused, only the IO logic is taken. Not yet proven
    // on hardware.
    'xc7a200t': _DdrPreplaceGeom(
      sites: ['X1Y187', 'X1Y175', 'X1Y174', 'X1Y161'],
      deadSite: 'X1Y199',
    ),
  };

  /// Generates the nextpnr-xilinx `--pre-place` Python script
  /// (`support/nextpnr/constraints.py`) for the openXC7 DDR3 flow.
  ///
  /// It pins each of the [lanes] DDR train SERDES pairs to the
  /// [device]-keyed [_ddrPreplaceGeom] sites. A device with no entry, or with
  /// fewer sites than [lanes], throws an [ArgumentError].
  String generateDdrPreplacePy({required int lanes}) {
    final g = _ddrPreplaceGeom[device.toLowerCase()];
    if (g == null) {
      throw ArgumentError.value(
        device,
        'device',
        'has no verified DDR train-SERDES sites. Known: '
            '${_ddrPreplaceGeom.keys.join(', ')}',
      );
    }
    if (lanes > g.sites.length) {
      throw ArgumentError.value(
        lanes,
        'lanes',
        '$device has train-SERDES sites for ${g.sites.length} lanes',
      );
    }

    final buf = StringBuffer();
    buf.writeln(
      '# Pin the bitslip-reference train serdes off the _SING tile '
      '(${g.deadSite}, which has',
    );
    buf.writeln(
      '# missing prjxray PIPs -> dead capture). Each lane\'s '
      'OSERDESE2/ISERDESE2 pair',
    );
    buf.writeln(
      '# must share the SAME ILOGIC/OLOGIC tile (they loop back via OFB).',
    );
    buf.writeln('def get_cells(part):');
    buf.writeln('    return [c.second for c in ctx.cells if part in c.first]');
    final pairs = [for (var l = 0; l < lanes; l++) "('$l', '${g.sites[l]}')"];
    buf.writeln('pairs = [${pairs.join(', ')}]');
    buf.writeln('for suf, y in pairs:');
    buf.writeln("    for c in get_cells('train_oserdes_' + suf):");
    buf.writeln("        c.setAttr('BEL', 'OLOGIC_' + y + '/OSERDESE2')");
    buf.writeln(
      "        print('PREPLACE train_oserdes_%s -> OLOGIC_%s' % (suf, y))",
    );
    buf.writeln("    for c in get_cells('train_iserdes_' + suf):");
    buf.writeln("        c.setAttr('BEL', 'ILOGIC_' + y + '/ISERDESE2')");
    buf.writeln(
      "        print('PREPLACE train_iserdes_%s -> ILOGIC_%s' % (suf, y))",
    );
    return buf.toString();
  }

  /// Generates the nextpnr-xilinx `--pre-pack` clock script
  /// (`support/nextpnr/clocks.py`). nextpnr-xilinx does not carry the XDC
  /// `create_clock` through a PLLE2/MMCM or a BUFG, so the script gives the
  /// source, core and DDR controller nets their real rates with `addClock`.
  /// Each net in the script and in [extraClocks] must exist in the design,
  /// or the build stops.
  String generateClockConstraintPy({
    required double coreClkMhz,
    required String coreClockNet,
    required String sourceClockNet,
    required double sourceClkMhz,
    required double ddrCtrlMhz,
    Map<String, double> extraClocks = const {},
  }) {
    final buf = StringBuffer(_netCheckPy);
    buf.writeln('for net, mhz in [');
    buf.writeln(
      "    ('$sourceClockNet', ${sourceClkMhz.toStringAsFixed(2)}),"
      '  # board oscillator',
    );
    buf.writeln(
      "    ('$coreClockNet', ${coreClkMhz.toStringAsFixed(2)}),  # core",
    );
    buf.writeln(
      "    ('ddr_clk', ${ddrCtrlMhz.toStringAsFixed(2)}),"
      '  # DDR controller',
    );
    for (final e in extraClocks.entries) {
      buf.writeln("    ('${e.key}', ${e.value.toStringAsFixed(2)}),");
    }
    buf.writeln(']:');
    buf.writeln('    require_net(net)');
    buf.writeln('    ctx.addClock(net, mhz)');
    buf.writeln("    print('ADDCLOCK %s -> %.2f MHz' % (net, mhz))");
    return buf.toString();
  }

  /// Generates `support/nextpnr/pll_clocks.py` for a design with PLL clocks
  /// and no DDR3 tree. Each net in [mhzByNet] gets an `addClock` at its real
  /// rate, because nextpnr gives a clock that comes from a MMCM and a BUFG a
  /// default 12 MHz target.
  ///
  /// nextpnr only warns when `addClock` gets a net that is not in the design,
  /// and then it keeps its default target. The script looks each net up first
  /// and stops the build when a net is missing.
  String generatePllClockConstraintPy(Map<String, double> mhzByNet) {
    final buf = StringBuffer(_netCheckPy);
    buf.writeln('for net, mhz in [');
    for (final e in mhzByNet.entries) {
      buf.writeln("    ('${e.key}', ${e.value.toStringAsFixed(2)}),");
    }
    buf.writeln(']:');
    buf.writeln('    require_net(net)');
    buf.writeln('    ctx.addClock(net, mhz)');
    buf.writeln("    print('ADDCLOCK %s -> %.2f MHz' % (net, mhz))");
    return buf.toString();
  }

  /// Python that defines `require_net`. It raises when `ctx.getNetByAlias`,
  /// the lookup that `addClock` uses, finds no net of the name or fails.
  static const _netCheckPy = '''
def require_net(net):
    try:
        found = ctx.getNetByAlias(net) is not None
    except Exception:
        found = False
    if not found:
        raise Exception("net '%s' does not exist in design" % net)

''';

  /// Generates the nextpnr-xilinx `--pre-route` BEL-placement diagnostic
  /// (`support/nextpnr/show_bels.py`) for the openXC7 DDR3 flow. It prints
  /// where the train SERDES landed after placement so a bad pin is visible.
  String generateDdrShowBelsPy() {
    final buf = StringBuffer();
    buf.writeln('def show(name_part):');
    buf.writeln('    found=False');
    buf.writeln('    for c in ctx.cells:');
    buf.writeln('        if name_part in c.first:');
    buf.writeln(
      '            print("BELCHK", c.first, "->", c.second.bel); found=True',
    );
    buf.writeln('    if not found: print("BELCHK none:", name_part)');
    buf.writeln("show('ISERDESE2_train')");
    buf.writeln("show('OSERDESE2_train')");
    return buf.toString();
  }

  /// Throws when a KC705 class part (xc7k325t, ffg900) has the PCIe reference
  /// clock pin in the design and no patch. The tools do not set the inter-quad
  /// reference clock path of this part, and the link does not come up without
  /// it. A target that a caller rebuilds from a board drops the patches.
  void _checkKc705RefclkPatch(
    List<HarborBitstreamPatch> patches,
    Set<String>? knownPorts,
  ) {
    const pin = 'pcie_refclk_p';
    if (vendor != HarborFpgaVendor.openXc7 ||
        device.toLowerCase() != 'xc7k325t' ||
        package.toLowerCase() != 'ffg900' ||
        !pinMap.containsKey(pin) ||
        !_emitPin(pin, knownPorts) ||
        patches.isNotEmpty) {
      return;
    }
    throw StateError(
      'The design has $pin on $device-$package and the target has no '
      'bitstream patch for the PCIe reference clock. Build the target with '
      'HarborBoard.fpgaTarget, which also takes extraConstraints, or pass '
      'bitstreamPatches.',
    );
  }

  /// Generates a complete Makefile for the FPGA build flow.
  ///
  /// With [pllClockScript], an openXC7 Makefile also takes
  /// `support/nextpnr/pll_clocks.py` as a `--pre-pack` script. That script
  /// has no `--timing-allow-fail`, so a missed clock fails the build.
  ///
  /// [knownPorts] is the set of top-level port base names of the design. A
  /// [bitstreamPatches] entry is in the Makefile only when the design has its
  /// pin, with the rule of [generateConstraints]. With null the design is
  /// taken to have every pin of [pinMap].
  ///
  /// An iCE40 or ECP5 Makefile gives [designPnrFlags] to nextpnr, for example
  /// the flags of `HarborNoiseRing.nextpnrFlags`.
  String generateMakefile(
    String topCell, {
    bool pllClockScript = false,
    Set<String>? knownPorts,
    List<String> designPnrFlags = const [],
  }) {
    if (vendor == HarborFpgaVendor.vivado) {
      return _generateVivadoMakefile(topCell);
    }
    final buf = StringBuffer();
    buf.writeln('# Auto-generated Makefile for $name');
    buf.writeln('TOP = $topCell');
    buf.writeln('DEVICE = $device');
    buf.writeln('PACKAGE = $package');
    buf.writeln();
    buf.writeln('SV_FILES = \$(wildcard rtl/*.sv)');
    buf.writeln();
    buf.writeln('# Extra nextpnr flags, such as --seed 3.');
    buf.writeln('PNRFLAGS ?=');
    buf.writeln();
    if (vendor == HarborFpgaVendor.cyclone4) {
      buf.writeln(
        '# Directory of synth_cyclone4.ys, which is '
        '<prefix>/share/nextpnr/himbaechel/cyclone4.',
      );
      buf.writeln('CYCLONE4_SHARE ?=');
      buf.writeln('# Directory of the strata database.');
      buf.writeln('CYCLONE4_DB ?=');
      buf.writeln('NEXTPNR ?= nextpnr-himbaechel');
      buf.writeln('STRATA ?= strata');
      buf.writeln();
    }

    // Synthesis
    buf.writeln('.PHONY: all synth pnr pack clean');
    buf.writeln();
    buf.writeln('all: \$(TOP).$bitstreamExtension');
    buf.writeln();
    buf.writeln('synth: \$(TOP).json');
    if (vendor == HarborFpgaVendor.cyclone4) {
      buf.writeln('\$(TOP).json: \$(SV_FILES) synth.tcl');
      buf.writeln(
        "\t@test -n \"\$(CYCLONE4_SHARE)\" || "
        "{ echo 'Set CYCLONE4_SHARE to the directory of synth_cyclone4.ys' "
        ">&2; exit 1; }",
      );
      buf.writeln(
        "\tyosys -s synth.tcl -p 'script \$(CYCLONE4_SHARE)/synth_cyclone4.ys; "
        "write_json \$(TOP).json'",
      );
    } else {
      buf.writeln('\$(TOP).json: \$(SV_FILES)');
      buf.writeln('\tyosys -s synth.tcl');
    }
    buf.writeln();

    // PnR + pack
    final pnrCmd = generateNextpnrCommand(topCell);
    final packCmd = generatePackCommand(topCell);
    if (vendor == HarborFpgaVendor.cyclone4 &&
        pnrCmd != null &&
        packCmd != null) {
      buf.writeln('PART ?= $cyclone4Part');
      buf.writeln('PLACER ?= ${placer.nextpnrName}');
      buf.writeln('ROUTER ?= router2');
      buf.writeln('SEED ?= 1');
      buf.writeln('THREADS ?= \$(shell nproc)');
      buf.writeln();
      buf.writeln('.DELETE_ON_ERROR:');
      buf.writeln();
      buf.writeln('pnr: \$(TOP).fasm');
      buf.writeln('\$(TOP).fasm: \$(TOP).json \$(TOP).$constraintExtension');
      buf.writeln(
        '\t$pnrCmd --threads \$(THREADS) --seed \$(SEED) '
        '-l \$(TOP)_pnr.log \$(PNRFLAGS)',
      );
      buf.writeln(
        "\t! grep -E 'matched nothing, so the .*constraint was NOT applied|"
        "ignoring XDC' \$(TOP)_pnr.log || { echo 'A clock "
        "constraint or XDC line was dropped, see \$(TOP)_pnr.log' >&2; "
        "exit 1; }",
      );
      buf.writeln();
      buf.writeln('pack: \$(TOP).$bitstreamExtension');
      buf.writeln('\$(TOP).$bitstreamExtension: \$(TOP).fasm');
      buf.writeln(
        "\t@test -n \"\$(CYCLONE4_DB)\" || "
        "{ echo 'Set CYCLONE4_DB to the strata database' >&2; exit 1; }",
      );
      buf.writeln('\t$packCmd');
    } else if (pnrCmd != null && packCmd != null) {
      final intermediate = vendor == HarborFpgaVendor.ice40
          ? '\$(TOP).asc'
          : '\$(TOP).config';
      buf.writeln(
        '# --pre-place/--pre-route hooks activate only when Harbor emitted the',
      );
      buf.writeln(
        '# scripts, which happens when a peripheral contributed a fragment.',
      );
      buf.writeln(
        '# Both are empty otherwise, so a plain design is unaffected.',
      );
      buf.writeln(
        'PREPLACE := \$(if \$(wildcard support/nextpnr/constraints.py),'
        '--pre-place support/nextpnr/constraints.py,)',
      );
      buf.writeln(
        'PREROUTE := \$(if \$(wildcard support/nextpnr/show_bels.py),'
        '--pre-route support/nextpnr/show_bels.py,)',
      );
      buf.writeln('# nextpnr seed and thread count, unset by default.');
      buf.writeln('SEED ?=');
      buf.writeln('THREADS ?=');
      buf.writeln();
      buf.writeln('pnr: $intermediate');
      buf.writeln('$intermediate: \$(TOP).json \$(TOP).$constraintExtension');
      buf.writeln(
        '\t$pnrCmd \$(PREPLACE) \$(PREROUTE)'
        '\$(if \$(SEED), --seed \$(SEED))'
        '\$(if \$(THREADS), --threads \$(THREADS))'
        '${[for (final f in designPnrFlags) ' $f'].join()} \$(PNRFLAGS)',
      );
      buf.writeln();
      buf.writeln('pack: \$(TOP).$bitstreamExtension');
      buf.writeln('\$(TOP).$bitstreamExtension: $intermediate');
      buf.writeln('\t$packCmd');
    } else if (vendor == HarborFpgaVendor.openXc7) {
      // openXC7 flow: json -> fasm -> frames -> bit. The nextpnr backend and
      // fasm2frames / xc7frames2bit are assumed on
      // PATH in the dev shell; the data files come from Make variables the
      // caller (nix/user) can override with `?=`.
      if (placer == HarborPlacer.static_ && !useHimbaechel) {
        throw ArgumentError.value(
          placer,
          'placer',
          'the static placer needs useHimbaechel',
        );
      }
      buf.writeln();
      buf.writeln(
        '# openXC7 (${useHimbaechel ? 'Himbächel' : 'nextpnr-xilinx'} + '
        'prjxray) place-and-route + pack.',
      );
      buf.writeln(
        '# XRAY_DB / PART / SEED are overridable (nix supplies them).',
      );
      if (!useHimbaechel) {
        buf.writeln(
          '# Default CHIPDB is the nextpnr-xilinx chipdb for this '
          'device/package.',
        );
        buf.writeln(
          'CHIPDB ?= \$(NEXTPNR_XILINX_CHIPDB)/\$(DEVICE)\$(PACKAGE).bin',
        );
      }
      buf.writeln('XRAY_DB ?= \$(PRJXRAY_DB)');
      buf.writeln('PART ?= \$(DEVICE)\$(PACKAGE)-$speedGrade');
      buf.writeln('FAMILY = $_prjxrayFamily');
      buf.writeln('SEED ?= 1');
      if (!useHimbaechel) {
        buf.writeln(
          '# nextpnr-xilinx has no --threads flag, but it links OpenMP, so the',
        );
        buf.writeln(
          '# thread count is set through OMP_NUM_THREADS on the pnr command.',
        );
      }
      buf.writeln(
        '# Defaults to all host cores; override with e.g. THREADS=8.',
      );
      buf.writeln('THREADS ?= \$(shell nproc)');
      buf.writeln(
        '# nextpnr placer: static (default with Himbaechel), heap or sa. '
        'static gives much shorter wires',
      );
      buf.writeln(
        '# than heap on dense designs. heap is analytical and its '
        'legalization is single-threaded.',
      );
      buf.writeln('PLACER ?= ${placer.nextpnrName}');
      if (useHimbaechel) {
        buf.writeln('ROUTER ?= router2');
      } else {
        buf.writeln(
          '# --pre-place/--pre-route hooks activate only when Harbor emitted '
          'the',
        );
        buf.writeln(
          '# matching script (openXC7 + DDR peripheral, or any peripheral '
          'that',
        );
        buf.writeln(
          '# contributes a fragment); empty otherwise. The two are tested '
          'apart,',
        );
        buf.writeln(
          '# so a design with a pre-place script but no BEL dump still routes.',
        );
        buf.writeln(
          'PREPLACE := \$(if \$(wildcard support/nextpnr/constraints.py),'
          '--pre-place support/nextpnr/constraints.py,)',
        );
        buf.writeln(
          'PREROUTE := \$(if \$(wildcard support/nextpnr/show_bels.py),'
          '--pre-route support/nextpnr/show_bels.py,)',
        );
      }
      // Himbächel has no Python, so the XDC carries its clocks.
      if (!useHimbaechel) {
        buf.writeln(
          '# --pre-pack gives the PLL/BUFG-derived clocks their real rates.',
        );
        buf.writeln('# A missed clock fails the build.');
        buf.writeln(
          pllClockScript
              ? 'PREPACK := \$(if \$(wildcard support/nextpnr/pll_clocks.py),'
                    '--pre-pack support/nextpnr/pll_clocks.py,)'
              : 'PREPACK := \$(if \$(wildcard support/nextpnr/clocks.py),'
                    '--pre-pack support/nextpnr/clocks.py,)',
        );
      }
      buf.writeln();
      final patches = [
        for (final p in bitstreamPatches)
          if (pinMap.containsKey(p.whenPin) && _emitPin(p.whenPin, knownPorts))
            p,
      ];
      _checkKc705RefclkPatch(patches, knownPorts);
      // A failed step must not leave a file that a new run takes as up to
      // date.
      buf.writeln('.DELETE_ON_ERROR:');
      buf.writeln();
      buf.writeln('pnr: \$(TOP).fasm');
      buf.writeln('\$(TOP).fasm: \$(TOP).json \$(TOP).$constraintExtension');
      if (useHimbaechel) {
        buf.writeln(
          '\tnextpnr-himbaechel --device \$(PART) '
          '-o xdc=\$(TOP).$constraintExtension '
          '--json \$(TOP).json --write \$(TOP)_routed.json '
          '-o fasm=\$(TOP).fasm --placer \$(PLACER) '
          '--router \$(ROUTER) --threads \$(THREADS) --seed \$(SEED) '
          '-l \$(TOP)_pnr.log \$(PNRFLAGS)',
        );
      } else {
        buf.writeln(
          '\tOMP_NUM_THREADS=\$(THREADS) nextpnr-xilinx --chipdb \$(CHIPDB) '
          '--xdc \$(TOP).$constraintExtension '
          '--json \$(TOP).json --write \$(TOP)_routed.json '
          '--fasm \$(TOP).fasm \$(PREPACK) \$(PREPLACE) \$(PREROUTE) '
          '--placer \$(PLACER) --seed \$(SEED) -l \$(TOP)_pnr.log '
          '\$(PNRFLAGS)',
        );
      }
      // nextpnr only warns when a clock constraint matches no net, and then
      // it does not apply the constraint. addClock gives its own warning.
      buf.writeln(
        "\t! grep -E 'matched nothing, so the .*constraint was NOT applied|ignoring clock constraint' "
        "\$(TOP)_pnr.log || { echo 'A clock constraint matched no net, see "
        "\$(TOP)_pnr.log' >&2; exit 1; }",
      );
      // nextpnr-xilinx always writes the 0.675 V internal VREF (SSTL135) for
      // a bank with SSTL inputs and ignores INTERNAL_VREF. SSTL15 needs 0.75 V.
      if (sstlVrefMv == 750) {
        buf.writeln(
          "\tsed -i 's/\\.VREF\\.V_675_MV\$\$/.VREF.V_750_MV/' \$(TOP).fasm",
        );
      }
      for (final patch in patches) {
        patch.check();
      }
      for (final patch in patches) {
        for (final line in patch.fasmLines) {
          buf.writeln("\techo '$line' >> \$(TOP).fasm");
        }
      }
      buf.writeln();
      buf.writeln('pack: \$(TOP).$bitstreamExtension');
      buf.writeln('\$(TOP).frames: \$(TOP).fasm');
      buf.writeln(
        '\tfasm2frames --db-root \$(XRAY_DB)/\$(FAMILY) --part \$(PART) '
        '\$(TOP).fasm \$(TOP).frames',
      );
      for (final patch in patches) {
        for (final f in patch.frames) {
          buf.writeln(_framePatchRecipe(f));
        }
      }
      buf.writeln('\$(TOP).$bitstreamExtension: \$(TOP).frames');
      buf.writeln(
        '\txc7frames2bit --part_file \$(XRAY_DB)/\$(FAMILY)/\$(PART)/part.yaml '
        '--part_name \$(PART) --frm_file \$(TOP).frames '
        '--output_file \$(TOP).$bitstreamExtension',
      );
    }

    // Bitstream programming (loads the board over USB/JTAG).
    if (progCommand != null) {
      buf.writeln();
      buf.writeln('.PHONY: prog');
      buf.writeln('prog: all');
      buf.writeln('\t$progCommand');
    }

    buf.writeln();
    buf.writeln('clean:');
    buf.writeln(
      '\trm -f \$(TOP).json \$(TOP).asc \$(TOP).config '
      '\$(TOP).fasm \$(TOP).frames \$(TOP)_routed.json '
      '\$(TOP).bin \$(TOP).bit',
    );
    if (vendor == HarborFpgaVendor.cyclone4) {
      buf.writeln('\trm -f \$(TOP).rbf \$(TOP)_report.json');
    }
    return buf.toString();
  }

  /// Generates the Vivado batch script of this target.
  ///
  /// The script reads [svFiles] and the XDC, runs synthesis, placement and
  /// routing, writes the reports and exits with a non-zero status when the
  /// worst setup or hold slack is negative. The bitstream comes after that
  /// check, so a design that misses timing has none.
  String generateVivadoTcl(
    String topCell, {
    List<String> svFiles = const [],
    String? resetBranchCells,
    int resetBranchCount = 0,
  }) {
    if (vendor != HarborFpgaVendor.vivado) {
      throw StateError('$name is not a Vivado target.');
    }
    if (svFiles.isEmpty) {
      throw StateError('A Vivado build needs at least one RTL file.');
    }
    final buf = StringBuffer();
    buf.writeln('# Auto-generated Vivado build for $name');
    buf.writeln('set top $topCell');
    buf.writeln('set part $device$package-$speedGrade');
    buf.writeln();
    buf.writeln('proc fail {message} {');
    buf.writeln('  puts "ERROR: \$message"');
    buf.writeln('  exit 1');
    buf.writeln('}');
    buf.writeln();
    // A gate report goes to the file and to the log, so the rows stay
    // visible when the build folder is not kept.
    buf.writeln('proc write_report {file lines} {');
    buf.writeln('  set fh [open \$file w]');
    buf.writeln('  puts \$fh [join \$lines "\\n"]');
    buf.writeln('  close \$fh');
    buf.writeln('  puts "ERROR: gate report [file normalize \$file]:"');
    buf.writeln('  foreach l \$lines {puts "ERROR:   \$l"}');
    buf.writeln('}');
    buf.writeln();
    buf.writeln('proc worst_slack {type} {');
    buf.writeln(
      '  set paths [get_timing_paths -delay_type \$type -max_paths 1]',
    );
    buf.writeln('  if {[llength \$paths] == 0} {return 0}');
    buf.writeln('  return [get_property SLACK [lindex \$paths 0]]');
    buf.writeln('}');
    buf.writeln();
    buf.writeln('set_msg_config -id {Designutils 20-1307} -new_severity ERROR');
    // An IDELAYCTRL copy with no RST never gives RDY on the board.
    buf.writeln('set_msg_config -id {Place 30-1113} -new_severity ERROR');
    // A constraint that matches nothing stops the build.
    buf.writeln('foreach id {');
    for (final id in [
      'Constraints 18-402',
      'Constraints 18-540',
      'Vivado 12-4739',
      'Vivado 12-1387',
      'Vivado 12-180',
      'Vivado 12-508',
      'Common 17-55',
    ]) {
      buf.writeln('  {$id}');
    }
    buf.writeln('} {set_msg_config -id \$id -new_severity ERROR}');
    buf.writeln('read_verilog -sv {');
    for (final f in svFiles) {
      buf.writeln('  $f');
    }
    buf.writeln('}');
    buf.writeln('read_xdc \$top.$constraintExtension');
    buf.writeln();
    buf.writeln('if {[catch {synth_design -top \$top -part \$part} err]} {');
    buf.writeln('  fail \$err');
    buf.writeln('}');
    // A differential output standard needs an OBUFDS. The driver can sit in
    // a kept hierarchy, so the leaf cells come from the leaf output pins of
    // all segments of the net. An output that is tied to a constant, such as
    // the clock of an unused DDR3 rank, has a single OBUF fed by a leaf GND or
    // VCC and takes the single-ended standard. Any other output stops the
    // build with the leaf cell and its REF_NAME.
    buf.writeln('proc leaf_drivers {obj} {');
    buf.writeln('  set net [get_nets -quiet -of_objects \$obj]');
    buf.writeln('  if {[llength \$net] == 0} {return {}}');
    buf.writeln('  set segs [get_nets -quiet -segments \$net]');
    buf.writeln(
      '  set pins [get_pins -quiet -leaf -of_objects \$segs '
      '-filter {DIRECTION == OUT}]',
    );
    buf.writeln('  if {[llength \$pins] == 0} {return {}}');
    buf.writeln('  return [get_cells -quiet -of_objects \$pins]');
    buf.writeln('}');
    buf.writeln(
      'foreach port [get_ports -quiet -filter '
      '{DIRECTION == OUT && IOSTANDARD =~ DIFF_*}] {',
    );
    buf.writeln('  set differential 0');
    buf.writeln('  set constant 0');
    buf.writeln('  set found {}');
    buf.writeln('  foreach b [leaf_drivers \$port] {');
    buf.writeln('    set ref [get_property REF_NAME \$b]');
    buf.writeln('    lappend found "\$b (\$ref)"');
    buf.writeln('    if {[string match OBUF*DS* \$ref]} {set differential 1}');
    buf.writeln('    if {\$ref in {GND VCC}} {set constant 1}');
    buf.writeln('    if {\$ref eq "OBUF"} {');
    buf.writeln('      foreach d [leaf_drivers [get_pins -quiet \$b/I]] {');
    buf.writeln('        if {[get_property REF_NAME \$d] in {GND VCC}} {');
    buf.writeln('          set constant 1');
    buf.writeln('        }');
    buf.writeln('      }');
    buf.writeln('    }');
    buf.writeln('  }');
    buf.writeln('  if {\$differential} continue');
    buf.writeln('  if {!\$constant} {');
    buf.writeln(
      '    fail "port \$port has a differential IO standard and a '
      'single-ended driver, leaf cells: [join \$found {, }]"',
    );
    buf.writeln('  }');
    buf.writeln(
      '  set_property IOSTANDARD '
      '[regsub {^DIFF_} [get_property IOSTANDARD \$port] {}] \$port',
    );
    buf.writeln('}');
    // read_xdc turns a failed command into a critical warning and goes on.
    // Each line runs on its own here, so a constraint that matches nothing
    // stops the build and the error lists every such line.
    buf.writeln('set fh [open \${top}_timing.$constraintExtension r]');
    buf.writeln('set timingLines [split [read \$fh] "\\n"]');
    buf.writeln('close \$fh');
    buf.writeln('set timingErrors {}');
    buf.writeln('foreach line \$timingLines {');
    buf.writeln('  set line [string trim \$line]');
    buf.writeln(
      '  if {\$line eq "" || [string index \$line 0] eq "#"} continue',
    );
    buf.writeln('  if {[catch {uplevel #0 \$line} err]} {');
    buf.writeln('    lappend timingErrors "\$line\\n  \$err"');
    buf.writeln('  }');
    buf.writeln('}');
    buf.writeln('if {[llength \$timingErrors] > 0} {');
    buf.writeln('  set fh [open \$top.timing_constraint_errors.rpt w]');
    buf.writeln('  puts \$fh [join \$timingErrors "\\n"]');
    buf.writeln('  close \$fh');
    buf.writeln(
      '  fail "[llength \$timingErrors] timing constraints failed, '
      'see \$top.timing_constraint_errors.rpt"',
    );
    buf.writeln('}');
    // Synthesis must keep each flop of a registered reset branch. A flop that
    // is merged or renamed drops its reset false path without a message.
    if (resetBranchCells != null && resetBranchCount > 0) {
      buf.writeln(
        'set resetBranchFlops [get_cells -hierarchical -filter {$resetBranchCells}]',
      );
      buf.writeln('if {[llength \$resetBranchFlops] != $resetBranchCount} {');
      buf.writeln(
        '  fail "$resetBranchCount registered reset branch flops are '
        'expected, [llength \$resetBranchFlops] were found"',
      );
      buf.writeln('}');
    }
    buf.writeln(
      'if {[catch {'
      '\n  opt_design'
      '\n  place_design'
      '\n  phys_opt_design'
      '\n  route_design'
      '\n} err]} {fail \$err}',
    );
    buf.writeln();
    buf.writeln('report_timing_summary -file \$top.timing.rpt');
    buf.writeln('report_utilization -file \$top.util.rpt');
    buf.writeln('report_clock_interaction -file \$top.clock_interaction.rpt');
    // A waiver file of the project goes into report_cdc before the report.
    buf.writeln('if {[file exists \${top}_cdc_waivers.tcl]} {');
    buf.writeln('  source \${top}_cdc_waivers.tcl');
    buf.writeln('}');
    buf.writeln('report_cdc -details -file \$top.cdc.rpt');
    buf.writeln('report_cdc -file \$top.cdc_summary.rpt');
    buf.writeln();
    buf.writeln(
      'set unconstrained [check_timing -override_defaults {no_clock} '
      '-return_string]',
    );
    buf.writeln(
      'if {[regexp {checking no_clock \\((\\d+)\\)} \$unconstrained -> n] '
      '&& \$n > 0} {',
    );
    buf.writeln('  fail "\$n register pins have no clock"');
    buf.writeln('}');
    buf.writeln('set fh [open \$top.clock_interaction.rpt r]');
    buf.writeln('set interaction [read \$fh]');
    buf.writeln('close \$fh');
    buf.writeln('set unsafe {}');
    buf.writeln('foreach line [split \$interaction "\\n"] {');
    buf.writeln(
      '  if {[string first "(unsafe)" \$line] >= 0} '
      '{lappend unsafe \$line}',
    );
    buf.writeln('}');
    // A pair with a negative slack that has no exception is a crossing that
    // no constraint covers.
    buf.writeln('set failing {}');
    buf.writeln('foreach line [split \$interaction "\\n"] {');
    buf.writeln(
      '  if {[regexp {^(\\S+)\\s+(\\S+)\\s+\\S+ - \\S+\\s+(-[0-9.]+)\\s} '
      '\$line -> from to wns] && \$from ne \$to '
      '&& [regexp {\\s(Timed|Partial False Path)} \$line]} '
      '{lappend failing "negative slack: \$line"}',
    );
    buf.writeln('}');
    buf.writeln('if {[llength \$unsafe] + [llength \$failing] > 0} {');
    buf.writeln(
      '  write_report \$top.unsafe_crossings.rpt '
      '[concat \$unsafe \$failing]',
    );
    buf.writeln(
      '  fail "[llength \$unsafe] clock pairs have no common clock or phase '
      'and [llength \$failing] pairs fail with no exception, '
      'see \$top.unsafe_crossings.rpt"',
    );
    buf.writeln('}');
    // An endpoint that report_cdc calls unsafe or unknown, or that has no
    // ASYNC_REG, and that has no waiver stops the build. A report with no
    // summary row also stops it.
    buf.writeln('set fh [open \$top.cdc_summary.rpt r]');
    buf.writeln('set cdcReport [read \$fh]');
    buf.writeln('close \$fh');
    buf.writeln('set cdcBad {}');
    buf.writeln('set cdcRows 0');
    buf.writeln('foreach line [split \$cdcReport "\\n"] {');
    buf.writeln(
      '  if {[regexp {^\\S+\\s+\\S+\\s+\\S+\\s+.*\\s(\\d+)\\s+(\\d+)\\s+(\\d+)'
      '\\s+(\\d+)\\s+(\\d+)\\s*\$} \$line -> total safe unsafe unknown noasync]} {',
    );
    buf.writeln('    incr cdcRows');
    buf.writeln(
      '    if {\$unsafe > 0 || \$unknown > 0 || \$noasync > 0} '
      '{lappend cdcBad \$line}',
    );
    buf.writeln('  }');
    buf.writeln('}');
    buf.writeln('if {\$cdcRows == 0} {');
    buf.writeln(
      '  fail "no summary row of \$top.cdc_summary.rpt could be read, so '
      'the CDC gate has no result"',
    );
    buf.writeln('}');
    buf.writeln('if {[llength \$cdcBad] > 0} {');
    buf.writeln(
      '  write_report \$top.cdc_unsafe.rpt '
      '[concat \$cdcBad [list "endpoints are in \$top.cdc.rpt"]]',
    );
    buf.writeln(
      '  fail "[llength \$cdcBad] clock pairs have unsafe, unknown or '
      'no ASYNC_REG CDC endpoints, see \$top.cdc_unsafe.rpt"',
    );
    buf.writeln('}');
    buf.writeln();
    buf.writeln('set wns [worst_slack max]');
    buf.writeln('set whs [worst_slack min]');
    buf.writeln('puts "WNS \$wns WHS \$whs"');
    buf.writeln(
      'if {\$wns < 0 || \$whs < 0} '
      '{fail "timing is not met, WNS \$wns WHS \$whs"}',
    );
    buf.writeln();
    buf.writeln(
      '# The JTAG startup clock is TCK, and the loader may stop TCK before '
      'DCI match.',
    );
    buf.writeln(
      'set_property BITSTREAM.STARTUP.MATCH_CYCLE NoWait [current_design]',
    );
    buf.writeln('write_bitstream -force \$top.$bitstreamExtension');
    return buf.toString();
  }

  String _generateVivadoMakefile(String topCell) {
    final buf = StringBuffer();
    buf.writeln('# Auto-generated Makefile for $name');
    buf.writeln('TOP = $topCell');
    buf.writeln();
    buf.writeln('SV_FILES = \$(wildcard rtl/*.sv)');
    buf.writeln();
    buf.writeln('.PHONY: all clean${progCommand == null ? '' : ' prog'}');
    buf.writeln('.DELETE_ON_ERROR:');
    buf.writeln();
    buf.writeln('all: \$(TOP).$bitstreamExtension');
    buf.writeln();
    buf.writeln(
      '\$(TOP).$bitstreamExtension: \$(SV_FILES) '
      '\$(TOP).$constraintExtension '
      '\$(TOP)_timing.$constraintExtension build.tcl',
    );
    buf.writeln(
      '\tvivado -mode batch -source build.tcl '
      '-log \$(TOP)_vivado.log -journal \$(TOP)_vivado.jou',
    );
    if (progCommand != null) {
      buf.writeln();
      buf.writeln('prog: all');
      buf.writeln('\t$progCommand');
    }
    buf.writeln();
    buf.writeln('clean:');
    buf.writeln(
      '\trm -rf \$(TOP).$bitstreamExtension \$(TOP).timing.rpt '
      '\$(TOP).util.rpt \$(TOP).clock_interaction.rpt '
      '\$(TOP).unsafe_crossings.rpt \$(TOP).cdc.rpt '
      '\$(TOP).timing_constraint_errors.rpt '
      '\$(TOP).cdc_summary.rpt \$(TOP).cdc_unsafe.rpt '
      '\$(TOP)_vivado.log \$(TOP)_vivado.jou '
      '.Xil usage_statistics_webtalk.*',
    );
    return buf.toString();
  }

  /// The Makefile line that sets [patch] in `$(TOP).frames`. It stops the
  /// build when the frame is not in the file.
  static String _framePatchRecipe(HarborFramePatch patch) =>
      '\tperl -pi -e \'if (/^${patch.frameText}\\s/i) { chomp; '
      'my (\$\$a, \$\$w) = split / /, \$\$_, 2; '
      'my @w = split /,/, \$\$w; '
      '\$\$w[${patch.word}] = sprintf("0x%08X", '
      'hex(\$\$w[${patch.word}]) | ${patch.maskText}); '
      '\$\$_ = "\$\$a " . join(",", @w) . "\\n"; \$\$hit = 1 } '
      'END { die "frame ${patch.frameText} is not in the frames\\n" '
      'unless \$\$hit }\' \$(TOP).frames';

  /// Generates a pin constraint file in the vendor's format.
  ///
  /// - iCE40: `.pcf` (Physical Constraints File)
  /// - ECP5: `.lpf` (Lattice Preference File)
  /// - Xilinx: `.xdc` (Xilinx Design Constraints)
  /// [knownPorts] is the set of top-level port base-names the design actually
  /// has. When given, a [pinMap] entry whose port is not among them is skipped:
  /// a board defines pins for every connector it carries (e.g. an unused HDMI
  /// header), but a constraint for a port the netlist does not expose makes the
  /// place-and-route tool reject the design. When null, every pin is emitted.
  ///
  /// [deviceLines] are lines from the devices of the design, see
  /// [HarborPinConstraintProvider]. They go before [extraConstraints].
  String generateConstraints({
    Set<String>? knownPorts,
    Map<String, int>? portWidths,
    List<String> deviceLines = const [],
  }) {
    final out = switch (vendor) {
      HarborFpgaVendor.ice40 => _generatePcf(knownPorts),
      HarborFpgaVendor.ecp5 => _generateLpf(knownPorts),
      HarborFpgaVendor.vivado ||
      HarborFpgaVendor.openXc7 => _generateXdc(knownPorts, portWidths),
      HarborFpgaVendor.cyclone4 => _generateXdc(knownPorts, null),
    };
    if (deviceLines.isEmpty) return out;
    final block = StringBuffer('# BEGIN device constraints\n');
    for (final line in deviceLines) {
      block.writeln(line);
    }
    block.writeln('# END device constraints');
    const extra = '# BEGIN extraConstraints';
    final at = out.indexOf(extra);
    return at < 0
        ? '$out$block'
        : '${out.substring(0, at)}$block${out.substring(at)}';
  }

  /// The internal VREF in mV that the SSTL inputs in [pinMap] need: 675 for
  /// SSTL135 (VCCO 1.35 V), 750 for SSTL15 (VCCO 1.5 V), null with neither.
  /// Throws when one design has both, since the openXC7 flow sets one level.
  int? get sstlVrefMv {
    final levels = <int>{};
    for (final v in pinMap.values) {
      final io = _ioAttrs(v).where((a) => !a.contains('=')).firstOrNull ?? '';
      if (RegExp(r'^(DIFF_)?SSTL135').hasMatch(io)) levels.add(675);
      if (RegExp(r'^(DIFF_)?SSTL15').hasMatch(io)) levels.add(750);
    }
    if (levels.length > 1) {
      throw StateError('$name mixes SSTL135 and SSTL15 pins.');
    }
    return levels.firstOrNull;
  }

  /// The pin keys that top-level ports need and [pinMap] does not have.
  ///
  /// [portWidths] maps each top-level port to its width. A 1-bit port needs
  /// the key `name`, a wider port needs `name[i]` for every bit.
  List<String> missingPins(Map<String, int> portWidths) {
    final missing = <String>[];
    for (final MapEntry(key: name, value: width) in portWidths.entries) {
      final keys = width == 1
          ? [name]
          : [for (var i = 0; i < width; i++) '$name[$i]'];
      missing.addAll(keys.where((k) => !_hasPin(k)));
    }
    return missing;
  }

  /// Whether [key] has a pin. A 1-bit port also takes the pin of `name[0]`.
  bool _hasPin(String key) =>
      pinMap.containsKey(key) || pinMap.containsKey('$key[0]');

  /// The port a [pinMap] key constrains, or null when the port has no such
  /// bit. A 1-bit port takes the pin `name[0]` when it has no pin `name`.
  String? _portOf(String pinKey, Map<String, int> portWidths) {
    if (_portHasBit(pinKey, portWidths)) return pinKey;
    final base = _portBaseName(pinKey);
    return pinKey == '$base[0]' &&
            portWidths[base] == 1 &&
            !pinMap.containsKey(base)
        ? base
        : null;
  }

  /// A pin key may carry a bus index (`sdram_dq[0]`); the port it belongs to is
  /// the base name (`sdram_dq`). Strip the index before checking [knownPorts].
  static String _portBaseName(String pinKey) {
    final b = pinKey.indexOf('[');
    return b < 0 ? pinKey : pinKey.substring(0, b);
  }

  /// Whether the top port of [pinKey] has that bit. A 1-bit port has the key
  /// `name`, and a wider port has `name[i]` for each bit.
  static bool _portHasBit(String pinKey, Map<String, int> portWidths) {
    final width = portWidths[_portBaseName(pinKey)];
    if (width == null) return false;
    final bit = RegExp(r"\[(\d+)\]$").firstMatch(pinKey)?.group(1);
    if (width == 1) return bit == null;
    return bit != null && int.parse(bit) < width;
  }

  /// Whether a [pinMap] entry should be emitted: always when [knownPorts] is
  /// null, else only if the design exposes the pin's port.
  static bool _emitPin(String pinKey, Set<String>? knownPorts) =>
      knownPorts == null || knownPorts.contains(_portBaseName(pinKey));

  /// A pin map value is the site name, optionally followed by
  /// whitespace-separated IO attributes (e.g. `"C17 SSTL135_I
  /// TERMINATION=OFF"`). The site is always the first token. `MGT` is a
  /// Xilinx-only marker for a transceiver/refclk package pin: it emits the
  /// PACKAGE_PIN property but deliberately no IOSTANDARD property (MGT pads
  /// have no SelectIO standard).
  static String _site(String value) => _pinTokens(value).firstOrNull ?? '';

  /// Splits a pin map value on whitespace. A token in double quotes keeps its
  /// spaces and its quotes (`"1.8 V"`).
  static List<String> _pinTokens(String value) {
    if ('"'.allMatches(value).length.isOdd) {
      throw ArgumentError.value(value, 'pin', 'has an unclosed double quote');
    }
    return [
      for (final m in RegExp(r'"[^"]*"|\S+').allMatches(value.trim()))
        m.group(0)!,
    ];
  }

  /// The IO attributes of a pin map value (everything after the site).
  ///
  /// Only the IO standard is a bare word. Every other attribute is KEY=VAL,
  /// so a stray word such as `PULLUP TRUE` throws and is not dropped.
  static List<String> _ioAttrs(String value) {
    final attrs = _pinTokens(value).skip(1).toList();
    if (attrs.where((a) => !a.contains('=')).length > 1) {
      throw ArgumentError.value(
        value,
        'pin',
        'has more than one attribute without "=", write KEY=VAL',
      );
    }
    return attrs;
  }

  /// Writes [extraConstraints] at the end of a constraint file, as a delimited
  /// block of lines that do not change.
  ///
  /// [family] names the constraint language for a person who reads the
  /// generated file. PCF, LPF and XDC all start a comment with `#`.
  void _writeExtraConstraints(StringBuffer buf, String family) {
    if (extraConstraints.isEmpty) return;
    buf.writeln('# BEGIN extraConstraints (raw $family lines)');
    for (final line in extraConstraints.values) {
      buf.writeln(line);
    }
    buf.writeln('# END extraConstraints');
  }

  String _generatePcf(Set<String>? knownPorts) {
    final buf = StringBuffer();
    buf.writeln('# Auto-generated PCF for $name');
    for (final entry in pinMap.entries) {
      if (!_emitPin(entry.key, knownPorts)) continue;
      buf.writeln('set_io ${entry.key} ${_site(entry.value)}');
    }
    if (frequency > 0) {
      final clkPin = pinMap[clockPortName];
      if (clkPin != null) {
        buf.writeln('set_frequency $clockPortName ${frequency / 1e6}');
      }
    }
    _writeExtraConstraints(buf, 'PCF');
    return buf.toString();
  }

  /// ECP5 CSFBGA285 ball -> I/O bank, for the DDR3 SSTL135 banks only (the rest
  /// of the package returns null = not a tracked DDR bank). VERIFIED against the
  /// nextpnr iodb / PnR VREF assignment for the OrangeCrab creek_ddrlevel build:
  /// "Using pin C15 as VREF for bank 7" and "Using pin H15 as VREF for bank 6" -
  /// the DQ/DQS input banks are 6 (lane1) and 7 (lane0). VREF is auto-selected by
  /// nextpnr for SSTL135_I, so only the VCCIO declaration is needed.
  ///
  /// Bank 7 carries lane-0 DQ/DQS (balls A13..A17, B13..B17, C16..C17, D15..D16,
  /// + B15 DQS0, C15 VREF). Bank 6 carries lane-1 DQ/DQS (F15..F18, G15..G18,
  /// H16, J16, C18, + G18 DQS1, H15 VREF). Mapped by the ball's row letter +
  /// column band, with the verified per-ball EXCEPTIONS that the row split gets
  /// wrong (C18 is a bank-6 lane-1 DQ ball, NOT bank 7 despite row C).
  static int? _ddrBankOf(String ball) {
    final m = RegExp(r'^([A-Z])(\d+)$').firstMatch(ball);
    if (m == null) return null;
    final row = m.group(1)!;
    final col = int.parse(m.group(2)!);
    if (col < 13) return null; // cmd/addr (SSTL outputs, no VREF) - not tracked
    // Verified per-ball exceptions to the row split (from the iodb / litex
    // OrangeCrab pinout): C18 is a lane-1 DQ ball in bank 6, not bank 7.
    if (ball == 'C18') return 6;
    // Right edge, columns 13..18: rows A..D -> bank 7, rows E..L -> bank 6.
    if ('ABCD'.contains(row)) return 7;
    if ('EFGHJKL'.contains(row)) return 6;
    return null;
  }

  String _generateLpf(Set<String>? knownPorts) {
    final buf = StringBuffer();
    buf.writeln('# Auto-generated LPF for $name');
    // Collect the DDR SSTL135 banks (from the DQ/DQS input pins) so each gets a
    // single VCCIO declaration. The SSTL135 input threshold is referenced to
    // VCCIO/2. Without an explicit BANK VCCIO the threshold is left undefined
    // (litex/Lattice ECP5 DDR3 lpf always sets it). Deduped, emitted once.
    final ddrBanks = <int>{};
    for (final entry in pinMap.entries) {
      if (!_emitPin(entry.key, knownPorts)) continue;
      final attrs = _ioAttrs(entry.value);
      final ioType = attrs.where((a) => !a.contains('=')).firstOrNull;
      if (ioType != null && ioType.startsWith('SSTL135')) {
        final bank = _ddrBankOf(_site(entry.value));
        if (bank != null) ddrBanks.add(bank);
      }
    }
    for (final bank in ddrBanks.toList()..sort()) {
      buf.writeln('BANK $bank VCCIO 1.35 V;');
    }
    for (final entry in pinMap.entries) {
      if (!_emitPin(entry.key, knownPorts)) continue;
      final attrs = _ioAttrs(entry.value);
      // A bare IO type may be given as the first attribute. Anything with
      // an '=' passes through verbatim (TERMINATION, DIFFRESISTOR, ...).
      final ioType = attrs.where((a) => !a.contains('=')).firstOrNull;
      final extras = attrs.where((a) => a.contains('=')).join(' ');
      buf.writeln('LOCATE COMP "${entry.key}" SITE "${_site(entry.value)}";');
      buf.writeln(
        'IOBUF PORT "${entry.key}" IO_TYPE=${ioType ?? 'LVCMOS33'}'
        '${extras.isEmpty ? '' : ' $extras'};',
      );
    }
    if (frequency > 0) {
      buf.writeln(
        'FREQUENCY PORT "$clockPortName" '
        '${(frequency / 1e6).toStringAsFixed(1)} MHz;',
      );
    }
    _writeExtraConstraints(buf, 'LPF');
    return buf.toString();
  }

  /// Rewrites the IO attributes of a pin for a Vivado build.
  ///
  /// A DQS pin takes the differential standard. On a High Performance (HP)
  /// bank, a DQ or DQS pin, or an SSTL15 pin with IN_TERM, takes the DCI
  /// standard and loses IN_TERM. IN_TERM on any other pin throws, as it does
  /// when the device and package have no HP table.
  String _vivadoIo(String signal, String value) {
    final attrs = value.trim().split(RegExp(r'\s+'));
    final hasTerm = attrs.any((a) => a.startsWith('IN_TERM='));
    final hpSites = harborXilinxHpSites(device, package);
    final hp = hpSites?.contains(attrs.first) ?? false;
    final isDqs = RegExp(r'(^|_)dqs(_n)?(\[\d+\])?$').hasMatch(signal);
    final isData = isDqs || RegExp(r'(^|_)dq(\[\d+\])?$').hasMatch(signal);
    if (attrs.length > 1 && !attrs[1].contains('=')) {
      if (isDqs && (attrs[1] == 'SSTL15' || attrs[1] == 'SSTL135')) {
        attrs[1] = 'DIFF_${attrs[1]}';
      }
      final sstl = attrs[1] == 'SSTL15' || attrs[1] == 'DIFF_SSTL15';
      if (hp && sstl && (isData || hasTerm)) {
        attrs[1] = '${attrs[1]}_T_DCI';
        attrs.removeWhere((a) => a.startsWith('IN_TERM='));
      }
    }
    if (hasTerm && attrs.any((a) => a.startsWith('IN_TERM='))) {
      if (hpSites == null || hp) {
        throw ArgumentError.value(
          value,
          signal,
          hpSites == null
              ? 'No HP bank table for $device in $package, so IN_TERM on a '
                    'Vivado pin cannot be checked.'
              : 'IN_TERM is not allowed on a pin in an HP bank. Use a DCI '
                    'IO standard.',
        );
      }
    }
    return attrs.join(' ');
  }

  /// The [pinMap] entries that the XDC file constrains, with the port name
  /// and the pin value after the Vivado rewrite.
  Iterable<({MapEntry<String, String> entry, String key, String value})>
  _xdcPins(Set<String>? knownPorts, Map<String, int>? portWidths) sync* {
    for (final entry in pinMap.entries) {
      if (!_emitPin(entry.key, knownPorts)) continue;
      var key = entry.key;
      if ((vendor == HarborFpgaVendor.vivado ||
              vendor == HarborFpgaVendor.openXc7) &&
          portWidths != null) {
        final port = _portOf(key, portWidths);
        if (port == null) continue;
        key = port;
      }
      final value = vendor == HarborFpgaVendor.vivado
          ? _vivadoIo(key, entry.value)
          : entry.value;
      yield (entry: entry, key: key, value: value);
    }
  }

  /// The pins that [generateConstraints] writes for the same arguments: the
  /// port, the site and the IO standard. A pin whose port the design does not
  /// have is not in the list.
  List<({String signal, String pin, String site, String standard})> padFacts({
    Set<String>? knownPorts,
    Map<String, int>? portWidths,
  }) => [
    for (final p in _xdcPins(knownPorts, portWidths))
      (
        signal: p.key,
        pin: p.entry.key,
        site: _site(p.value),
        standard: switch (vendor) {
          HarborFpgaVendor.ice40 => '-',
          _ =>
            (_ioAttrs(p.value).where((a) => !a.contains('=')).firstOrNull ??
                    defaultIoStandard)
                .replaceAll('"', ''),
        },
      ),
  ];

  String _generateXdc(Set<String>? knownPorts, Map<String, int>? portWidths) {
    final buf = StringBuffer();
    buf.writeln('# Auto-generated XDC for $name');
    for (final (:entry, :key, :value) in _xdcPins(knownPorts, portWidths)) {
      final attrs = _ioAttrs(value);
      final ioStandard = attrs.where((a) => !a.contains('=')).firstOrNull;
      if (vendor == HarborFpgaVendor.cyclone4) {
        // The nextpnr cyclone4 XDC reader takes PACKAGE_PIN and IOSTANDARD
        // only and drops every other property.
        final extra = attrs.where((a) => a.contains('=')).firstOrNull;
        if (extra != null) {
          throw ArgumentError.value(
            entry.value,
            key,
            'pin $key has attribute $extra, which nextpnr cyclone4 '
            'does not support',
          );
        }
        buf.writeln(
          'set_property PACKAGE_PIN ${_site(entry.value)} '
          '[get_ports ${key}]',
        );
        buf.writeln(
          'set_property IOSTANDARD ${ioStandard ?? defaultIoStandard} '
          '[get_ports ${key}]',
        );
        continue;
      }
      // A KEY=VAL attribute (e.g. IN_TERM=UNTUNED_SPLIT_50) joins the dict.
      final extras = [
        for (final a in attrs.where((a) => a.contains('=')))
          ' ${a.replaceFirst('=', ' ')}',
      ].join();
      // No braces around the port name in get_ports: the open-source
      // nextpnr-xilinx XDC parser rejects `[get_ports {name}]` (asserts on the
      // brace token), unlike Vivado which accepts either form.
      final properties = StringBuffer('PACKAGE_PIN ${_site(value)}');
      if (ioStandard != 'MGT') {
        properties.write(' IOSTANDARD ${ioStandard ?? defaultIoStandard}');
      }
      properties.write(extras);
      // A bus bit takes braces in Vivado, so the Tcl parser does not read the
      // index as a command.
      final port = vendor == HarborFpgaVendor.vivado && key.contains('[')
          ? '{$key}'
          : key;
      buf.writeln('set_property -dict {$properties} [get_ports $port]');
    }
    if (frequency > 0) {
      final periodNs = 1e9 / frequency;
      buf.writeln(
        'create_clock -period ${periodNs.toStringAsFixed(3)} '
        '[get_ports $clockPortName]',
      );
      if (clockNPortName != null && vendor == HarborFpgaVendor.openXc7) {
        buf.writeln(
          'create_clock -period ${periodNs.toStringAsFixed(3)} '
          '[get_nets $differentialClockNet]',
        );
      }
    }
    // Extra raw XDC lines (values written verbatim). Used for openXC7 clock-BEL
    // placement constraints the auto placer gets wrong, e.g. pinning the DDR3
    // PHY's regional clock buffers (BUFHCE) into the DDR bank's clock region so
    // the BUFG->BUFH dedicated arc routes (nextpnr-xilinx otherwise places them
    // in the wrong clock region and the dedicated clock router rejects the arc).
    // The key is a label only, the value is the full XDC line.
    _writeExtraConstraints(buf, 'XDC');
    return buf.toString();
  }
}

/// DDR train-SERDES pre-place sites for one FPGA part (openXC7 flow).
///
/// See [HarborFpgaTarget.generateDdrPreplacePy].
class _DdrPreplaceGeom {
  /// OLOGIC/ILOGIC site suffix (`X<x>Y<y>`) for each lane, lane 0 first.
  final List<String> sites;

  /// The dead `_SING` tile the sites keep clear of, for the script comment.
  final String deadSite;

  const _DdrPreplaceGeom({required this.sites, required this.deadSite});
}

/// Describes a macro/tile module for hierarchical hardening.
///
/// Each macro is synthesized and placed-and-routed independently,
/// then placed as a hard macro in the top-level chip assembly.
class HarborAsicMacro {
  /// Module name in the RTL hierarchy.
  final String moduleName;

  /// Utilization target for this macro's internal placement.
  final double utilization;

  /// Halo spacing around this macro in the top-level layout (um).
  final double haloUm;

  /// Pin placement on all 4 edges for grid connectivity.
  final bool pinOnAllEdges;

  const HarborAsicMacro({
    required this.moduleName,
    this.utilization = 0.6,
    this.haloUm = 10.0,
    this.pinOnAllEdges = true,
  });
}

/// A clock domain that enters the core on a top input port other than `clk`.
typedef HarborClockInput = ({String domain, String port, int frequency});

/// ASIC tapeout target with PDK configuration.
///
/// Supports two flows:
/// - **Flat**: entire design synthesized and placed at once
/// - **Hierarchical**: specified modules are hardened as macros first,
///   then assembled into the top-level chip (like Aegis tile flow)
///
/// The emitted synth/PnR TCL is driven by `asix.mkTapeout`: PDK paths and
/// floorplan knobs are read from environment variables (LIB_FILE, TECH_LEF,
/// CELL_LEF_DIR, SYNTH_V, SDC_FILE, SITE_NAME, UTILIZATION, etc.) rather than
/// baked into the script, and RTL is read relative to the script via
/// `[info script]`. Cell *names* (tie/fill/clock-buffer) stay baked from the
/// [PdkProvider]. Knobs that asix also owns ([utilization], [frequency]) act as
/// defaults only: asix's matching args take precedence at build time.
///
/// ```dart
/// final target = HarborAsicTarget(
///   provider: Sky130Provider(pdkRoot: '/path/to/sky130A'),
///   topCell: 'MySoC',
///   frequency: 50000000,
///   macros: [
///     HarborAsicMacro(moduleName: 'RiverCore'),
///     HarborAsicMacro(moduleName: 'L2Cache'),
///   ],
/// );
/// ```
class HarborAsicTarget extends HarborDeviceTarget {
  @override
  String get name => '${provider.name}-${provider.node}';

  /// The PDK provider supplying cell libraries, analog blocks, etc.
  final PdkProvider provider;

  /// Top-level cell name for synthesis.
  final String topCell;

  /// Target clock frequency in Hz.
  ///
  /// Drives [generateSdc] for standalone/FPGA use. Under `asix.mkTapeout` the
  /// constraints come from asix's own `clockPeriodNs` (it generates its own
  /// `constraints.sdc` and points `SDC_FILE` at it), so keep the two in sync.
  final int frequency;

  /// Utilization target for placement (0.0 to 1.0).
  ///
  /// Advisory under `asix.mkTapeout`: the PnR script reads `UTILIZATION` from
  /// the env (asix's `coreUtilization`), so this value is the default rather
  /// than the build-time effective one.
  final double utilization;

  /// Modules to harden as macros before top-level assembly.
  ///
  /// Empty list = flat flow (no hierarchical hardening).
  final List<HarborAsicMacro> macros;

  /// Space from the PnR die edge to the core (um).
  ///
  /// The `CORE_MARGIN_UM` env var overrides it. With neither and a
  /// `DIE_AREA`, the core is a square in the middle of the die, sized from
  /// the cell area and `UTILIZATION`. With neither and no `DIE_AREA`, the
  /// space is [defaultCoreSpaceUm].
  final double? dieMarginUm;

  /// Core space for a floorplan from `UTILIZATION` with no margin set (um).
  static const double defaultCoreSpaceUm = 10;

  /// Minimum metal layer for top-level routing (skip lower layers
  /// used internally by macros to avoid DRC violations).
  final int topRoutingMinLayer;

  /// KLayout scripts configuration (null = no KLayout scripts).
  final HarborKlayoutDrcConfig? klayoutDrc;

  /// Analog GDS files to merge into the final layout.
  final List<String> analogGdsPaths;

  /// Pad ring around the core. With a plan, the flow top is `chip_top` and
  /// the PnR die is `DIE_AREA`. Null gives a core-only flow.
  final HarborPadPlan? padPlan;

  /// SRAM macros at a set core edge of the pad ring. The flow places them
  /// before the other SRAM macros.
  final List<HarborMacroPin> macroPins;

  HarborAsicTarget({
    required this.provider,
    required this.topCell,
    this.frequency = 0,
    this.utilization = 0.5,
    this.macros = const [],
    this.dieMarginUm,
    this.topRoutingMinLayer = 2,
    this.klayoutDrc,
    this.analogGdsPaths = const [],
    this.padPlan,
    this.macroPins = const [],
  }) {
    final insts = <String>{};
    for (final pin in macroPins) {
      if (!insts.add(pin.inst)) {
        throw ArgumentError('The SRAM ${pin.inst} has two macro pins');
      }
      if (pin.edge != HarborIoPadEdge.south &&
          pin.edge != HarborIoPadEdge.north) {
        throw ArgumentError(
          'The SRAM ${pin.inst} must be on the south or north core edge',
        );
      }
    }
  }

  /// Whether this uses hierarchical macro hardening.
  bool get isHierarchical => macros.isNotEmpty;

  /// Top cell of the synthesis and PnR flow.
  String get flowTop => padPlan == null ? topCell : 'chip_top';

  /// Pad cells and core ring of the PDK for [padPlan].
  ({HarborPadLibrary library, HarborCoreRing ring}) get padCells {
    final library = provider.padLibrary;
    final ring = provider.coreRing;
    if (library == null || ring == null) {
      if (provider is Sky130Provider) {
        // gpiov2 pulls are weak DM drives: up is DM 3'b010 with OE_N 0 and
        // OUT 1, down is DM 3'b011 with OE_N 0 and OUT 0. The model has no
        // Schmitt mode.
        throw ArgumentError('sky130 pad cells are not verified');
      }
      throw ArgumentError(
        '${provider.name} has no verified pad cells for a pad ring',
      );
    }
    if (ring.layers.length != 2) {
      throw ArgumentError(
        'The core ring of ${provider.name} needs two layers, '
        'not ${ring.layers.length}',
      );
    }
    return (library: library, ring: ring);
  }

  /// Chip top pad port of the clock input in [padPlan] that is not in
  /// [others], or null.
  String? _clockPadPort(Set<String> others) {
    for (final pad in padPlan?.all ?? const <HarborPlacedPad>[]) {
      final p = pad.port;
      if (p != null &&
          p.kind == HarborPadKind.clockInput &&
          !others.contains(p.name)) {
        return '${p.name}_PAD';
      }
    }
    return null;
  }

  /// Generates an SDC timing constraints file.
  ///
  /// `asix.mkTapeout` uses this file as `constraints.sdc` when the IP ships
  /// it, and writes a one clock SDC only when the IP has none.
  ///
  /// Each of [clockInputs] gets its own clock, named after its port. All the
  /// clocks are in asynchronous groups, because the domains of a Harbor SoC
  /// cross only through the Harbor CDC blocks. The input and output delays
  /// stay on `clk`, and a clock port gets no input delay. Each port of
  /// [asyncResetInputs] gets a false path: it asserts the resets at once,
  /// and synchronizer flops release them. Throws when an input has no
  /// frequency.
  String generateSdc({
    List<HarborClockInput> clockInputs = const [],
    List<String> asyncResetInputs = const [],
  }) {
    final buf = StringBuffer();
    buf.writeln('# Auto-generated SDC for $name');
    final clocks = <String>[];
    void clock(String clockName, int hz, String port) {
      final periodNs = 1e9 / hz;
      buf.writeln(
        'create_clock -name $clockName -period ${periodNs.toStringAsFixed(3)} '
        '[get_ports {$port}]',
      );
      clocks.add(clockName);
    }

    if (frequency > 0) {
      final others = {for (final c in clockInputs) c.port};
      clock('clk', frequency, _clockPadPort(others) ?? 'clk');
    }
    for (final c in clockInputs) {
      if (c.frequency <= 0) {
        throw ArgumentError(
          'The clock domain "${c.domain}" on port ${c.port} has no frequency',
        );
      }
      clock(c.port, c.frequency, padPlan == null ? c.port : '${c.port}_PAD');
    }
    buf.writeln('set_input_delay 0 -clock clk [all_inputs -no_clocks]');
    for (final r in asyncResetInputs) {
      final port = padPlan == null ? r : '${r}_PAD';
      buf.writeln('set_false_path -from [get_ports {$port}]');
    }
    buf.writeln('set_output_delay 0 -clock clk [all_outputs]');
    if (clocks.length > 1) {
      buf.writeln(
        'set_clock_groups -asynchronous '
        '${clocks.map((c) => '-group {$c}').join(' ')}',
      );
    }
    return buf.toString();
  }

  /// Generates a Yosys synthesis TCL script for the top-level design.
  ///
  /// In hierarchical mode, macro modules are replaced with blackbox
  /// stubs so only the glue logic is synthesized at the top level.
  ///
  /// Set [hasBlackboxes] when `blackboxes.v` exists next to the script.
  String generateYosysTcl({bool hasBlackboxes = false}) {
    final lib = provider.standardCellLibrary;
    final top = flowTop;
    if (padPlan != null) padCells;
    final buf = StringBuffer();
    // asix runs `yosys -c`, a Tcl shell, so the Yosys commands must be imported.
    buf.writeln('yosys -import');
    buf.writeln('# Auto-generated Yosys synthesis for $top');
    buf.writeln('# PDK: ${provider.name}');
    buf.writeln(
      '# Run by asix.mkTapeout (yosys -c). The standard-cell liberty',
    );
    buf.writeln(
      '# comes from \$::env(LIB_FILE); RTL/stubs are read relative to',
    );
    buf.writeln(
      '# this script via [info script] so the flow is location-agnostic.',
    );
    if (isHierarchical) {
      buf.writeln('# Mode: hierarchical (${macros.length} macros)');
    }
    buf.writeln();
    buf.writeln('set ipdir [file dirname [info script]]');
    buf.writeln('read_verilog -sv \$ipdir/rtl/*.sv');

    if (hasBlackboxes) {
      buf.writeln('read_verilog -lib \$ipdir/blackboxes.v');
    }
    if (padPlan != null) {
      buf.writeln(
        r'read_verilog -lib $::env(IO_DIR)/verilog/'
        r'$::env(IO_LIB_NAME)__blackbox.v',
      );
      buf.writeln(r'read_verilog $ipdir/chip_top.v');
    }

    // In hierarchical mode, replace macros with blackbox stubs
    if (isHierarchical) {
      buf.writeln();
      buf.writeln('# Replace hardened macros with blackbox stubs');
      buf.writeln('read_verilog \$::env(STUBS_V)');
      for (final macro in macros) {
        buf.writeln('blackbox ${macro.moduleName}');
      }
      buf.writeln();
    }

    buf.writeln('hierarchy -top $top -keep_portwidths');
    buf.writeln('synth -top $top -flatten');
    final skip = _dontUseArgs(lib.synthDontUseCells);
    buf.writeln('dfflibmap -liberty \$::env(LIB_FILE)$skip');
    buf.writeln('abc -liberty \$::env(LIB_FILE)$skip');
    buf.writeln('setundef -zero');
    buf.writeln(
      'hilomap -hicell ${lib.tieHighCell} ${lib.tieHighPin} '
      '-locell ${lib.tieLowCell} ${lib.tieLowPin}',
    );
    buf.writeln('opt_clean -purge');
    buf.writeln('write_verilog -noattr ${top}_synth.v');
    buf.writeln('stat -liberty \$::env(LIB_FILE)');
    return buf.toString();
  }

  /// Generates a Yosys synthesis TCL script for a single macro module.
  ///
  /// Used in hierarchical flow to harden each macro independently.
  String generateMacroYosysTcl(HarborAsicMacro macro) {
    final lib = provider.standardCellLibrary;
    final buf = StringBuffer();
    buf.writeln('yosys -import');
    buf.writeln(
      '# Auto-generated Yosys synthesis for macro: ${macro.moduleName}',
    );
    buf.writeln('# PDK: ${provider.name}');
    buf.writeln(
      '# Run by asix.mkTapeout (yosys -c); liberty from \$::env(LIB_FILE),',
    );
    buf.writeln(
      '# RTL read relative to this script. Macro scripts live in the',
    );
    buf.writeln('# ip macros/ subdir, so rtl/ is one level up from here.');
    buf.writeln();
    buf.writeln('set iproot [file dirname [file dirname [info script]]]');
    buf.writeln('read_verilog -sv \$iproot/rtl/*.sv');
    buf.writeln('hierarchy -top ${macro.moduleName}');
    buf.writeln('synth -top ${macro.moduleName} -flatten');
    final skip = _dontUseArgs(lib.synthDontUseCells);
    buf.writeln('dfflibmap -liberty \$::env(LIB_FILE)$skip');
    buf.writeln('abc -liberty \$::env(LIB_FILE)$skip');
    buf.writeln('setundef -zero');
    buf.writeln(
      'hilomap -hicell ${lib.tieHighCell} ${lib.tieHighPin} '
      '-locell ${lib.tieLowCell} ${lib.tieLowPin}',
    );
    buf.writeln('opt_clean -purge');
    buf.writeln('write_verilog -noattr ${macro.moduleName}_synth.v');
    buf.writeln('stat -liberty \$::env(LIB_FILE)');
    return buf.toString();
  }

  /// Generates an OpenROAD PnR script for a single macro (tile hardening).
  ///
  /// Produces three outputs per macro:
  /// - `<macro>_final.def`: routed layout
  /// - `<macro>.lef`: LEF abstract for top-level placement
  /// - `<macro>.lib`: Liberty timing model for top-level STA
  String generateMacroOpenroadTcl(HarborAsicMacro macro) {
    final lib = provider.standardCellLibrary;
    final m = macro.moduleName;
    final buf = StringBuffer();
    buf.writeln('# Auto-generated OpenROAD macro hardening for $m');
    buf.writeln('# PDK: ${provider.name}');
    buf.writeln(
      '# Run by asix.mkTapeout (openroad -exit). Liberty/LEF come from',
    );
    buf.writeln(
      '# the env (LIB_FILE/TECH_LEF/CELL_LEF_DIR); utilization is the',
    );
    buf.writeln(
      '# per-tile TILE_UTIL. asix provides no macro SDC, so timing is',
    );
    buf.writeln('# left unconstrained at the tile level.');
    buf.writeln();

    // Read inputs (paths supplied by asix via env vars)
    buf.writeln('read_liberty \$::env(LIB_FILE)');
    buf.writeln(
      'if {[info exists ::env(TECH_LEF)] && \$::env(TECH_LEF) ne ""} {',
    );
    buf.writeln('    read_lef \$::env(TECH_LEF)');
    buf.writeln('}');
    buf.writeln(
      'foreach _lef [lsort [glob -nocomplain \$::env(CELL_LEF_DIR)/*.lef]] {',
    );
    buf.writeln(
      '    if {[string match *tech* [file tail \$_lef]]} { continue }',
    );
    buf.writeln('    read_lef \$_lef');
    buf.writeln('}');
    buf.writeln('read_verilog ${m}_synth.v');
    buf.writeln('link_design $m');
    _writeDontUse(buf, lib);
    buf.writeln();

    // Floorplan
    buf.writeln('initialize_floorplan \\');
    buf.writeln('    -utilization \$::env(TILE_UTIL) \\');
    buf.writeln('    -core_space 2 \\');
    buf.writeln('    -site \$::env(SITE_NAME)');
    buf.writeln('make_tracks');
    _writeRoutingLayers(buf, lib);
    _writeLayerAdjustments(buf);
    buf.writeln();

    if (macro.pinOnAllEdges) _writePlacePins(buf, lib);

    _writePower(buf, lib, tile: true);

    // Placement
    buf.writeln('global_placement -density \$::env(TILE_UTIL)');
    buf.writeln('detailed_placement');
    buf.writeln('estimate_parasitics -placement');
    buf.writeln('repair_design');
    buf.writeln('detailed_placement');
    buf.writeln();

    // CTS
    if (lib.clockBufferCells.isNotEmpty) {
      buf.writeln('estimate_parasitics -placement');
      buf.writeln(
        'clock_tree_synthesis -buf_list '
        '{${lib.clockBufferCells.join(" ")}}',
      );
      buf.writeln('detailed_placement');
      buf.writeln();
    }

    // Routing
    buf.writeln('global_route -allow_congestion');
    _writeDetailedRoute(
      buf,
      lib,
      '    detailed_route -output_drc $m.drc.rpt',
      '    detailed_route -output_drc $m.drc.rpt',
    );
    buf.writeln();

    _writeFill(buf, lib);
    buf.writeln('global_connect');

    // Output macro artifacts
    buf.writeln('# Macro outputs');
    buf.writeln('write_def ${m}_final.def');
    buf.writeln('write_verilog -include_pwr_gnd ${m}_final_pwr.v');
    buf.writeln('write_abstract_lef ${m}.lef');
    buf.writeln('write_timing_model ${m}.lib');
    buf.writeln();
    _writeReports(buf, m, [
      'report_checks -path_delay min_max > ${m}_timing.rpt',
      'tee -file ${m}_area.rpt {report_design_area}',
    ]);

    return buf.toString();
  }

  /// Writes `place_pins` on the PDK pin layers. Writes nothing when the
  /// library has no pin layers.
  static void _writePlacePins(StringBuffer buf, StandardCellLibrary lib) {
    final hor = lib.pinHorizontalLayer;
    final ver = lib.pinVerticalLayer;
    if (hor == null || ver == null) return;
    buf.writeln('place_pins -hor_layers $hor -ver_layers $ver');
  }

  /// Tcl that stops the script when `UTILIZATION` is not a fraction in (0, 1].
  static const _utilizationCheckTcl = [
    r'if {$::env(UTILIZATION) <= 0.0 || $::env(UTILIZATION) > 1.0} {',
    r'    puts stderr "UTILIZATION must be in (0, 1], got $::env(UTILIZATION)"',
    r'    exit 1',
    r'}',
  ];

  /// Tcl that sets `_cx0 _cy0 _cx1 _cy1` to a square core in the middle of
  /// the die. The core holds the cell area at `UTILIZATION`, plus each macro
  /// with its `MACRO_HALO`, and has a side of at least 80 um. The script stops
  /// when that side is larger than the die.
  static const _autoCoreTcl = [
    r'set _block [ord::get_db_block]',
    r'set _dbu [$_block getDbUnitsPerMicron]',
    r'set _halo [expr {[info exists ::env(MACRO_HALO)] ? $::env(MACRO_HALO) : 0}]',
    r'set _cells 0.0',
    r'set _macros 0.0',
    r'foreach _inst [$_block getInsts] {',
    r'    set _master [$_inst getMaster]',
    r'    set _w [expr {double([$_master getWidth]) / $_dbu}]',
    r'    set _h [expr {double([$_master getHeight]) / $_dbu}]',
    r'    if {[$_master isBlock]} {',
    r'        set _macros [expr {$_macros + ($_w + 2 * $_halo) * ($_h + 2 * $_halo)}]',
    r'    } else {',
    r'        set _cells [expr {$_cells + $_w * $_h}]',
    r'    }',
    r'}',
    ..._utilizationCheckTcl,
    r'set _side [expr {max(80.0, sqrt($_cells / $::env(UTILIZATION) + $_macros))}]',
    r'set _avail [expr {min($_dx1 - $_dx0, $_dy1 - $_dy0)}]',
    r'if {$_side > $_avail} {',
    r'    puts stderr "core needs ${_side} um a side, die gives ${_avail} um '
        r'(DIE_AREA $::env(DIE_AREA), UTILIZATION $::env(UTILIZATION), '
        r'the die area is already inside the seal ring)"',
    r'    exit 1',
    r'}',
    r'set _cx0 [expr {int(($_dx0 + $_dx1 - $_side) / 2)}]',
    r'set _cy0 [expr {int(($_dy0 + $_dy1 - $_side) / 2)}]',
    r'set _cx1 [expr {$_cx0 + ceil($_side)}]',
    r'set _cy1 [expr {$_cy0 + ceil($_side)}]',
  ];

  void _writeRoutingLayers(StringBuffer buf, StandardCellLibrary lib) {
    final signal = lib.signalRoutingLayers;
    final clock = lib.clockRoutingLayers;
    if (signal == null || clock == null) return;
    buf.writeln('set_routing_layers -signal $signal -clock $clock');
  }

  /// Writes a global routing adjustment for each `LAYER_ADJ_<layer>` env var
  /// that asix exports from the PDK.
  static void _writeLayerAdjustments(StringBuffer buf) {
    buf.writeln('foreach _name [array names ::env LAYER_ADJ_*] {');
    buf.writeln(
      '    set_global_routing_layer_adjustment '
      '[string range \$_name 10 end] \$::env(\$_name)',
    );
    buf.writeln('}');
  }

  /// Writes the report commands in a `catch`. A failed report prints the
  /// error and writes it to the `<name>.report_failed` marker file. The flow
  /// still ends with the layout files, so a later step reads the marker.
  static void _writeReports(StringBuffer buf, String name, List<String> lines) {
    buf.writeln('if { [catch {');
    for (final line in lines) {
      buf.writeln('  $line');
    }
    buf.writeln('} report_err] } {');
    buf.writeln(r'  puts stderr "A report failed: $report_err"');
    buf.writeln('  set fh [open $name.report_failed w]');
    buf.writeln(r'  puts $fh "A report failed: $report_err"');
    buf.writeln(r'  close $fh');
    buf.writeln('}');
  }

  /// Yosys `-dont_use` arguments for the cell patterns in [cells].
  static String _dontUseArgs(List<String> cells) =>
      [for (final c in cells) ' -dont_use $c'].join();

  /// Writes `set_dont_use` for the cells the PDK keeps out of resizing.
  static void _writeDontUse(StringBuffer buf, StandardCellLibrary lib) {
    if (lib.pnrDontUseCells.isEmpty) return;
    buf.writeln('set_dont_use {${lib.pnrDontUseCells.join(' ')}}');
  }

  static String _um(double v) =>
      v == v.roundToDouble() ? v.toInt().toString() : v.toString();

  /// Writes the power connections, the tap and endcap cells, and the PDN.
  ///
  /// A [tile] grid stops one stripe layer below the top, so that the top
  /// level stripes can cross the tile. The top level connects to the tile
  /// pins of each cell in [macroCells].
  ///
  /// With a [ring], the global connections are already written, the stripes
  /// extend to the core ring and the ring connects to the power pads.
  ///
  /// With [sramPdk], the SRAM macros in the Tcl list `srams` get a power grid
  /// of their own and a check of their supply pins.
  static void _writePower(
    StringBuffer buf,
    StandardCellLibrary lib, {
    bool tile = false,
    List<String> macroCells = const [],
    HarborCoreRing? ring,
    PdkProvider? sramPdk,
  }) {
    if (ring == null) _writeGlobalConnections(buf, lib, sramPdk: sramPdk);

    final tap = lib.tapCell;
    if (tap != null) {
      if (macroCells.isNotEmpty) {
        buf.writeln(
          'cut_rows -halo_width_x \$::env(MACRO_HALO) '
          '-halo_width_y \$::env(MACRO_HALO) '
          '-row_min_width ${_um(_rowMinWidthUm(lib))}',
        );
      }
      final endcap = lib.endcapCell;
      buf.writeln('tapcell -distance ${_um(lib.tapDistanceUm)} \\');
      buf.writeln('    -tapcell_master $tap${endcap == null ? '' : ' \\'}');
      if (endcap != null) buf.writeln('    -endcap_master $endcap');
      buf.writeln('global_connect');
      buf.writeln();
    }

    final pdn = lib.pdn;
    if (pdn == null) return;
    var stripes = pdn.stripes;
    if (tile && stripes.length > 1) {
      stripes = stripes.sublist(0, stripes.length - 1);
    }
    buf.writeln('set_voltage_domain -name CORE -power VDD -ground VSS');
    buf.writeln(
      'define_pdn_grid -name stdcell -voltage_domains CORE '
      '-pins {${stripes.map((s) => s.layer).join(' ')}}',
    );
    buf.writeln(
      'add_pdn_stripe -grid stdcell -layer ${pdn.railLayer} '
      '-width ${_um(pdn.railWidthUm)} -followpins',
    );
    for (final s in stripes) {
      buf.writeln(
        'add_pdn_stripe -grid stdcell -layer ${s.layer} '
        '-width ${_um(s.widthUm)} -pitch ${_um(s.pitchUm)} '
        '-offset ${_um(s.offsetUm)} -spacing ${_um(s.spacingUm)} '
        '-starts_with POWER${ring == null ? '' : ' -extend_to_core_ring'}',
      );
    }
    if (ring != null) {
      buf.writeln(
        'add_pdn_ring -grid stdcell -layers {${ring.layers.join(' ')}} '
        '-widths [list \$ring_width \$ring_width] \\',
      );
      buf.writeln(
        '  -spacings [list \$ring_space \$ring_space] '
        '-core_offset [list \$ring_offset \$ring_offset] \\',
      );
      buf.writeln('  -connect_to_pads -connect_to_pad_layers ${ring.padLayer}');
    }
    var below = pdn.railLayer;
    for (final s in stripes) {
      buf.writeln('add_pdn_connect -grid stdcell -layers {$below ${s.layer}}');
      below = s.layer;
    }
    if (ring != null) {
      final [outer, inner] = ring.layers;
      for (final pair in [
        '$outer $inner',
        '$outer ${ring.padLayer}',
        '$inner ${ring.padLayer}',
      ]) {
        buf.writeln('add_pdn_connect -grid stdcell -layers {$pair}');
      }
    }
    if (macroCells.isNotEmpty && stripes.length > 1) {
      final n = stripes.length;
      buf.writeln(
        'define_pdn_grid -name macros -macro -cells {${macroCells.join(' ')}} '
        '-voltage_domains CORE -grid_over_boundary',
      );
      buf.writeln(
        'add_pdn_connect -grid macros '
        '-layers {${stripes[n - 2].layer} ${stripes[n - 1].layer}}',
      );
    }
    if (sramPdk != null) {
      buf.writeln(
        r'define_pdn_grid -name sram -macro -instances $srams '
        r'-voltage_domains CORE -grid_over_boundary -halo $halo',
      );
      buf.writeln(
        'add_pdn_connect -grid sram -layers '
        '{${sramPdk.sramPdnLayers.join(' ')}}',
      );
    }
    buf.writeln('pdngen');
    final pins = sramPdk == null
        ? const <String>[]
        : [...sramPdk.sramPowerPins, ...sramPdk.sramGroundPins];
    for (final line in _powerCheckTcl(pins, ring != null)) {
      buf.writeln(line);
    }
    buf.writeln();
  }

  /// Writes the VDD and VSS connections of the cell supply pins, of the pad
  /// supply pins in [ring] and of the SRAM supply pins of [sramPdk].
  static void _writeGlobalConnections(
    StringBuffer buf,
    StandardCellLibrary lib, {
    HarborCoreRing? ring,
    PdkProvider? sramPdk,
  }) {
    final power = {
      ...lib.powerPins,
      ...?ring?.padPowerPins,
      ...?sramPdk?.sramPowerPins,
    };
    final ground = {
      ...lib.groundPins,
      ...?ring?.padGroundPins,
      ...?sramPdk?.sramGroundPins,
    };
    for (final pin in power) {
      buf.writeln(
        'add_global_connection -net VDD -pin_pattern {^$pin\$} -power',
      );
    }
    for (final pin in ground) {
      buf.writeln(
        'add_global_connection -net VSS -pin_pattern {^$pin\$} -ground',
      );
    }
    buf.writeln('global_connect');
    buf.writeln();
  }

  /// Writes antenna repair around detailed routing.
  ///
  /// [withEnv] runs when [guardEnv] is set, [without] runs otherwise. With no
  /// guard, [without] runs. With [sramLegalize], a failed antenna repair
  /// legalizes with the SRAM displacement and routes again.
  static void _writeDetailedRoute(
    StringBuffer buf,
    StandardCellLibrary lib,
    String withEnv,
    String without, {
    String? guardEnv,
    bool sramLegalize = false,
  }) {
    final diode = lib.antennaCell;
    void recover(String indent) {
      buf.writeln('${indent}puts \$_err');
      buf.writeln('${indent}detailed_placement -max_displacement \$sram_disp');
      buf.writeln('${indent}global_route -allow_congestion');
    }

    if (diode != null) {
      buf.writeln('set _diode $diode');
      const first =
          'repair_antennas \$_diode -iterations 3 -ratio_margin 10 '
          '-allow_congestion';
      if (sramLegalize) {
        buf.writeln('if {[catch {$first} _err]} {');
        recover('    ');
        buf.writeln('}');
      } else {
        buf.writeln(first);
      }
    }
    void route() {
      if (guardEnv == null) {
        buf.writeln(without.trim());
        return;
      }
      buf.writeln('if {[info exists ::env($guardEnv)]} {');
      buf.writeln(withEnv);
      buf.writeln('} else {');
      buf.writeln(without);
      buf.writeln('}');
    }

    route();
    if (diode != null) {
      buf.writeln('for {set _i 0} {\$_i < 10 && [check_antennas]} {incr _i} {');
      const again =
          'repair_antennas \$_diode -ratio_margin 10 -allow_congestion';
      if (sramLegalize) {
        buf.writeln('    set _more 1');
        buf.writeln('    if {[catch {set _more [$again]} _err]} {');
        recover('        ');
        buf.writeln('    }');
        buf.writeln('    if {!\$_more} { break }');
      } else {
        buf.writeln('    if {![$again]} { break }');
      }
      route();
      buf.writeln('}');
      buf.writeln('check_antennas -verbose');
    }
  }

  /// Writes decap cell fill, then plain cell fill. Metal fill is left to asix.
  static void _writeFill(StringBuffer buf, StandardCellLibrary lib) {
    final cells = [...lib.decapCells, ...lib.fillCells];
    if (cells.isEmpty) return;
    buf.writeln('filler_placement {${cells.join(" ")}}');
    buf.writeln();
  }

  /// Generates an OpenROAD place-and-route TCL script for the top level.
  ///
  /// In hierarchical mode, reads pre-hardened macro LEF/LIB files
  /// and places them with halos. Routes only on upper metal layers
  /// to avoid DRC violations with macro-internal routing.
  ///
  /// [leafCells] are the hard cells of the netlist. The flow reads, places
  /// and powers the PDK SRAM macros among them.
  String generateOpenroadTcl({List<String> leafCells = const []}) {
    final lib = provider.standardCellLibrary;
    final plan = padPlan;
    final pads = plan == null ? null : padCells;
    final srams = _sramCells(leafCells);
    if (pads != null && isHierarchical) {
      throw ArgumentError(
        'A pad ring cannot have hardened macros: macro_placement would '
        'move the SRAM macros',
      );
    }
    if (srams.isNotEmpty && isHierarchical) {
      throw ArgumentError(
        'Hardened macros cannot have PDK SRAM macros: macro_placement would '
        'move the SRAM macros',
      );
    }
    if (srams.isNotEmpty && provider.sramPdnLayers.length != 2) {
      throw ArgumentError(
        '${provider.name} has no SRAM power grid layers for ${srams.first}',
      );
    }
    if (macroPins.isNotEmpty) {
      if (pads == null) {
        throw ArgumentError('Macro pins need a pad ring');
      }
      if (srams.isEmpty) {
        throw ArgumentError('Macro pins need SRAM macros in the netlist');
      }
    }
    final top = flowTop;
    final buf = StringBuffer();
    buf.writeln('# Auto-generated OpenROAD P&R for $top');
    buf.writeln('# PDK: ${provider.name}');
    buf.writeln('# Run by asix.mkTapeout (openroad -exit). All PDK paths and');
    buf.writeln('# floorplan knobs come from the env: LIB_FILE/TECH_LEF/');
    buf.writeln('# CELL_LEF_DIR/SYNTH_V/SDC_FILE/SITE_NAME/UTILIZATION/');
    buf.writeln(
      '# MACRO_HALO/PLACEMENT_DENSITY/DROUTE_END_ITER (+optional DIE_AREA,',
    );
    buf.writeln('# CORE_MARGIN_UM, LAYER_ADJ_*).');
    if (pads != null) {
      buf.writeln('# Pad ring: DIE_AREA, IO_DIR, IO_LIB_NAME, LIB_CORNER.');
    }
    if (srams.isNotEmpty) {
      buf.writeln(
        '# SRAM macros: SRAM_DIR, ${pads == null ? 'LIB_CORNER' : 'SRAM_LIB_NAME'}.',
      );
    }
    if (isHierarchical) {
      buf.writeln(
        '# Mode: hierarchical assembly '
        '(${macros.length} pre-hardened macros)',
      );
    }
    buf.writeln();

    if (pads != null) {
      _writePadRingReads(buf, srams);
    } else {
      if (srams.isNotEmpty) _writeSramEnvCheck(buf);
      // Read inputs (paths supplied by asix via env vars). The tech LEF is
      // read explicitly, then every other cell LEF is globbed from
      // CELL_LEF_DIR while skipping anything that looks like the tech LEF
      // (avoids a double read).
      buf.writeln('read_liberty \$::env(LIB_FILE)');
      buf.writeln(
        'if {[info exists ::env(TECH_LEF)] && \$::env(TECH_LEF) ne ""} {',
      );
      buf.writeln('    read_lef \$::env(TECH_LEF)');
      buf.writeln('}');
      _writeCellLefs(buf);
      for (final cell in srams) {
        buf.writeln('read_lef \$::env(SRAM_DIR)/lef/$cell.lef');
      }
      for (final cell in srams) {
        buf.writeln('read_liberty \$::env(SRAM_DIR)/lib/${_sramLiberty(cell)}');
      }
    }

    // Read macro LEF/LIB in hierarchical mode (asix copies these into the CWD)
    if (isHierarchical) {
      buf.writeln();
      buf.writeln('# Read hardened macro abstracts');
      for (final macro in macros) {
        buf.writeln('read_lef ${macro.moduleName}.lef');
        buf.writeln('read_liberty ${macro.moduleName}.lib');
      }
    }

    buf.writeln();
    buf.writeln('read_verilog \$::env(SYNTH_V)');
    buf.writeln('link_design $top');
    buf.writeln('read_sdc \$::env(SDC_FILE)');
    _writeDontUse(buf, lib);
    final rcLayer = lib.wireRcLayer;
    if (rcLayer != null) {
      buf.writeln('if {[info exists ::env(RC_TCL)]} {');
      buf.writeln('    source \$::env(RC_TCL)');
      buf.writeln('} else {');
      buf.writeln('    set_wire_rc -layer $rcLayer');
      buf.writeln('}');
    }
    buf.writeln();

    if (plan != null && pads != null) {
      _writePadRing(buf, lib, plan, pads.library, pads.ring);
      if (srams.isNotEmpty) _writeSramPlacement(buf, pads.ring);
    } else {
      _writeCoreFloorplan(buf);
      if (srams.isNotEmpty) _writeCoreSramPlacement(buf, srams);
    }
    // Routing layers need the tracks of the floorplan.
    if (lib.signalRoutingLayers != null && lib.clockRoutingLayers != null) {
      _writeRoutingLayers(buf, lib);
      buf.writeln();
    }

    // Macro placement with halos (halo width supplied by asix as MACRO_HALO)
    if (isHierarchical) {
      buf.writeln('# Macro placement with halos');
      for (final macro in macros) {
        buf.writeln(
          'set_macro_halo -halo_x \$::env(MACRO_HALO) '
          '-halo_y \$::env(MACRO_HALO) '
          '[get_cells -hierarchical -filter "ref_name == ${macro.moduleName}"]',
        );
      }
      buf.writeln('macro_placement');
      buf.writeln();
    }

    _writePower(
      buf,
      lib,
      macroCells: [for (final m in macros) m.moduleName],
      ring: pads?.ring,
      sramPdk: srams.isEmpty ? null : provider,
    );

    // Placement (density supplied by asix as PLACEMENT_DENSITY). With pin
    // layers, a first pass without the pins lets place_pins put each pin near
    // its cells. A pad ring has its I/O terminals placed already.
    if (pads != null) {
      buf.writeln(
        'global_placement -density \$::env(PLACEMENT_DENSITY) -skip_io',
      );
    } else {
      if (lib.pinHorizontalLayer != null && lib.pinVerticalLayer != null) {
        buf.writeln(
          'global_placement -density \$::env(PLACEMENT_DENSITY) -skip_io',
        );
        _writePlacePins(buf, lib);
      }
      buf.writeln('global_placement -density \$::env(PLACEMENT_DENSITY)');
    }
    buf.writeln('detailed_placement');
    buf.writeln('estimate_parasitics -placement');
    buf.writeln('repair_design');
    // The resizer does not see the SRAM halos.
    final legalize = srams.isEmpty
        ? 'detailed_placement'
        : r'detailed_placement -max_displacement $sram_disp';
    buf.writeln(legalize);
    buf.writeln();

    // CTS. The database before the legalization stays for a failed run.
    if (lib.clockBufferCells.isNotEmpty) {
      buf.writeln('estimate_parasitics -placement');
      buf.writeln(
        'clock_tree_synthesis -buf_list '
        '{${lib.clockBufferCells.join(" ")}}',
      );
      buf.writeln('set_propagated_clock [all_clocks]');
      buf.writeln('write_db ${top}_cts.odb');
      buf.writeln(legalize);
      buf.writeln();
    }
    buf.writeln('estimate_parasitics -placement');
    buf.writeln('repair_timing -setup');
    buf.writeln('repair_timing -hold');
    buf.writeln(legalize);
    buf.writeln();

    // Routing: skip lower metal layers in hierarchical mode
    if (isHierarchical && topRoutingMinLayer > 1) {
      buf.writeln(
        '# Skip Metal1-${topRoutingMinLayer - 1} '
        '(used internally by macros)',
      );
      buf.writeln(
        'set_global_routing_layer_adjustment '
        'Metal1-Metal${topRoutingMinLayer - 1} 1.0',
      );
    }
    buf.writeln('global_route -allow_congestion');
    _writeDetailedRoute(
      buf,
      lib,
      '    detailed_route -droute_end_iter \$::env(DROUTE_END_ITER) '
          '-output_drc $top.drc.rpt',
      '    detailed_route -output_drc $top.drc.rpt',
      guardEnv: 'DROUTE_END_ITER',
      sramLegalize: srams.isNotEmpty,
    );
    buf.writeln();

    _writeFill(buf, lib);
    buf.writeln('global_connect');

    // Outputs first, so a failed report keeps the layout
    buf.writeln('write_def ${top}_final.def');
    buf.writeln('write_verilog ${top}_final.v');
    buf.writeln('write_verilog -include_pwr_gnd ${top}_final_pwr.v');
    buf.writeln();
    _writeReports(buf, top, [
      'report_checks -path_delay min_max > timing.rpt',
      'report_checks -path_delay max -group_path_count 5 >> timing.rpt',
      'report_checks -path_delay min >> timing.rpt',
      'tee -append -file timing.rpt {report_wns}',
      'tee -append -file timing.rpt {report_tns}',
      if (srams.isNotEmpty) ..._sramReadPathReportTcl,
      'tee -file area.rpt {report_design_area}',
      'report_power > power.rpt',
    ]);

    return buf.toString();
  }

  /// Writes a `read_lef` of each cell LEF in `CELL_LEF_DIR` except the tech
  /// LEF.
  static void _writeCellLefs(StringBuffer buf) {
    buf.writeln(
      'foreach _lef [lsort [glob -nocomplain \$::env(CELL_LEF_DIR)/*.lef]] {',
    );
    buf.writeln(
      '    if {[string match *tech* [file tail \$_lef]]} { continue }',
    );
    buf.writeln('    read_lef \$_lef');
    buf.writeln('}');
  }

  /// Writes the env checks, the PDK pad configuration and the LEF and
  /// liberty reads of a pad ring flow.
  void _writePadRingReads(StringBuffer buf, List<String> srams) {
    for (final env in [
      'DIE_AREA',
      'IO_DIR',
      'IO_LIB_NAME',
      'TECH_LEF',
      'LIB_CORNER',
      if (srams.isNotEmpty) ...['SRAM_DIR', 'SRAM_LIB_NAME'],
    ]) {
      buf.writeln('if {![info exists ::env($env)]} {');
      buf.writeln('  puts stderr "The pad ring needs the $env env var"');
      buf.writeln('  exit 1');
      buf.writeln('}');
    }
    if (srams.isNotEmpty) _writeSramCorner(buf);
    buf.writeln();
    for (final line in const [
      '# The pad cell names, sites, fillers and I/O terminals come from the '
          'PDK pad configuration.',
      r'set io_pdk_dir [file dirname [file dirname $::env(IO_DIR)]]',
      r'set ::env(PDK) [file tail $io_pdk_dir]',
      r'set ::env(PDK_ROOT) [file dirname $io_pdk_dir]',
      r'set ::env(PAD_CELL_LIBRARY) $::env(IO_LIB_NAME)',
      r'source $io_pdk_dir/libs.tech/librelane/$::env(IO_LIB_NAME)/config.tcl',
      '',
      r'read_lef $::env(TECH_LEF)',
      r'dict for {site size} $::env(PAD_FAKE_SITES) {',
      r'  lassign [split $size ","] site_w site_h',
      r'  make_fake_io_site -name $site -width [string trim $site_w] '
          r'-height [string trim $site_h]',
      '}',
    ]) {
      buf.writeln(line);
    }
    _writeCellLefs(buf);
    for (final line in const [
      r'foreach _lef [lsort [glob $::env(IO_DIR)/lef/$::env(IO_LIB_NAME)__*.lef]] {',
      r'    read_lef $_lef',
      '}',
    ]) {
      buf.writeln(line);
    }
    final names = [for (final cell in srams) _sramLibCell(cell)];
    for (final name in names) {
      buf.writeln('read_lef \$::env(SRAM_DIR)/lef/$name.lef');
    }
    buf.writeln(r'read_liberty $::env(LIB_FILE)');
    for (final name in names) {
      buf.writeln('read_liberty \$::env(SRAM_DIR)/lib/${_sramLiberty(name)}');
    }
    buf.writeln(
      r'read_liberty $::env(IO_DIR)/lib/$::env(IO_LIB_NAME)__$::env(LIB_CORNER).lib',
    );
  }

  /// The PDK SRAM macro cells in [leafCells].
  List<String> _sramCells(List<String> leafCells) {
    final known = provider.sramMacroCells.toSet();
    return {
      for (final c in leafCells)
        if (known.contains(c)) c,
    }.toList()..sort();
  }

  /// [cell] with the SRAM library prefix as the `SRAM_LIB_NAME` env var.
  String _sramLibCell(String cell) {
    final libName = provider.sramLibName;
    if (libName == null) return cell;
    return '\$::env(SRAM_LIB_NAME)__${cell.substring(libName.length + 2)}';
  }

  /// The liberty file name of the SRAM macro [name] at the flow corner.
  String _sramLiberty(String name) => provider.sramLibertyFile(
    name,
    provider.sramLibCorners == null ? r'$::env(LIB_CORNER)' : r'$sram_corner',
  );

  /// Writes the env checks of the core flow SRAM macros and the SRAM corner.
  void _writeSramEnvCheck(StringBuffer buf) {
    for (final env in ['SRAM_DIR', 'LIB_CORNER']) {
      buf.writeln('if {![info exists ::env($env)]} {');
      buf.writeln('  puts stderr "The SRAM macros need the $env env var"');
      buf.writeln('  exit 1');
      buf.writeln('}');
    }
    _writeSramCorner(buf);
    buf.writeln();
  }

  /// Writes `sram_corner`, the SRAM liberty corner of `LIB_CORNER`. Writes
  /// nothing when the SRAM liberty files use the `LIB_CORNER` name.
  void _writeSramCorner(StringBuffer buf) {
    final corners = provider.sramLibCorners;
    if (corners == null) return;
    final pairs = [for (final e in corners.entries) '${e.key} ${e.value}'];
    buf.writeln('set sram_corners {${pairs.join(' ')}}');
    buf.writeln(r'if {![dict exists $sram_corners $::env(LIB_CORNER)]} {');
    buf.writeln(
      r'  puts stderr "The SRAM macros have no liberty for LIB_CORNER '
      r'$::env(LIB_CORNER)"',
    );
    buf.writeln('  exit 1');
    buf.writeln('}');
    buf.writeln(r'set sram_corner [dict get $sram_corners $::env(LIB_CORNER)]');
  }

  /// Writes the core flow SRAM placement and the row cuts at the macro halos.
  void _writeCoreSramPlacement(StringBuffer buf, List<String> srams) {
    buf.writeln(
      '# SRAM macros, in rows from the south-west corner of the core. '
      'sram_channel stays free between',
    );
    buf.writeln(
      '# two macros and between the core edge and a macro, for the signal '
      'pins on each side.',
    );
    buf.writeln('set block [ord::get_db_block]');
    buf.writeln(r'set dbu [$block getDbUnitsPerMicron]');
    buf.writeln(
      'set halo [expr {[info exists ::env(MACRO_HALO)] ? '
      '\$::env(MACRO_HALO) : ${_um(provider.sramHaloUm)}}]',
    );
    buf.writeln('set sram_channel ${_um(provider.sramChannelUm)}');
    _writeSramRowBloat(buf);
    buf.writeln('set sram_masters {${srams.join(' ')}}');
    for (final line in _coreSramPlaceTcl) {
      buf.writeln(line);
    }
    buf.writeln();
  }

  /// Writes `sram_row_bloat`, half the followpin width. pdngen grows each
  /// row by this value in y before it compares the row with a macro halo.
  /// Also writes `sram_row_min_width`, the [_rowMinWidthUm] of the cut.
  void _writeSramRowBloat(StringBuffer buf) {
    final lib = provider.standardCellLibrary;
    buf.writeln('set sram_row_bloat ${_um((lib.pdn?.railWidthUm ?? 0) / 2)}');
    buf.writeln('set sram_row_min_width ${_um(_rowMinWidthUm(lib))}');
  }

  /// The minimum width of a row piece that the row cut keeps.
  ///
  /// A piece narrower than one pitch and one width of the first stripe layer
  /// can have no stripe of a net over it. pdngen then adds a repair stripe
  /// for that piece, and the repair stripe can float.
  static double _rowMinWidthUm(StandardCellLibrary lib) {
    final stripes = lib.pdn?.stripes ?? const <HarborPdnStripe>[];
    if (stripes.isEmpty) return 0;
    final first = stripes.first;
    return ((first.pitchUm + first.widthUm) * 1000).round() / 1000;
  }

  /// Tcl that finds the SRAM macros and places them in rows in the core.
  static const _coreSramPlaceTcl = [
    'set srams {}',
    r'foreach inst [$block getInsts] {',
    r'  if { [[$inst getMaster] getName] in $sram_masters } {',
    r'    lappend srams [$inst getName]',
    '  }',
    '}',
    r'set srams [lsort $srams]',
    r'set core [$block getCoreArea]',
    r'set cx0 [expr [$core xMin] / double($dbu)]',
    r'set cy0 [expr [$core yMin] / double($dbu)]',
    r'set cx1 [expr [$core xMax] / double($dbu)]',
    r'set cy1 [expr [$core yMax] / double($dbu)]',
    r'set x [expr $cx0 + $sram_channel]',
    r'set y [expr $cy0 + $sram_channel]',
    'set row_h 0',
    r'foreach name $srams {',
    r'  set master [[$block findInst $name] getMaster]',
    r'  set w [expr [$master getWidth] / double($dbu)]',
    r'  set h [expr [$master getHeight] / double($dbu)]',
    r'  if { $x + $w + $sram_channel > $cx1 } {',
    r'    set x [expr $cx0 + $sram_channel]',
    r'    set y [expr $y + $row_h + $sram_channel]',
    '    set row_h 0',
    '  }',
    r'  if { $x + $w + $sram_channel > $cx1 || '
        r'$y + $h + $sram_channel > $cy1 } {',
    r'    puts stderr "The SRAM $name does not fit in the core"',
    '    exit 1',
    '  }',
    r'  place_macro -macro_name $name -location [list $x $y] -orientation R0',
    r'  set x [expr $x + $w + $sram_channel]',
    r'  set row_h [expr max($row_h, $h)]',
    '}',
    ..._sramHaloTcl,
  ];

  /// Writes the SRAM placement inside the pad ring and the row cuts at the
  /// macro halos.
  void _writeSramPlacement(StringBuffer buf, HarborCoreRing ring) {
    buf.writeln(
      '# SRAM macros. The signal pins are on the bottom side of the macro, '
      'so the pins of a north',
    );
    buf.writeln(
      '# macro face into the core. The antenna repair needs free sites below '
      'the pins: a south macro',
    );
    buf.writeln(
      '# sits above the core edge by sram_lift, and the area sram_lift below '
      'a north macro stays free.',
    );
    buf.writeln(
      'set halo [expr {[info exists ::env(MACRO_HALO)] ? '
      '\$::env(MACRO_HALO) : ${_um(provider.sramHaloUm)}}]',
    );
    buf.writeln('set sram_lift ${_um(ring.sramLiftUm)}');
    _writeSramRowBloat(buf);
    buf.writeln('set macro_channel ${_um(provider.sramChannelUm)}');
    final pins = [
      for (final p in macroPins)
        '{${p.inst} ${p.edge.name} {${p.offsetUm == null ? '' : _um(p.offsetUm!)}}}',
    ];
    buf.writeln('set sram_pins {${pins.join(' ')}}');
    for (final line in _sramPlaceTcl) {
      buf.writeln(line);
    }
    buf.writeln();
  }

  /// Tcl that finds and places the SRAM macros.
  static const _sramPlaceTcl = [
    'set srams {}',
    r'foreach inst [$block getInsts] {',
    r'  if { [string match $::env(SRAM_LIB_NAME)__* [[$inst getMaster] getName]] } {',
    r'    lappend srams [$inst getName]',
    '  }',
    '}',
    r'set srams [lsort $srams]',
    r'if { [llength $srams] == 0 } {',
    r'  puts stderr "The netlist has no SRAM of $::env(SRAM_LIB_NAME)"',
    '  exit 1',
    '}',
    'set sram_rects {}',
    '',
    '# Tries the SRAM at x on the edge. The result is "placed", "full" when '
        'the SRAM goes out of the',
    '# core, or the east side of the macro that is in the way.',
    'proc sram_try { name edge x } {',
    '  global block dbu halo sram_lift macro_channel cx0 cy0 cx1 cy1 '
        'sram_rects',
    r'  set master [[$block findInst $name] getMaster]',
    r'  set w [expr [$master getWidth] / double($dbu)]',
    r'  set h [expr [$master getHeight] / double($dbu)]',
    '  # y0 is the bottom of the macro and of the free area below its pins.',
    r'  if { $edge eq "south" } {',
    r'    set y [expr $cy0 + $halo + $sram_lift]',
    r'    set y0 $y',
    '  } else {',
    r'    set y [expr $cy1 - $halo - $h]',
    r'    set y0 [expr $y - $sram_lift]',
    '  }',
    r'  if { $x < $cx0 + $halo || $x + $w + $halo > $cx1 || '
        r'$y0 < $cy0 + $halo || $y + $h + $halo > $cy1 } {',
    '    return full',
    '  }',
    r'  foreach rect $sram_rects {',
    r'    lassign $rect rx0 ry0 rx1 ry1',
    r'    if { $x < $rx1 + $macro_channel && $x + $w + $macro_channel > $rx0 '
        r'&& $y0 < $ry1 + $macro_channel && $y + $h + $macro_channel > $ry0 } {',
    r'      return $rx1',
    '    }',
    '  }',
    r'  place_macro -macro_name $name -location [list $x $y] -orientation R0',
    r'  lappend sram_rects [list $x $y0 [expr $x + $w] [expr $y + $h]]',
    '  return placed',
    '}',
    '',
    '# Puts the SRAM on the first free location of the edge, from west to '
        'east.',
    'proc sram_pack { name edge } {',
    '  global cx0 halo macro_channel',
    r'  set x [expr $cx0 + $halo]',
    '  while 1 {',
    r'    set result [sram_try $name $edge $x]',
    r'    if { $result eq "placed" || $result eq "full" } { return $result }',
    r'    set x [expr $result + $macro_channel]',
    '  }',
    '}',
    '',
    r'foreach pin $sram_pins {',
    r'  lassign $pin name edge offset',
    r'  if { $name ni $srams } {',
    r'    puts stderr "The pinned SRAM $name is not in the netlist"',
    '    exit 1',
    '  }',
    r'  if { $offset eq "" } {',
    r'    set result [sram_pack $name $edge]',
    '  } else {',
    r'    set result [sram_try $name $edge [expr $cx0 + $offset]]',
    '  }',
    r'  if { $result eq "full" } {',
    r'    puts stderr "The SRAM $name does not fit in the core"',
    '    exit 1',
    '  }',
    r'  if { $result ne "placed" } {',
    r'    puts stderr "The SRAM $name overlaps another SRAM"',
    '    exit 1',
    '  }',
    '}',
    r'foreach name $srams {',
    r'  if { [lsearch -index 0 $sram_pins $name] >= 0 } { continue }',
    r'  if { [sram_pack $name south] ne "placed" && '
        r'[sram_pack $name north] ne "placed" } {',
    r'    puts stderr "The SRAM $name does not fit in the core"',
    '    exit 1',
    '  }',
    '}',
    ..._sramHaloTcl,
  ];

  /// Tcl that puts a hard halo on each placed SRAM, cuts the rows at the
  /// halos and sets `sram_disp`, the detailed placement window.
  ///
  /// CTS and the placers keep cells out of a hard halo, so no cell goes into
  /// a channel that is only halo. A cell that the resizer puts in such a
  /// channel can move across the full SRAM area, so the window is the larger
  /// side of that area, and never less than the default of 500 sites and
  /// 100 rows.
  static const _sramHaloTcl = [
    r'set halo_dbu [expr {round($halo * $dbu)}]',
    '# The row cut uses the hard halo and not its halo options. The y halo '
        'adds sram_row_bloat, so',
    '# no row that the PDN check grows goes into a halo.',
    r'set halo_y_dbu [expr {round(($halo + $sram_row_bloat) * $dbu)}]',
    'set sram_xs {}',
    'set sram_ys {}',
    r'foreach name $srams {',
    r'  set inst [$block findInst $name]',
    r'  $inst setHalo $halo_dbu $halo_y_dbu $halo_dbu $halo_y_dbu 0',
    r'  set box [$inst getBBox]',
    r'  lappend sram_xs [$box xMin] [$box xMax]',
    r'  lappend sram_ys [$box yMin] [$box yMax]',
    '}',
    r'cut_rows -halo_width_x $halo -halo_width_y $halo '
        r'-row_min_width $sram_row_min_width',
    r'set sram_span [expr {int(ceil(max('
        r'[tcl::mathfunc::max {*}$sram_xs] - [tcl::mathfunc::min {*}$sram_xs], '
        r'[tcl::mathfunc::max {*}$sram_ys] - [tcl::mathfunc::min {*}$sram_ys]) '
        r'/ double($dbu) + 2 * $halo))}]',
    r'set row_site [[lindex [$block getRows] 0] getSite]',
    'set sram_disp [list '
        r'[expr {max($sram_span, int(ceil(500 * [$row_site getWidth] / double($dbu))))}] '
        r'[expr {max($sram_span, int(ceil(100 * [$row_site getHeight] / double($dbu))))}]]',
  ];

  /// Tcl that appends the paths through the SRAM output pins to the timing
  /// report.
  static const _sramReadPathReportTcl = [
    r'set sram_outs {}',
    r'foreach name $srams {',
    r'  foreach pin [get_pins -quiet -of_objects [get_cells $name] '
        r'-filter "direction == output"] {',
    r'    lappend sram_outs $pin',
    '  }',
    '}',
    r'if { [llength $sram_outs] == 0 } {',
    r'  error "No SRAM output pin found for the timing report"',
    '}',
    r'report_checks -path_delay max -through $sram_outs '
        r'-group_path_count 5 >> timing.rpt',
  ];

  /// Tcl that stops the flow when an SRAM supply pin in [pins] has no net or
  /// the power grid of VDD or VSS does not connect. Without pins, only the
  /// power grid is checked.
  static List<String> _powerCheckTcl(List<String> pins, bool padRing) => [
    if (pins.isNotEmpty) ...[
      r'foreach name $srams {',
      '  foreach pin {${pins.join(' ')}} {',
      r'    set iterm [[$block findInst $name] findITerm $pin]',
      r'    if { $iterm eq "NULL" || [$iterm getNet] eq "NULL" } {',
      r'      puts stderr "The SRAM pin $name/$pin has no net"',
      '      exit 1',
      '    }',
      '  }',
      '}',
    ],
    '# The ${padRing ? 'pad ring' : 'core'} nets have no terminals. Cells '
        'that are not fixed yet are not checked.',
    'foreach net {VDD VSS} {',
    r'  set pg_report pdn_$net.rpt',
    r'  file delete -force $pg_report',
    r'  if { [catch {check_power_grid -net $net -floorplanning '
        r'-dont_require_terminals -error_file $pg_report} err] } {',
    if (pins.isNotEmpty) ...[
      '    set floating {}',
      r'    if { [file exists $pg_report] } {',
      r'      set fh [open $pg_report]',
      r'      set floating [regexp -all -inline {inst:\S+} [read $fh]]',
      r'      close $fh',
      '    }',
      r'    foreach name $srams {',
      r'      if { "inst:$name" in $floating } {',
      r'        puts stderr "The SRAM $name is not connected to the $net power grid"',
      '        exit 1',
      '      }',
      '    }',
    ],
    r'    puts stderr "The $net power grid is not connected: $err"',
    '    exit 1',
    '  }',
    '}',
  ];

  /// Tcl of the corner size.
  static const _padCornerTcl = [
    '',
    r'set corner_site [pad::find_site $::env(PAD_CORNER_SITE_NAME)]',
    r'set corner_w [expr double([$corner_site getWidth]) / $dbu]',
    r'set corner_h [expr double([$corner_site getHeight]) / $dbu]',
  ];

  /// Tcl of the pad slots on a fab slot. Each pad opening center goes on its
  /// slot position. The I/O rows of `make_io_sites` keep cell x = 0 at the
  /// low edge along each side, so the opening is the same distance from the
  /// low edge on every side.
  static const _padSlotsFabTcl = [
    '',
    '# The result is a list of pad name, start and width along the side.',
    'proc pad_slots { side } {',
    '  global pads centers pad_opening block dbu dx0 dy0 dx1 dy1 corner_w '
        'corner_h',
    r'  set horizontal [expr {$side eq "south" || $side eq "north"}]',
    r'  set end [expr {$horizontal ? $dx0 + $corner_w : $dy0 + $corner_h}]',
    r'  set hi [expr {$horizontal ? $dx1 - $corner_w : $dy1 - $corner_h}]',
    '  set slots {}',
    r'  foreach name $pads($side) center $centers($side) {',
    r'    set w [expr [[[$block findInst $name] getMaster] getWidth] / '
        r'double($dbu)]',
    r'    set pos [expr $center - $pad_opening]',
    r'    if { $pos < $end - 0.001 || $pos + $w > $hi + 0.001 } {',
    r'      puts stderr "The pad $name at $center on the $side side overlaps '
        r'a pad or a corner"',
    '      exit 1',
    '    }',
    r'    lappend slots [list $name $pos $w]',
    r'    set end [expr $pos + $w]',
    '  }',
    r'  return $slots',
    '}',
  ];

  /// Tcl that checks the orientation of each I/O row.
  static const _padRowCheckTcl = [
    'foreach side {south east north west} {',
    '  set row ""',
    r'  foreach r [$block getRows] {',
    r'    if { [$r getName] eq "IO_[string toupper $side]" } { set row $r }',
    '  }',
    r'  if { $row eq "" } {',
    r'    puts stderr "make_io_sites made no IO_[string toupper $side] row"',
    '    exit 1',
    '  }',
    r'  if { [$row getOrient] ne $pad_orient($side) } {',
    r'    puts stderr "The IO_[string toupper $side] row has orientation '
        r'[$row getOrient], the pad openings need $pad_orient($side)"',
    '    exit 1',
    '  }',
    '}',
  ];

  /// Tcl that checks the pad openings after the pads are placed.
  static const _padPlacedCheckTcl = [
    'foreach side {south east north west} {',
    r'  set horizontal [expr {$side eq "south" || $side eq "north"}]',
    r'  foreach name $pads($side) center $centers($side) {',
    r'    set inst [$block findInst $name]',
    r'    set box [$inst getBBox]',
    r'    set lo [expr {($horizontal ? [$box xMin] : [$box yMin]) / '
        r'double($dbu)}]',
    r'    if { [$inst getOrient] ne $pad_orient($side) } {',
    r'      puts stderr "The pad $name has orientation [$inst getOrient], the '
        r'pad opening needs $pad_orient($side)"',
    '      exit 1',
    '    }',
    r'    set got [expr $lo + $pad_opening]',
    r'    if { abs($got - $center) > 0.001 } {',
    r'      puts stderr "The pad opening of $name is at $got, slot position '
        r'$center"',
    '      exit 1',
    '    }',
    '  }',
    '}',
  ];

  /// Tcl of the evenly spread pad slots.
  static const _padSlotsEvenTcl = [
    '',
    '# Each side centers its pads. The gap between two pads is a whole number '
        'of micrometers.',
    '# Filler cells close the gaps.',
    '# The result is a list of pad name, start and width along the side.',
    'proc pad_slots { side } {',
    '  global pads block dbu dx0 dy0 dx1 dy1 corner_w corner_h',
    r'  set horizontal [expr {$side eq "south" || $side eq "north"}]',
    r'  set side_len [expr {$horizontal ? ($dx1 - $dx0) - 2 * $corner_w : '
        r'($dy1 - $dy0) - 2 * $corner_h}]',
    '  set pad_sum 0.0',
    r'  foreach name $pads($side) {',
    r'    set pad_sum [expr $pad_sum + [[[$block findInst $name] getMaster] '
        r'getWidth] / double($dbu)]',
    '  }',
    r'  if { $pad_sum > $side_len } {',
    r'    puts stderr "The pads of the $side side are wider than the side"',
    '    exit 1',
    '  }',
    r'  set free [expr $side_len - $pad_sum]',
    r'  set gap [expr floor($free / ([llength $pads($side)] + 1))]',
    r'  set start [expr ($free - $gap * ([llength $pads($side)] - 1)) / 2]',
    r'  set origin [expr {$horizontal ? $dx0 : $dy0}]',
    r'  set pos [expr $origin + $start + [expr {$horizontal ? $corner_w : '
        r'$corner_h}]]',
    '  set slots {}',
    r'  foreach name $pads($side) {',
    r'    set w [expr [[[$block findInst $name] getMaster] getWidth] / '
        r'double($dbu)]',
    r'    lappend slots [list $name $pos $w]',
    r'    set pos [expr $pos + $gap + $w]',
    '  }',
    r'  return $slots',
    '}',
  ];

  /// Tcl of the core area inside the pad ring.
  static const _padCoreAreaTcl = [
    '',
    '# The core starts at the inner edge of the pad ring. The PDN ring sits '
        'between the pad cells and',
    '# the core, so the straps from the power pads to the ring stay short.',
    r'set ring_extent [expr $ring_offset + 2 * $ring_width + $ring_space]',
    r'set cx0 [expr int(ceil($dx0 + $corner_w + $ring_extent + $pad_clearance))]',
    r'set cy0 [expr int(ceil($dy0 + $corner_h + $ring_extent + $pad_clearance))]',
    r'set cx1 [expr int(floor($dx1 - $corner_w - $ring_extent - $pad_clearance))]',
    r'set cy1 [expr int(floor($dy1 - $corner_h - $ring_extent - $pad_clearance))]',
    r'if { $cx0 >= $cx1 || $cy0 >= $cy1 } {',
    '  puts stderr "The core does not fit inside the pad ring"',
    '  exit 1',
    '}',
    '',
    'foreach side {south east north west} {',
    r'  foreach slot [pad_slots $side] {',
    r'    lassign $slot name pos w',
    r'    if { [[[$block findInst $name] getMaster] getName] ni $power_masters } '
        'continue',
    r'    if { $side eq "south" || $side eq "north" } {',
    r'      lassign [list $cx0 $cx1] lo hi',
    '    } else {',
    r'      lassign [list $cy0 $cy1] lo hi',
    '    }',
    r'    if { $pos < $lo - $ring_extent || $pos + $w > $hi + $ring_extent } {',
    r'      puts stderr "The power ring does not span the pad $name"',
    '      exit 1',
    '    }',
    '  }',
    '}',
    '',
    r'initialize_floorplan \',
    r'  -die_area $::env(DIE_AREA) \',
    r'  -core_area [list $cx0 $cy0 $cx1 $cy1] \',
    r'  -site $::env(SITE_NAME)',
    'make_tracks',
  ];

  /// Tcl of the I/O rows.
  static const _padSitesTcl = [
    '# Pad ring. The PnR die edge is the outer edge of the pad cells, so the '
        'sites have no offset.',
    'make_io_sites \\',
    r'  -horizontal_site $::env(PAD_SITE_NAME) \',
    r'  -vertical_site $::env(PAD_SITE_NAME) \',
    r'  -corner_site $::env(PAD_CORNER_SITE_NAME) \',
    '  -offset 0',
  ];

  /// Tcl that places the pads, corners, fillers and I/O terminals.
  static const _padPlaceTcl = [
    '',
    'foreach side {south east north west} {',
    r'  foreach slot [pad_slots $side] {',
    r'    lassign $slot name pos w',
    r'    set master [[[$block findInst $name] getMaster] getName]',
    r'    place_pad -row IO_[string toupper $side] -location $pos $name '
        r'-master $master',
    '  }',
    '}',
  ];

  /// Tcl of the corners, fillers and I/O terminals.
  static const _padFinishTcl = [
    r'place_corners $::env(PAD_CORNER)',
    'foreach side {north south west east} {',
    r'  place_io_fill -row IO_[string toupper $side] {*}$::env(PAD_FILLERS)',
    '}',
    'connect_by_abutment',
    'foreach side {south east north west} {',
    r'  foreach name $pads($side) {',
    r'    if { $name in $spare_pads } continue',
    r'    set master [[[$block findInst $name] getMaster] getName]',
    r'    foreach master_pin $::env(PAD_PLACE_IO_TERMINALS) {',
    r'      lassign [split $master_pin /] terminal_master terminal_pin',
    r'      if { $master eq $terminal_master } {',
    r'        place_io_terminals $name/$terminal_pin',
    '        break',
    '      }',
    '    }',
    '  }',
    '}',
    'remove_io_rows',
  ];

  /// Writes the pad ring floorplan: the pad slots on `DIE_AREA`, the core
  /// inside the ring, the supply connections and the placed pads.
  static void _writePadRing(
    StringBuffer buf,
    StandardCellLibrary lib,
    HarborPadPlan plan,
    HarborPadLibrary library,
    HarborCoreRing ring,
  ) {
    final powerMasters = {
      for (final k in const [
        HarborPadKind.ioPower,
        HarborPadKind.ioGround,
        HarborPadKind.corePower,
        HarborPadKind.coreGround,
      ])
        library.cellName(k),
    };
    buf.writeln(r'lassign $::env(DIE_AREA) dx0 dy0 dx1 dy1');
    buf.writeln();
    buf.writeln('# The PDN ring and the pad ring set the size of the core.');
    buf.writeln('set ring_offset ${_um(ring.offsetUm)}');
    buf.writeln('set ring_width ${_um(ring.widthUm)}');
    buf.writeln('set ring_space ${_um(ring.spaceUm)}');
    buf.writeln('set pad_clearance ${_um(ring.padClearanceUm)}');
    buf.writeln('set power_masters {${powerMasters.join(' ')}}');
    buf.writeln();
    buf.writeln('set block [ord::get_db_block]');
    buf.writeln(r'set dbu [$block getDbUnitsPerMicron]');
    buf.writeln();
    for (final e in HarborPadPlan.sideOrder) {
      final insts = [for (final p in plan.side(e)) p.inst].join(' ');
      buf.writeln('set pads(${e.name}) {$insts}');
    }
    final spares = [
      for (final p in plan.all)
        if (p.kind == HarborPadKind.spare) p.inst,
    ];
    buf.writeln('set spare_pads {${spares.join(' ')}}');
    final slot = plan.slot;
    if (slot != null) _writeFabSlot(buf, plan, slot, library);
    for (final line in [
      ..._padCornerTcl,
      ...(slot == null ? _padSlotsEvenTcl : _padSlotsFabTcl),
      ..._padCoreAreaTcl,
    ]) {
      buf.writeln(line);
    }
    _writeLayerAdjustments(buf);
    buf.writeln();
    buf.writeln(
      '# The pad cells tie the I/O and core supplies together. '
      'Both pin names join the same nets.',
    );
    _writeGlobalConnections(buf, lib, ring: ring);
    for (final line in [
      ..._padSitesTcl,
      if (slot != null) ..._padRowCheckTcl,
      ..._padPlaceTcl,
      if (slot != null) ..._padPlacedCheckTcl,
      ..._padFinishTcl,
    ]) {
      buf.writeln(line);
    }
    buf.writeln();
  }

  /// Orientation of the I/O row on each side after `make_io_sites`.
  static const _padRowOrient = {
    HarborIoPadEdge.south: 'R0',
    HarborIoPadEdge.east: 'R90',
    HarborIoPadEdge.north: 'MX',
    HarborIoPadEdge.west: 'MXR90',
  };

  /// Writes the slot positions of each pad and the check of `DIE_AREA`
  /// against [slot].
  static void _writeFabSlot(
    StringBuffer buf,
    HarborPadPlan plan,
    HarborFabSlot slot,
    HarborPadLibrary library,
  ) {
    final offset = library.openingOffsetUm;
    final edge = library.openingEdgeUm;
    if (offset == null || edge == null) {
      throw ArgumentError(
        '${library.libName} has no pad opening position for slot ${slot.name}',
      );
    }
    final margin = slot.openingInsetUm - edge;
    buf.writeln();
    buf.writeln(
      '# The pad openings must be on the pad mask of slot ${slot.name}. '
      'The die is the slot',
    );
    buf.writeln('# less the seal ring margin, in slot coordinates.');
    buf.writeln('set slot_margin ${_um(margin)}');
    buf.writeln(
      r'if { abs($dx0 - $slot_margin) > 0.001 || '
      r'abs($dy0 - $slot_margin) > 0.001 || '
      'abs(\$dx1 - ${_um(slot.widthUm - margin)}) > 0.001 || '
      'abs(\$dy1 - ${_um(slot.heightUm - margin)}) > 0.001 } {',
    );
    buf.writeln('  puts stderr "DIE_AREA does not match slot ${slot.name}"');
    buf.writeln('  exit 1');
    buf.writeln('}');
    buf.writeln('set pad_opening ${_um(offset)}');
    for (final e in HarborPadPlan.sideOrder) {
      buf.writeln('set pad_orient(${e.name}) ${_padRowOrient[e]}');
    }
    for (final e in HarborPadPlan.sideOrder) {
      final centers = slot.centers[e]!;
      if (plan.side(e).length != centers.length) {
        throw ArgumentError(
          'The pad plan has ${plan.side(e).length} pads on the ${e.name} '
          'side, slot ${slot.name} has ${centers.length}',
        );
      }
      buf.writeln('set centers(${e.name}) {${centers.map(_um).join(' ')}}');
    }
  }

  /// Writes the core-only floorplan.
  void _writeCoreFloorplan(StringBuffer buf) {
    // Floorplan: a fixed DIE_AREA (fab-slot tapeouts) takes precedence over a
    // utilization-driven auto floorplan.
    buf.writeln('if {[info exists ::env(CORE_MARGIN_UM)]} {');
    buf.writeln('    set _m \$::env(CORE_MARGIN_UM)');
    if (dieMarginUm != null) {
      buf.writeln('} else {');
      buf.writeln('    set _m ${_um(dieMarginUm!)}');
    }
    buf.writeln('}');
    buf.writeln('if {[info exists ::env(DIE_AREA)]} {');
    buf.writeln('    lassign \$::env(DIE_AREA) _dx0 _dy0 _dx1 _dy1');
    buf.writeln('    if {[info exists _m]} {');
    buf.writeln('        set _cx0 [expr {\$_dx0 + \$_m}]');
    buf.writeln('        set _cy0 [expr {\$_dy0 + \$_m}]');
    buf.writeln('        set _cx1 [expr {\$_dx1 - \$_m}]');
    buf.writeln('        set _cy1 [expr {\$_dy1 - \$_m}]');
    buf.writeln('    } else {');
    for (final line in _autoCoreTcl) {
      buf.writeln('        $line');
    }
    buf.writeln('    }');
    buf.writeln('    initialize_floorplan \\');
    buf.writeln('        -die_area "\$_dx0 \$_dy0 \$_dx1 \$_dy1" \\');
    buf.writeln('        -core_area "\$_cx0 \$_cy0 \$_cx1 \$_cy1" \\');
    buf.writeln('        -site \$::env(SITE_NAME)');
    buf.writeln('} else {');
    buf.writeln(
      '    if {![info exists _m]} { set _m ${_um(defaultCoreSpaceUm)} }',
    );
    for (final line in _utilizationCheckTcl) {
      buf.writeln('    $line');
    }
    buf.writeln('    initialize_floorplan \\');
    buf.writeln(
      '        -utilization [expr {\$::env(UTILIZATION) * 100.0}] \\',
    );
    buf.writeln('        -core_space \$_m \\');
    buf.writeln('        -site \$::env(SITE_NAME)');
    buf.writeln('}');
    buf.writeln('make_tracks');
    _writeLayerAdjustments(buf);
    buf.writeln();
  }
}

/// Supported FPGA vendors / toolchains.
/// The nextpnr placer for the openXC7 flow.
enum HarborPlacer {
  heap('heap'),
  sa('sa'),

  /// Only nextpnr-himbaechel has this placer.
  static_('static');

  const HarborPlacer(this.nextpnrName);

  /// The value of the nextpnr `--placer` option.
  final String nextpnrName;
}

enum HarborFpgaVendor {
  /// Lattice iCE40: Yosys + nextpnr-ice40
  ice40,

  /// Lattice ECP5: Yosys + nextpnr-ecp5
  ecp5,

  /// Xilinx Vivado (proprietary)
  vivado,

  /// Xilinx openXC7 (open-source)
  openXc7,

  /// Intel Cyclone IV E: Yosys + nextpnr-himbaechel + strata
  cyclone4,
}

/// Verilator simulation target.
///
/// Verilator cannot simulate vendor IP, so this is not an FPGA vendor and not a
/// variant of one: under this target the SoC instantiates NO vendor primitives
/// at all. No PLL, no SERDES, no BSCAN, no PDK memory macro. Clock domains
/// become top-level input ports driven by the generated C++ harness at their
/// configured frequency, so clock-crossing logic is still exercised rather than
/// collapsed onto one clock.
///
/// The emitted Silicon IP Package builds a simulator with `make` the same way
/// an FPGA package builds a bitstream, and keeps the same `.dts`/`.svd`, so the
/// same software images boot against it.
class HarborSimTarget extends HarborDeviceTarget {
  @override
  String get name => 'verilator';

  /// Top-level module name for the Verilated design.
  final String topCell;

  /// Frequency in Hz of the primary input clock. Every other domain is derived
  /// from its own [HarborClockConfig] frequency by the harness clock wheel.
  final int frequency;

  /// Emit FST waveform tracing support. Tracing costs a large constant factor
  /// in run time, so it is opt-in and also gated behind a `--trace` flag in the
  /// generated harness.
  final bool trace;

  /// Verilator's `--trace-depth`. Ignored when [trace] is false.
  final int traceDepth;

  /// Serve the RISC-V debug module over OpenOCD's `remote_bitbang` protocol on
  /// this TCP port. Only takes effect when the SoC has a [HarborJtagDebug]
  /// master; see [generateOpenocdConfig].
  ///
  /// Defaults to [JtagRemote.defaultPort], so the Verilator server and the
  /// ROHD-side [JtagRemote] answer on the same port and one openocd.cfg works
  /// against either simulator.
  final int jtagPort;

  /// Extra Verilator warnings to suppress, on top of the defaults that ROHD
  /// output reliably trips.
  final List<String> extraWarningsOff;

  /// Optimisation level passed to Verilator (`-O3` by default) and to the
  /// generated C++.
  final int optLevel;

  /// Number of runtime threads for the Verilated model (`--threads N`).
  ///
  /// This is the SIM-time thread count, not the build parallelism (which is the
  /// `-j` flag). A value of 1 keeps the single-threaded model, which Verilator
  /// runs with no synchronisation overhead. A value above 1 partitions the
  /// model across that many host threads: useful for a large SoC where a boot
  /// is billions of cycles, but a small design can go slower because the
  /// partition sync costs more than it saves. Clamped to at least 1.
  final int threads;

  const HarborSimTarget({
    this.topCell = 'harbor_soc',
    this.frequency = 100000000,
    this.trace = false,
    this.traceDepth = 99,
    this.jtagPort = JtagRemote.defaultPort,
    this.extraWarningsOff = const [],
    this.optLevel = 3,
    this.threads = 1,
  });

  /// Warnings ROHD-emitted SystemVerilog actually trips, measured by linting a
  /// full SoC (core + fabric + DDR + SDIO) with NO suppressions:
  ///
  /// - `WIDTHEXPAND` (82 hits) and `CASEINCOMPLETE` (21) come from ROHD's
  ///   explicit sizing and its `Case` lowering, not from design bugs.
  /// - `UNOPTFLAT` does not appear in a lint run because it is a `--cc`
  ///   scheduling diagnostic that lint does not analyse. It is kept for the
  ///   combinational ack paths through the bus fabric, and is the one entry
  ///   here still worth re-testing on a full `--cc` build.
  ///
  /// `WIDTHTRUNC`, `UNUSEDSIGNAL`, `UNDRIVEN` and `MULTIDRIVEN` were suppressed
  /// on my guess and never fired once measured, so they are gone: a suppression
  /// nothing needs only hides the day one of them means something.
  static const defaultWarningsOff = [
    'UNOPTFLAT',
    'WIDTHEXPAND',
    'CASEINCOMPLETE',
  ];

  List<String> get warningsOff => [...defaultWarningsOff, ...extraWarningsOff];
}

/// Emission for [HarborSimTarget]: the Verilator build of a Silicon IP Package.
extension HarborSimTargetEmit on HarborSimTarget {
  /// Verilator invocation. Mirrors [HarborFpgaTarget.generateMakefile]: `make`
  /// in the package directory produces the artifact, here a simulator binary
  /// rather than a bitstream.
  String generateMakefile(
    String topName, {
    List<HarborSimModel> models = const [],
  }) {
    final buf = StringBuffer();
    buf.writeln('# Auto-generated Makefile for the Verilator simulation build');
    buf.writeln('TOP = $topCell');
    buf.writeln('SIM = V\$(TOP)');
    buf.writeln('VERILATOR ?= verilator');
    buf.writeln();
    buf.writeln('WARNINGS = ${warningsOff.map((w) => '-Wno-$w').join(' ')}');
    buf.writeln('VFLAGS = --cc --exe --build -j 0 -O$optLevel \\');
    buf.writeln('         --top-module \$(TOP) -f filelist.f \$(WARNINGS) \\');
    buf.writeln('         -CFLAGS "-O$optLevel -std=c++17"');
    // Build flags the host-side models asked for (a graphics backend, a codec).
    // Deduplicated so two instances of one model do not double their flags.
    final cflags = {for (final m in models) ...m.cflags};
    final ldflags = {for (final m in models) ...m.ldflags};
    final packages = {for (final m in models) ...m.pkgConfig};
    if (packages.isNotEmpty) {
      buf.writeln();
      buf.writeln(
        '# Host libraries the simulation models need. Resolved here,',
      );
      buf.writeln('# at build time, so this package carries no host paths.');
      for (final pkg in packages) {
        final variable = pkg.toUpperCase().replaceAll(
          RegExp(r'[^A-Z0-9]'),
          '_',
        );
        buf.writeln(
          '${variable}_CFLAGS := \$(shell pkg-config --cflags $pkg '
          '2>/dev/null)',
        );
        buf.writeln(
          '${variable}_LIBS := \$(shell pkg-config --libs $pkg 2>/dev/null)',
        );
        // An unfound package otherwise expands to empty flags, and the build
        // fails much later with an error that names something else entirely.
        buf.writeln('ifeq (\$(strip \$(${variable}_LIBS)),)');
        buf.writeln(
          '\$(error pkg-config cannot find "$pkg", which a simulation model '
          'needs. Install it, or set PKG_CONFIG_PATH.)',
        );
        buf.writeln('endif');
        buf.writeln('VFLAGS += -CFLAGS "\$(${variable}_CFLAGS)"');
        buf.writeln('VFLAGS += -LDFLAGS "\$(${variable}_LIBS)"');
      }
      buf.writeln();
    }
    if (cflags.isNotEmpty) {
      buf.writeln('VFLAGS += -CFLAGS "${cflags.join(' ')}"');
    }
    if (ldflags.isNotEmpty) {
      buf.writeln('VFLAGS += -LDFLAGS "${ldflags.join(' ')}"');
    }
    final simThreads = threads < 1 ? 1 : threads;
    if (simThreads > 1) {
      // Runtime multi-threading of the Verilated model. This is not the build
      // `-j`; it partitions the simulation across host threads at run time.
      buf.writeln('VFLAGS += --threads $simThreads');
      if (trace) {
        // A threaded model needs a threaded trace writer, or the FST dump
        // serialises the whole model back onto one thread.
        buf.writeln('VFLAGS += --trace-threads $simThreads');
      }
    }
    if (trace) {
      buf.writeln('VFLAGS += --trace-fst --trace-depth $traceDepth');
    }
    buf.writeln();
    buf.writeln('.PHONY: all run clean');
    buf.writeln();
    buf.writeln('all: obj_dir/\$(SIM)');
    buf.writeln();
    buf.writeln(
      'obj_dir/\$(SIM): filelist.f sim/main.cpp \$(wildcard rtl/*.sv)',
    );
    buf.writeln('\t\$(VERILATOR) \$(VFLAGS) sim/main.cpp');
    buf.writeln();
    buf.writeln('run: obj_dir/\$(SIM)');
    buf.writeln('\t./obj_dir/\$(SIM) \$(SIM_ARGS)');
    buf.writeln();
    buf.writeln('clean:');
    buf.writeln('\trm -rf obj_dir');
    return buf.toString();
  }

  /// OpenOCD configuration for the simulated debug module.
  ///
  /// Unlike the FPGA targets there is no config-JTAG TAP and no BSCAN tunnel:
  /// the debug module sits directly on top-level TCK/TMS/TDI/TDO, which the
  /// harness serves over OpenOCD's `remote_bitbang` protocol. So no
  /// `innerIrWidth` and no tunnel stanza.
  String generateOpenocdConfig({int? dmIdcode, String targetName = 'cpu'}) {
    final buf = StringBuffer();
    buf.writeln('# Auto-generated by Harbor. OpenOCD against the Verilator');
    buf.writeln('# simulation over remote_bitbang. Start the simulator first,');
    buf.writeln('# then: openocd -f openocd.cfg');
    buf.writeln();
    buf.writeln('adapter driver remote_bitbang');
    buf.writeln('remote_bitbang host localhost');
    buf.writeln('remote_bitbang port $jtagPort');
    buf.writeln();
    // No real adapter, so the speed setting is advisory only.
    buf.writeln('transport select jtag');
    buf.writeln();
    if (dmIdcode != null) {
      final id = '0x${dmIdcode.toRadixString(16).padLeft(8, '0')}';
      buf.writeln('jtag newtap $targetName tap -irlen 5 -expected-id $id');
    } else {
      buf.writeln('jtag newtap $targetName tap -irlen 5');
    }
    buf.writeln(
      'target create $targetName.0 riscv -chain-position $targetName.tap',
    );
    buf.writeln('init');
    buf.writeln('halt');
    return buf.toString();
  }
}

/// C++ harness emission for [HarborSimTarget].
extension HarborSimTargetHarness on HarborSimTarget {
  /// The Verilated testbench.
  ///
  /// [clockPorts] maps each derived clock's top-level port name to its
  /// frequency in Hz. The primary input clock is added at [frequency].
  /// [halfPeriodsPs] sets the half period of the ports of a related group,
  /// see [harborRelatedHalfPeriodsPs]. These ports rise together at time 0.
  /// Each clock keeps its own next-edge time, so domains genuinely run at
  /// different rates and the crossings are exercised.
  String generateMain({
    required String topCell,
    required Map<String, int> clockPorts,
    Map<String, int> halfPeriodsPs = const {},
    List<HarborSimModel> models = const [],
    bool hasJtag = false,
    String resetPort = 'reset',
    String primaryClockPort = 'clk',
    String jtagTckPort = 'jtag_tck',
    String jtagTmsPort = 'jtag_tms',
    String jtagTdiPort = 'jtag_tdi',
    String jtagTdoPort = 'jtag_tdo',
    String jtagTrstPort = 'jtag_trst',
  }) {
    final all = <String, int>{primaryClockPort: frequency, ...clockPorts};
    final b = StringBuffer();

    b.writeln('// Auto-generated Verilator harness for $topCell.');
    b.writeln('// Build with `make`, run with `make run SIM_ARGS="..."`.');
    b.writeln('#include <cstdio>');
    b.writeln('#include <cstdlib>');
    b.writeln('#include <cstring>');
    b.writeln('#include <cstdint>');
    b.writeln('#include "V$topCell.h"');
    b.writeln('#include "verilated.h"');
    if (trace) b.writeln('#include "verilated_fst_c.h"');
    for (final h in {for (final m in models) m.headerPath}) {
      // headerPath is relative to the package root; main.cpp lives in sim/.
      b.writeln('#include "${h.substring('sim/'.length)}"');
    }
    if (hasJtag) {
      b.writeln('#include <arpa/inet.h>');
      b.writeln('#include <fcntl.h>');
      b.writeln('#include <netinet/in.h>');
      b.writeln('#include <netinet/tcp.h>');
      b.writeln('#include <unistd.h>');
    }
    b.writeln();
    b.writeln('static V$topCell* top;');
    for (final m in models) {
      b.writeln(m.declaration);
    }
    b.writeln('static uint64_t time_ps = 0;');
    b.writeln('double sc_time_stamp() { return (double)time_ps; }');
    b.writeln();

    // --- clock wheel -------------------------------------------------------
    b.writeln(
      '// One entry per clock domain. Each advances on its own period,',
    );
    b.writeln('// so the design sees genuinely asynchronous domains.');
    b.writeln('struct ClockPort {');
    b.writeln('  const char* name;');
    b.writeln('  uint64_t half_ps;   // half period');
    b.writeln('  uint64_t next_ps;   // time of the next edge');
    b.writeln('  CData* sig;');
    b.writeln('};');
    b.writeln();
    b.writeln('static ClockPort clocks[] = {');
    for (final e in all.entries) {
      // Half period in ps. 1e12 / (2*f), rounded to at least one ps. A clock
      // of a related group takes the half period of its group.
      final halfPs =
          halfPeriodsPs[e.key] ?? (1000000000000 / (2 * e.value)).round();
      b.writeln(
        '  {"${e.key}", ${halfPs < 1 ? 1 : halfPs}, 0, nullptr}, '
        '// ${e.value} Hz',
      );
    }
    b.writeln('};');
    b.writeln(
      'static const int kNumClocks = '
      '${all.length};',
    );
    b.writeln();
    b.writeln('static void bindClocks() {');
    var i = 0;
    for (final e in all.entries) {
      b.writeln('  clocks[$i].sig = &top->${e.key};');
      // A clock of a related group rises at time 0, so the rising edges of
      // the group line up as on the outputs of one PLL.
      final first = halfPeriodsPs.containsKey(e.key)
          ? '0'
          : 'clocks[$i].half_ps';
      b.writeln('  clocks[$i].next_ps = $first;');
      i++;
    }
    b.writeln('}');
    b.writeln();

    if (hasJtag)
      _emitJtagServer(
        b,
        jtagTckPort,
        jtagTmsPort,
        jtagTdiPort,
        jtagTdoPort,
        jtagTrstPort,
      );

    // --- main --------------------------------------------------------------
    b.writeln('int main(int argc, char** argv) {');
    b.writeln('  Verilated::commandArgs(argc, argv);');
    b.writeln('  uint64_t max_ps = 0;      // 0 = run forever');
    if (trace) b.writeln('  const char* trace_path = nullptr;');
    if (hasJtag) b.writeln('  int jtag_port = $jtagPort;');
    b.writeln('  for (int a = 1; a < argc; a++) {');
    b.writeln('    if (!strncmp(argv[a], "--max-ns=", 9))');
    b.writeln('      max_ps = strtoull(argv[a] + 9, nullptr, 0) * 1000ULL;');
    if (trace) {
      b.writeln('    else if (!strncmp(argv[a], "--trace=", 8))');
      b.writeln('      trace_path = argv[a] + 8;');
    }
    if (hasJtag) {
      b.writeln('    else if (!strncmp(argv[a], "--jtag-port=", 12))');
      b.writeln('      jtag_port = atoi(argv[a] + 12);');
    }
    for (final m in models) {
      final cli = m.cliOption;
      if (cli != null) b.writeln('    $cli');
    }
    b.writeln('  }');
    b.writeln();
    b.writeln('  top = new V$topCell;');
    b.writeln('  bindClocks();');
    if (trace) {
      b.writeln('  VerilatedFstC* tfp = nullptr;');
      b.writeln('  if (trace_path) {');
      b.writeln('    Verilated::traceEverOn(true);');
      b.writeln('    tfp = new VerilatedFstC;');
      b.writeln('    top->trace(tfp, $traceDepth);');
      b.writeln('    tfp->open(trace_path);');
      b.writeln('  }');
    }
    if (hasJtag) {
      b.writeln('  jtagListen(jtag_port);');
      b.writeln('  top->$jtagTrstPort = 0;');
    }
    b.writeln();
    b.writeln(
      '  // Hold reset over several edges of the SLOWEST clock, so every',
    );
    b.writeln(
      '  // domain sees it asserted for at least a few of its own edges.',
    );
    b.writeln('  uint64_t slowest_half = 0;');
    b.writeln('  for (int c = 0; c < kNumClocks; c++)');
    b.writeln(
      '    if (clocks[c].half_ps > slowest_half) '
      'slowest_half = clocks[c].half_ps;',
    );
    b.writeln('  const uint64_t reset_until = slowest_half * 20;');
    b.writeln('  top->$resetPort = 1;');
    b.writeln();
    b.writeln('  while (!Verilated::gotFinish()) {');
    b.writeln('    if (max_ps && time_ps >= max_ps) break;');
    b.writeln(
      '    // Advance to the next edge of whichever clock is due first.',
    );
    b.writeln('    uint64_t next = UINT64_MAX;');
    b.writeln('    for (int c = 0; c < kNumClocks; c++)');
    b.writeln('      if (clocks[c].next_ps < next) next = clocks[c].next_ps;');
    b.writeln('    time_ps = next;');
    b.writeln('    bool toggled[kNumClocks] = {false};');
    b.writeln('    for (int c = 0; c < kNumClocks; c++) {');
    b.writeln('      if (clocks[c].next_ps != time_ps) continue;');
    b.writeln('      *clocks[c].sig = !*clocks[c].sig;');
    b.writeln('      clocks[c].next_ps += clocks[c].half_ps;');
    b.writeln('      toggled[c] = true;');
    b.writeln('    }');
    b.writeln(
      '    if (top->$resetPort && time_ps >= reset_until) '
      'top->$resetPort = 0;',
    );
    b.writeln('    top->eval();');
    if (models.isNotEmpty) {
      b.writeln(
        '    // Host-side models, on the edges of the clock domain each',
      );
      b.writeln('    // one declared. Gated on the clock having actually');
      b.writeln(
        '    // toggled this iteration: another domain\'s edge must not',
      );
      b.writeln(
        '    // tick a model whose own clock merely happens to be high.',
      );
      final ports = all.keys.toList();
      final byClock = <String, List<HarborSimModel>>{};
      for (final m in models) {
        (byClock[m.clockPort] ??= []).add(m);
      }
      for (final entry in byClock.entries) {
        final index = ports.indexOf(entry.key);
        if (index < 0) {
          throw StateError(
            'sim model on clock port "${entry.key}", which is not a clock '
            'domain of this SoC (have: ${ports.join(', ')})',
          );
        }
        final rising = entry.value
            .where((m) => m.edge == HarborSimClockEdge.rising)
            .toList();
        final falling = entry.value
            .where((m) => m.edge == HarborSimClockEdge.falling)
            .toList();
        final both = entry.value
            .where((m) => m.edge == HarborSimClockEdge.both)
            .toList();
        b.writeln('    if (toggled[$index]) {');
        for (final m in both) {
          b.writeln('      ${m.tick}');
        }
        if (rising.isNotEmpty) {
          b.writeln('      if (top->${entry.key}) {');
          for (final m in rising) {
            b.writeln('        ${m.tick}');
          }
          b.writeln('      }');
        }
        if (falling.isNotEmpty) {
          b.writeln('      if (!top->${entry.key}) {');
          for (final m in falling) {
            b.writeln('        ${m.tick}');
          }
          b.writeln('      }');
        }
        b.writeln('    }');
      }
    }
    if (hasJtag) {
      b.writeln('    // Serve JTAG only on the primary clock rising edge: the');
      b.writeln('    // bitbang protocol drives TCK itself, so it must not be');
      b.writeln('    // stepped faster than the design can sample it.');
      b.writeln('    if (*clocks[0].sig) { jtagPoll(); top->eval(); }');
    }
    if (trace) b.writeln('    if (tfp) tfp->dump(time_ps);');
    b.writeln('  }');
    b.writeln();
    if (trace) b.writeln('  if (tfp) { tfp->close(); delete tfp; }');
    b.writeln('  top->final();');
    b.writeln('  delete top;');
    b.writeln('  return 0;');
    b.writeln('}');
    return b.toString();
  }

  /// OpenOCD `remote_bitbang`: a one-character-per-operation ASCII protocol
  /// over TCP. This is what spike and rocket-chip speak, so stock OpenOCD and
  /// GDB attach with no custom adapter.
  void _emitJtagServer(
    StringBuffer b,
    String tck,
    String tms,
    String tdi,
    String tdo,
    String trst,
  ) {
    b.writeln(
      '// --- OpenOCD remote_bitbang server ---------------------------',
    );
    b.writeln('// Protocol: 0-7 write {tck,tms,tdi} (bit2=TCK, bit1=TMS,');
    b.writeln(
      '// bit0=TDI); R read TDO; r/s/t/u reset (bit1=TRST, bit0=SRST);',
    );
    b.writeln('// B/b blink; Q quit.');
    b.writeln('static int jtag_listen_fd = -1;');
    b.writeln('static int jtag_fd = -1;');
    b.writeln();
    b.writeln('static void jtagListen(int port) {');
    b.writeln('  jtag_listen_fd = socket(AF_INET, SOCK_STREAM, 0);');
    b.writeln('  if (jtag_listen_fd < 0) { perror("socket"); exit(1); }');
    b.writeln('  int one = 1;');
    b.writeln(
      '  setsockopt(jtag_listen_fd, SOL_SOCKET, SO_REUSEADDR, '
      '&one, sizeof(one));',
    );
    b.writeln('  sockaddr_in addr {};');
    b.writeln('  addr.sin_family = AF_INET;');
    b.writeln('  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);');
    b.writeln('  addr.sin_port = htons(port);');
    b.writeln(
      '  if (bind(jtag_listen_fd, (sockaddr*)&addr, sizeof(addr)) < 0) '
      '{ perror("bind"); exit(1); }',
    );
    b.writeln(
      '  if (listen(jtag_listen_fd, 1) < 0) '
      '{ perror("listen"); exit(1); }',
    );
    b.writeln('  fcntl(jtag_listen_fd, F_SETFL, O_NONBLOCK);');
    b.writeln(
      '  printf("[harbor] remote_bitbang listening on port %d\\n", '
      'port);',
    );
    b.writeln('  fflush(stdout);');
    b.writeln('}');
    b.writeln();
    b.writeln('static void jtagPoll() {');
    b.writeln('  if (jtag_fd < 0) {');
    b.writeln('    jtag_fd = accept(jtag_listen_fd, nullptr, nullptr);');
    b.writeln('    if (jtag_fd < 0) return;');
    b.writeln('    fcntl(jtag_fd, F_SETFL, O_NONBLOCK);');
    b.writeln('    int one = 1;');
    b.writeln(
      '    setsockopt(jtag_fd, IPPROTO_TCP, TCP_NODELAY, '
      '&one, sizeof(one));',
    );
    b.writeln('    printf("[harbor] openocd attached\\n"); fflush(stdout);');
    b.writeln('  }');
    b.writeln('  char c;');
    b.writeln('  // One command per call keeps TCK stepping in lockstep with');
    b.writeln('  // the design clock rather than racing ahead of it.');
    b.writeln('  ssize_t n = read(jtag_fd, &c, 1);');
    b.writeln('  if (n != 1) return;');
    b.writeln('  switch (c) {');
    b.writeln('    case \'B\': case \'b\': break;                 // blink');
    b.writeln('    case \'R\': {');
    b.writeln('      char r = top->$tdo ? \'1\' : \'0\';');
    b.writeln('      if (write(jtag_fd, &r, 1) != 1) { /* peer gone */ }');
    b.writeln('      break;');
    b.writeln('    }');
    b.writeln('    case \'Q\':');
    b.writeln('      close(jtag_fd); jtag_fd = -1;');
    b.writeln('      break;');
    b.writeln('    case \'0\': case \'1\': case \'2\': case \'3\':');
    b.writeln('    case \'4\': case \'5\': case \'6\': case \'7\': {');
    b.writeln('      int v = c - \'0\';');
    b.writeln('      top->$tck = (v >> 2) & 1;');
    b.writeln('      top->$tms = (v >> 1) & 1;');
    b.writeln('      top->$tdi = (v >> 0) & 1;');
    b.writeln('      break;');
    b.writeln('    }');
    b.writeln('    case \'r\': case \'s\': case \'t\': case \'u\': {');
    b.writeln('      int v = c - \'r\';');
    b.writeln('      top->$trst = (v >> 1) & 1;   // bit0 (SRST) unused: the');
    b.writeln(
      '                                   // harness owns system reset',
    );
    b.writeln('      break;');
    b.writeln('    }');
    b.writeln('    default: break;');
    b.writeln('  }');
    b.writeln('}');
    b.writeln();
  }
}

/// Mixed into a `isSystemVerilogLeaf` [BridgeModule] that supplies its own
/// behavioral body under [HarborSimTarget], because the real implementation is
/// vendor IP Verilator cannot compile.
///
/// The body lives on the leaf itself, next to the port list it has to match,
/// so the two cannot drift. `generateAll` writes it to
/// `sim/<definitionName>.sv` and appends that to `filelist.f`; the file name is
/// derived from the module name for the same reason `rtl/` file names are
/// derived from `SynthFileContents.name`.
///
/// A leaf that does NOT mix this in is a build error under a sim target rather
/// than a silent stub: an unimplemented leaf reads as X in simulation and
/// sends you hunting for a design bug that is not there.
mixin HarborSimLeaf {
  /// SystemVerilog defining a module named exactly `definitionName`.
  String get simRtl;
}

/// Which edge of a [HarborSimModel]'s clock port ticks it.
enum HarborSimClockEdge {
  /// Tick when the clock goes high. The default: what a single-data-rate pin
  /// is sampled on.
  rising,

  /// Tick when the clock goes low.
  falling,

  /// Tick on both edges, for a DDR pin that carries a bit per edge.
  both,
}

/// A C++ model of whatever is attached to a peripheral's pins in the real
/// world: a terminal on a UART, a card on an SD bus, a file behind a flash.
///
/// The design's own logic belongs in ROHD, which emits SystemVerilog that
/// Verilator compiles with everything else. These models are only for what
/// ROHD cannot express: host I/O. Keep them small; a large one is a sign the
/// logic belonged in ROHD.
class HarborSimModel {
  /// C++ struct name. The header is written to `sim/models/<className>.h`,
  /// derived so the file and the type cannot disagree, and deduplicated so two
  /// instances of the same peripheral share one header.
  final String className;

  /// Header source defining [className]. Must be self-contained and
  /// include-guarded.
  final String header;

  /// C++ declaring the instance at file scope, e.g.
  /// `static UartSink uart0_sink(434, "uart0");`
  final String declaration;

  /// Called after `eval()` on [clockPort]'s rising edge, e.g.
  /// `uart0_sink.tick(top->uart0_tx);`
  final String tick;

  /// Top-level clock port whose edges tick this model. A model ticked on the
  /// wrong domain looks like a protocol bug, so it is explicit.
  final String clockPort;

  /// Which edge of [clockPort] ticks this model. A single-data-rate pin is
  /// sampled on one edge; a DDR pin (a TMDS lane, a DDR3 command) carries a
  /// different bit on each edge, so a model that reads one only sees half the
  /// stream.
  final HarborSimClockEdge edge;

  /// Optional `else if` branches spliced into the argument loop, e.g.
  /// `else if (!strncmp(argv[a], "--uart-baud=", 12)) ...`
  final String? cliOption;

  /// Literal compiler flags this model's header needs, e.g. a `-D`.
  final List<String> cflags;

  /// Literal linker flags this model needs.
  final List<String> ldflags;

  /// Host libraries this model needs, by pkg-config package name (`cairo`,
  /// `gtk+-3.0`).
  ///
  /// Resolved when the simulator is BUILT, not when it is generated, so the
  /// output carries no host paths. A package pkg-config cannot find stops the
  /// build with a message naming it, because the alternative is a compiler
  /// command line with empty flags in it, which fails somewhere unrelated.
  final List<String> pkgConfig;

  const HarborSimModel({
    required this.className,
    required this.header,
    required this.declaration,
    required this.tick,
    required this.clockPort,
    this.edge = HarborSimClockEdge.rising,
    this.cliOption,
    this.cflags = const [],
    this.ldflags = const [],
    this.pkgConfig = const [],
  });

  String get headerPath => 'sim/models/$className.h';
}

/// What a peripheral needs to know to emit a [HarborSimModel]: chiefly the
/// TOP-LEVEL names its pins were exposed under, which it cannot know itself.
class HarborSimModelContext {
  /// Peripheral port name -> top-level port name, for pins pulled up with
  /// `HarborSoC.exposePin`.
  final Map<String, String> exposedPins;

  /// Primary input clock frequency in Hz.
  final int clockHz;

  /// Top-level port name of the primary clock.
  final String primaryClockPort;

  /// Top-level clock port THIS peripheral runs on. Not always the primary: a
  /// peripheral on a derived domain gets its own top-level input.
  final String peripheralClockPort;

  /// Frequency of [peripheralClockPort] in Hz.
  ///
  /// A model must take its tick domain AND any rate it derives from the SAME
  /// clock. Mixing them is how a UART sink ends up ticking at 100 MHz while
  /// sizing its bit period for 50 MHz, which decodes as garbage rather than as
  /// an error.
  final int peripheralClockHz;

  const HarborSimModelContext({
    required this.exposedPins,
    required this.clockHz,
    required this.primaryClockPort,
    required this.peripheralClockPort,
    required this.peripheralClockHz,
  });

  /// The top-level name of [portName], or null if it was never exposed. A null
  /// means the pin is internal, so no host-side model can reach it.
  String? topPort(String portName) => exposedPins[portName];
}

/// Implemented by a peripheral that has something to model on the host side
/// under [HarborSimTarget].
mixin HarborSimModelProvider {
  /// Models for this peripheral, or empty when its pins are not exposed.
  List<HarborSimModel> simModels(HarborSimModelContext ctx);
}

/// State a [HarborNextpnrPreplaceProvider] gets when the SoC asks it for a
/// nextpnr pre-place fragment.
///
/// The peripheral knows the names of its own cells. The target knows the part.
/// This context carries the part down so a provider can pin a cell to a BEL
/// that is correct for the device, or return null for a part it has no
/// verified placement for.
class HarborNextpnrPreplaceContext {
  /// FPGA family the build targets. A BEL name is family-specific, so a
  /// provider must check this before it emits a pin.
  final HarborFpgaVendor vendor;

  /// FPGA part, as [HarborFpgaTarget.device] gives it (e.g. `xc7s50`,
  /// `lfe5u-45f`, `up5k`).
  final String device;

  /// FPGA package, as [HarborFpgaTarget.package] gives it (e.g. `csga324`).
  final String package;

  const HarborNextpnrPreplaceContext({
    required this.vendor,
    required this.device,
    required this.package,
  });
}

/// Implemented by a peripheral that must pin one of its cells to a BEL before
/// nextpnr places the design.
///
/// The SoC collects a fragment from every peripheral that has this mixin, joins
/// them, and writes the result as `support/nextpnr/constraints.py`. The
/// generated Makefile passes that file to nextpnr with `--pre-place`, but only
/// when the file exists, so a design with no provider runs the normal flow.
///
/// A fragment is Python that nextpnr runs with `ctx` bound to the design. Give
/// each helper function a name that cannot collide with another fragment: all
/// fragments share ONE namespace.
///
/// ```dart
/// class MyPhy extends Module with HarborNextpnrPreplaceProvider {
///   @override
///   String? nextpnrPreplacePy(HarborNextpnrPreplaceContext ctx) {
///     if (ctx.vendor != HarborFpgaVendor.ecp5) return null;
///     return "for c in ctx.cells:\n"
///         "    if 'my_phy_ff' in c.first:\n"
///         "        c.second.setAttr('BEL', 'X0/Y0/SLICEA')\n";
///   }
/// }
/// ```
mixin HarborNextpnrPreplaceProvider {
  /// The pre-place Python for this peripheral, or null when it has nothing to
  /// pin on [ctx]. Return null (not an empty string) for a part or a family
  /// this peripheral has no verified placement for.
  String? nextpnrPreplacePy(HarborNextpnrPreplaceContext ctx);
}

/// A device that states the rates of its own clocks, for the nets that the
/// open flows do not time from the pin constraints. Such a net is the output
/// of a MMCM or of a clock buffer, which nextpnr times at 12 MHz when it has
/// no rate.
///
/// The SoC calls [clockRates] and gives the rates to the nextpnr clock script,
/// or to the constraint file in a flow that has no script. A standalone top
/// can pass the result to [HarborFpgaTarget.generatePllClockConstraintPy].
mixin HarborClockRateProvider {
  /// The clock nets of the device and their rates in MHz.
  ///
  /// [instance] is the name of the device in the top module, or the path to
  /// it from the top module with `.` between the names. Each net name has the
  /// same form, from the top module.
  Map<String, double> clockRates(String instance);
}

/// A device that adds timing constraints for its own pins, such as the
/// clocks and IO delays of an RGMII front end.
///
/// The SoC calls [pinConstraints] when it writes the constraint file and
/// puts the lines after the pin lines.
mixin HarborPinConstraintProvider {
  /// Constraint lines in the language of [target], or an empty list.
  ///
  /// [topPort] gives the top-level port name of a device port, or null
  /// when the port is not on the top level. [instance] is the instance name
  /// of the device in the SoC, for cell and pin patterns.
  List<String> pinConstraints(
    HarborFpgaTarget target,
    String? Function(String port) topPort,
    String instance,
  );
}

/// A module that puts some of its cells on fixed sites.
///
/// The SoC calls [cellPlacements] for each such module in its hierarchy, a
/// bus peripheral or not, and puts the lines after the pin lines.
mixin HarborCellPlacementProvider {
  /// Constraint lines in the language of [target], or an empty list.
  ///
  /// [instance] is the path to the module from the top module, with `.`
  /// between the instance names. This is the cell name prefix that Yosys
  /// gives after it flattens the design.
  List<String> cellPlacements(HarborFpgaTarget target, String instance);
}
