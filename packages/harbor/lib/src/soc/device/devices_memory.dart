import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../../blackbox/xilinx/xilinx.dart';
import '../../bus/port/fabric_kind.dart';
import '../../clock/cdc.dart' show harborCdcJoinReset;
import '../../clock/clock_domain.dart';
import '../../peripherals/ddr3/harbor_ddr3.dart';
import '../../peripherals/harbor_sdram.dart';
import '../../peripherals/sdram_config.dart';
import '../../peripherals/spi_flash.dart';
import '../../peripherals/spi_flash_cpu_port.dart';
import '../../video/adv7511_initializer.dart' show HarborOpenDrainPad;
import '../board.dart';
import '../target.dart';
import 'device.dart';
import 'device_context.dart';
import 'devices_display_pcie.dart';

const _flashParts = [
  'w25q128',
  'is25lp128',
  'n25q128',
  's25fl256',
  's25fl128s',
  'gd25q128',
  'generic',
];

/// Bitstream size in bytes of each Xilinx 7-series part, the configuration bits
/// of UG470 divided by 8.
const _flashBitstreamBytes = <String, int>{
  'xc7s50': 2192012,
  'xc7a100t': 3825788,
  'xc7a200t': 9730652,
  'xc7k325t': 11443612,
};

/// The bitstream slot of a target that has no size in the table.
const _flashDefaultBitSlot = 0x300000;

const _flashFsblSize = 0x100000;
const _flashFirmwareSize = 0x200000;
const _flashVarsSize = 0x40000;

HarborSpiFlashConfig _flashConfig(
  String part,
  int size,
  List<HarborFlashPartition> partitions,
) => switch (part) {
  'w25q128' => HarborSpiFlashConfig.w25q128(partitions: partitions),
  'is25lp128' => HarborSpiFlashConfig.is25lp128(partitions: partitions),
  'n25q128' => HarborSpiFlashConfig.n25q128(partitions: partitions),
  's25fl256' => HarborSpiFlashConfig.s25fl256(partitions: partitions),
  's25fl128s' => HarborSpiFlashConfig.s25fl128s(partitions: partitions),
  'gd25q128' => HarborSpiFlashConfig.gd25q128(partitions: partitions),
  _ => HarborSpiFlashConfig(
    size: size,
    mode: HarborSpiFlashMode.quad,
    readCommand: 0x6B,
    addressBytes: size > 16 * 1024 * 1024 ? 4 : 3,
    dummyCycles: 8,
    partitions: partitions,
  ),
};

/// The partition map of a flash of [size] bytes, in flash order:
/// `fpga-bitstream` at offset 0 (an FPGA target only, rounded up to 1 MiB),
/// `river-fsbl` (1 MiB), `river-firmware` (2 MiB) and `river-vars` (256 KiB).
/// Each partition follows the one before it. [readOnly] names the partitions
/// that the OS sees as read-only. It replaces the default, which is
/// `river-vars`. A name can drop the `river-` prefix. It throws an
/// [ArgumentError] when the partitions do not fit, or when a Xilinx 7-series
/// target has no bitstream size.
List<HarborFlashPartition> harborFlashLayout(
  HarborDeviceTarget? target,
  int size,
  List<String>? readOnly,
) {
  final bitSlot = target is HarborFpgaTarget
      ? ((_flashBitstreamSize(target) + 0xfffff) & ~0xfffff)
      : 0;
  final firmwareOffset = bitSlot + _flashFsblSize;
  final varsOffset = firmwareOffset + _flashFirmwareSize;
  if (varsOffset + _flashVarsSize > size) {
    throw ArgumentError.value(
      size,
      'size',
      'is too small for the partitions, which end at '
          '${varsOffset + _flashVarsSize}',
    );
  }
  final defaults = [
    if (target is HarborFpgaTarget)
      HarborFlashPartition(label: 'fpga-bitstream', offset: 0, size: bitSlot),
    HarborFlashPartition(
      label: 'river-fsbl',
      offset: bitSlot,
      size: _flashFsblSize,
    ),
    HarborFlashPartition(
      label: 'river-firmware',
      offset: firmwareOffset,
      size: _flashFirmwareSize,
    ),
    HarborFlashPartition(
      label: 'river-vars',
      offset: varsOffset,
      size: _flashVarsSize,
      osReadOnly: true,
    ),
  ];
  if (readOnly == null) return defaults;
  final labels = [for (final p in defaults) p.label];
  final ro = <String>{};
  for (final name in readOnly) {
    final label = labels.contains(name) ? name : 'river-$name';
    if (!labels.contains(label)) {
      throw ArgumentError.value(
        name,
        'ro',
        'is not a flash partition, known: ${labels.join(', ')}',
      );
    }
    ro.add(label);
  }
  return [
    for (final p in defaults)
      HarborFlashPartition(
        label: p.label,
        offset: p.offset,
        size: p.size,
        osReadOnly: ro.contains(p.label),
      ),
  ];
}

int _flashBitstreamSize(HarborFpgaTarget target) {
  final bytes = _flashBitstreamBytes[target.device];
  if (bytes != null) return bytes;
  if (target.device.startsWith('xc7')) {
    throw ArgumentError.value(
      target.device,
      'target',
      'has no bitstream size, known: ${_flashBitstreamBytes.keys.join(', ')}',
    );
  }
  return _flashDefaultBitSlot;
}

class HarborFlashDevice extends HarborDevice {
  @override
  String get type => 'flash';
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.string(
      'part',
      doc: 'Flash part, one of the names in the flash part list.',
      defaultFrom: _boardFlashPart,
      validate: _checkPart,
    ),
    HarborDeviceParam.string(
      'ro',
      doc:
          'Partitions that the OS sees as read-only, as a+b, or none. '
          'The default is river-vars.',
    ),
    HarborDeviceParam.integer(
      'ctrl',
      doc: 'Base address of the write port, a 4 KiB register window.',
    ),
    harborDeviceClockParam,
  ];

  static Object? _boardFlashPart(HarborDeviceContext ctx) =>
      ctx.board?.spiFlashPart;

  static String? _checkPart(Object value, HarborDeviceContext ctx) =>
      _flashParts.contains(value)
      ? null
      : 'unknown flash part $value, known: ${_flashParts.join(', ')}';

  static List<String>? _readOnly(HarborDeviceSpec spec) {
    final ro = spec.get<String?>('ro');
    if (ro == null) return null;
    return ro == 'none' ? const [] : ro.split('+');
  }

  /// The part of the board, else a 16 MiB flash is a w25q128 and any other
  /// size is a generic quad flash.
  static String _part(HarborDeviceSpec spec, int size) =>
      spec.get<String?>('part') ??
      (size == 16 * 1024 * 1024 ? 'w25q128' : 'generic');

  static bool _ownPads(HarborDeviceTarget? target) =>
      target is HarborFpgaTarget &&
      (target.vendor == HarborFpgaVendor.ecp5 ||
          target.vendor == HarborFpgaVendor.openXc7 ||
          target.vendor == HarborFpgaVendor.vivado);

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final size = spec.size;
    if (size == null) return [spec.issue('needs a size', key: 'size')];
    final part = _part(spec, size);
    final fact = ctx.board?.spiFlashPart;
    final issues = <HarborDeviceIssue>[
      if (fact != null && part != fact)
        spec.issue(
          'the board ${ctx.board!.name} has the flash part $fact',
          key: 'part',
        ),
    ];
    final fixed = part == 'generic'
        ? size
        : _flashConfig(part, size, const []).size;
    if (size != fixed) {
      issues.add(
        spec.issue('the size must be $fixed, the size of $part', key: 'size'),
      );
      return issues;
    }
    try {
      harborFlashLayout(ctx.target, size, _readOnly(spec));
    } on ArgumentError catch (e) {
      issues.add(
        spec.issue(
          '${e.message}',
          key: switch (e.name) {
            'target' => null,
            final n => n ?? 'size',
          },
        ),
      );
    }
    final ctrl = spec.get<int?>('ctrl');
    if (ctrl != null) {
      final config = _flashConfig(part, size, const []);
      if (!HarborSpiFlashController.supportsWriteEngine(config)) {
        issues.add(
          spec.issue(
            'the write port needs 4 KiB sectors and 3-byte addresses',
            key: 'ctrl',
          ),
        );
      } else if (ctrl % HarborSpiFlashCpuPort.windowBytes != 0) {
        issues.add(
          spec.issue(
            'must be a multiple of ${HarborSpiFlashCpuPort.windowBytes}',
            key: 'ctrl',
          ),
        );
      } else {
        issues.addAll(_checkCtrlRange(spec, ctrl, ctx));
      }
    }
    return issues;
  }

  static List<HarborDeviceIssue> _checkCtrlRange(
    HarborDeviceSpec spec,
    int ctrl,
    HarborDeviceContext ctx,
  ) {
    const bytes = HarborSpiFlashCpuPort.windowBytes;
    return [
      for (final other in [
        spec,
        ...ctx.devices.where((d) => d.name != spec.name),
      ])
        if (other.address != null &&
            other.size != null &&
            ctrl < other.address! + other.size! &&
            other.address! < ctrl + bytes)
          spec.issue(
            identical(other, spec)
                ? 'the write port overlaps the flash window'
                : 'the write port overlaps ${other.name}',
            key: 'ctrl',
          ),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final target = ctx.target;
    final config = _flashConfig(
      _part(spec, spec.size!),
      spec.size!,
      harborFlashLayout(target, spec.size!, _readOnly(spec)),
    );
    final isEcp5 =
        target is HarborFpgaTarget && target.vendor == HarborFpgaVendor.ecp5;
    final isXilinx =
        target is HarborFpgaTarget &&
        (target.vendor == HarborFpgaVendor.openXc7 ||
            target.vendor == HarborFpgaVendor.vivado);
    final ownPads = _ownPads(target);
    final flash = HarborSpiFlashController(
      fabricKind: ctx.fabric,
      config: config,
      baseAddress: spec.address!,
      clockHz: ctx.clockHz(spec.clock),
      busAddressWidth: ctx.busAddressWidth,
      busDataWidth: ctx.busDataWidth,
      useUsrmclk: isEcp5,
      useStartupe2: isXilinx,
      ownPads: ownPads,
      crossFabricClock: spec.clock != null,
      cpuPortBase: spec.get<int?>('ctrl'),
      name: spec.name,
    );
    final ports = [
      if (!ownPads) 'spi_clk',
      ...switch (config.mode) {
        HarborSpiFlashMode.standard => const [
          'spi_cs_n',
          'spi_mosi',
          'spi_miso',
        ],
        _ when ownPads => const ['spi_cs_n', 'spi_io'],
        _ => const ['spi_cs_n', 'spi_io_out', 'spi_io_oe', 'spi_io_in'],
      },
    ];
    final shared = ctx.devices.where((d) => d.type == 'flash').length > 1;
    return HarborDeviceParts(
      peripheral: flash,
      clockDomain: spec.clock,
      pins: [
        for (final p in ports)
          HarborDevicePin(p, shared ? '${spec.name}_$p' : p),
      ],
    );
  }
}

const _sdramParts = ['as4c16m16sb6'];

const _sdramPads = [
  'sdram_clk',
  'sdram_cke',
  'sdram_cs_n',
  'sdram_ras_n',
  'sdram_cas_n',
  'sdram_we_n',
  'sdram_ba',
  'sdram_addr',
  'sdram_dqm',
  'sdram_dq',
];

class HarborSdramDevice extends HarborDevice {
  @override
  String get type => 'sdram';
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.string(
      'part',
      doc: 'SDRAM part, as4c16m16sb6.',
      defaultFrom: _boardSdramPart,
      validate: _checkPart,
    ),
    HarborDeviceParam.integer(
      'clockfreq',
      doc:
          'Frequency in Hz of the mem clock domain. Without it the '
          'controller runs on the fabric clock.',
      min: 1,
    ),
  ];

  static Object? _boardSdramPart(HarborDeviceContext ctx) =>
      ctx.board?.sdramPart ?? _sdramParts.first;

  static String? _checkPart(Object value, HarborDeviceContext ctx) =>
      _sdramParts.contains(value)
      ? null
      : 'unknown sdram part $value, known: ${_sdramParts.join(', ')}';

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final size = spec.size;
    const config = HarborSdramConfig.as4c16m16sb6();
    final first = ctx.devices.where((d) => d.type == 'sdram').firstOrNull;
    return [
      if (size == null)
        spec.issue('needs a size', key: 'size')
      else if (size != config.sizeBytes)
        spec.issue(
          'the size must be ${config.sizeBytes}, the size of ${config.part}',
          key: 'size',
        ),
      if (first != null &&
          !identical(first, spec) &&
          first.get<int?>('clockfreq') != spec.get<int?>('clockfreq'))
        spec.issue(
          'the sdram devices share one clock, so clockfreq must agree '
          'with ${first.name}',
          key: 'clockfreq',
        ),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final hz = spec.get<int?>('clockfreq');
    const config = HarborSdramConfig.as4c16m16sb6();
    final scanout = ctx.devices.where((d) => d.type == 'display').firstOrNull;
    final first = ctx.devices.where((d) => d.type == 'sdram').firstOrNull;
    final scans = scanout != null && (first == null || identical(first, spec));
    final sdram = HarborSdram(
      protocol: ctx.fabric,
      config: config,
      scanoutPorts: scans ? 1 : 0,
      scanoutLine: scans
          ? HarborDisplayDevice.scanoutLine(
              scanout,
              sdramClockHz: hz ?? ctx.clockHz(null),
              wordBytes: config.dataWidth ~/ 8,
            )
          : null,
      baseAddress: spec.address!,
      clockHz: hz ?? ctx.clockHz(null),
      busClockSync: hz == null,
      busAddressWidth: ctx.busAddressWidth,
      busDataWidth: ctx.busDataWidth ?? 32,
      target: ctx.target,
      idWidth: ctx.memoryIdWidth,
      exclusive: ctx.memoryExclusive,
      name: spec.name,
    );
    return HarborDeviceParts(
      peripheral: sdram,
      pins: [
        for (final p
            in ctx.target is HarborSimTarget ? const <String>[] : _sdramPads)
          HarborDevicePin(p, p),
      ],
      extra: hz == null
          ? null
          : (soc) {
              final domain = soc.clockDomain('mem');
              if (domain == null) {
                throw StateError(
                  '${spec.name}: clockfreq needs the mem clock domain',
                );
              }
              sdram.input('mem_clk').srcConnection! <= domain.clk;
              sdram.input('mem_reset').srcConnection! <= domain.reset;
            },
    );
  }
}

const _ddrPads = [
  'sdram_ck',
  'sdram_ck_n',
  'sdram_cke',
  'sdram_cs_n',
  'sdram_ras_n',
  'sdram_cas_n',
  'sdram_we_n',
  'sdram_ba',
  'sdram_addr',
  'sdram_dm',
  'sdram_dq',
  'sdram_dqs',
  'sdram_odt',
  'sdram_reset_n',
];

const _runtimeTrainParts = {'arty-s7', 'orangecrab', 'kc705', 'nexys-video'};

/// The board preset of each DDR3 part.
const _ddrBoardPreset = {
  'arty-s7': 'arty-s7-50',
  'orangecrab': 'orangecrab-25f',
  'kc705': 'kc705',
  'ax7203': 'ax7203',
  'nexys-video': 'nexys-video',
};

final _ddrPartOfPreset = {
  for (final e in _ddrBoardPreset.entries) e.value: e.key,
};

HarborDdr3Board _ddrBoard(
  String part, {
  required int tCkPs,
  required bool runtimeTrain,
}) => switch (part) {
  'arty-s7' => HarborDdr3Board.artyS7(tCkPs: tCkPs, runtimeTrain: runtimeTrain),
  'orangecrab' => HarborDdr3Board.orangeCrab(
    tCkPs: tCkPs,
    runtimeTrain: runtimeTrain,
  ),
  'kc705' => HarborDdr3Board.kc705(tCkPs: tCkPs, runtimeTrain: runtimeTrain),
  'ax7203' => HarborDdr3Board.ax7203(tCkPs: tCkPs),
  'nexys-video' => HarborDdr3Board.nexysVideo(
    tCkPs: tCkPs,
    runtimeTrain: runtimeTrain,
  ),
  _ => throw ArgumentError.value(part, 'part', 'unknown dram part'),
};

class HarborDramDevice extends HarborDevice {
  @override
  String get type => 'dram';
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.string(
      'part',
      doc: 'DDR3 board, such as arty-s7, kc705 or orangecrab.',
      defaultFrom: _boardDdrPart,
      validate: _checkPart,
    ),
    HarborDeviceParam.enumeration(
      'train',
      doc:
          'hw keeps the calibration in the controller. runtime exposes the '
          'knob window for the firmware sweep.',
      allowed: ['hw', 'runtime'],
      defaultValue: 'hw',
    ),
    HarborDeviceParam.integer(
      'ctrlgear',
      doc: 'Gear ratio of the controller clock. Only 1 is built.',
      min: 1,
      max: 2,
      defaultValue: 1,
    ),
    HarborDeviceParam.integer(
      'outstanding',
      doc: 'Requests that the port keeps in flight on AXI4 and TileLink.',
      min: 1,
    ),
    HarborDeviceParam.integer(
      'clockfreq',
      doc: 'DDR CK frequency in Hz.',
      min: 1,
    ),
    HarborDeviceParam.integer(
      'oscfreq',
      doc:
          'Frequency in Hz of the oscillator that feeds the DDR clock tree. '
          'A value that differs from the board oscillator adds the ddr_osc '
          'pin.',
      defaultFrom: _oscillatorHz,
      min: 1,
    ),
  ];

  static Object? _boardDdrPart(HarborDeviceContext ctx) =>
      _ddrPartOfPreset[ctx.board?.preset];

  static Object? _oscillatorHz(HarborDeviceContext ctx) => ctx.oscillatorHz;

  static String? _checkPart(Object value, HarborDeviceContext ctx) =>
      _ddrBoardPreset.containsKey(value)
      ? null
      : 'unknown dram part $value, known: '
            '${_ddrBoardPreset.keys.join(', ')}';

  static bool _separateOsc(HarborDeviceSpec spec, HarborDeviceContext ctx) =>
      spec.get<int>('oscfreq') != ctx.oscillatorHz;

  static int _ckHz(HarborDeviceSpec spec, HarborDeviceContext ctx, bool ecp5) =>
      spec.get<int?>('clockfreq') ??
      (ecp5
          ? 400000000
          : _separateOsc(spec, ctx) && spec.get<int>('oscfreq') == 100000000
          ? 400000000
          : 333333333);

  static ({double ckMhz, double ctrlMhz})? _xilinxClocks(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final sol = solveDdr3ClockTree(
      spec.get<int>('oscfreq'),
      _ckHz(spec, ctx, false),
      200000000,
    );
    return sol == null
        ? null
        : (
            ckMhz: sol.vco / sol.ckDivide / 1e6,
            ctrlMhz: sol.vco / sol.ctrlDivide / 1e6,
          );
  }

  /// The realised CK and controller rates of the ECP5 tree, or the reason
  /// that the tree cannot be built.
  static ({({double ckMhz, double ctrlMhz})? clocks, String? error})
  _ecp5Clocks(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final ckHz = _ckHz(spec, ctx, true);
    if (ckHz % 4 != 0) {
      return (
        clocks: null,
        error: 'the CK of $ckHz Hz must divide by 4 for the controller clock',
      );
    }
    try {
      final sol = HarborClockGenerator.ecp5PllSolve(
        spec.get<int>('oscfreq'),
        ckHz,
      );
      if (sol.clkosDiv != null) {
        return (
          clocks: null,
          error:
              'the PLL has no direct CLKOP setting for $ckHz Hz from '
              '${spec.get<int>('oscfreq')} Hz',
        );
      }
      return (
        clocks: (ckMhz: sol.fout / 1e6, ctrlMhz: sol.fout / 4 / 1e6),
        error: null,
      );
    } on ArgumentError catch (e) {
      return (clocks: null, error: '${e.message}');
    }
  }

  /// The controller needs a CK period of 3000 ps or less.
  static String? _slowCk(double ckMhz) => (1e6 / ckMhz).round() > 3000
      ? 'the CK of $ckMhz MHz is below 333.33 MHz'
      : null;

  static bool _isEcp5(HarborDeviceTarget? t) =>
      t is HarborFpgaTarget && t.vendor == HarborFpgaVendor.ecp5;

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final part = spec.get<String?>('part');
    final size = spec.size;
    final target = ctx.target;
    final issues = <HarborDeviceIssue>[
      if (part == null)
        spec.issue('needs a part, the board gives none', key: 'part'),
      if (size == null) spec.issue('needs a size', key: 'size'),
      if (target == null) spec.issue('the controller needs a target'),
      if (spec.get<int>('ctrlgear') != 1)
        spec.issue(
          'ctrlgear=${spec.get<int>('ctrlgear')}: the DDR3 controller has no '
          'gearbox',
          key: 'ctrlgear',
        ),
    ];
    final fact = _ddrPartOfPreset[ctx.board?.preset];
    if (part != null && fact != null && part != fact) {
      issues.add(
        spec.issue(
          'the board ${ctx.board!.name} has the dram part $fact',
          key: 'part',
        ),
      );
    }
    if (part != null) {
      final board = _ddrBoard(part, tCkPs: 3000, runtimeTrain: false);
      if (size != null && size != board.config.size) {
        issues.add(
          spec.issue(
            'the size must be ${board.config.size}, the size of $part',
            key: 'size',
          ),
        );
      }
      if (target is HarborFpgaTarget &&
          (board.ecp5 != null) != _isEcp5(target)) {
        issues.add(
          spec.issue(
            'the part $part needs a ${board.ecp5 != null ? 'ECP5' : 'Xilinx'} '
            'target',
            key: 'part',
          ),
        );
      } else if (target is HarborFpgaTarget && board.ecp5 != null) {
        final r = _ecp5Clocks(spec, ctx);
        final error = r.error ?? _slowCk(r.clocks!.ckMhz);
        if (error != null) {
          issues.add(spec.issue(error, key: 'clockfreq'));
        }
      } else if (target is HarborFpgaTarget) {
        final clocks = _xilinxClocks(spec, ctx);
        final error = clocks == null
            ? 'no legal PLL setting for ${_ckHz(spec, ctx, false)} Hz from '
                  '${spec.get<int>('oscfreq')} Hz'
            : _slowCk(clocks.ckMhz);
        if (error != null) {
          issues.add(spec.issue(error, key: 'clockfreq'));
        }
      }
      if (_separateOsc(spec, ctx) && (board.xilinx?.alignedDqClkDiv ?? false)) {
        issues.add(
          spec.issue(
            'the part $part needs the DDR clock tree in the SoC, so oscfreq '
            'must be the board oscillator',
            key: 'oscfreq',
          ),
        );
      }
      if (spec.get<String>('train') == 'runtime' &&
          !_runtimeTrainParts.contains(part)) {
        issues.add(
          spec.issue('the part $part has no runtime train', key: 'train'),
        );
      }
    }
    final first = ctx.devices.where((d) => d.type == 'dram').firstOrNull;
    if (first != null && first.name != spec.name) {
      issues.add(
        spec.issue('a SoC takes one dram device, ${first.name} is first'),
      );
    }
    return issues;
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final part = spec.get<String>('part');
    final target = ctx.target!;
    final runtime = spec.get<String>('train') == 'runtime';
    final addressWidth = ctx.busAddressWidth;
    final dataWidth = ctx.busDataWidth ?? 32;
    if (target is HarborSimTarget) {
      final ddr = HarborDdr3(
        protocol: ctx.fabric,
        config: _ddrBoard(part, tCkPs: 3000, runtimeTrain: false).config,
        baseAddress: spec.address!,
        clockHz: ctx.clockHz(null),
        busAddressWidth: addressWidth,
        busDataWidth: dataWidth,
        target: target,
        ckPeriodPs: 1250,
        simExternalMem: true,
        idWidth: ctx.memoryIdWidth,
        exclusive: ctx.memoryExclusive,
        name: spec.name,
      );
      return HarborDeviceParts(
        peripheral: ddr,
        pins: HarborDevicePin.all(ddr, const [
          'mem_stb',
          'mem_we',
          'mem_adr',
          'mem_dat_w',
          'mem_sel',
          'mem_ack',
          'mem_dat_r',
        ], device: spec.name),
      );
    }
    final ecp5 = _isEcp5(target);
    final ckHz = _ckHz(spec, ctx, ecp5);
    final separate = _separateOsc(spec, ctx);
    final sourceHz = spec.get<int>('oscfreq');
    final clocks = ecp5
        ? _ecp5Clocks(spec, ctx).clocks
        : _xilinxClocks(spec, ctx);
    if (clocks == null) {
      throw StateError('${spec.name}: no legal PLL setting for $ckHz Hz');
    }
    final ckMhz = clocks.ckMhz;
    final ctrlMhz = clocks.ctrlMhz;
    final board = _ddrBoard(
      part,
      tCkPs: (1e6 / ckMhz).round(),
      runtimeTrain: runtime,
    );
    final ddr = HarborDdr3(
      protocol: ctx.fabric,
      board: board,
      baseAddress: spec.address!,
      clockHz: (ctrlMhz * 1e6).round(),
      busAddressWidth: addressWidth,
      busDataWidth: dataWidth,
      target: target,
      ddrCkMhz: ecp5 ? null : ckMhz,
      outstanding: ecp5 || ctx.fabric == HarborFabricKind.wishbone
          ? null
          : spec.get<int?>('outstanding'),
      idWidth: ctx.memoryIdWidth,
      exclusive: ctx.memoryExclusive,
      idelayCtrl: false,
      name: spec.name,
    );
    final spd = board.config.spd;
    final ddrBoardPins = HarborBoard.get(_ddrBoardPreset[part]!).pins.keys;
    final vccio = ddrBoardPins.where((k) => k.startsWith('ddr_vccio[')).length;
    final gnd = ddrBoardPins.where((k) => k.startsWith('ddr_gnd[')).length;
    final dramPorts = [
      for (final p in _ddrPads)
        if (board.config.chipSelect || p != 'sdram_cs_n') p,
      if (!ecp5) 'sdram_dqs_n',
    ];
    for (final p in dramPorts) {
      ddr.port(p);
    }
    return HarborDeviceParts(
      peripheral: ddr,
      pins: [
        for (final p in dramPorts) HarborDevicePin(p, p),
        if (!ecp5 && spd?.muxResetPin != null)
          const HarborDevicePin('mux_reset_n', 'i2c_mux_reset_n'),
      ],
      extraPorts: [
        if (ecp5) ...[
          'ddr_cal_failed',
          if (vccio > 0) 'ddr_vccio',
          if (gnd > 0) 'ddr_gnd',
        ] else if (spd != null) ...[
          'i2c_scl',
          'i2c_sda',
        ],
      ],
      extra: (soc) {
        final sys = soc.clockDomain('sys');
        if (sys == null) {
          throw StateError('${spec.name}: DDR3 needs the sys clock domain');
        }
        final Logic source;
        if (separate) {
          if (!soc.inputs.containsKey('ddr_osc')) {
            soc.createPort('ddr_osc', PortDirection.input);
          }
          source = soc.input('ddr_osc');
        } else {
          source = soc.input('clk');
        }
        if (ecp5) {
          final tree = buildEcp5Ddr3ClockTree(
            soc,
            source: source,
            sourceHz: sourceHz,
            ddrCkHz: ckHz,
          );
          ddr.input('ddr_clk').srcConnection! <= tree.controllerClk;
          ddr.input('ddr_reset').srcConnection! <=
              harborCdcJoinReset(
                tree.controllerClk,
                sys.reset,
                ~tree.locked,
                name: 'ddr_rst',
              );
          ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
          ddr.input('ddr_locked').srcConnection! <= tree.locked;
          soc.createPort('ddr_cal_failed', PortDirection.output);
          soc.output('ddr_cal_failed') <= ~ddr.output('cal_failed');
          if (vccio > 0) {
            soc.createPort('ddr_vccio', PortDirection.output, width: vccio);
            soc.output('ddr_vccio') <= ~Const(0, width: vccio);
          }
          if (gnd > 0) {
            soc.createPort('ddr_gnd', PortDirection.output, width: gnd);
            soc.output('ddr_gnd') <= Const(0, width: gnd);
          }
          return;
        }
        final existing = soc.xilinxDdr3Clocks;
        if (existing != null &&
            ((existing.ddrCkMhz - ckMhz).abs() > 0.01 ||
                (existing.controllerClkMhz - ctrlMhz).abs() > 0.01)) {
          throw StateError(
            '${spec.name}: the SoC DDR3 clock tree runs CK at '
            '${existing.ddrCkMhz} MHz and the controller at '
            '${existing.controllerClkMhz} MHz, the device needs $ckMhz MHz '
            'and $ctrlMhz MHz',
          );
        }
        final tree =
            existing ??
            buildXilinxDdr3ClockTree(
              soc,
              source: source,
              sourceHz: sourceHz,
              ddrCkHz: ckHz,
              idelayRefHz: 200000000,
              dqsPhaseDeg: 180.0,
              alignedDqClkDiv: board.xilinx?.alignedDqClkDiv ?? false,
              name: 'ddr3clk',
            );
        soc.useDdr3IdelayRef(tree);
        ddr.input('ddr_clk').srcConnection! <= tree.controllerClk;
        ddr.input('ddr_reset').srcConnection! <=
            harborCdcJoinReset(
              tree.controllerClk,
              sys.reset,
              ~tree.locked,
              name: 'ddr_rst',
            );
        ddr.input('ddr_ck_fast').srcConnection! <= tree.ddrCk;
        ddr.input('ddr_ck90_fast').srcConnection! <= tree.ddrCk90;
        if (spd != null) {
          for (final line in const ['scl', 'sda']) {
            soc.createPort('i2c_$line', PortDirection.inOut);
            final pad = soc.inOut('i2c_$line');
            HarborOpenDrainPad(
              oe: ddr.output('i2c_${line}_oe'),
              pad: pad,
              name: 'i2c_${line}_pad',
            );
            ddr.input('i2c_${line}_in').srcConnection! <= pad;
          }
        }
      },
    );
  }
}

/// Registers the memory devices through [register].
void registerMemoryDevices(void Function(HarborDevice) register) {
  register(HarborFlashDevice());
  register(HarborSdramDevice());
  register(HarborDramDevice());
}
