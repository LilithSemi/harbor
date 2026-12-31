import 'dart:math';

import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../bus/port/memory_port.dart';
import '../bus/port/memory_waist.dart';
import '../clock/cdc.dart' show harborInterruptFlop;
import '../clock/clock_domain.dart';
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import '../soc/target.dart';
import '../video/adv7511_initializer.dart';
import '../video/dual_clock_display.dart';
import 'display.dart';
import 'i2c_arbiter.dart' show HarborI2cArbiter;
import 'register_map.dart';

/// Who places the framebuffer of a [HarborScanoutDisplay].
enum HarborFramebufferPlacement {
  /// The build fixes the framebuffer pool. The device tree has a
  /// `reserved-memory` node for it and a `simple-framebuffer` node in
  /// `/chosen`, and FB_BASE resets to the pool base.
  fixed,

  /// The firmware places the framebuffer. The device tree has no
  /// `reserved-memory` node, no `simple-framebuffer` node and no
  /// `memory-region` on the display node. FB_BASE resets to 0 and the display
  /// is off after a reset.
  firmware,
}

/// A display with a register block, scanning an sdram through its scanout
/// port.
///
/// The module holds a [HarborDualClockDisplay] and the registers that drive
/// it. Software sets the enable bit and the framebuffer address, and the
/// display takes the change at the next frame start. The register port
/// runs on `clk`, the scanout port on `scan_clk` (the sdram `scan_clk`) and
/// the video on `pixel_clk` and `shift_clk`.
///
/// Each register has its own 8-byte slot, so a 32-bit access lands in the
/// low word on a 32-bit and on a 64-bit fabric. The window is 0x1000 bytes.
///
/// | offset | name        | access | content |
/// |--------|-------------|--------|---------|
/// | 0x00   | CTRL        | rw     | bit 0 enable |
/// | 0x08   | STATUS      | ro     | bit 0 running, 1 update pending, 2 underrun (sticky), 3 memory ready |
/// | 0x10   | FB_BASE     | rw     | framebuffer byte address, bits 1:0 read 0 |
/// | 0x18   | FB_STRIDE   | ro     | bytes from one line to the next |
/// | 0x20   | H_ACTIVE    | ro     | active pixels of a line |
/// | 0x28   | H_TIMING    | ro     | 9:0 front porch, 19:10 sync, 29:20 back porch, 30 sync high |
/// | 0x30   | V_ACTIVE    | ro     | active lines |
/// | 0x38   | V_TIMING    | ro     | like H_TIMING, in lines |
/// | 0x40   | INT_STATUS  | rw1c   | bit 0 vblank, bit 1 underrun, bit 2 bus error |
/// | 0x48   | INT_ENABLE  | rw     | one bit for each INT_STATUS bit |
/// | 0x50   | PIXEL_CLOCK | ro     | pixel clock in Hz |
/// | 0x58   | FORMAT      | rw     | pixel format code in use, see [harborPixelFormatBitOrder] |
/// | 0x60   | FORMATS     | ro     | bit n is set when format code n is supported |
/// | 0x68   | UNDERRUN_COUNT | ro  | 15:0 underruns since reset, saturating |
/// | 0x78   | ADV7511_STATUS | ro  | adv7511 build only, else 0. 7:0 status, 15:8 finished passes, 23:16 register 0x3E, 31:24 register 0x3D. See [HarborAdv7511Initializer.status] |
///
/// With [fabricMemory] the display reads the framebuffer through a memory
/// master port `fb` of the fabric kind, with bursts of [burstBeats] beats, so
/// it can read any memory of the SoC. It has no `rq_*`, `rd_*`, `scan_*` and
/// `init_done` ports, and the scanout runs on `clk`. Add it to a SoC with
/// `addMaster(display, busInterfaceName: 'fb', memory: true, realtime: true)`.
/// FB_STRIDE is a multiple of [burstBeats] words of the bus.
///
/// A write to CTRL or FB_BASE starts an update. The display copies CTRL,
/// FB_BASE and FORMAT together and takes them at the next frame start, so
/// write FORMAT first and FB_BASE last. A write to FORMAT with a code that
/// the build does not support changes nothing. FB_BASE, FB_STRIDE and
/// FORMAT read the value that the display uses now, so they change at the
/// frame start after the write. CTRL reads the last written value. STATUS
/// bit 1 is high from the write until the frame start, and an update that
/// comes while it is high waits for it. It stays high while the pixel clock
/// is stopped.
///
/// FB_STRIDE is read only. A scanout port needs each line to start on a new
/// sdram row, so the only legal stride is the one from
/// [HarborSdram.scanoutStride] for the format. A build with more than one
/// format gives the stride of the format in use.
///
/// The display runs only when the sdram is ready: the register block ANDs
/// the enable bit with `init_done` when the build has that input. STATUS bit
/// 3 shows it, and bit 0 shows the enable that the display took.
///
/// The input `error_in` is a one clock pulse for a bus error on a
/// framebuffer read. It sets INT_STATUS bit 2 and STATUS bit 4, with the
/// pulse of the display for a memory waist build. The sdram scanout port has
/// no error response, so a SoC with that port ties it to 0.
///
/// INT_STATUS bit 0 sets at the start of each vertical blank. Bit 1 sets
/// when the display reports an underrun, and is also STATUS bit 2. A write
/// of 1 to a bit clears it. `interrupt` is high while a bit of INT_STATUS
/// and INT_ENABLE is high.
///
/// FB_BASE is 0x0 after a reset unless the build has [framebufferBase],
/// which is the reset value. The display is off after a reset unless
/// [enableOnReset] is set.
class HarborScanoutDisplay extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborReservedMemoryProvider {
  /// Size of the register window in bytes.
  static const windowBytes = 0x1000;

  static const ctrlOffset = 0x00;
  static const statusOffset = 0x08;
  static const fbBaseOffset = 0x10;
  static const fbStrideOffset = 0x18;
  static const hActiveOffset = 0x20;
  static const hTimingOffset = 0x28;
  static const vActiveOffset = 0x30;
  static const vTimingOffset = 0x38;
  static const intStatusOffset = 0x40;
  static const intEnableOffset = 0x48;
  static const pixelClockOffset = 0x50;
  static const formatOffset = 0x58;
  static const formatsOffset = 0x60;
  static const underrunCountOffset = 0x68;
  static const adv7511StatusOffset = 0x78;

  /// STATUS bit: the display took the enable bit.
  static const statusRunning = 1 << 0;

  /// STATUS bit: an update waits for the next frame start.
  static const statusUpdatePending = 1 << 1;

  /// STATUS bit: an underrun happened, until a write to INT_STATUS clears it.
  static const statusUnderrun = 1 << 2;

  /// STATUS bit: the sdram finished its init.
  static const statusMemoryReady = 1 << 3;

  /// INT_STATUS bit: a vertical blank started.
  static const intVblank = 1 << 0;

  /// INT_STATUS bit: the display ran out of data.
  static const intUnderrun = 1 << 1;

  /// INT_STATUS bit: a read of the framebuffer ended with a bus error.
  static const intBusError = 1 << 2;

  /// STATUS bit: a bus error happened, until a write to INT_STATUS clears it.
  static const statusBusError = 1 << 4;

  /// The pixel formats a scanout display can show.
  static const supportedFormats = [
    HarborPixelFormat.rgb565,
    HarborPixelFormat.xrgb8888,
    HarborPixelFormat.argb8888,
  ];

  /// Default of the pixel clock tolerance, 1%. It takes the 25.0 MHz of an
  /// ECP5 with a 25 MHz source for the 25.175 MHz of 640x480, 0.7% low.
  static const pixelClockTolerancePpm = 10000;

  /// The PLL clock config for the shift and pixel clocks of a display. One
  /// PLL makes both: the shift clock, 5 times the pixel clock, on CLKOP and
  /// the pixel clock on CLKOS. Give it to [HarborSoC.new] in `clocks`, or let
  /// [HarborSocScanoutDisplay.addScanoutDisplay] add it. On [target] the
  /// pixel clock is the one of [reachablePixelClock], so the PLL can make
  /// both rates exactly.
  static HarborClockConfig clockConfig({
    required int pixelClockHz,
    required int sourceClockHz,
    required HarborDeviceTarget? target,
    int tolerancePpm = pixelClockTolerancePpm,
    String shiftName = 'shift',
    String pixelName = 'pixel',
  }) {
    final pixel = target == null
        ? pixelClockHz
        : reachablePixelClock(
            target,
            sourceClockHz,
            pixelClockHz,
            tolerancePpm,
          );
    return HarborClockConfig(
      name: shiftName,
      rate: HarborFixedClockRate(pixel * 5),
      sourceFrequency: sourceClockHz,
      coClkosSecondary: (name: pixelName, frequency: pixel, tolerancePpm: 0),
    );
  }

  /// The pixel clock of an ECP5 PLL or a Xilinx 7-series PLLE2 that is nearest
  /// to [wantHz] and that has a shift clock of exactly 5 times its rate from
  /// [sourceHz] on the same PLL. Other targets keep [wantHz]. Throws when the
  /// nearest clock is more than [tolerancePpm] away.
  static int reachablePixelClock(
    HarborDeviceTarget target,
    int sourceHz,
    int wantHz,
    int tolerancePpm,
  ) {
    if (target is! HarborFpgaTarget) return wantHz;
    final String vendor;
    final candidates = <int>{};
    final void Function(int pixel) solve;
    switch (target.vendor) {
      case HarborFpgaVendor.ecp5:
        vendor = 'ECP5';
        for (var div = 1; div <= 128; div++) {
          for (var mult = 1; mult <= 80; mult++) {
            final shift = sourceHz * mult;
            if (shift % (div * 5) == 0) candidates.add(shift ~/ (div * 5));
          }
        }
        solve = (pixel) => HarborClockGenerator.ecp5CoSecondaryDividers(
          sourceHz,
          5 * pixel,
          pixel,
        );
      case HarborFpgaVendor.vivado || HarborFpgaVendor.openXc7:
        vendor = 'Xilinx';
        // A VCO of sourceHz * mult / div, the shift clock on CLKOUT0 at VCO / o
        // and the pixel clock on CLKOUT1 at VCO / 5o.
        for (var div = 1; div <= 56; div++) {
          for (var mult = 2; mult <= 64; mult++) {
            if (sourceHz * mult % div != 0) continue;
            final vco = sourceHz * mult ~/ div;
            for (var o = 1; 5 * o <= 128; o++) {
              if (vco % (5 * o) == 0) candidates.add(vco ~/ (5 * o));
            }
          }
        }
        solve = (pixel) => HarborClockGenerator.xilinxPllGroupSolve(sourceHz, [
          5 * pixel,
          pixel,
        ]);
      default:
        return wantHz;
    }
    final ordered = candidates.toList()
      ..sort((a, b) => (a - wantHz).abs().compareTo((b - wantHz).abs()));
    for (final pixel in ordered) {
      try {
        solve(pixel);
      } on ArgumentError {
        continue;
      }
      final ppm = (pixel - wantHz).abs() * 1000000 / wantHz;
      if (ppm > tolerancePpm) {
        throw ArgumentError(
          'no $vendor PLL setting makes a pixel clock of $wantHz Hz from '
          '$sourceHz Hz within $tolerancePpm ppm, the nearest is $pixel Hz '
          '(${ppm.toStringAsFixed(0)} ppm)',
        );
      }
      return pixel;
    }
    throw ArgumentError(
      'no $vendor PLL setting makes a pixel clock of $wantHz Hz from $sourceHz Hz',
    );
  }

  /// Base address of the register window.
  final int baseAddress;

  /// The video mode. The pixel clock is the real rate of `pixel_clk`.
  final HarborDisplayTiming timing;

  /// The formats of the build. The first one is the format after a reset.
  final List<HarborPixelFormat> formats;

  /// Bytes from one line to the next, for each of [formats].
  final List<int> strides;

  /// First byte of the framebuffer region, and the reset value of FB_BASE.
  final int framebufferBase;

  /// Size of the framebuffer region in bytes.
  final int framebufferSize;

  /// The sdram span that the scanout port reads, or null when unknown. It is
  /// the `harbor,scanout-memory` property of the node, so the firmware can
  /// place the framebuffer where the display can read it.
  final BusAddressRange? scanoutMemory;

  /// Who places the framebuffer, see [HarborFramebufferPlacement].
  final HarborFramebufferPlacement placement;

  /// True when the node tree has a `simple-framebuffer` node for the
  /// region, for the firmware and early boot.
  final bool simpleFramebuffer;

  /// True when the display is on after a reset.
  final bool enableOnReset;

  /// True when the display reads the framebuffer through the memory master
  /// port [fb] and has no sdram scanout port.
  final bool fabricMemory;

  /// Beats of a framebuffer burst, with [fabricMemory].
  final int burstBeats;

  /// The memory master port of a build with [fabricMemory].
  late final HarborMemoryMasterPort fb;

  /// True when the build has the `init_done` input.
  final bool gateOnInitDone;

  /// Label of the reserved memory node.
  String get reservedLabel =>
      '${name}_fb'.replaceAll(RegExp('[^a-zA-Z0-9_]'), '_');

  /// Address width of the register port. It is the width of the fabric.
  final int busAddressWidth;

  /// Data width of the register port, the width of the fabric. The registers
  /// are 32 bits wide and sit in the low word.
  final int busDataWidth;

  /// Bus slave port.
  late final BusSlavePort bus;

  /// The display behind the registers.
  late final HarborDualClockDisplay display;

  /// Interrupt output.
  Logic get interrupt => output('interrupt');

  /// The display took the enable bit.
  Logic get running => output('running');

  /// An update waits for the next frame start.
  Logic get updatePending => output('update_pending');

  /// An underrun happened and INT_STATUS did not clear it.
  Logic get underrun => output('underrun');

  /// Underruns since reset, saturating at 0xffff (UNDERRUN_COUNT).
  Logic get underrunCount => output('underrun_count');

  /// A bus error happened and INT_STATUS did not clear it.
  Logic get busError => output('bus_error');

  /// The sdram finished its init (STATUS bit 3).
  Logic get memReady => output('mem_ready');

  /// The four serialized video lanes, ordered blue, green, red, clock.
  Logic get gpdi => output('gpdi');

  /// The video output of the build. The default is [HarborDisplayInterface.dvi].
  final HarborDisplayInterface outputType;

  /// Clock of the register port in Hz. An adv7511 build divides it down to
  /// get the I2C clock.
  final int? busClockHz;

  /// Clocks between two passes of the ADV7511 initializer, or null for 100 ms
  /// of [busClockHz].
  final int? adv7511RepeatCycles;

  /// The ADV7511 initializer shares the I2C bus through a
  /// [HarborI2cArbiter]. The display then has no I2C pads. It has the
  /// `adv_scl_oe`, `adv_sda_oe` and `adv_i2c_request` outputs and the
  /// `adv_scl_in`, `adv_sda_in` and `adv_i2c_grant` inputs.
  final bool sharedI2c;

  /// The ADV7511 initializer, null unless the build has an adv7511 output.
  late final HarborAdv7511Initializer? initializer;

  /// ADV7511 status, see [HarborAdv7511Initializer.status].
  Logic get adv7511Status => output('adv7511_status');

  /// High when the last ADV7511 pass ended with no NACK and the chip ID read
  /// back. It does not need a monitor.
  Logic get adv7511Ready => output('adv7511_ready');

  HarborScanoutDisplay({
    required this.baseAddress,
    required this.timing,
    this.formats = const [HarborPixelFormat.rgb565],
    required this.strides,
    required this.framebufferBase,
    required this.framebufferSize,
    required HarborDeviceTarget target,
    this.scanoutMemory,
    this.placement = HarborFramebufferPlacement.fixed,
    this.simpleFramebuffer = true,
    this.enableOnReset = false,
    bool? gateOnInitDone,
    this.fabricMemory = false,
    this.burstBeats = 16,
    this.outputType = HarborDisplayInterface.dvi,
    this.busClockHz,
    this.adv7511RepeatCycles,
    this.sharedI2c = false,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    this.busAddressWidth = 12,
    this.busDataWidth = 32,
    bool crossFabricClock = false,
    super.name = 'display',
  }) : gateOnInitDone = gateOnInitDone ?? !fabricMemory,
       super(
         harborStableDefinitionName('HarborScanoutDisplay', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: busAddressWidth,
             dataWidth: busDataWidth,
             cross: crossFabricClock,
           ),
           'f${formats.map(harborPixelFormatBitOrder.indexOf).join('x')}',
           's${strides.join('x')}',
           'h${timing.hActive}_${timing.hFrontPorch}_${timing.hSyncWidth}_'
               '${timing.hBackPorch}${timing.hSyncPositive ? 'p' : 'n'}',
           'v${timing.vActive}_${timing.vFrontPorch}_${timing.vSyncWidth}_'
               '${timing.vBackPorch}${timing.vSyncPositive ? 'p' : 'n'}',
           'c${timing.pixelClock}',
           'b${framebufferBase.toRadixString(16)}',
           if (placement == HarborFramebufferPlacement.firmware) 'fw',
           if (enableOnReset) 'on',
           if (gateOnInitDone ?? !fabricMemory) 'g',
           if (fabricMemory) 'fm$burstBeats',
           if (outputType == HarborDisplayInterface.adv7511)
             'adv${busClockHz}_$adv7511RepeatCycles',
           if (outputType == HarborDisplayInterface.adv7511 && sharedI2c) 'si',
           target is HarborFpgaTarget ? target.vendor.name : 'generic',
         ]),
       ) {
    _check();
    if (fabricMemory && this.gateOnInitDone) {
      throw ArgumentError(
        'a display with fabricMemory reads the fabric, which has no init_done '
        'to gate on',
      );
    }
    if (fabricMemory && crossFabricClock) {
      throw ArgumentError(
        'a display with fabricMemory runs its fb port on the clk of the '
        'register port, so crossFabricClock is not supported',
      );
    }
    final multi = formats.length > 1;
    final adv7511 = outputType == HarborDisplayInterface.adv7511;
    if (outputType != HarborDisplayInterface.dvi && !adv7511) {
      throw ArgumentError.value(
        outputType,
        'outputType',
        'a scanout display drives dvi or adv7511',
      );
    }
    if (adv7511 && busClockHz == null) {
      throw ArgumentError.notNull('busClockHz');
    }

    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    createPort('pixel_clk', PortDirection.input);
    createPort('pixel_reset', PortDirection.input);
    createPort('shift_clk', PortDirection.input);
    createPort('shift_reset', PortDirection.input);
    if (!fabricMemory) {
      createPort('scan_clk', PortDirection.input);
      createPort('scan_reset', PortDirection.input);
      createPort('rq_ready', PortDirection.input);
      createPort('rd_valid', PortDirection.input);
      createPort('rd_data', PortDirection.input, width: 16);
      if (this.gateOnInitDone) createPort('init_done', PortDirection.input);
      createPort('error_in', PortDirection.input);
    }

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: busAddressWidth,
      dataWidth: busDataWidth,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );
    final clk = input('clk');
    final reset = bus.reset;

    final fmtBits = max(1, (formats.length - 1).bitLength);
    int abi(HarborPixelFormat f) => harborPixelFormatBitOrder.indexOf(f);

    // Low bits of the word address that FB_BASE ignores.
    final alignBits = fabricMemory ? (busDataWidth ~/ 8).bitLength - 3 : 0;
    final resetFb = framebufferBase >> 2;
    final enableStage = Logic(name: 'enable_stage');
    final fbStage = Logic(name: 'fb_stage', width: 30);
    final fmtStage = Logic(name: 'fmt_stage', width: fmtBits);
    final snapFb = Logic(name: 'fb_snap', width: 30);
    final snapFmt = Logic(name: 'fmt_snap', width: fmtBits);
    final activeFb = Logic(name: 'fb_active', width: 30);
    final activeFmt = Logic(name: 'fmt_active', width: fmtBits);
    final dirty = Logic(name: 'dirty');
    final update = Logic(name: 'update');
    final pendingPrev = Logic(name: 'pending_prev');
    final vblankFlag = Logic(name: 'int_vblank');
    final underrunFlag = Logic(name: 'int_underrun');
    final busErrorFlag = Logic(name: 'int_bus_error');
    final intStatus = [busErrorFlag, underrunFlag, vblankFlag].concat();
    final intEnable = Logic(name: 'int_enable', width: 3);
    final vblankPrev = Logic(name: 'vblank_prev');
    final underrunPrev = Logic(name: 'underrun_prev');
    final enablePrev = Logic(name: 'enable_prev');

    // The sdram init flag crosses into the register clock.
    Logic memReady;
    if (this.gateOnInitDone) {
      memReady = input('init_done');
      for (var i = 0; i < 2; i++) {
        memReady = flop(clk, memReady, reset: reset).named('init_done_sync$i');
      }
    } else {
      memReady = Const(1);
    }
    final enableEff = (enableStage & memReady).named('enable_eff');

    Logic byFormat(Logic sel, List<int> values, int width) {
      if (!multi) return Const(values.first, width: width);
      Logic out = Const(values.last, width: width);
      for (var i = values.length - 2; i >= 0; i--) {
        out = mux(sel.eq(i), Const(values[i], width: width), out);
      }
      return out;
    }

    final stagePitch = byFormat(fmtStage, strides, 32).named('stage_pitch');
    final activeStride = byFormat(
      activeFmt,
      strides,
      32,
    ).named('active_stride');
    final activeCode = byFormat(activeFmt, [
      for (final f in formats) abi(f),
    ], 8).named('active_code');

    if (fabricMemory) {
      fb = HarborMemoryMasterPort.create(
        module: this,
        name: 'fb',
        kind: fabricKind,
        config: HarborMemoryWaistConfig(
          addressWidth: 32,
          dataWidth: busDataWidth,
          idWidth: 1,
          outstanding: 2,
        ),
        clk: clk,
        reset: input('reset'),
        readOnly: true,
      );
    }

    display = HarborDualClockDisplay(
      target: target,
      timing: timing,
      pixelClk: input('pixel_clk'),
      pixelReset: input('pixel_reset'),
      shiftClk: input('shift_clk'),
      shiftReset: input('shift_reset'),
      sysClk: fabricMemory ? clk : input('scan_clk'),
      sysReset: fabricMemory ? reset : input('scan_reset'),
      controlClk: clk,
      controlReset: reset,
      enable: enableEff,
      update: update,
      fbBase: [fbStage, Const(0, width: 2)].concat(),
      memory: fabricMemory ? fb.waist : null,
      burstWords: burstBeats,
      rqReady: fabricMemory ? null : input('rq_ready'),
      rdValid: fabricMemory ? null : input('rd_valid'),
      rdData: fabricMemory ? null : input('rd_data'),
      lineStride: multi ? null : strides.first,
      formats: formats,
      formatSel: multi ? fmtStage : null,
      planePitch: multi ? [stagePitch] : const [],
      outputType: outputType,
    );

    if (!fabricMemory) {
      addOutput('rq_valid') <= display.rqValid;
      addOutput('rq_addr', width: 32) <= display.rqAddr;
      addOutput('rq_words', width: display.rqWords.width) <= display.rqWords;
    }
    if (adv7511) {
      addOutput('adv_d', width: 16) <= display.output('adv_d');
      addOutput('adv_de') <= display.output('adv_de');
      addOutput('adv_hsync') <= display.output('adv_hsync');
      addOutput('adv_vsync') <= display.output('adv_vsync');
      addOutput('adv_clk') <= display.output('adv_clk');
      addOutput('adv7511_status', width: 8);
      if (sharedI2c) {
        createPort('adv_scl_in', PortDirection.input);
        createPort('adv_sda_in', PortDirection.input);
        createPort('adv_i2c_grant', PortDirection.input);
        final init = HarborAdv7511Initializer(
          clk: clk,
          reset: reset,
          sclIn: input('adv_scl_in'),
          sdaIn: input('adv_sda_in'),
          grant: input('adv_i2c_grant'),
          clockFrequency: busClockHz!,
          repeatCycles: adv7511RepeatCycles,
        );
        initializer = init;
        addOutput('adv_scl_oe') <= init.sclOe;
        addOutput('adv_sda_oe') <= init.sdaOe;
        addOutput('adv_i2c_request') <= init.output('request');
        output('adv7511_status') <= init.status;
      } else {
        createPort('adv_scl', PortDirection.inOut);
        createPort('adv_sda', PortDirection.inOut);
        addOutput('adv_mux_reset_n');
        final scl = inOut('adv_scl');
        final sda = inOut('adv_sda');
        final init = HarborAdv7511Initializer(
          clk: clk,
          reset: reset,
          sclIn: scl,
          sdaIn: sda,
          clockFrequency: busClockHz!,
          repeatCycles: adv7511RepeatCycles,
        );
        initializer = init;
        HarborOpenDrainPad(oe: init.sclOe, pad: scl, name: 'scl_pad');
        HarborOpenDrainPad(oe: init.sdaOe, pad: sda, name: 'sda_pad');
        output('adv_mux_reset_n') <= init.muxResetN;
        output('adv7511_status') <= init.status;
      }
      final s = output('adv7511_status');
      addOutput('adv7511_ready') <= s[5] & s[3] & ~s[4];
    } else {
      initializer = null;
      addOutput('gpdi', width: 4) <= display.gpdi;
      if (display.tryOutput('gpdi_n') != null) {
        addOutput('gpdi_n', width: 4) <= display.gpdiN;
      }
    }
    addOutput('interrupt');
    addOutput('running') <= display.active;
    addOutput('update_pending');
    addOutput('underrun');
    addOutput('underrun_count', width: 16);
    addOutput('bus_error');
    addOutput('mem_ready');

    final pending = display.updatePending;
    final anyPending = (pending | dirty | update).named('any_pending');
    output('update_pending') <= anyPending;
    final vblankEvent = display.vblank & ~vblankPrev;
    final busErrorEvent =
        (fabricMemory ? display.busError : display.busError | input('error_in'))
            .named('bus_error_event');
    final underrunCounter = Logic(name: 'underrun_counter', width: 16);
    // The display counts late and skipped lines. Without that count, the
    // register block counts frames of an underrun.
    final lineCount =
        display.tryOutput('underrun_count') ??
        display.tryOutput('plane_underrun_count_0');
    final underrunEvent = display.underrun & ~underrunPrev;
    output('interrupt') <=
        harborInterruptFlop(
          clk,
          reset,
          (intStatus & intEnable).or(),
          cross: crossFabricClock,
        );
    output('underrun') <= underrunFlag;
    output('underrun_count') <= (lineCount ?? underrunCounter);
    output('bus_error') <= busErrorFlag;
    output('mem_ready') <= memReady;

    final statusWord = [
      Const(0, width: 27),
      busErrorFlag,
      memReady,
      underrunFlag,
      anyPending,
      display.active,
    ].concat();

    final writeAny = bus.stb & ~bus.ack & bus.we;
    Logic writeAt(int offset, {int bytes = 4}) =>
        writeAny &
        bus.windowAddr(windowBytes).eq(Const(offset, width: 12)) &
        bus.selAny(offset, bytes);
    final writeCtrl = writeAt(ctrlOffset, bytes: 1).named('write_ctrl');
    final writeFb = writeAt(fbBaseOffset).named('write_fb_base');
    final formatCode = bus.dataIn.getRange(0, 8);

    final fbMerged = bus.selMerge(
      [fbStage, Const(0, width: 2)].concat(),
      fbBaseOffset,
    );
    final intClear = bus.selMasked(intStatusOffset, 3);
    final intMerged = bus.selMerge(intEnable, intEnableOffset);

    final fire = (dirty & ~pending & ~update).named('update_fire');
    final took = (pendingPrev & ~pending).named('update_took');
    final enableChanged = (enableEff ^ enablePrev).named('enable_changed');

    Sequential(
      clk,
      reset: reset,
      resetValues: {
        enableStage: enableOnReset ? 1 : 0,
        fbStage: resetFb,
        fmtStage: 0,
        snapFb: resetFb,
        snapFmt: 0,
        activeFb: resetFb,
        activeFmt: 0,
        dirty: 0,
        update: 0,
        pendingPrev: 0,
        vblankFlag: 0,
        underrunFlag: 0,
        busErrorFlag: 0,
        intEnable: 0,
        vblankPrev: 0,
        underrunPrev: 0,
        enablePrev: 0,
        underrunCounter: 0,
      },
      [
        update < fire,
        pendingPrev < pending,
        vblankPrev < display.vblank,
        underrunPrev < display.underrun,
        enablePrev < enableEff,
        If(fire, then: [dirty < Const(0)]),
        If(writeCtrl | writeFb | enableChanged, then: [dirty < Const(1)]),
        If(update, then: [snapFb < fbStage, snapFmt < fmtStage]),
        If(took, then: [activeFb < snapFb, activeFmt < snapFmt]),
        If(writeCtrl, then: [enableStage < bus.dataIn[0]]),
        // A 64 bit waist reads whole beats, so FB_BASE keeps no bit below the
        // beat.
        If(
          writeFb,
          then: [
            fbStage <
                (alignBits == 0
                    ? fbMerged.getRange(2, 32)
                    : [
                        fbMerged.getRange(2 + alignBits, 32),
                        Const(0, width: alignBits),
                      ].concat()),
          ],
        ),
        if (multi)
          If(
            writeAt(formatOffset, bytes: 1),
            then: [
              for (var i = 0; i < formats.length; i++)
                If(
                  formatCode.eq(Const(abi(formats[i]), width: 8)),
                  then: [fmtStage < Const(i, width: fmtBits)],
                ),
            ],
          ),
        // A set wins over a clear in the same clock.
        If(
          writeAt(intStatusOffset),
          then: [
            If(intClear[0], then: [vblankFlag < Const(0)]),
            If(intClear[1], then: [underrunFlag < Const(0)]),
            If(intClear[2], then: [busErrorFlag < Const(0)]),
          ],
        ),
        If(vblankEvent, then: [vblankFlag < Const(1)]),
        If(underrunEvent, then: [underrunFlag < Const(1)]),
        If(
          underrunEvent & underrunCounter.neq(Const(0xffff, width: 16)),
          then: [underrunCounter < underrunCounter + 1],
        ),
        If(busErrorEvent, then: [busErrorFlag < Const(1)]),
        If(writeAt(intEnableOffset), then: [intEnable < intMerged]),
      ],
    );

    final readData = Logic(name: 'read_data', width: 32);
    Combinational([
      readData < Const(0, width: 32),
      Case(bus.windowAddr(windowBytes), [
        CaseItem(Const(ctrlOffset, width: 12), [
          readData < enableStage.zeroExtend(32),
        ]),
        CaseItem(Const(statusOffset, width: 12), [readData < statusWord]),
        CaseItem(Const(fbBaseOffset, width: 12), [
          readData < [activeFb, Const(0, width: 2)].concat(),
        ]),
        CaseItem(Const(fbStrideOffset, width: 12), [readData < activeStride]),
        CaseItem(Const(hActiveOffset, width: 12), [
          readData < Const(timing.hActive, width: 32),
        ]),
        CaseItem(Const(hTimingOffset, width: 12), [
          readData <
              Const(
                _timingWord(
                  timing.hFrontPorch,
                  timing.hSyncWidth,
                  timing.hBackPorch,
                  timing.hSyncPositive,
                ),
                width: 32,
              ),
        ]),
        CaseItem(Const(vActiveOffset, width: 12), [
          readData < Const(timing.vActive, width: 32),
        ]),
        CaseItem(Const(vTimingOffset, width: 12), [
          readData <
              Const(
                _timingWord(
                  timing.vFrontPorch,
                  timing.vSyncWidth,
                  timing.vBackPorch,
                  timing.vSyncPositive,
                ),
                width: 32,
              ),
        ]),
        CaseItem(Const(intStatusOffset, width: 12), [
          readData < intStatus.zeroExtend(32),
        ]),
        CaseItem(Const(intEnableOffset, width: 12), [
          readData < intEnable.zeroExtend(32),
        ]),
        CaseItem(Const(pixelClockOffset, width: 12), [
          readData < Const(timing.pixelClock, width: 32),
        ]),
        CaseItem(Const(formatOffset, width: 12), [
          readData < activeCode.zeroExtend(32),
        ]),
        CaseItem(Const(formatsOffset, width: 12), [
          readData < Const(display.planeFormats.first, width: 32),
        ]),
        CaseItem(Const(underrunCountOffset, width: 12), [
          readData < (lineCount ?? underrunCounter).zeroExtend(32),
        ]),
        if (initializer != null)
          CaseItem(Const(adv7511StatusOffset, width: 12), [
            readData <
                [
                  initializer!.timing,
                  initializer!.vic,
                  initializer!.passes,
                  initializer!.status,
                ].concat(),
          ]),
      ]),
    ]);

    Sequential(
      clk,
      reset: reset,
      resetValues: {bus.ack: 0, bus.dataOut: 0},
      [
        bus.ack < Const(0),
        bus.dataOut < Const(0, width: busDataWidth),
        If(
          bus.stb & ~bus.ack,
          then: [
            bus.ack < Const(1),
            bus.dataOut < readData.zeroExtend(busDataWidth),
          ],
        ),
      ],
    );
  }

  void _check() {
    if (formats.isEmpty) {
      throw ArgumentError.value(formats, 'formats', 'must not be empty');
    }
    for (final f in formats) {
      if (!supportedFormats.contains(f)) {
        throw ArgumentError.value(
          f,
          'formats',
          'a scanout display shows rgb565, xrgb8888 and argb8888',
        );
      }
    }
    if (formats.toSet().length != formats.length) {
      throw ArgumentError.value(formats, 'formats', 'must be distinct');
    }
    if (strides.length != formats.length) {
      throw ArgumentError.value(
        strides,
        'strides',
        'needs one stride for each format',
      );
    }
    for (final (i, f) in formats.indexed) {
      final line = f.lineBytes(0, timing.hActive);
      final step = fabricMemory ? burstBeats * (busDataWidth ~/ 8) : 4;
      if (strides[i] < line || strides[i] % step != 0) {
        throw ArgumentError.value(
          strides[i],
          'strides',
          '${f.name} needs a multiple of $step and at least $line',
        );
      }
    }
    if (placement == HarborFramebufferPlacement.firmware &&
        (framebufferBase != 0 || enableOnReset || simpleFramebuffer)) {
      throw ArgumentError(
        'a framebuffer that the firmware places has a framebufferBase of 0, '
        'no simple-framebuffer node, and a display that is off after a reset',
      );
    }
    if (fabricMemory && framebufferBase % (busDataWidth ~/ 8) != 0) {
      throw ArgumentError.value(
        framebufferBase,
        'framebufferBase',
        'must be a multiple of ${busDataWidth ~/ 8} on a fabric memory build',
      );
    }
    if (framebufferBase % 4 != 0 || framebufferBase < 0) {
      throw ArgumentError.value(
        framebufferBase,
        'framebufferBase',
        'must be a multiple of 4',
      );
    }
    final need = [for (final s in strides) s * timing.vActive].reduce(max);
    if (framebufferSize < need) {
      throw ArgumentError.value(
        framebufferSize,
        'framebufferSize',
        'a frame needs $need bytes',
      );
    }
    if (timing.hFrontPorch > 1023 ||
        timing.hSyncWidth > 1023 ||
        timing.hBackPorch > 1023 ||
        timing.vFrontPorch > 1023 ||
        timing.vSyncWidth > 1023 ||
        timing.vBackPorch > 1023) {
      throw ArgumentError('a timing field has at most 10 bits');
    }
  }

  static int _timingWord(int fp, int sync, int bp, bool high) =>
      fp | (sync << 10) | (bp << 20) | ((high ? 1 : 0) << 30);

  static String _fbName(HarborPixelFormat f) => switch (f) {
    HarborPixelFormat.rgb565 => 'r5g6b5',
    HarborPixelFormat.xrgb8888 => 'x8r8g8b8',
    HarborPixelFormat.argb8888 => 'a8r8g8b8',
    _ => throw ArgumentError.value(f, 'format'),
  };

  BusAddressRange get _framebufferRange =>
      BusAddressRange(framebufferBase, framebufferSize);

  Map<String, Object> get _modeProperties => {
    'harbor,hactive': timing.hActive,
    'harbor,hfront-porch': timing.hFrontPorch,
    'harbor,hsync-len': timing.hSyncWidth,
    'harbor,hback-porch': timing.hBackPorch,
    'harbor,hsync-active': timing.hSyncPositive ? 1 : 0,
    'harbor,vactive': timing.vActive,
    'harbor,vfront-porch': timing.vFrontPorch,
    'harbor,vsync-len': timing.vSyncWidth,
    'harbor,vback-porch': timing.vBackPorch,
    'harbor,vsync-active': timing.vSyncPositive ? 1 : 0,
    'harbor,pixel-clock-hz': timing.pixelClock,
    'harbor,formats': [for (final f in formats) _fbName(f)],
    'harbor,strides': strides,
  };

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: const ['harbor,display'],
    reg: BusAddressRange(baseAddress, windowBytes),
    properties: {
      ..._modeProperties,
      if (scanoutMemory != null)
        'harbor,scanout-memory': HarborDeviceTreeRegion(scanoutMemory!),
      if (placement == HarborFramebufferPlacement.fixed)
        'memory-region': HarborDeviceTreeRef(reservedLabel),
    },
  );

  @override
  List<HarborDeviceTreeNode> get chosenDtNodes =>
      !simpleFramebuffer || placement == HarborFramebufferPlacement.firmware
      ? const []
      : [
          HarborDeviceTreeNode(
            compatible: const ['simple-framebuffer'],
            name: 'framebuffer',
            reg: _framebufferRange,
            properties: {
              'width': timing.hActive,
              'height': timing.vActive,
              'stride': strides.first,
              'format': _fbName(formats.first),
            },
          ),
        ];

  @override
  List<HarborReservedMemory> get reservedMemory =>
      placement == HarborFramebufferPlacement.firmware
      ? const []
      : [
          HarborReservedMemory(
            label: reservedLabel,
            name: 'framebuffer',
            range: _framebufferRange,
            compatible: 'shared-dma-pool',
          ),
        ];

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, windowBytes)],
    properties: {
      'compatible': const ['harbor,display'],
      ..._modeProperties,
      if (scanoutMemory != null)
        'harbor,scanout-memory': [scanoutMemory!.start, scanoutMemory!.size],
    },
  );

  /// The registers of the block, for the SVD and the manual.
  HarborRegisterMap get registerMap {
    HarborRegister reg(
      String name,
      int offset,
      String description, {
      required String value,
      int reset = 0,
      bool live = false,
      int width = 32,
      String field = 'VALUE',
    }) => HarborRegister(
      name,
      offset: offset,
      description: description,
      fields: [
        HarborField(
          field,
          bit: 0,
          width: width,
          reset: reset,
          description: value,
          access: live ? HarborAccess.ro : HarborAccess.rw,
          source: live ? HarborFieldSource.live : HarborFieldSource.storage,
        ),
      ],
    );
    return HarborRegisterMap(
      name: 'display',
      description: 'Scanout display controller.',
      size: windowBytes,
      registers: [
        reg(
          'CTRL',
          ctrlOffset,
          'Control.',
          value:
              'Set to 1 to run the display. The display takes the value at the next frame start.',
          reset: enableOnReset ? 1 : 0,
          width: 1,
          field: 'ENABLE',
        ),
        reg(
          'STATUS',
          statusOffset,
          'Status.',
          live: true,
          value:
              'Bit 0 running, bit 1 update pending, bit 2 underrun, bit 3 memory ready, bit 4 bus error.',
        ),
        reg(
          'FB_BASE',
          fbBaseOffset,
          'Frame buffer base address.',
          value: 'Byte address of the frame buffer in use. Bits 1:0 read 0.',
          reset: framebufferBase & 0xffffffff,
        ),
        reg(
          'FB_STRIDE',
          fbStrideOffset,
          'Frame buffer stride.',
          value:
              'Bytes from one line to the next, for the pixel format in use.',
          reset: strides.first,
          live: true,
        ),
        reg(
          'H_ACTIVE',
          hActiveOffset,
          'Active pixels of a line.',
          value: 'Number of active pixels in a line.',
          reset: timing.hActive,
          live: true,
        ),
        reg(
          'H_TIMING',
          hTimingOffset,
          'Horizontal timing.',
          value:
              'Bits 9:0 front porch, bits 19:10 sync width, bits 29:20 back porch, bit 30 sync polarity, all in pixels.',
          reset: _timingWord(
            timing.hFrontPorch,
            timing.hSyncWidth,
            timing.hBackPorch,
            timing.hSyncPositive,
          ),
          live: true,
        ),
        reg(
          'V_ACTIVE',
          vActiveOffset,
          'Active lines of a frame.',
          value: 'Number of active lines in a frame.',
          reset: timing.vActive,
          live: true,
        ),
        reg(
          'V_TIMING',
          vTimingOffset,
          'Vertical timing.',
          value: 'Same layout as H_TIMING, counted in lines.',
          reset: _timingWord(
            timing.vFrontPorch,
            timing.vSyncWidth,
            timing.vBackPorch,
            timing.vSyncPositive,
          ),
          live: true,
        ),
        HarborRegister(
          'INT_STATUS',
          offset: intStatusOffset,
          description: 'Interrupt status.',
          fields: const [
            HarborField(
              'VBLANK',
              bit: 0,
              access: HarborAccess.w1c,
              description:
                  'Sets at the start of each vertical blank. Write 1 to clear.',
            ),
            HarborField(
              'UNDERRUN',
              bit: 1,
              access: HarborAccess.w1c,
              description:
                  'Sets when the display reports an underrun. Write 1 to clear.',
            ),
            HarborField(
              'BUS_ERROR',
              bit: 2,
              access: HarborAccess.w1c,
              description:
                  'Sets on a bus error of a framebuffer read. Write 1 to clear.',
            ),
          ],
        ),
        reg(
          'INT_ENABLE',
          intEnableOffset,
          'Interrupt enable.',
          value: 'Bit n lets INT_STATUS bit n raise the interrupt.',
          width: 3,
        ),
        reg(
          'PIXEL_CLOCK',
          pixelClockOffset,
          'Pixel clock in hertz.',
          value: 'Pixel clock frequency in hertz.',
          reset: timing.pixelClock,
          live: true,
        ),
        reg(
          'FORMAT',
          formatOffset,
          'Pixel format.',
          value:
              'Code of the pixel format the display uses, see the format list of the build.',
          reset: harborPixelFormatBitOrder.indexOf(formats.first),
          width: 8,
        ),
        reg(
          'FORMATS',
          formatsOffset,
          'Mask of the supported pixel formats.',
          value: 'Bit n is 1 when pixel format code n is supported.',
          reset: HarborDualClockDisplay.formatMask(formats),
          live: true,
        ),
        reg(
          'UNDERRUN_COUNT',
          underrunCountOffset,
          'Underruns since reset, saturating.',
          value: 'Count of underruns since reset. It stops at 0xFFFF.',
          live: true,
          width: 16,
          field: 'COUNT',
        ),
        if (initializer != null)
          HarborRegister(
            'ADV7511_STATUS',
            offset: adv7511StatusOffset,
            description: 'Status of the ADV7511 initializer.',
            fields: const [
              HarborField(
                'STATUS',
                bit: 0,
                width: 8,
                access: HarborAccess.ro,
                source: HarborFieldSource.live,
                description: 'Status of the initializer.',
              ),
              HarborField(
                'PASSES',
                bit: 8,
                width: 8,
                access: HarborAccess.ro,
                source: HarborFieldSource.live,
                description: 'Count of finished passes.',
              ),
              HarborField(
                'VIC',
                bit: 16,
                width: 8,
                access: HarborAccess.ro,
                source: HarborFieldSource.live,
                description: 'Register 0x3E of the ADV7511.',
              ),
              HarborField(
                'TIMING',
                bit: 24,
                width: 8,
                access: HarborAccess.ro,
                source: HarborFieldSource.live,
                description: 'Register 0x3D of the ADV7511.',
              ),
            ],
          ),
      ],
    );
  }

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'DISPLAY',
    groupName: 'DISPLAY',
    description: 'Scanout display controller',
    baseAddress: baseAddress,
    size: windowBytes,
    registers: registerMap,
  );
}
