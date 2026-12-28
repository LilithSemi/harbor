import '../../bus/bus.dart' show BusAddressRange;
import '../../peripherals/display.dart';
import '../../peripherals/harbor_sdram.dart';
import '../../peripherals/pcie/pcie_endpoint.dart';
import '../../peripherals/scanout_display.dart';
import '../../peripherals/sdram_config.dart';
import '../pcie_soc.dart';
import '../scanout_display_soc.dart';
import '../target.dart';
import 'device.dart';
import 'device_context.dart';

const _displayFormats = [
  HarborPixelFormat.rgb565,
  HarborPixelFormat.xrgb8888,
  HarborPixelFormat.argb8888,
];

/// A display that scans its framebuffer from the SDR SDRAM.
class HarborDisplayDevice extends HarborDevice {
  @override
  String get type => 'display';
  @override
  int? get defaultSize => HarborScanoutDisplay.windowBytes;
  @override
  int interrupts(HarborDeviceSpec spec) => 1;
  @override
  List<HarborDeviceParam> get params => [
    const HarborDeviceParam.string(
      'res',
      doc: 'Active resolution as WxH, for example 640x480. Required.',
    ),
    const HarborDeviceParam.integer(
      'fb',
      doc:
          'Framebuffer address. Without it the firmware places the '
          'framebuffer and the display is off after a reset.',
      min: 0,
    ),
    HarborDeviceParam.enumeration(
      'out',
      doc: 'Display output. The scanout display drives dvi.',
      allowed: [HarborDisplayInterface.dvi.name],
      defaultValue: HarborDisplayInterface.dvi.name,
    ),
    const HarborDeviceParam.flag(
      'scanout',
      doc: 'Starts the scanout after a reset. Needs fb.',
    ),
    const HarborDeviceParam.integer(
      'pixelhz',
      doc: 'Pixel clock in Hz. Without it the clock of the video mode.',
      min: 1,
    ),
    HarborDeviceParam.enumeration(
      'format',
      doc: 'Pixel format of the framebuffer.',
      allowed: [for (final f in _displayFormats) f.name],
      defaultValue: HarborPixelFormat.rgb565.name,
    ),
  ];

  /// The width and height of the `res` value, or null when it is not WxH.
  static ({int width, int height})? parseResolution(String? value) {
    final wh = value?.split('x');
    if (wh == null || wh.length != 2) return null;
    final width = int.tryParse(wh[0]);
    final height = int.tryParse(wh[1]);
    if (width == null || height == null || width <= 0 || height <= 0) {
      return null;
    }
    return (width: width, height: height);
  }

  /// The named video mode of a resolution. Another resolution gets short
  /// porches and a 25 MHz pixel clock.
  static HarborDisplayTiming timingFor(int width, int height) =>
      switch ((width, height)) {
        (640, 480) => const HarborDisplayTiming.vga640x480(),
        (800, 600) => const HarborDisplayTiming.svga800x600(),
        (1024, 768) => const HarborDisplayTiming.xga1024x768(),
        (1280, 720) => const HarborDisplayTiming.hd720(),
        (1920, 1080) => const HarborDisplayTiming.fhd1080(),
        _ => HarborDisplayTiming(
          hActive: width,
          hFrontPorch: 4,
          hSyncWidth: 4,
          hBackPorch: 4,
          vActive: height,
          vFrontPorch: 2,
          vSyncWidth: 2,
          vBackPorch: 2,
          pixelClock: 25000000,
        ),
      };

  static HarborDisplayTiming _timing(HarborDeviceSpec spec) {
    final res = parseResolution(spec.get<String?>('res'))!;
    return timingFor(res.width, res.height);
  }

  static int _pixelHz(HarborDeviceSpec spec) =>
      spec.get<int?>('pixelhz') ?? _timing(spec).pixelClock;

  static HarborPixelFormat _format(HarborDeviceSpec spec) =>
      _displayFormats.firstWhere((f) => f.name == spec.get<String>('format'));

  /// The scanout line that an sdram of [sdramClockHz] and [wordBytes] needs
  /// for the display of [spec].
  static HarborScanoutLine scanoutLine(
    HarborDeviceSpec spec, {
    required int sdramClockHz,
    required int wordBytes,
  }) => HarborScanoutLine.forMode(
    timing: _timing(spec),
    formats: [_format(spec)],
    pixelClockHz: _pixelHz(spec),
    sdramClockHz: sdramClockHz,
    wordBytes: wordBytes,
  );

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final res = spec.get<String?>('res');
    final fb = spec.get<int?>('fb');
    final sdrams = ctx.devices.where((d) => d.type == 'sdram').toList();
    return [
      if (res == null)
        spec.issue('needs res=WxH', key: 'res')
      else if (parseResolution(res) == null)
        spec.issue("'$res' is not WxH, for example 640x480", key: 'res'),
      if (spec.get<bool>('scanout') && fb == null)
        spec.issue(
          'scanout needs fb, because a display that the firmware places '
          'is off after a reset',
          key: 'scanout',
        ),
      if (ctx.devices.isNotEmpty && sdrams.isEmpty)
        spec.issue(
          'needs an sdram device to scan, the dram device has no scanout port',
        ),
      if (sdrams.isNotEmpty &&
          ctx.devices.toList().indexOf(sdrams.first) >
              ctx.devices.toList().indexOf(spec))
        spec.issue('the sdram must come before the display'),
      if (fb != null) ..._checkFramebuffer(spec, fb, sdrams),
    ];
  }

  List<HarborDeviceIssue> _checkFramebuffer(
    HarborDeviceSpec spec,
    int fb,
    List<HarborDeviceSpec> sdrams,
  ) {
    final issues = <HarborDeviceIssue>[];
    if (fb % 4096 != 0) {
      issues.add(spec.issue('fb must be a multiple of 4096', key: 'fb'));
    }
    final first = sdrams.firstOrNull;
    if (first == null) return issues;
    final base = first.address;
    final size = first.size;
    if (base == null || size == null) {
      issues.add(
        spec.issue(
          'the size of the sdram ${first.name} is not known, so fb cannot be '
          'checked',
          key: 'fb',
        ),
      );
      return issues;
    }
    final res = parseResolution(spec.get<String?>('res'));
    if (res == null) return issues;
    final timing = timingFor(res.width, res.height);
    final line = _format(spec).lineBytes(0, timing.hActive);
    final page = const HarborSdramConfig.as4c16m16sb6().pageBytes;
    final frame = (line + page - 1) ~/ page * page * timing.vActive;
    if (fb < base || fb + frame > base + size) {
      issues.add(
        spec.issue(
          'the frame of $frame bytes at fb must lie inside the sdram '
          '${first.name}, from 0x${base.toRadixString(16)} to 0x'
          '${(base + size).toRadixString(16)}',
          key: 'fb',
        ),
      );
    }
    return issues;
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final fb = spec.get<int?>('fb');
    final scanout = spec.get<bool>('scanout');
    final pixelHz = spec.get<int?>('pixelhz');
    return HarborDeviceParts(
      extraAtPosition: true,
      extra: (soc) {
        final sdram = soc.peripherals
            .whereType<HarborSdram>()
            .where((s) => s.scanoutPorts > 0)
            .firstOrNull;
        if (sdram == null) {
          throw StateError(
            '${spec.name}: a display needs an sdram device that has a '
            'scanout port',
          );
        }
        soc.addScanoutDisplay(
          sdram: sdram,
          timing: _timing(spec),
          formats: [_format(spec)],
          framebuffer: fb == null
              ? HarborFramebufferPlacement.firmware
              : HarborFramebufferPlacement.fixed,
          framebufferBase: fb,
          baseAddress: spec.address!,
          pixelClockHz: pixelHz,
          busAddressWidth: ctx.busAddressWidth ?? 32,
          busDataWidth: ctx.busDataWidth ?? 32,
          enableOnReset: scanout,
          name: spec.name,
        );
      },
    );
  }
}

const _pciePins = ['pcie_refclk_p', 'pcie_refclk_n', 'pcie_perst_n'];

bool _isPowerOfTwo(int v) => v > 0 && v & (v - 1) == 0;

/// An x1 PCIe endpoint with the DMA engine and the status registers. It has an
/// optional BAR2 memory window and an optional BAR4 register window.
class HarborPcieDevice extends HarborDevice {
  @override
  String get type => 'pcie';
  @override
  int? get defaultSize => 0x1000;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.integer(
      'window',
      doc: 'Fabric address where the BAR2 memory window starts.',
      min: 0,
    ),
    HarborDeviceParam.size(
      'windowsize',
      doc: 'Size of the BAR2 window and of the fabric range that it maps.',
    ),
    HarborDeviceParam.integer(
      'regwindow',
      doc: 'Fabric address where the BAR4 register window starts.',
      min: 0,
    ),
    HarborDeviceParam.size(
      'regwindowsize',
      doc: 'Size of the BAR4 window and of the fabric range that it maps.',
    ),
  ];

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final board = ctx.board;
    final missing = board == null
        ? const <String>[]
        : [
            for (final p in _pciePins)
              if (!board.pins.containsKey(p)) p,
            for (final p in const [
              'pcie_rxp',
              'pcie_rxn',
              'pcie_txp',
              'pcie_txn',
            ])
              if (!board.pcieLane0Pins.containsKey(p)) '$p[0]',
          ];
    return [
      if (spec.get<int?>('window') == null &&
          (ctx.dmaTargetRanges ?? const []).isEmpty)
        spec.issue(
          'the DMA reaches nothing, because the SoC has no DMA target ranges and '
          'the endpoint has no window',
        ),
      if (board == null)
        spec.issue('needs a board with PCIe pins')
      else if (missing.isNotEmpty)
        spec.issue('the board ${board.name} has no ${missing.join(', ')} pins'),
      if (ctx.target != null && ctx.target is! HarborFpgaTarget)
        spec.issue('needs an FPGA target'),
      ..._checkWindow(
        spec,
        'window',
        'windowsize',
        'a BAR needs a size, and there is no default worth guessing because '
            'the size is how much of the fabric a host can reach',
      ),
      ..._checkWindow(
        spec,
        'regwindow',
        'regwindowsize',
        'a BAR needs a size, and a size needs the fabric address it maps',
      ),
    ];
  }

  List<HarborDeviceIssue> _checkWindow(
    HarborDeviceSpec spec,
    String baseKey,
    String sizeKey,
    String reason,
  ) {
    final base = spec.get<int?>(baseKey);
    final bytes = spec.get<int?>(sizeKey);
    if (base == null) {
      return [
        if (bytes != null)
          spec.issue(
            '$sizeKey without $baseKey describes a BAR that decodes nothing, '
            'name where the window starts with $baseKey=<addr>',
            key: sizeKey,
          ),
      ];
    }
    if (bytes == null) {
      return [
        spec.issue(
          '$baseKey=<addr> needs $sizeKey=<bytes>: $reason',
          key: sizeKey,
        ),
      ];
    }
    return [
      if (!_isPowerOfTwo(bytes) || bytes < 4096)
        spec.issue(
          '$sizeKey is a PCI memory BAR, so it is a power of two of at least '
          '4K, got $bytes',
          key: sizeKey,
        ),
      if (base % 4 != 0)
        spec.issue(
          '$baseKey=0x${base.toRadixString(16)} is not a multiple of 4, and '
          'the completer maps whole words',
          key: baseKey,
        ),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final window = spec.get<int?>('window');
    final windowBytes = spec.get<int?>('windowsize');
    final regWindow = spec.get<int?>('regwindow');
    final regBytes = spec.get<int?>('regwindowsize');
    final ranges = <BusAddressRange>[...?ctx.dmaTargetRanges];
    if (window != null && windowBytes != null) {
      final end = window + windowBytes;
      if (!ranges.any((r) => r.start <= window && end <= r.end)) {
        ranges.add(BusAddressRange(window, windowBytes));
      }
    }
    final config = HarborPcieEndpointConfig(
      bar2Bytes: windowBytes ?? 0,
      bar4Bytes: regBytes ?? 0,
    );
    return HarborDeviceParts(
      extraAtPosition: true,
      extra: (soc) {
        soc.addPcieEndpoint(
          baseAddress: spec.address!,
          config: config,
          bar2Memory: window,
          bar4Memory: regWindow,
          memoryAddressWidth: ctx.busAddressWidth ?? 32,
          memoryDataWidth: ctx.busDataWidth ?? 32,
          memoryRanges: ranges,
          name: spec.name,
        );
      },
    );
  }
}

/// Registers the display and PCIe devices through [register].
void registerDisplayPcieDevices(void Function(HarborDevice) register) {
  register(HarborDisplayDevice());
  register(HarborPcieDevice());
}
