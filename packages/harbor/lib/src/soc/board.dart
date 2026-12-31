import 'board_gpio.dart';
import 'board_led.dart';
import '../peripherals/ethernet/eth_config.dart'
    show HarborEthPhy, HarborEthRgmiiDelay, HarborEthernetConfig;
import 'target.dart';

/// How the SD card slot detect pin of a board reads.
enum HarborSdCardDetect {
  /// The pin reads high with a card present.
  high,

  /// The pin reads low with a card present.
  low,
}

/// The power switch of an SD card slot, driven by the controller.
class HarborSdPowerSwitch {
  /// Name of the board pin that drives the switch.
  final String pin;

  /// Whether the pin is low to power the card.
  final bool activeLow;

  const HarborSdPowerSwitch({required this.pin, this.activeLow = false});
}

/// The LEDs that one channel of a `HarborLedDriver` drives on a board.
class HarborBoardLedChannel {
  /// The channel kind and pin map.
  final HarborLedChannelConfig config;

  /// The pin catalog name of each pin of [config], in the order of its pin
  /// map.
  final List<String> pins;

  const HarborBoardLedChannel(this.config, this.pins);

  /// The pixel count that the channel needs.
  int get pixels => config.pixelsUsed;
}

/// A physical FPGA board: a named bundle of the vendor part, the on-board
/// oscillator, a catalog of usable pins, and how to program it.
///
/// This is the whole-board cousin of River's `DdrBoard`. Instead of describing
/// a DRAM part, it describes a complete board so an SoC can target it by name
/// without hand-entering pin sites. Use [fpgaTarget] to turn a board into a
/// [HarborFpgaTarget].
class HarborBoard {
  /// Board name (e.g. `'ulx3s-85f'`).
  final String name;

  /// FPGA vendor.
  final HarborFpgaVendor vendor;

  /// Device part (e.g. `'lfe5u-85f'`).
  final String device;

  /// Package (e.g. `'CABGA381'`).
  final String package;

  /// On-board oscillator frequency in Hz. Used as the default target clock and
  /// for the input-clock timing constraint.
  final int oscillatorHz;

  /// Pin catalog: logical signal name -> `"SITE [IO_TYPE] [ATTR=VAL...]"`, in
  /// the format [HarborFpgaTarget] renders into constraints.
  final Map<String, String> pins;

  /// Named external connectors (a Pmod header, a built-in card slot, ...). Each
  /// entry maps a peripheral pad role to a `"SITE [IO_TYPE] [ATTR]"` string, in
  /// the same format as [pins]. A device with `iface=<name>` (e.g. an `spi`
  /// controller) binds its pads to the roles here, so the board author bakes the
  /// connector wiring once (e.g. the Digilent Pmod-SPI convention) and an SoC
  /// need not hand-enter Pmod sites. SPI roles: `sck`, `mosi`, `miso`, `cs`.
  final Map<String, Map<String, String>> interfaces;

  /// The free balls of each named header, in header order, as
  /// `"SITE [IO_TYPE] [ATTR]"`. A gpio device with `header=<name>` or
  /// `balls=` binds its bits to these balls. A ball that [pins] or
  /// [interfaces] uses is not in a list.
  final Map<String, List<String>> gpioHeaders;

  /// DLL-OFF DQS# override for a board whose DDR3 DQS pad is DLL-dependent
  /// (e.g. OrangeCrab). Keyed like [pins]. [ddrPinsFor] merges these in and
  /// drops the matching `sdram_dqs[*]` entries to single-ended when
  /// `dllOn: false`. Empty for a board with no such pad (its DQS mapping does
  /// not change with the DDR3 controller's DLL mode).
  final Map<String, String> ddrDqsComplementPins;

  /// Bitstream programming command for the generated `prog` Makefile target.
  final String? progCommand;

  /// FTDI channel and layout of the config JTAG used by the OpenOCD config.
  final HarborFtdiJtag ftdiJtag;

  /// Name of the board's clock signal in [pins] and the SoC top port (default
  /// `'clk'`). For a differential clock this is the P side.
  final String clockPortName;

  /// Name of the N side of a differential board clock in [pins], or null for a
  /// single-ended clock.
  final String? clockNPortName;

  /// Speed grade of the fitted part. The default is `'6'` for ECP5 and `'1'`
  /// for the other vendors. See [HarborFpgaTarget.speedGrade].
  final String speedGrade;

  /// Package balls that reach a global clock net with no clock buffer.
  ///
  /// A design that clocks logic from a pin must know if the ball is on a
  /// dedicated clock route. A ball that is not on one needs a vendor clock
  /// buffer between the pad and the logic (an ECP5 `DCCA`, a Xilinx `BUFG`,
  /// an iCE40 `SB_GB`). Without the buffer the tool routes the clock through
  /// general fabric, where the skew across the loads is large and the design
  /// fails on hardware even though it passes in simulation.
  ///
  /// The entries are SITE names (package balls), NOT catalog signal names,
  /// because clock capability belongs to the part and the package and not to
  /// the role a board gives a ball. A design that moves a signal to another
  /// ball is then still judged correctly. Use [siteIsClockCapable] to ask.
  ///
  /// The default is empty, which reads as "no ball is known to reach a clock
  /// net". A design then puts a clock buffer on every pin it clocks from,
  /// which is always correct and costs one global buffer. A board lists the
  /// balls it has confirmed. A list can be incomplete: an absent ball only
  /// gives a buffer that was not necessary.
  final Set<String> clockCapableSites;

  /// The user LEDs as channels of a `HarborLedDriver`, with the pin catalog
  /// name of each pin. Empty for a board that has no preset.
  final List<HarborBoardLedChannel> ledChannels;

  /// The pin groups that `HarborSoC.bindBoardGpio` can bind. A board with no
  /// entry for a group cannot bind it.
  final Map<HarborBoardGpioGroup, HarborBoardGpioPins> gpioGroups;

  /// Edits that the openXC7 Makefile makes to the FASM and the frames. See
  /// [HarborBitstreamPatch].
  final List<HarborBitstreamPatch> bitstreamPatches;

  /// Catalog names that are a second name for the ball of another entry.
  /// [fpgaTarget] leaves them out of the "all pins" set, so two signals
  /// never take one ball. A build can still select one by name.
  final Set<String> pinAliases;

  /// Whether the pins of this preset have a Vivado IO standard set. Only a
  /// board with it takes `toolchain=vivado`.
  final bool vivadoPins;

  /// Pin values that replace the catalog value of a signal in a Vivado build.
  /// The openXC7 pin set does not change.
  final Map<String, String> vivadoPinOverrides;

  /// How the SD card slot detect pin reads, null when it is not known.
  final HarborSdCardDetect? sdCardDetect;

  /// Whether the card detect pin of the SD slot cannot be trusted, null when
  /// it is not known. The OS polls the card when it is true.
  final bool? sdCardDetectBroken;

  /// The power switch of the SD card slot, null when the slot has none or
  /// the switch is not known.
  final HarborSdPowerSwitch? sdPowerSwitch;

  /// Name of the SPI flash part on the board, null when the part is not known.
  final String? spiFlashPart;

  /// Name of the SDR SDRAM part on the board, null when the board has none.
  final String? sdramPart;

  /// PHY interface of the board Ethernet port, null when the board has none
  /// or the interface is not known.
  final HarborEthPhy? ethernetPhy;

  /// Which side adds the RGMII clock delays on the board Ethernet port.
  final HarborEthRgmiiDelay rgmiiDelay;

  /// Delay taps on the RGMII RX data and control of the board Ethernet port.
  /// See [HarborEthernetConfig.rgmiiRxDelayTaps].
  final int rgmiiRxDelayTaps;

  /// Time in ns that the PHY holds the RGMII RX data valid before and after
  /// each RX clock edge at the pins, or null for the default of the MAC.
  /// See [HarborEthernetConfig.rgmiiRxSetupNs].
  final ({double setupNs, double holdNs})? rgmiiRxWindow;

  const HarborBoard({
    required this.name,
    required this.vendor,
    required this.device,
    required this.package,
    required this.oscillatorHz,
    required this.pins,
    this.interfaces = const {},
    this.gpioHeaders = const {},
    this.ddrDqsComplementPins = const {},
    this.progCommand,
    this.ftdiJtag = const HarborFtdiJtag(),
    this.clockPortName = 'clk',
    this.clockNPortName,
    String? speedGrade,
    this.clockCapableSites = const {},
    this.ledChannels = const [],
    this.gpioGroups = const {},
    this.bitstreamPatches = const [],
    this.pinAliases = const {},
    this.vivadoPins = false,
    this.vivadoPinOverrides = const {},
    this.sdCardDetect,
    this.sdCardDetectBroken,
    this.sdPowerSwitch,
    this.spiFlashPart,
    this.sdramPart,
    this.ethernetPhy,
    this.rgmiiDelay = HarborEthRgmiiDelay.mac,
    this.rgmiiRxDelayTaps = 0,
    this.rgmiiRxWindow,
  }) : speedGrade =
           speedGrade ??
           (vendor == HarborFpgaVendor.ecp5
               ? '6'
               : vendor == HarborFpgaVendor.cyclone4
               ? '8'
               : '1');

  /// Whether [pin] is on a ball that reaches a global clock net with no clock
  /// buffer, per [clockCapableSites].
  ///
  /// [pin] is a pin map VALUE, so both a bare ball (`"K1"`) and a full catalog
  /// entry (`"K1 LVCMOS33 PULLMODE=UP"`) are accepted. Only the site token is
  /// read. Give the value from the target the design really builds, so a pin
  /// the build moved is judged on the ball it moved to.
  bool siteIsClockCapable(String pin) =>
      clockCapableSites.contains(pin.trim().split(RegExp(r'\s+')).first);

  /// The pins of PCIe lane 0 under the 1-bit port names `pcie_rxp`,
  /// `pcie_rxn`, `pcie_txp` and `pcie_txn`, from the `pcie_rxp[0]` entries of
  /// [pins]. A 1-bit top port needs a pin with its plain name, so a design
  /// with a x1 endpoint passes this map as `extraPins` of [fpgaTarget]. The
  /// map is empty when the board has no lane 0 pins.
  Map<String, String> get pcieLane0Pins => {
    for (final p in const ['pcie_rxp', 'pcie_rxn', 'pcie_txp', 'pcie_txn'])
      if (pins['$p[0]'] case final site?) p: site,
  };

  /// The DDR3 pin catalog for a given DLL engagement.
  ///
  /// DLL-on (default [pins]) uses a true differential SSTL135D_I pad for
  /// `sdram_dqs[*]` on the LDQS _p ball, so nextpnr derives the _n rail and
  /// there is no `sdram_dqs_n`. DLL-off drops `sdram_dqs[*]` to single-ended
  /// SSTL135_I (keeping its site and other attributes) and merges in
  /// [ddrDqsComplementPins], the explicit `sdram_dqs_n[*]` the controller
  /// drives when the DLL is off. A board with no [ddrDqsComplementPins]
  /// returns [pins] unchanged either way, since its DQS mapping has nothing
  /// to switch.
  Map<String, String> ddrPinsFor({required bool dllOn}) {
    if (dllOn || ddrDqsComplementPins.isEmpty) return pins;
    final out = <String, String>{};
    for (final e in pins.entries) {
      // A single-ended pad takes no differential resistor.
      out[e.key] = e.key.startsWith('sdram_dqs[')
          ? e.value
                .replaceFirst('SSTL135D_I', 'SSTL135_I')
                .replaceFirst(' DIFFRESISTOR=100', '')
          : e.value;
    }
    out.addAll(ddrDqsComplementPins);
    return out;
  }

  /// Built-in board presets, keyed by [name].
  static const byName = <String, HarborBoard>{
    'ulx3s-85f': _ulx3s85f,
    'orangecrab-25f': _orangeCrab25f,
    'arty-s7-50': _artyS7_50,
    'ax7203': _ax7203,
    'kc705': _kc705,
    'nexys-video': _nexysVideo,
    'bladerf-x40': _bladerfX40,
  };

  /// Resolves a board preset by name, throwing if it is unknown.
  ///
  /// The name is `<preset>[:<field>]...`. A bare field is the speed grade,
  /// which must be valid for the vendor of the preset. The field
  /// `toolchain=openxc7` or `toolchain=vivado` selects the vendor of a Xilinx
  /// preset. Each field is allowed once, in any order. The result has the full
  /// string as [name].
  static HarborBoard get(String name) {
    final fields = name.split(':');
    final board = byName[fields.first];
    if (board == null) {
      throw ArgumentError(
        'Unknown board "$name". Known: ${byName.keys.join(', ')}.',
      );
    }
    if (fields.length == 1) return board;
    String? grade;
    HarborFpgaVendor? vendor;
    for (final field in fields.skip(1)) {
      if (field.startsWith('toolchain=')) {
        if (vendor != null) {
          throw ArgumentError('Board "$name" has two toolchain fields.');
        }
        if (board.vendor != HarborFpgaVendor.openXc7 &&
            board.vendor != HarborFpgaVendor.vivado) {
          throw ArgumentError(
            'Board "$name" has no toolchain choice. Only Xilinx boards take '
            'a toolchain field.',
          );
        }
        if (field == 'toolchain=vivado' && !board.vivadoPins) {
          throw ArgumentError(
            'Board "$name" has no Vivado pin set. The preset '
            '"${fields.first}" cannot take toolchain=vivado.',
          );
        }
        vendor = switch (field.substring('toolchain='.length)) {
          'openxc7' => HarborFpgaVendor.openXc7,
          'vivado' => HarborFpgaVendor.vivado,
          final other => throw ArgumentError.value(
            other,
            'toolchain',
            'is not a toolchain. Use openxc7 or vivado.',
          ),
        };
      } else {
        if (grade != null) {
          throw ArgumentError('Board "$name" has two speed grade fields.');
        }
        grade = field;
      }
    }
    vendor ??= board.vendor;
    if (grade != null) HarborFpgaTarget.checkSpeedGrade(vendor, grade);
    return board._with(name, grade ?? board.speedGrade, vendor);
  }

  /// The preset name without the option fields.
  String get preset => name.split(':').first;

  HarborBoard _with(String newName, String grade, HarborFpgaVendor newVendor) =>
      HarborBoard(
        name: newName,
        vendor: newVendor,
        device: device,
        package: package,
        oscillatorHz: oscillatorHz,
        pins: pins,
        interfaces: interfaces,
        gpioHeaders: gpioHeaders,
        ddrDqsComplementPins: ddrDqsComplementPins,
        progCommand: progCommand,
        ftdiJtag: ftdiJtag,
        clockPortName: clockPortName,
        clockNPortName: clockNPortName,
        speedGrade: grade,
        clockCapableSites: clockCapableSites,
        ledChannels: ledChannels,
        gpioGroups: gpioGroups,
        bitstreamPatches: bitstreamPatches,
        pinAliases: pinAliases,
        vivadoPins: vivadoPins,
        vivadoPinOverrides: vivadoPinOverrides,
        sdCardDetect: sdCardDetect,
        sdCardDetectBroken: sdCardDetectBroken,
        sdPowerSwitch: sdPowerSwitch,
        spiFlashPart: spiFlashPart,
        sdramPart: sdramPart,
        ethernetPhy: ethernetPhy,
        rgmiiDelay: rgmiiDelay,
        rgmiiRxDelayTaps: rgmiiRxDelayTaps,
        rgmiiRxWindow: rgmiiRxWindow,
      );

  String get _vendorPrefix => switch (vendor) {
    HarborFpgaVendor.ice40 => 'ice40',
    HarborFpgaVendor.ecp5 => 'ecp5',
    HarborFpgaVendor.cyclone4 => 'cyclone4',
    HarborFpgaVendor.vivado || HarborFpgaVendor.openXc7 => _xilinxFamilyName,
  };

  String get _xilinxFamilyName {
    final d = device.toLowerCase();
    if (d.startsWith('xc7a')) return 'artix7';
    if (d.startsWith('xc7k')) return 'kintex7';
    return 'spartan7';
  }

  /// Throws if a PERST# pin has no pull-up and no declared external one.
  static void _checkPerstPull(String signal, String value) {
    if (!signal.endsWith('perst_n')) return;
    final pull = value
        .trim()
        .split(RegExp(r'\s+'))
        .where((a) => a.startsWith('PULLTYPE='))
        .map((a) => a.substring('PULLTYPE='.length))
        .firstOrNull;
    if (pull == 'PULLUP' || pull == 'NONE') return;
    throw ArgumentError.value(
      value,
      signal,
      'PCIe PERST# needs PULLTYPE=PULLUP, or PULLTYPE=NONE with an external '
      'pull-up. A floating or low PERST# holds the PHY MMCM in reset, so the '
      'link never comes up.',
    );
  }

  /// Adds the vendor pull-up to an SD CMD or DAT pin that names no pull.
  ///
  /// The host releases these lines at rest, so a pull-up must hold them high.
  /// An explicit PULLMODE or PULLTYPE attribute, including NONE, stays as is.
  /// An iCE40 target throws unless the pin states NONE. A Cyclone IV target
  /// always throws.
  String _withSdPull(String signal, String value) {
    if (!RegExp(r'(^|_)sd_(cmd|dat\d)$').hasMatch(signal)) return value;
    if (vendor == HarborFpgaVendor.cyclone4) {
      throw ArgumentError.value(
        value,
        signal,
        'nextpnr cyclone4 has no pull attribute, so the SD pull-up would be '
        'dropped. Use an external pull-up and leave the signal out of pins.',
      );
    }
    final attrs = value.trim().split(RegExp(r'\s+'));
    if (vendor == HarborFpgaVendor.ice40) {
      // The PCF writer keeps only the site, so a pull-up would be lost.
      if (attrs.contains('PULLTYPE=NONE') || attrs.contains('PULLMODE=NONE')) {
        return value;
      }
      throw ArgumentError.value(
        value,
        signal,
        'An iCE40 PCF has no pull attribute, so the SD pull-up would be '
        'dropped. Add an external pull-up and write PULLTYPE=NONE.',
      );
    }
    if (attrs.any(
      (a) => a.startsWith('PULLMODE=') || a.startsWith('PULLTYPE='),
    )) {
      return value;
    }
    final pull = vendor == HarborFpgaVendor.ecp5
        ? 'PULLMODE=UP'
        : 'PULLTYPE=PULLUP';
    return '${attrs.join(' ')} $pull';
  }

  /// Builds a [HarborFpgaTarget] for this board.
  ///
  /// [pins] selects which catalog signals to constrain (defaults to all of
  /// them), requesting a signal not in the catalog throws. With a
  /// differential clock, one leg in [pins] also selects the other.
  /// [extraPins] adds board-specific pins not in the catalog. [frequency]
  /// overrides the target clock (defaults to [oscillatorHz]).
  ///
  /// An openXC7 board uses nextpnr-himbaechel by default. [useHimbaechel]
  /// false selects the legacy nextpnr-xilinx flow.
  ///
  /// [extraConstraints] go to the target as they are. The [bitstreamPatches]
  /// of the board always go to the target, and the Makefile has a patch only
  /// when the design has its pin.
  ///
  /// [ddrDllOn] picks the DDR3 DQS mapping (see [ddrPinsFor]) for a board
  /// with [ddrDqsComplementPins]. Pass the DLL mode the DDR3 controller
  /// config actually builds with; this preset does not assume one, so
  /// selecting any `sdram_dqs*` pin on such a board without it throws.
  HarborFpgaTarget fpgaTarget({
    Iterable<String>? pins,
    int? frequency,
    Map<String, String> extraPins = const {},
    bool? ddrDllOn,
    bool? useHimbaechel,
    HarborPlacer? placer,
    Map<String, String> extraConstraints = const {},
  }) {
    useHimbaechel ??= vendor == HarborFpgaVendor.openXc7;
    if (useHimbaechel && vendor != HarborFpgaVendor.openXc7) {
      throw ArgumentError('Himbächel is only available for openXC7 boards.');
    }
    if (placer == HarborPlacer.static_ &&
        !useHimbaechel &&
        vendor != HarborFpgaVendor.cyclone4) {
      throw ArgumentError.value(
        placer,
        'placer',
        'the static placer needs useHimbaechel',
      );
    }
    // "All pins" (pins: null) includes the ambiguous sdram_dqs* entries
    // whenever this board has any, same as naming them explicitly.
    final wantsDdrDqs =
        ddrDqsComplementPins.isNotEmpty &&
        (pins == null || pins.any((s) => s.startsWith('sdram_dqs')));
    if (wantsDdrDqs && ddrDllOn == null) {
      throw ArgumentError(
        'Board "$name" has a DLL-dependent DDR3 DQS pad; pass ddrDllOn '
        '(the DDR3 controller\'s DLL mode) to fpgaTarget.',
      );
    }
    final catalog = ddrDqsComplementPins.isEmpty
        ? this.pins
        : ddrPinsFor(dllOn: ddrDllOn ?? true);
    // A differential clock always takes both legs.
    final clkN = clockNPortName;
    final selected = {
      ...(pins ?? catalog.keys.where((k) => !pinAliases.contains(k))),
      if (clkN != null &&
          pins != null &&
          (pins.contains(clockPortName) || pins.contains(clkN))) ...[
        clockPortName,
        clkN,
      ],
    };
    final pinMap = <String, String>{};
    for (final signal in selected) {
      final site = catalog[signal];
      if (site == null) {
        throw ArgumentError(
          'Pin "$signal" is not in board "$name"\'s catalog. '
          'Known: ${catalog.keys.join(', ')}.',
        );
      }
      pinMap[signal] = site;
    }
    if (vendor == HarborFpgaVendor.vivado) {
      for (final MapEntry(:key, :value) in vivadoPinOverrides.entries) {
        if (pinMap.containsKey(key)) pinMap[key] = value;
      }
    }
    // With no named pins every catalog entry is a candidate, and an extra pin
    // may take the site of one the design does not use. With named pins the
    // extras are checked too.
    final checked = pins == null ? {...pinMap} : {...pinMap, ...extraPins};
    pinMap.addAll(extraPins);
    pinMap.updateAll(_withSdPull);
    final bySite = <String, String>{};
    for (final e in checked.entries) {
      final site = e.value.trim().split(RegExp(r'\s+')).first;
      final other = bySite[site];
      if (other != null) {
        throw ArgumentError(
          'Pins "$other" and "${e.key}" are both on site $site of board '
          '"$name". Select one of them.',
        );
      }
      bySite[site] = e.key;
    }
    for (final e in {...this.pins, ...extraPins}.entries) {
      _checkPerstPull(e.key, e.value);
    }

    HarborFpgaTarget.checkSpeedGrade(vendor, speedGrade);
    return HarborFpgaTarget(
      name: '$_vendorPrefix-$device',
      vendor: vendor,
      device: device,
      package: package,
      frequency: frequency ?? oscillatorHz,
      pinMap: pinMap,
      clockPortName: clockPortName,
      clockNPortName: clockNPortName,
      speedGrade: speedGrade,
      progCommand: progCommand,
      ftdiJtag: ftdiJtag,
      useHimbaechel: useHimbaechel,
      placer: placer,
      extraConstraints: extraConstraints,
      bitstreamPatches: bitstreamPatches,
    );
  }
}

/// ULX3S with the Lattice ECP5 LFE5U-85F (CABGA381), 25 MHz oscillator.
///
/// Fully open toolchain (yosys + nextpnr + trellis) with GPDI/HDMI display
/// output. The catalog covers the oscillator, the FTDI console UART, the GPDI
/// TMDS lanes and sideband, the LEDs, the buttons, and the sdram. Sites come
/// from the upstream `ulx3s_v20.lpf` constraint file (emard/ulx3s).
const _ulx3s85f = HarborBoard(
  name: 'ulx3s-85f',
  spiFlashPart: 'is25lp128',
  sdramPart: 'as4c16m16sb6',
  vendor: HarborFpgaVendor.ecp5,
  device: 'lfe5u-85f',
  package: 'CABGA381',
  oscillatorHz: 25000000,
  pins: {
    'clk': 'G2', // clk_25mhz
    'uart_tx': 'L4', // ftdi_rxd (FPGA drives FTDI receive)
    'uart_rx': 'M1', // ftdi_txd (FPGA reads FTDI transmit)
    // GPDI (HDMI) TMDS lanes, ULX3S v2.0. LVCMOS33D is a true differential
    // output, so only the positive ball is constrained, the tool drives the
    // complement pad. Channels 0..2 are data (blue/green/red), 3 is the clock.
    'gpdi_dp[0]': 'A16 LVCMOS33D DRIVE=4',
    'gpdi_dp[1]': 'A14 LVCMOS33D DRIVE=4',
    'gpdi_dp[2]': 'A12 LVCMOS33D DRIVE=4',
    'gpdi_dp[3]': 'A17 LVCMOS33D DRIVE=4',
    // GPDI sideband. sda and scl are an I2C bus shared with the on-board
    // RTC, so a driver must not assume it owns the bus.
    'gpdi_sda': 'B19 LVCMOS33 DRIVE=4 PULLMODE=UP',
    'gpdi_scl': 'E12 LVCMOS33 DRIVE=4 PULLMODE=UP',
    'gpdi_hpd': 'B20 LVCMOS33 DRIVE=4',
    'gpdi_cec': 'A18 LVCMOS33 DRIVE=4 PULLMODE=UP',
    // USB device port ("US2" on the schematic), wired straight to the FPGA
    // and not through the FTDI chip. Confirmed on real hardware: a bitstream
    // with this mapping enumerates over USB.
    //
    // usb_fpga_dp/dn (E16/F16) are differential input only and cannot
    // transmit, so they are not usable for a device port and are left out.
    // usb_fpga_pu_dn (C12) is left out too: the hardware-proven build does
    // not constrain it.
    'usb_dp': 'D15 LVCMOS33 DRIVE=4 PULLMODE=NONE', // usb_fpga_bd_dp
    'usb_dm': 'E15 LVCMOS33 DRIVE=4 PULLMODE=NONE', // usb_fpga_bd_dn
    'usb_pullup': 'B12 LVCMOS33 DRIVE=16 PULLMODE=NONE', // usb_fpga_pu_dp
    // LEDs. Active high, no inversion noted upstream.
    'led[0]': 'B2 LVCMOS33 DRIVE=4 PULLMODE=NONE',
    'led[1]': 'C2 LVCMOS33 DRIVE=4 PULLMODE=NONE',
    'led[2]': 'C1 LVCMOS33 DRIVE=4 PULLMODE=NONE',
    'led[3]': 'D2 LVCMOS33 DRIVE=4 PULLMODE=NONE',
    'led[4]': 'D1 LVCMOS33 DRIVE=4 PULLMODE=NONE',
    'led[5]': 'E2 LVCMOS33 DRIVE=4 PULLMODE=NONE',
    'led[6]': 'E1 LVCMOS33 DRIVE=4 PULLMODE=NONE',
    'led[7]': 'H3 LVCMOS33 DRIVE=4 PULLMODE=NONE',
    // BTN_PWRn. It is ACTIVE LOW (pressed reads 0), while the SoC top port
    // `reset` is active high, so a design must invert this pin, same as
    // OrangeCrab's rst_n. `power_key` and `rst_n` name the same ball D6, so
    // a board build binds one of them and never both.
    'rst_n': 'D6 LVCMOS33 DRIVE=4 PULLMODE=UP',
    'power_key': 'D6 LVCMOS33 DRIVE=4 PULLMODE=UP',
    // Drive high for at least 0.5 s to remove the board power. The ball is
    // G16 and it needs PCB v1.7.5 or newer. Sources: emard/ulx3s
    // doc/constraints/ulx3s_v20.lpf (btn[0] D6 BTN_PWRn, shutdown G16) and
    // the litex-boards radiona_ulx3s platform (shutdown G16, PULLMODE=DOWN).
    'shutdown': 'G16 LVCMOS33 DRIVE=4 PULLMODE=DOWN',
    // PROGRAMN reloads the bitstream from the flash. Drive it low for 1 ms
    // or more. The ball M4 is wired to it from PCB v2.0.5 (user_programn in
    // ulx3s_v20.lpf).
    'programn': 'M4 LVCMOS33 DRIVE=4 PULLMODE=UP',
    // Fire and direction buttons. Active high, pulled down when idle.
    'btn_fire1': 'R1 LVCMOS33 DRIVE=4 PULLMODE=DOWN',
    'btn_fire2': 'T1 LVCMOS33 DRIVE=4 PULLMODE=DOWN',
    'btn_up': 'R18 LVCMOS33 DRIVE=4 PULLMODE=DOWN',
    'btn_down': 'V1 LVCMOS33 DRIVE=4 PULLMODE=DOWN',
    'btn_left': 'U1 LVCMOS33 DRIVE=4 PULLMODE=DOWN',
    'btn_right': 'H16 LVCMOS33 DRIVE=4 PULLMODE=DOWN',
    // sdram (AS4C16M16SB). The upstream names are sdram_csn, sdram_a and
    // sdram_d. Here they follow the HarborSdram port names.
    'sdram_clk': 'F19 LVCMOS33 SLEWRATE=FAST',
    'sdram_cke': 'F20 LVCMOS33 SLEWRATE=FAST',
    'sdram_cs_n': 'P20 LVCMOS33 SLEWRATE=FAST',
    'sdram_we_n': 'T20 LVCMOS33 SLEWRATE=FAST',
    'sdram_ras_n': 'R20 LVCMOS33 SLEWRATE=FAST',
    'sdram_cas_n': 'T19 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[0]': 'M20 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[1]': 'M19 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[2]': 'L20 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[3]': 'L19 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[4]': 'K20 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[5]': 'K19 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[6]': 'K18 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[7]': 'J20 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[8]': 'J19 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[9]': 'H20 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[10]': 'N19 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[11]': 'G20 LVCMOS33 SLEWRATE=FAST',
    'sdram_addr[12]': 'G19 LVCMOS33 SLEWRATE=FAST',
    'sdram_ba[0]': 'P19 LVCMOS33 SLEWRATE=FAST',
    'sdram_ba[1]': 'N20 LVCMOS33 SLEWRATE=FAST',
    'sdram_dqm[0]': 'U19 LVCMOS33 SLEWRATE=FAST',
    'sdram_dqm[1]': 'E20 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[0]': 'J16 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[1]': 'L18 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[2]': 'M18 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[3]': 'N18 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[4]': 'P18 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[5]': 'T18 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[6]': 'T17 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[7]': 'U20 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[8]': 'E19 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[9]': 'D20 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[10]': 'D19 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[11]': 'C20 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[12]': 'E18 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[13]': 'F18 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[14]': 'J18 LVCMOS33 SLEWRATE=FAST',
    'sdram_dq[15]': 'J17 LVCMOS33 SLEWRATE=FAST',
  },
  // openFPGALoader knows the ULX3S. Loads the bitstream over USB.
  progCommand: 'openFPGALoader -b ulx3s \$(TOP).bit',
  pinAliases: {'rst_n'},
  // Eight active high LEDs, each one a plain LED on its own pixel.
  ledChannels: [
    HarborBoardLedChannel(
      HarborLedChannelConfig.pwm([
        HarborLedPin(0, HarborLedByte.b),
        HarborLedPin(1, HarborLedByte.b),
        HarborLedPin(2, HarborLedByte.b),
        HarborLedPin(3, HarborLedByte.b),
        HarborLedPin(4, HarborLedByte.b),
        HarborLedPin(5, HarborLedByte.b),
        HarborLedPin(6, HarborLedByte.b),
        HarborLedPin(7, HarborLedByte.b),
      ]),
      [
        'led[0]',
        'led[1]',
        'led[2]',
        'led[3]',
        'led[4]',
        'led[5]',
        'led[6]',
        'led[7]',
      ],
    ),
  ],
);

/// OrangeCrab r0.2 with the Lattice ECP5 LFE5U-25F (CSFBGA285), 48 MHz oscillator.
///
/// Fully open toolchain (yosys + nextpnr-ecp5 + trellis). The catalog covers the
/// oscillator, the DirtyJTAG CDC UART, the config SPI flash (quad, clock via
/// the ECP5 USRMCLK macro so there is no spi_clk pad), the USB device pads, the
/// button, and the green LED, plus the DDR3 sdram_* pad map shared with
/// River and Glacier. Sites come from the litex-boards `gsd_orangecrab`
/// `_io_r0_2` table (checked against litex-boards commit 6f70475) and are
/// proven on hardware for the non-DDR pins: a bitstream with those pins
/// enumerates over USB. Loaded over DirtyJTAG.
///
/// The DDR3 sites are for board revision r0.2 only: r0.1 moves CKE and
/// RESET# and reshuffles the address bus, so this map must never be used on
/// an r0.1 board.
///
/// The ECP5 DDR3 PHY (`Ddr3PhyEcp5`) is simulation-proven only. OrangeCrab
/// DDR3 calibration has not passed on real hardware (writes failed at write
/// leveling).
///
/// DQS has two valid pad maps, picked by [ddrPinsFor]/[fpgaTarget]'s
/// `ddrDllOn`:
/// - DLL-on (default [pins]): `sdram_dqs[*]` is a true differential
///   SSTL135D_I pad on the LDQS _p ball (B15/G18); nextpnr derives the LDQSN
///   _n rail, so there is no `sdram_dqs_n`.
/// - DLL-off ([ddrDqsComplementPins]): `sdram_dqs[*]` drops to single-ended
///   SSTL135_I, and the explicit `sdram_dqs_n[*]` LDQSN _n pads (A16/H17,
///   from the prjtrellis LFE5U-25F/CSFBGA285 pair database) are added for
///   the controller's own complement ODDR. Never flatten the two: an SSTL135D_I
///   `sdram_dqs[*]` with no `sdram_dqs_n` constraint on a DLL-off build routes
///   fine and fails on the board.
///
/// `sdram_ck`/`sdram_ck_n` are the opposite of DQS: both balls (J18/K18) are
/// single-ended SSTL135_I in both DLL modes, because the RTL drives the CK
/// complement explicitly (nextpnr does not auto-pair the B side of a "D"
/// output type the way it does for a differential input like DQS).
///
/// `ddr_vccio[*]`/`ddr_gnd[*]` complete the OrangeCrab's fake-VTT network (no
/// onboard VTT regulator): 6 pins driven high and 2 driven low.
const _orangeCrab25f = HarborBoard(
  name: 'orangecrab-25f',
  spiFlashPart: 'gd25q128',
  vendor: HarborFpgaVendor.ecp5,
  device: 'lfe5u-25f',
  package: 'CSFBGA285',
  oscillatorHz: 48000000,
  pins: {
    'clk': 'A9 LVCMOS33',
    // This order works on the board through the DirtyJTAG UART. It is the
    // opposite of litex-boards `feather_serial`, which has tx on M18.
    'uart_tx': 'N17 LVCMOS33', // FPGA drives the DirtyJTAG CDC receive
    'uart_rx': 'M18 LVCMOS33', // FPGA reads the DirtyJTAG CDC transmit
    // Config SPI flash (W25Q128, quad). The clock has no pad: the controller
    // drives it through USRMCLK, so only cs_n + the 4-bit io bus are constrained.
    'spi_cs_n': 'U17 LVCMOS33',
    'spi_io[0]': 'U18 LVCMOS33',
    'spi_io[1]': 'T18 LVCMOS33',
    'spi_io[2]': 'R18 LVCMOS33',
    'spi_io[3]': 'N18 LVCMOS33',
    // USB device port (the same USB-C socket that carries power). The FPGA
    // drives the full-speed pads itself, there is no PHY chip. D+ and D- are
    // bidirectional, so a design binds one top-level pad port to each and
    // drives it with an output enable. usb_pullup enables the 1k5 pull-up on
    // D+, which is how a full-speed device tells the host it is present: hold
    // it low to stay disconnected, drive it high to enumerate.
    'usb_dp': 'N1 LVCMOS33',
    'usb_dm': 'M2 LVCMOS33',
    'usb_pullup': 'N2 LVCMOS33',
    // The user button. It is ACTIVE LOW (pressed reads 0), while the SoC top
    // port `reset` is active high, so a design must invert this pin.
    'rst_n': 'V17 LVCMOS33',
    // Green channel of the RGB LED. It is active low (drive 0 to light it).
    // The blue channel is added when a bring-up needs it.
    'led_g': 'M3 LVCMOS33',
    // Feather I2C (litex-boards `feather_i2c`, GPIO:2 and GPIO:3). The weak
    // pad pull-up holds an empty bus high. A wing on the bus still needs its
    // own pull-ups.
    'i2c_sda': 'C10 LVCMOS33 PULLMODE=UP',
    'i2c_scl': 'C9 LVCMOS33 PULLMODE=UP',
    // Red channel of the RGB LED (gsd_orangecrab.py _io_r0_2, user_led 0,
    // "K4"). Wired to the DDR3 cal-failed signal. Active low, so a lit LED
    // means calibration failed.
    'ddr_cal_failed': 'K4 LVCMOS33',
    // The microSD socket, 1-bit mode. Sites from the litex-boards
    // `gsd_orangecrab` `_io_r0_2` table. CMD and DAT carry a pull-up, which
    // is what an SD host and an SD card both expect on an idle line: the line
    // reads high while nothing drives it, so a released line is not a start
    // bit. The clock needs no pull-up, because the host always drives it.
    //
    // DAT1 to DAT3 are here although the 1-bit datapath reads none of them.
    // An SD HOST holds its command inhibit while DAT[3:0] read busy, and a
    // real card holds all four lines high through pull-ups. A ball with no
    // constraint has no pull-up and floats, so a host can read a card that
    // is permanently busy and send no command at all. A design that takes
    // these three lines therefore needs only a top-level port for each one:
    // the pad pull-up then holds the line high the way a card does. The
    // 4-bit datapath reads the same three lines later.
    //
    // A constraint for a port the design has no pin for makes nextpnr reject
    // the build, so a design that does not carry these ports must not ask
    // for these pins.
    //
    // sd_clk takes a pull-down. The host drives the clock, so nothing holds
    // the line when no host is connected. A floating input picks up noise,
    // and every noise edge counts as a clock in DBG_SD_CLK, which makes that
    // counter lie during bring-up. A pull-down gives a clean 0 instead.
    //
    // sd_clk is on K1, which is NOT a clock-capable ball (see
    // [clockCapableSites]), so a design that clocks logic from it must put a
    // DCCA between the pad and the logic.
    'sd_clk': 'K1 LVCMOS33 PULLMODE=DOWN',
    'sd_cmd': 'K2 LVCMOS33 PULLMODE=UP',
    'sd_dat0': 'J1 LVCMOS33 PULLMODE=UP',
    'sd_dat1': 'K3 LVCMOS33 PULLMODE=UP',
    'sd_dat2': 'L3 LVCMOS33 PULLMODE=UP',
    'sd_dat3': 'M1 LVCMOS33 PULLMODE=UP',
    // DDR3 (Micron MT41K64M16, r0.2 only). sdram_ck/_n are both single-ended
    // SSTL135_I: the RTL drives the CK complement itself, because nextpnr does
    // not build the B side of a D-suffixed output type. sdram_dqs[*] is
    // the DLL-on true-differential SSTL135D_I map; [ddrPinsFor] rewrites it
    // for DLL-off.
    'sdram_ck': 'J18 SSTL135_I SLEWRATE=FAST',
    'sdram_ck_n': 'K18 SSTL135_I SLEWRATE=FAST',
    'sdram_cke': 'D18 SSTL135_I SLEWRATE=FAST',
    'sdram_cs_n': 'A12 SSTL135_I SLEWRATE=FAST',
    'sdram_ras_n': 'C12 SSTL135_I SLEWRATE=FAST',
    'sdram_cas_n': 'D13 SSTL135_I SLEWRATE=FAST',
    'sdram_we_n': 'B12 SSTL135_I SLEWRATE=FAST',
    'sdram_odt': 'C13 SSTL135_I SLEWRATE=FAST',
    'sdram_reset_n': 'L18 SSTL135_I SLEWRATE=FAST',
    'sdram_ba[0]': 'D6 SSTL135_I SLEWRATE=FAST',
    'sdram_ba[1]': 'B7 SSTL135_I SLEWRATE=FAST',
    'sdram_ba[2]': 'A6 SSTL135_I SLEWRATE=FAST',
    // 13 of the platform's 16 reserved address sites (the MT41K64M16 is a
    // 1Gb part); the rest float. Litex order.
    'sdram_addr[0]': 'C4 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[1]': 'D2 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[2]': 'D3 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[3]': 'A3 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[4]': 'A4 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[5]': 'D4 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[6]': 'C3 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[7]': 'B2 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[8]': 'B1 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[9]': 'D1 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[10]': 'A7 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[11]': 'C2 SSTL135_I SLEWRATE=FAST',
    'sdram_addr[12]': 'B6 SSTL135_I SLEWRATE=FAST',
    // DM sites in litex order so each lane's DM shares its lane's DQS group
    // (D16=lane0, G16=lane1).
    'sdram_dm[0]': 'D16 SSTL135_I SLEWRATE=FAST',
    'sdram_dm[1]': 'G16 SSTL135_I SLEWRATE=FAST',
    'sdram_dq[0]': 'C17 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[1]': 'D15 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[2]': 'B17 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[3]': 'C16 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[4]': 'A15 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[5]': 'B13 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[6]': 'A17 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[7]': 'A13 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[8]': 'F17 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[9]': 'F16 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[10]': 'G15 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[11]': 'F15 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[12]': 'J16 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[13]': 'C18 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[14]': 'H16 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dq[15]': 'F18 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    // DLL-on: true differential strobe on the LDQS _p ball. [ddrPinsFor]
    // drops this to SSTL135_I for DLL-off. Termination follows litex-boards.
    // River used TERMINATION=75 here with no recorded reason, not validated.
    'sdram_dqs[0]':
        'B15 SSTL135D_I SLEWRATE=FAST TERMINATION=OFF DIFFRESISTOR=100',
    'sdram_dqs[1]':
        'G18 SSTL135D_I SLEWRATE=FAST TERMINATION=OFF DIFFRESISTOR=100',
    // Fake-VTT network (no onboard VTT regulator): 6 pins driven high, 2
    // driven low, sites from litex-boards' vccio/gnd ddram subsignals.
    'ddr_vccio[0]': 'K16 SSTL135_II SLEWRATE=FAST',
    'ddr_vccio[1]': 'D17 SSTL135_II SLEWRATE=FAST',
    'ddr_vccio[2]': 'K15 SSTL135_II SLEWRATE=FAST',
    'ddr_vccio[3]': 'K17 SSTL135_II SLEWRATE=FAST',
    'ddr_vccio[4]': 'B18 SSTL135_II SLEWRATE=FAST',
    'ddr_vccio[5]': 'C6 SSTL135_II SLEWRATE=FAST',
    'ddr_gnd[0]': 'L15 SSTL135_II SLEWRATE=FAST',
    'ddr_gnd[1]': 'L16 SSTL135_II SLEWRATE=FAST',
  },
  // The Feather header as an SPI connector. MISO, SCK and MOSI follow the
  // litex-boards `feather_spi` (GPIO:14 N15, GPIO:15 R17, GPIO:16 N16). The
  // header has no chip select, so cs is the ball of Feather pin 10 (GPIO:10).
  interfaces: {
    'feather': {
      'cs': 'B8 LVCMOS33',
      'mosi': 'N16 LVCMOS33',
      'miso': 'N15 LVCMOS33 PULLMODE=UP',
      'sck': 'R17 LVCMOS33',
    },
  },
  // The Feather balls that the UART, I2C and SPI above do not use, from the
  // litex-boards `_connectors_r0_2` GPIO list, GPIO:5, 6, 9, 11, 12, 13 and
  // 18 to 23 in that order.
  gpioHeaders: {
    'feather': [
      'B10 LVCMOS33',
      'B9 LVCMOS33',
      'C8 LVCMOS33',
      'A8 LVCMOS33',
      'H2 LVCMOS33',
      'J2 LVCMOS33',
      'L4 LVCMOS33',
      'N3 LVCMOS33',
      'N4 LVCMOS33',
      'H4 LVCMOS33',
      'G4 LVCMOS33',
      'T17 LVCMOS33',
    ],
  },
  // DLL-off explicit DQS# complement: the LDQSN _n balls (A16/H17), single-
  // ended SSTL135_I. ddrPinsFor(dllOn: false) adds these and drops
  // sdram_dqs[*] to SSTL135_I; DLL-on uses the SSTL135D_I pad above alone.
  ddrDqsComplementPins: {
    'sdram_dqs_n[0]': 'A16 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
    'sdram_dqs_n[1]': 'H17 SSTL135_I SLEWRATE=FAST TERMINATION=OFF',
  },
  // The 48 MHz oscillator ball is the one confirmed clock input of this
  // board. Every other ball the catalog carries is a general I/O, so a clock
  // taken from one of them needs a DCCA. The list is deliberately short: it
  // states what is proven, and an absent ball only costs a clock buffer that
  // was not necessary.
  clockCapableSites: {'A9'},
  // DirtyJTAG speaks the OrangeCrab JTAG. openFPGALoader loads to SRAM.
  progCommand: 'openFPGALoader -c dirtyJtag \$(TOP).bit',
);

/// Digilent Arty S7-50 with the Xilinx Spartan-7 XC7S50 (csga324), 100 MHz
/// oscillator, via the open-source openXC7 flow (yosys synth_xilinx +
/// nextpnr-xilinx + prjxray, the only Xilinx flow that runs on aarch64).
///
/// Covers the oscillator, the USB-UART bridge (the HW-proven Weir-boot pins),
/// a TMDS adapter on Pmod JA, and the DDR3L sdram_* sites.
///
/// The DDR3L part is a Micron MT41K128M16: 256 MB, x16, sites from the
/// litex/migen `arty_s7` platform. Every project that drives this board wants
/// the same table, so it belongs here and not beside one project's generator.
/// Pair it with `DdrParams.artyS7()`, which carries the geometry.
///
/// CK and DQS are single-ended SSTL135 on BOTH the _p and the _n ball, not a
/// true differential pair. The DLL-off PHY drives the complement itself, so
/// there is no hard OBUFDS pair for a DIFF_SSTL135 site to feed. The XDC
/// writer emits PACKAGE_PIN and IOSTANDARD only, so migen's IN_TERM and SLEW
/// attributes are dropped.
///
/// A Vivado build reads the DQS pair as DIFF_SSTL135, and the clock pin at R2
/// as SSTL135, since bank 34 runs at 1.35 V.
///
/// The config SPI flash sites are still not here.
const _artyS7_50 = HarborBoard(
  name: 'arty-s7-50',
  spiFlashPart: 's25fl128s',
  // R2 is in bank 34, which runs at 1.35 V with the DDR3L. Vivado needs
  // SSTL135 there. The openXC7 pin set keeps the default standard.
  vivadoPins: true,
  vivadoPinOverrides: {'clk': 'R2 SSTL135'},
  vendor: HarborFpgaVendor.openXc7,
  device: 'xc7s50',
  package: 'csga324',
  oscillatorHz: 100000000,
  pins: {
    'clk': 'R2', // 100 MHz board oscillator
    'uart_tx': 'R12 LVCMOS33', // FPGA -> USB-UART bridge RX (Pmod/onboard)
    'uart_rx': 'V12 LVCMOS33', // FPGA <- USB-UART bridge TX
    // A passive TMDS adapter (the MuseLab/iCESugar PMOD-HDMI) on header JA.
    // Header pins 1 to 4 are the balls of `pmod@ja`, read as a display instead,
    // so a build binds one or the other and never both. `pmod@jb` shares no
    // ball with the display and stays free for an SPI Pmod.
    //
    // Both pins of a lane are plain LVCMOS33, NOT a differential pair, which
    // is what the iCESugar reference design does: the open Xilinx flow has no
    // TMDS_33 site, and the adapter is passive, so the design puts out the
    // true lane AND the complement itself.
    //
    // The adapter pairs a lane ACROSS the two rows of the header (its pin 1
    // with its pin 12), while the FPGA pairs balls WITHIN a row, so a lane's
    // two balls are not an FPGA pair and are not length matched. That is fine
    // at a 25 MHz pixel clock. Pair quality does not pick the header, because
    // every pin is LVCMOS33 and the lane is driven as two single-ended pins.
    // JA is the header the adapter is wired to on the bench.
    //
    // Lane order matches the display's `gpdi` bus: 0 blue, 1 green, 2 red,
    // 3 clock. Polarity comes from the adapter schematic, which puts the MINUS
    // side of every lane on header pins 1 to 4 and the PLUS side on 7 to 10.
    // TMDS reads the difference between the two pins, so swapping them inverts
    // the bits and 8b/10b decoding fails. Swapping every lane does not cancel.
    //
    // No drive strength is set. The iCESugar reference uses DRIVE=4 on Lattice,
    // but the XDC writer emits PACKAGE_PIN and IOSTANDARD only, so a DRIVE here
    // would read as if it applied and would not. If the lanes need taming, add
    // it to the XDC writer first, and check that nextpnr-xilinx accepts it.
    //
    // Sites from the Digilent Arty-S7-50 master XDC (JA1=L17 JA2=L18 JA3=M14
    // JA4=N14, JA7=M16 JA8=M17 JA9=M18 JA10=N18), all bank 14.
    'gpdi_dp[0]': 'M18 LVCMOS33', // blue +, header pin 9
    'gpdi_dp[1]': 'M17 LVCMOS33', // green +, header pin 8
    'gpdi_dp[2]': 'M16 LVCMOS33', // red +, header pin 7
    'gpdi_dp[3]': 'N18 LVCMOS33', // clock +, header pin 10
    'gpdi_dn[0]': 'M14 LVCMOS33', // blue -, header pin 3
    'gpdi_dn[1]': 'L18 LVCMOS33', // green -, header pin 2
    'gpdi_dn[2]': 'L17 LVCMOS33', // red -, header pin 1
    'gpdi_dn[3]': 'N14 LVCMOS33', // clock -, header pin 4
    // User LEDs. Sites from the Digilent Arty-S7-50 master XDC. The LiteX
    // digilent_arty_s7 platform gives the same sites. Both are bank 15,
    // LVCMOS33. The reference manual says the four plain LEDs are anode
    // connected and light on a logic high, and that the RGB LED inputs drive
    // a transistor that inverts, so a logic high lights the RGB LED too. All
    // ten pins are active high. The XDC names led[0] to led[3] LD2 to LD5.
    'led[0]': 'E18 LVCMOS33',
    'led[1]': 'F13 LVCMOS33',
    'led[2]': 'E13 LVCMOS33',
    'led[3]': 'H15 LVCMOS33',
    'led0_r': 'J15 LVCMOS33',
    'led0_g': 'G17 LVCMOS33',
    'led0_b': 'F15 LVCMOS33',
    'led1_r': 'E15 LVCMOS33',
    'led1_g': 'F18 LVCMOS33',
    'led1_b': 'E14 LVCMOS33',
    // DDR3L (Micron MT41K128M16, 256 MB, x16). Address a[13:0] gives 14 row
    // lines. Lane 0 is DM0/DQS0 with DQ[7:0], lane 1 is DM1/DQS1 with
    // DQ[15:8], in litex site order.
    //
    // Both DQS rails are constrained. The PHY always drives the _n rail, so
    // leaving it out fails place-and-route with "no IOSTANDARD" rather than
    // falling back to a generated complement.
    'sdram_ck': 'R5 DIFF_SSTL135',
    'sdram_ck_n': 'T4 DIFF_SSTL135',
    'sdram_cke': 'T2 SSTL135',
    'sdram_cs_n': 'R3 SSTL135',
    'sdram_ras_n': 'U1 SSTL135',
    'sdram_cas_n': 'V3 SSTL135',
    'sdram_we_n': 'P7 SSTL135',
    'sdram_odt': 'P5 SSTL135',
    'sdram_reset_n': 'J6 SSTL135',
    'sdram_ba[0]': 'V5 SSTL135',
    'sdram_ba[1]': 'T1 SSTL135',
    'sdram_ba[2]': 'U3 SSTL135',
    'sdram_addr[0]': 'U2 SSTL135',
    'sdram_addr[1]': 'R4 SSTL135',
    'sdram_addr[2]': 'V2 SSTL135',
    'sdram_addr[3]': 'V4 SSTL135',
    'sdram_addr[4]': 'T3 SSTL135',
    'sdram_addr[5]': 'R7 SSTL135',
    'sdram_addr[6]': 'V6 SSTL135',
    'sdram_addr[7]': 'T6 SSTL135',
    'sdram_addr[8]': 'U7 SSTL135',
    'sdram_addr[9]': 'V7 SSTL135',
    'sdram_addr[10]': 'P6 SSTL135',
    'sdram_addr[11]': 'T5 SSTL135',
    'sdram_addr[12]': 'R6 SSTL135',
    'sdram_addr[13]': 'U6 SSTL135',
    'sdram_dm[0]': 'K4 SSTL135',
    'sdram_dm[1]': 'M3 SSTL135',
    'sdram_dq[0]': 'K2 SSTL135',
    'sdram_dq[1]': 'K3 SSTL135',
    'sdram_dq[2]': 'L4 SSTL135',
    'sdram_dq[3]': 'M6 SSTL135',
    'sdram_dq[4]': 'K6 SSTL135',
    'sdram_dq[5]': 'M4 SSTL135',
    'sdram_dq[6]': 'L5 SSTL135',
    'sdram_dq[7]': 'L6 SSTL135',
    'sdram_dq[8]': 'N4 SSTL135',
    'sdram_dq[9]': 'R1 SSTL135',
    'sdram_dq[10]': 'N1 SSTL135',
    'sdram_dq[11]': 'N5 SSTL135',
    'sdram_dq[12]': 'M2 SSTL135',
    'sdram_dq[13]': 'P1 SSTL135',
    'sdram_dq[14]': 'M1 SSTL135',
    'sdram_dq[15]': 'P2 SSTL135',
    'sdram_dqs[0]': 'K1 SSTL135',
    'sdram_dqs[1]': 'N3 SSTL135',
    'sdram_dqs_n[0]': 'L1 SSTL135',
    'sdram_dqs_n[1]': 'N2 SSTL135',
  },
  // Pmod headers as SPI connectors, wired to the Digilent Pmod-SPI (Type 2A)
  // convention: connector pin 1 = ~CS, 2 = MOSI, 3 = MISO, 4 = SCK. A device
  // with `iface=pmod@ja` (e.g. a PmodSD SD card in SPI mode) binds its pads
  // here. MISO gets a pull-up so an empty socket reads high, not floating.
  // Sites from the Digilent Arty-S7-50 master XDC (JA1=L17 JA2=L18 JA3=M14
  // JA4=N14; JB1=P17 JB2=P18 JB3=R18 JB4=T18; JD1=V15 JD2=U12 JD3=V13 JD4=T12), all bank 14
  // LVCMOS33. The LiteX digilent_arty_s7 platform gives the same JD sites.
  interfaces: {
    'pmod@ja': {
      'cs': 'L17 LVCMOS33',
      'mosi': 'L18 LVCMOS33',
      'miso': 'M14 LVCMOS33 PULLTYPE=PULLUP',
      'sck': 'N14 LVCMOS33',
    },
    'pmod@jb': {
      'cs': 'P17 LVCMOS33',
      'mosi': 'P18 LVCMOS33',
      'miso': 'R18 LVCMOS33 PULLTYPE=PULLUP',
      'sck': 'T18 LVCMOS33',
    },
    'pmod@jd': {
      'cs': 'V15 LVCMOS33',
      'mosi': 'U12 LVCMOS33',
      'miso': 'V13 LVCMOS33 PULLTYPE=PULLUP',
      'sck': 'T12 LVCMOS33',
    },
  },
  // Four plain LEDs on pixels 0 to 3 and two RGB LEDs on pixels 4 and 5, all
  // active high. The Digilent Arty S7 Reference Manual advises at most 50%
  // duty on the RGB LEDs, so their ceiling is 128 of 255.
  ledChannels: [
    HarborBoardLedChannel(
      HarborLedChannelConfig.pwm([
        HarborLedPin(0, HarborLedByte.b),
        HarborLedPin(1, HarborLedByte.b),
        HarborLedPin(2, HarborLedByte.b),
        HarborLedPin(3, HarborLedByte.b),
        HarborLedPin(4, HarborLedByte.r, maxDuty: 128),
        HarborLedPin(4, HarborLedByte.g, maxDuty: 128),
        HarborLedPin(4, HarborLedByte.b, maxDuty: 128),
        HarborLedPin(5, HarborLedByte.r, maxDuty: 128),
        HarborLedPin(5, HarborLedByte.g, maxDuty: 128),
        HarborLedPin(5, HarborLedByte.b, maxDuty: 128),
      ]),
      [
        'led[0]',
        'led[1]',
        'led[2]',
        'led[3]',
        'led0_r',
        'led0_g',
        'led0_b',
        'led1_r',
        'led1_g',
        'led1_b',
      ],
    ),
  ],
);

/// Alinx AX7203 with the Xilinx Artix-7 XC7A200T-2FBG484I, 200 MHz
/// differential oscillator, via the openXC7 flow.
///
/// Sites come from the Alinx AX7203 user manual V1.0 (page numbers in the
/// comments). Pins and IO standards that the manual does not give come from
/// the litex-boards `alinx_ax7203` platform, and each one is marked "LiteX".
/// Where the two disagree, the manual wins.
///
/// The DDR3 is two Micron MT41J256M16HA-125 parts on a 32-bit bus (p.12).
/// Pair it with `HarborDdrConfig.ax7203()`. Banks 34 and 35 run at 1.5 V
/// (p.10), so the DDR3 pins are SSTL15. CK is a DIFF_SSTL15 pair. DQS is
/// SSTL15 on both balls, the same choice as the Arty S7 preset, which is
/// hardware-proven with this PHY on openXC7. LiteX uses DIFF_SSTL15 for DQS.
/// DQ and DQS take IN_TERM=UNTUNED_SPLIT_50 as in LiteX.
///
/// The two KSZ9031 RGMII PHYs are `eth0` (PHY1) and `eth1` (PHY2), both at
/// MDIO address 1 (p.27-29). Each has `eth<n>_rgmii_*` pins with the port
/// names of an RGMII `HarborEthernetMac`, and `eth<n>_mdc`, `eth<n>_mdio`
/// and `eth<n>_rst_n`. Use `HarborEthernetConfig.ax7203()` for the MACs,
/// with `mdioPad: true`. All pins of both PHYs are in bank 16, so each RX
/// clock (B17 and E19, SRCC) reaches its RX pins through a BUFIO. The
/// preset has no RX delay taps, so the MACs need no IDELAYCTRL. If taps are
/// added, the bank 16 clock region needs its own IDELAYCTRL, since the DDR3
/// one is in bank 34 or 35.
///
/// The top must give each MAC `clk125` and `clk125_90` from an MMCM or PLL
/// output that the DDR3 tree does not use, and must drive `eth<n>_rst_n`.
/// The KSZ9031 needs its reset low for 10 ms after power up. On a Wishbone
/// fabric the MAC DMA port is one request at a time. Use AXI4 for the full
/// rate.
///
/// The PCIe x4 connector is hardware-proven at Gen1 x1 through the openXC7
/// flow: the 100 MHz host reference clock is on MGTREFCLK1 of quad 216, so a
/// 7-series hard-IP wrapper must use GTREFCLK1 and PLL0REFCLKSEL=3'b010. Lane
/// zero is channel 1 (GTPE2_CHANNEL_X0Y5), not channel 0. The remaining board
/// lane/channel order is 1/0, 2/2, 3/3. The `MGT` pin-map marker suppresses an
/// invalid IOSTANDARD property on transceiver and reference-clock pads.
const _ax7203 = HarborBoard(
  name: 'ax7203',
  ethernetPhy: HarborEthPhy.rgmii,
  vendor: HarborFpgaVendor.openXc7,
  device: 'xc7a200t',
  package: 'fbg484',
  speedGrade: '2',
  oscillatorHz: 200000000,
  clockNPortName: 'clk_n',
  pins: {
    // SYS_CLK_P/N on the bank 34 MRCC pair (p.10-11). The oscillator is AC
    // coupled. DIFF_SSTL15 is from LiteX.
    'clk': 'R4 DIFF_SSTL15',
    'clk_n': 'T4 DIFF_SSTL15',
    // SoM reset key, active low (p.17-18). LVCMOS15 is from LiteX. The name
    // matches the HarborSoC `reset_n` port.
    'reset_n': 'T6 LVCMOS15',
    // CP2102 USB-UART (p.36).
    'uart_tx': 'N15 LVCMOS33', // UART1_TXD, FPGA drives the CP2102 RXD
    'uart_rx': 'P20 LVCMOS33', // UART1_RXD, FPGA reads the CP2102 TXD
    // Carrier user LEDs LED1-4, active low (p.41-42).
    'led_n[0]': 'B13 LVCMOS33',
    'led_n[1]': 'C13 LVCMOS33',
    'led_n[2]': 'D14 LVCMOS33',
    'led_n[3]': 'D15 LVCMOS33',
    // SoM user LED1, active high, on the 1.5 V bank 34 (p.16-17).
    'som_led': 'W5 LVCMOS15',
    // Carrier keys KEY1 and KEY2, active low (p.40-41).
    'key_n[0]': 'J21 LVCMOS33',
    'key_n[1]': 'E13 LVCMOS33',
    // On-board 125 MHz SiT9102 GTP reference clock (p.11-12).
    'gtp_refclk_p': 'F6 MGT',
    'gtp_refclk_n': 'E6 MGT',
    // PCIe x4 (p.29-31). These are MGT pads except PERST#.
    'pcie_refclk_p': 'F10 MGT',
    'pcie_refclk_n': 'E10 MGT',
    // The PCIe PHY resets its MMCM while PERST# is low, so this pin needs the
    // pull-up.
    'pcie_perst_n': 'J20 LVCMOS33 PULLTYPE=PULLUP',
    'pcie_rxp[0]': 'D11 MGT',
    'pcie_rxn[0]': 'C11 MGT',
    'pcie_txp[0]': 'D5 MGT',
    'pcie_txn[0]': 'C5 MGT',
    'pcie_rxp[1]': 'B8 MGT',
    'pcie_rxn[1]': 'A8 MGT',
    'pcie_txp[1]': 'B4 MGT',
    'pcie_txn[1]': 'A4 MGT',
    'pcie_rxp[2]': 'B10 MGT',
    'pcie_rxn[2]': 'A10 MGT',
    'pcie_txp[2]': 'B6 MGT',
    'pcie_txn[2]': 'A6 MGT',
    'pcie_rxp[3]': 'D9 MGT',
    'pcie_rxn[3]': 'C9 MGT',
    'pcie_txp[3]': 'D7 MGT',
    'pcie_txn[3]': 'C7 MGT',
    // N25Q128 configuration flash (p.13). CCLK is driven through STARTUPE2.
    'spi_cs_n': 'T19 LVCMOS33',
    'spi_io[0]': 'P22 LVCMOS33',
    'spi_io[1]': 'R22 LVCMOS33',
    'spi_io[2]': 'P21 LVCMOS33',
    'spi_io[3]': 'R21 LVCMOS33',
    // SiI9134 HDMI transmitter, parallel input (p.31-32). hdmi_d[23:16],
    // [15:8] and [7:0] drive the top 8 bits of the SiI9134 D[35:24], D[23:12]
    // and D[11:0] channels. The color of each channel is set by the SiI9134
    // input setup over I2C. LiteX names hdmi_d[7:0] red and [23:16] blue.
    // 9134_CLK to IDCK. Drive it from the display's forwarded pixel clock.
    'hdmi_clk': 'M13 LVCMOS33',
    'hdmi_de': 'V13 LVCMOS33',
    'hdmi_hsync': 'T15 LVCMOS33',
    'hdmi_vsync': 'T14 LVCMOS33',
    'hdmi_reset_n': 'J19 LVCMOS33', // 9134_nRESET
    'hdmi_d[0]': 'V14 LVCMOS33',
    'hdmi_d[1]': 'H14 LVCMOS33',
    'hdmi_d[2]': 'J14 LVCMOS33',
    'hdmi_d[3]': 'K13 LVCMOS33',
    'hdmi_d[4]': 'K14 LVCMOS33',
    'hdmi_d[5]': 'L13 LVCMOS33',
    'hdmi_d[6]': 'L19 LVCMOS33',
    'hdmi_d[7]': 'L20 LVCMOS33',
    'hdmi_d[8]': 'K17 LVCMOS33',
    'hdmi_d[9]': 'J17 LVCMOS33',
    'hdmi_d[10]': 'L16 LVCMOS33',
    'hdmi_d[11]': 'K16 LVCMOS33',
    'hdmi_d[12]': 'L14 LVCMOS33',
    'hdmi_d[13]': 'L15 LVCMOS33',
    'hdmi_d[14]': 'M15 LVCMOS33',
    'hdmi_d[15]': 'M16 LVCMOS33',
    'hdmi_d[16]': 'L18 LVCMOS33',
    'hdmi_d[17]': 'M18 LVCMOS33',
    'hdmi_d[18]': 'N18 LVCMOS33',
    'hdmi_d[19]': 'N19 LVCMOS33',
    'hdmi_d[20]': 'M20 LVCMOS33',
    'hdmi_d[21]': 'N20 LVCMOS33',
    'hdmi_d[22]': 'L21 LVCMOS33',
    'hdmi_d[23]': 'M21 LVCMOS33',
    // HDMI I2C, from LiteX (the manual draws the nets but gives no balls). On
    // this board the pair is the SiI9134 and SiI9013 config bus, not the
    // monitor DDC. It uses the ULX3S sideband names so a display DDC
    // controller binds to it. The manual gives no I2C address.
    'gpdi_scl': 'E16 LVCMOS33',
    'gpdi_sda': 'F16 LVCMOS33',
    // DDR3 (p.12-15). DQ[15:0] with DQS0-1/DM0-1 go to one chip and DQ[31:16]
    // with DQS2-3/DM2-3 to the other. Address and command are shared.
    'sdram_ck': 'R3 DIFF_SSTL15',
    'sdram_ck_n': 'R2 DIFF_SSTL15',
    'sdram_cke': 'T5 SSTL15',
    'sdram_cs_n': 'AB3 SSTL15', // DDR3_S0
    'sdram_ras_n': 'V4 SSTL15',
    'sdram_cas_n': 'W4 SSTL15',
    'sdram_we_n': 'AA1 SSTL15',
    'sdram_odt': 'U5 SSTL15',
    'sdram_reset_n': 'W6 LVCMOS15', // LVCMOS15 is from LiteX
    'sdram_ba[0]': 'AA3 SSTL15',
    'sdram_ba[1]': 'Y3 SSTL15',
    'sdram_ba[2]': 'Y4 SSTL15',
    'sdram_addr[0]': 'AA4 SSTL15',
    'sdram_addr[1]': 'AB2 SSTL15',
    'sdram_addr[2]': 'AA5 SSTL15',
    'sdram_addr[3]': 'AB5 SSTL15',
    'sdram_addr[4]': 'AB1 SSTL15',
    'sdram_addr[5]': 'U3 SSTL15',
    'sdram_addr[6]': 'W1 SSTL15',
    'sdram_addr[7]': 'T1 SSTL15',
    'sdram_addr[8]': 'V2 SSTL15',
    'sdram_addr[9]': 'U2 SSTL15',
    'sdram_addr[10]': 'Y1 SSTL15',
    'sdram_addr[11]': 'W2 SSTL15',
    'sdram_addr[12]': 'Y2 SSTL15',
    'sdram_addr[13]': 'U1 SSTL15',
    'sdram_addr[14]': 'V3 SSTL15',
    'sdram_dm[0]': 'D2 SSTL15',
    'sdram_dm[1]': 'G2 SSTL15',
    'sdram_dm[2]': 'M2 SSTL15',
    'sdram_dm[3]': 'M5 SSTL15',
    'sdram_dqs[0]': 'E1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[1]': 'K2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[2]': 'M1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[3]': 'P5 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[0]': 'D1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[1]': 'J2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[2]': 'L1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[3]': 'P4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[0]': 'C2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[1]': 'G1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[2]': 'A1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[3]': 'F3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[4]': 'B2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[5]': 'F1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[6]': 'B1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[7]': 'E2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[8]': 'H3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[9]': 'G3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[10]': 'H2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[11]': 'H5 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[12]': 'J1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[13]': 'J5 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[14]': 'K1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[15]': 'H4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[16]': 'L4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[17]': 'M3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[18]': 'L3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[19]': 'J6 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[20]': 'K3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[21]': 'K6 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[22]': 'J4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[23]': 'L5 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[24]': 'P1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[25]': 'N4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[26]': 'R1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[27]': 'N2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[28]': 'M6 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[29]': 'N5 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[30]': 'P6 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[31]': 'P2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    // KSZ9031 PHY1, RGMII (p.28-29). LVCMOS33 is from LiteX.
    'eth0_rgmii_txc': 'E18 LVCMOS33',
    'eth0_rgmii_txd[0]': 'C20 LVCMOS33',
    'eth0_rgmii_txd[1]': 'D20 LVCMOS33',
    'eth0_rgmii_txd[2]': 'A19 LVCMOS33',
    'eth0_rgmii_txd[3]': 'A18 LVCMOS33',
    'eth0_rgmii_tx_ctl': 'F18 LVCMOS33',
    'eth0_rgmii_rxc': 'B17 LVCMOS33',
    'eth0_rgmii_rxd[0]': 'A16 LVCMOS33',
    'eth0_rgmii_rxd[1]': 'B18 LVCMOS33',
    'eth0_rgmii_rxd[2]': 'C18 LVCMOS33',
    'eth0_rgmii_rxd[3]': 'C19 LVCMOS33',
    'eth0_rgmii_rx_ctl': 'A15 LVCMOS33',
    'eth0_mdc': 'B16 LVCMOS33',
    'eth0_mdio': 'B15 LVCMOS33',
    'eth0_rst_n': 'D16 LVCMOS33',
    // KSZ9031 PHY2, RGMII (p.29). LVCMOS33 is from LiteX.
    'eth1_rgmii_txc': 'A14 LVCMOS33',
    'eth1_rgmii_txd[0]': 'E17 LVCMOS33',
    'eth1_rgmii_txd[1]': 'C14 LVCMOS33',
    'eth1_rgmii_txd[2]': 'C15 LVCMOS33',
    'eth1_rgmii_txd[3]': 'A13 LVCMOS33',
    'eth1_rgmii_tx_ctl': 'D17 LVCMOS33',
    'eth1_rgmii_rxc': 'E19 LVCMOS33',
    'eth1_rgmii_rxd[0]': 'A20 LVCMOS33',
    'eth1_rgmii_rxd[1]': 'B20 LVCMOS33',
    'eth1_rgmii_rxd[2]': 'D19 LVCMOS33',
    'eth1_rgmii_rxd[3]': 'C17 LVCMOS33',
    'eth1_rgmii_rx_ctl': 'F19 LVCMOS33',
    'eth1_mdc': 'F20 LVCMOS33',
    'eth1_mdio': 'C22 LVCMOS33',
    'eth1_rst_n': 'B22 LVCMOS33',
  },
  // R4 is the P side of a bank 34 MRCC pair (p.10). B17 and E19 are the
  // RGMII RX clocks, on SRCC pins.
  clockCapableSites: {'R4', 'B17', 'E19'},
);

/// Xilinx KC705 with the Kintex-7 XC7K325T-2FFG900C, 200 MHz differential
/// oscillator, via the openXC7 flow.
///
/// Sites and IO standards come from the Xilinx KC705 board file
/// (`part0_pins.xml`, XilinxBoardStore 2021.2, board revision 1.6), which
/// follows the master XDC. The board file has the LCD, BPI flash and user SMA
/// pins. LiteX has the LCD, BPI flash, Si570 and SMA pins. The SD card,
/// FLASH_WAIT, PMBus and FMC_C2M_PG pins are only in the master XDC (UG810
/// appendix C), and each group is marked "Xilinx". The DDR3 SODIMM, the
/// ADV7511 HDMI pads and the SI5324 pads are in neither file. They come from
/// the litex-boards `xilinx_kc705` platform, and each group is marked "LiteX". Where the
/// sources disagree, the Xilinx files win.
///
/// Banks 14 and 15 are fixed at 2.5 V. Banks 12, 13, 16, 17 and 18 are on
/// VADJ, which is 2.5 V by default and can be 1.8 V or 3.3 V, so their
/// LVCMOS25 pins assume the default. A design that changes VADJ must change
/// the IO standard of every LVCMOS25 or LVDS_25 pin in those banks. Banks 32 to
/// 34 run at 1.5 V. The DDR3 pins are SSTL15 (UG810 Table 1-3). The `MGT`
/// pin-map marker suppresses an invalid IOSTANDARD property on transceiver
/// and reference-clock pads.
///
/// The BPI flash pins share balls with the configuration pins. Its data bits 0
/// to 3 and CE# are the SPI flash balls. A design that drives them must keep
/// the configuration mode in mind.
///
/// This preset lists the pads for later DDR3, PCIe x8, GMII Ethernet, HDMI
/// and SFP work. The reset button is active high. A `HarborSoC` with clock
/// domains takes an active-low `reset_n`, so a top must invert `reset`.
const _kc705 = HarborBoard(
  name: 'kc705',
  sdCardDetect: HarborSdCardDetect.low,
  sdCardDetectBroken: true,
  spiFlashPart: 'n25q128',
  ethernetPhy: HarborEthPhy.gmii,
  vendor: HarborFpgaVendor.openXc7,
  device: 'xc7k325t',
  package: 'ffg900',
  speedGrade: '2',
  oscillatorHz: 200000000,
  clockNPortName: 'clk_n',
  progCommand: 'openFPGALoader -b kc705 \$(TOP).bit',
  // The push buttons C, N, S, W and E, the DIP switches and the LEDs are
  // active high.
  gpioGroups: {
    HarborBoardGpioGroup.buttons: HarborBoardGpioPins([
      'btn_c',
      'btn_n',
      'btn_s',
      'btn_w',
      'btn_e',
    ]),
    HarborBoardGpioGroup.dips: HarborBoardGpioPins([
      'dip[0]',
      'dip[1]',
      'dip[2]',
      'dip[3]',
    ]),
    HarborBoardGpioGroup.leds: HarborBoardGpioPins([
      'led[0]',
      'led[1]',
      'led[2]',
      'led[3]',
      'led[4]',
      'led[5]',
      'led[6]',
      'led[7]',
    ]),
  },
  bitstreamPatches: [
    // The reference clock is in quad 115 and lane 0 is in quad 116. The
    // netlist uses the reference clock as a local one, so the tools do not
    // set the north reference clock path of quad 116. FASM lines of the
    // tile pair and one frame bit set it.
    HarborBitstreamPatch(
      whenPin: 'pcie_refclk_p',
      fasmLines: [
        'GTX_CHANNEL_3_X219Y254.GTXE2_CHANNEL.GTREFCLK1_USED',
        'GTX_COMMON_X219Y231.GTXE2_COMMON.GTREFCLK0_USED',
        'GTX_COMMON_X219Y231.GTXE2_COMMON.GTREFCLK1_USED',
      ],
      frames: [
        HarborFramePatch(frame: 0x00002C9F, word: 46, orMask: 0x00020000),
      ],
    ),
  ],
  pins: {
    // SYSCLK 200 MHz oscillator on the bank 33 MRCC pair. DIFF_SSTL15 is from
    // part0_pins.xml. UG810 Table 1-9 says LVDS. Both are valid on a 1.5 V
    // bank.
    'clk': 'AD12 DIFF_SSTL15',
    'clk_n': 'AD11 DIFF_SSTL15',
    // CPU_RESET push button, active high (Xilinx). A top must invert it for
    // the active-low `reset_n` port of a HarborSoC.
    'reset': 'AB7 LVCMOS15',
    // CP2103 USB-UART. The sites are Xilinx and LVCMOS25 is LiteX.
    'uart_tx': 'K24 LVCMOS25',
    'uart_rx': 'M19 LVCMOS25',
    // User LEDs, active high (Xilinx sites and IO standards).
    'led[0]': 'AB8 LVCMOS15',
    'led[1]': 'AA8 LVCMOS15',
    'led[2]': 'AC9 LVCMOS15',
    'led[3]': 'AB9 LVCMOS15',
    'led[4]': 'AE26 LVCMOS25',
    'led[5]': 'G19 LVCMOS25',
    'led[6]': 'E18 LVCMOS25',
    'led[7]': 'F16 LVCMOS25',
    // Push buttons C, N, S, W, E, active high (Xilinx).
    'btn_c': 'G12 LVCMOS25',
    'btn_n': 'AA12 LVCMOS15',
    'btn_s': 'AB12 LVCMOS15',
    'btn_w': 'AC6 LVCMOS15',
    'btn_e': 'AG5 LVCMOS15',
    // DIP switches (Xilinx).
    'dip[0]': 'Y29 LVCMOS25',
    'dip[1]': 'W29 LVCMOS25',
    'dip[2]': 'AA28 LVCMOS25',
    'dip[3]': 'Y28 LVCMOS25',
    // N25Q128 quad SPI flash (Xilinx). CCLK is driven through STARTUPE2.
    'spi_cs_n': 'U19 LVCMOS25',
    'spi_io[0]': 'P24 LVCMOS25',
    'spi_io[1]': 'R25 LVCMOS25',
    'spi_io[2]': 'R20 LVCMOS25',
    'spi_io[3]': 'R21 LVCMOS25',
    // PCIe x8 edge connector (Xilinx). Reference clock is MGTREFCLK1 of quad
    // 115, IBUFDS_GTE2_X0Y1. PERST# is bank 16, 2.5 V. Lanes 0 to 3 are quad
    // 116 channels 3 to 0, and lane 0 is GTXE2_CHANNEL_X0Y7. Lanes 4 to 7 are
    // quad 115 channels 3 to 0. The bitstream patch above sets the path from
    // the reference clock in quad 115 to quad 116.
    'pcie_refclk_p': 'U8 MGT',
    'pcie_refclk_n': 'U7 MGT',
    'pcie_perst_n': 'G25 LVCMOS25 PULLTYPE=PULLUP',
    'pcie_rxp[0]': 'M6 MGT',
    'pcie_rxp[1]': 'P6 MGT',
    'pcie_rxp[2]': 'R4 MGT',
    'pcie_rxp[3]': 'T6 MGT',
    'pcie_rxp[4]': 'V6 MGT',
    'pcie_rxp[5]': 'W4 MGT',
    'pcie_rxp[6]': 'Y6 MGT',
    'pcie_rxp[7]': 'AA4 MGT',
    'pcie_rxn[0]': 'M5 MGT',
    'pcie_rxn[1]': 'P5 MGT',
    'pcie_rxn[2]': 'R3 MGT',
    'pcie_rxn[3]': 'T5 MGT',
    'pcie_rxn[4]': 'V5 MGT',
    'pcie_rxn[5]': 'W3 MGT',
    'pcie_rxn[6]': 'Y5 MGT',
    'pcie_rxn[7]': 'AA3 MGT',
    'pcie_txp[0]': 'L4 MGT',
    'pcie_txp[1]': 'M2 MGT',
    'pcie_txp[2]': 'N4 MGT',
    'pcie_txp[3]': 'P2 MGT',
    'pcie_txp[4]': 'T2 MGT',
    'pcie_txp[5]': 'U4 MGT',
    'pcie_txp[6]': 'V2 MGT',
    'pcie_txp[7]': 'Y2 MGT',
    'pcie_txn[0]': 'L3 MGT',
    'pcie_txn[1]': 'M1 MGT',
    'pcie_txn[2]': 'N3 MGT',
    'pcie_txn[3]': 'P1 MGT',
    'pcie_txn[4]': 'T1 MGT',
    'pcie_txn[5]': 'U3 MGT',
    'pcie_txn[6]': 'V1 MGT',
    'pcie_txn[7]': 'Y1 MGT',
    // 88E1111 PHY in GMII mode, bank 14 and 15, 2.5 V (Xilinx sites and IO
    // standards).
    'eth0_gmii_gtx_clk': 'K30 LVCMOS25',
    'eth0_gmii_tx_clk': 'M28 LVCMOS25',
    'eth0_gmii_txd[0]': 'N27 LVCMOS25',
    'eth0_gmii_txd[1]': 'N25 LVCMOS25',
    'eth0_gmii_txd[2]': 'M29 LVCMOS25',
    'eth0_gmii_txd[3]': 'L28 LVCMOS25',
    'eth0_gmii_txd[4]': 'J26 LVCMOS25',
    'eth0_gmii_txd[5]': 'K26 LVCMOS25',
    'eth0_gmii_txd[6]': 'L30 LVCMOS25',
    'eth0_gmii_txd[7]': 'J28 LVCMOS25',
    'eth0_gmii_tx_en': 'M27 LVCMOS25',
    'eth0_gmii_tx_er': 'N29 LVCMOS25',
    'eth0_gmii_rx_clk': 'U27 LVCMOS25',
    'eth0_gmii_rxd[0]': 'U30 LVCMOS25',
    'eth0_gmii_rxd[1]': 'U25 LVCMOS25',
    'eth0_gmii_rxd[2]': 'T25 LVCMOS25',
    'eth0_gmii_rxd[3]': 'U28 LVCMOS25',
    'eth0_gmii_rxd[4]': 'R19 LVCMOS25',
    'eth0_gmii_rxd[5]': 'T27 LVCMOS25',
    'eth0_gmii_rxd[6]': 'T26 LVCMOS25',
    'eth0_gmii_rxd[7]': 'T28 LVCMOS25',
    'eth0_gmii_rx_dv': 'R28 LVCMOS25',
    'eth0_gmii_rx_er': 'V26 LVCMOS25',
    'eth0_gmii_crs': 'R30 LVCMOS25',
    'eth0_gmii_col': 'W19 LVCMOS25',
    'eth0_mdc': 'R23 LVCMOS25',
    'eth0_mdio': 'J21 LVCMOS25',
    'eth0_rst_n': 'L20 LVCMOS25',
    'eth0_int_n': 'N30 LVCMOS25',
    // Shared I2C bus and PCA9548 mux reset (Xilinx). The ADV7511 sits behind
    // the mux. The board has external pull-ups.
    'i2c_scl': 'K21 LVCMOS25',
    'i2c_sda': 'L21 LVCMOS25',
    'i2c_mux_reset_n': 'P23 LVCMOS25',
    // SFP cage, quad 117 channel 2 (UG810 Table 1-14). On boards before
    // Rev 1.1 the RX pair is swapped on the SFP+ connector. The 125 MHz
    // oscillator is MGTREFCLK0 of quad 117 (Xilinx name SGMIICLK_Q0).
    // TX_DISABLE and LOS use LVCMOS25 from LiteX. The Xilinx file lists LVDS.
    'sfp_txp': 'H2 MGT',
    'sfp_txn': 'H1 MGT',
    'sfp_rxp': 'G4 MGT',
    'sfp_rxn': 'G3 MGT',
    'sfp_refclk_p': 'G8 MGT',
    'sfp_refclk_n': 'G7 MGT',
    'sfp_tx_disable': 'Y20 LVCMOS25',
    'sfp_los': 'P19 LVCMOS25',
    // SI5324 clock synthesizer, all LiteX. CLKOUT feeds MGTREFCLK0 of quad 116.
    'si5324_clkout_p': 'L8 MGT',
    'si5324_clkout_n': 'L7 MGT',
    'si5324_clkin_p': 'W27 LVDS_25',
    'si5324_clkin_n': 'W28 LVDS_25',
    'si5324_rst_n': 'AE20 LVCMOS25',
    'si5324_int_n': 'AG24 LVCMOS25',
    // ADV7511 HDMI transmitter, all LiteX. hdmi_d[0] to hdmi_d[17] go to the
    // ADV7511 D8 to D25 inputs (UG810 Table 1-21).
    'hdmi_clk': 'K18 LVCMOS25',
    'hdmi_de': 'H17 LVCMOS25',
    'hdmi_hsync': 'J18 LVCMOS25',
    'hdmi_vsync': 'H20 LVCMOS25',
    'hdmi_int_n': 'AH24 LVCMOS25',
    'hdmi_spdif': 'J17 LVCMOS25',
    'hdmi_spdif_out': 'G20 LVCMOS25',
    'hdmi_d[0]': 'B23 LVCMOS25',
    'hdmi_d[1]': 'A23 LVCMOS25',
    'hdmi_d[2]': 'E23 LVCMOS25',
    'hdmi_d[3]': 'D23 LVCMOS25',
    'hdmi_d[4]': 'F25 LVCMOS25',
    'hdmi_d[5]': 'E25 LVCMOS25',
    'hdmi_d[6]': 'E24 LVCMOS25',
    'hdmi_d[7]': 'D24 LVCMOS25',
    'hdmi_d[8]': 'F26 LVCMOS25',
    'hdmi_d[9]': 'E26 LVCMOS25',
    'hdmi_d[10]': 'G23 LVCMOS25',
    'hdmi_d[11]': 'G24 LVCMOS25',
    'hdmi_d[12]': 'J19 LVCMOS25',
    'hdmi_d[13]': 'H19 LVCMOS25',
    'hdmi_d[14]': 'L17 LVCMOS25',
    'hdmi_d[15]': 'L18 LVCMOS25',
    'hdmi_d[16]': 'K19 LVCMOS25',
    'hdmi_d[17]': 'K20 LVCMOS25',
    // 16x2 character LCD through a level shifter, 1.5 V (Xilinx). The 4-bit
    // data bus is DB4 to DB7.
    'lcd_db4': 'AA13 LVCMOS15',
    'lcd_db5': 'AA10 LVCMOS15',
    'lcd_db6': 'AA11 LVCMOS15',
    'lcd_db7': 'Y10 LVCMOS15',
    'lcd_rs': 'Y11 LVCMOS15',
    'lcd_rw': 'AB13 LVCMOS15',
    'lcd_e': 'AB10 LVCMOS15',
    // SD card slot, bank 12 on VADJ (Xilinx XDC only). The CMD, CLK
    // and DAT lines go through a level shifter. DAT3 is the CD_DAT3 line. Card
    // detect and write protect go straight to the FPGA.
    'sd_clk': 'AB23 LVCMOS25',
    'sd_cmd': 'AB22 LVCMOS25',
    'sd_dat[0]': 'AC20 LVCMOS25',
    'sd_dat[1]': 'AA23 LVCMOS25',
    'sd_dat[2]': 'AA22 LVCMOS25',
    'sd_dat[3]': 'AC21 LVCMOS25',
    'sd_cd': 'AA21 LVCMOS25 PULLTYPE=PULLUP',
    'sd_wp': 'Y21 LVCMOS25',
    // BPI linear flash (Xilinx). Data bits 0 to 3 and CE# are the balls of
    // `spi_io[0]` to `spi_io[3]` and `spi_cs_n`, so they have no second name.
    // Every BPI ball is also a configuration pin.
    'flash_a[0]': 'W22 LVCMOS25',
    'flash_a[1]': 'W21 LVCMOS25',
    'flash_a[2]': 'V24 LVCMOS25',
    'flash_a[3]': 'U24 LVCMOS25',
    'flash_a[4]': 'V22 LVCMOS25',
    'flash_a[5]': 'V21 LVCMOS25',
    'flash_a[6]': 'U23 LVCMOS25',
    'flash_a[7]': 'W24 LVCMOS25',
    'flash_a[8]': 'W23 LVCMOS25',
    'flash_a[9]': 'V20 LVCMOS25',
    'flash_a[10]': 'V19 LVCMOS25',
    'flash_a[11]': 'W26 LVCMOS25',
    'flash_a[12]': 'V25 LVCMOS25',
    'flash_a[13]': 'V30 LVCMOS25',
    'flash_a[14]': 'V29 LVCMOS25',
    'flash_a[15]': 'V27 LVCMOS25',
    'flash_a[16]': 'P22 LVCMOS25',
    'flash_a[17]': 'P21 LVCMOS25',
    'flash_a[18]': 'N24 LVCMOS25',
    'flash_a[19]': 'N22 LVCMOS25',
    'flash_a[20]': 'N21 LVCMOS25',
    'flash_a[21]': 'N20 LVCMOS25',
    'flash_a[22]': 'N19 LVCMOS25',
    'flash_a[23]': 'N26 LVCMOS25',
    'flash_a[24]': 'M23 LVCMOS25',
    'flash_a[25]': 'M22 LVCMOS25',
    'flash_dq[4]': 'T20 LVCMOS25',
    'flash_dq[5]': 'T21 LVCMOS25',
    'flash_dq[6]': 'T22 LVCMOS25',
    'flash_dq[7]': 'T23 LVCMOS25',
    'flash_dq[8]': 'U20 LVCMOS25',
    'flash_dq[9]': 'P29 LVCMOS25',
    'flash_dq[10]': 'R29 LVCMOS25',
    'flash_dq[11]': 'P27 LVCMOS25',
    'flash_dq[12]': 'P28 LVCMOS25',
    'flash_dq[13]': 'T30 LVCMOS25',
    'flash_dq[14]': 'P26 LVCMOS25',
    'flash_dq[15]': 'R26 LVCMOS25',
    'flash_oe_n': 'M24 LVCMOS25',
    'flash_we_n': 'M25 LVCMOS25',
    'flash_adv_n': 'M30 LVCMOS25',
    // FLASH_WAIT is only in the master XDC.
    'flash_wait': 'U29 LVCMOS25',
    // Si570 user clock, 156.25 MHz by default, and the user SMA pairs
    // (Xilinx). The SMA GPIO pair is LVCMOS25 in UG810. The
    // Xilinx board file lists LVDS_25 for it.
    'user_clock_p': 'K28 LVDS_25',
    'user_clock_n': 'K29 LVDS_25',
    'user_sma_clock_p': 'L25 LVDS_25',
    'user_sma_clock_n': 'K25 LVDS_25',
    'user_sma_gpio_p': 'Y23 LVCMOS25',
    'user_sma_gpio_n': 'Y24 LVCMOS25',
    // PMBus to the power controllers, bank 32 at 1.5 V (Xilinx XDC only).
    'pmbus_clk': 'AG17 LVCMOS15',
    'pmbus_data': 'Y14 LVCMOS15',
    'pmbus_alert': 'AB14 LVCMOS15',
    // FMC HPC and LPC on VADJ, LVCMOS25 at the default 2.5 V (Xilinx sites
    // and IO standards, the same sites as LiteX). The HPC connector has LA
    // and HA pins and no HB pins. Data pairs are single pins, P and N. The
    // GTX lanes and the GBT clocks are MGT pads. C2M is carrier to module
    // and M2C is module to carrier. PRSNT is active low.
    'fmc_hpc_clk0_m2c_p': 'D27 LVCMOS25',
    'fmc_hpc_clk0_m2c_n': 'C27 LVCMOS25',
    'fmc_hpc_clk1_m2c_p': 'D17 LVCMOS25',
    'fmc_hpc_clk1_m2c_n': 'D18 LVCMOS25',
    'fmc_hpc_dp0_c2m_p': 'D2 MGT',
    'fmc_hpc_dp0_c2m_n': 'D1 MGT',
    'fmc_hpc_dp0_m2c_p': 'E4 MGT',
    'fmc_hpc_dp0_m2c_n': 'E3 MGT',
    'fmc_hpc_dp1_c2m_p': 'C4 MGT',
    'fmc_hpc_dp1_c2m_n': 'C3 MGT',
    'fmc_hpc_dp1_m2c_p': 'D6 MGT',
    'fmc_hpc_dp1_m2c_n': 'D5 MGT',
    'fmc_hpc_dp2_c2m_p': 'B2 MGT',
    'fmc_hpc_dp2_c2m_n': 'B1 MGT',
    'fmc_hpc_dp2_m2c_p': 'B6 MGT',
    'fmc_hpc_dp2_m2c_n': 'B5 MGT',
    'fmc_hpc_dp3_c2m_p': 'A4 MGT',
    'fmc_hpc_dp3_c2m_n': 'A3 MGT',
    'fmc_hpc_dp3_m2c_p': 'A8 MGT',
    'fmc_hpc_dp3_m2c_n': 'A7 MGT',
    'fmc_hpc_gbtclk0_m2c_p': 'C8 MGT',
    'fmc_hpc_gbtclk0_m2c_n': 'C7 MGT',
    'fmc_hpc_gbtclk1_m2c_p': 'E8 MGT',
    'fmc_hpc_gbtclk1_m2c_n': 'E7 MGT',
    'fmc_hpc_ha00_p': 'D12 LVCMOS25',
    'fmc_hpc_ha00_n': 'D13 LVCMOS25',
    'fmc_hpc_ha01_p': 'H14 LVCMOS25',
    'fmc_hpc_ha01_n': 'G14 LVCMOS25',
    'fmc_hpc_ha02_p': 'D11 LVCMOS25',
    'fmc_hpc_ha02_n': 'C11 LVCMOS25',
    'fmc_hpc_ha03_p': 'C12 LVCMOS25',
    'fmc_hpc_ha03_n': 'B12 LVCMOS25',
    'fmc_hpc_ha04_p': 'F11 LVCMOS25',
    'fmc_hpc_ha04_n': 'E11 LVCMOS25',
    'fmc_hpc_ha05_p': 'F15 LVCMOS25',
    'fmc_hpc_ha05_n': 'E16 LVCMOS25',
    'fmc_hpc_ha06_p': 'D14 LVCMOS25',
    'fmc_hpc_ha06_n': 'C14 LVCMOS25',
    'fmc_hpc_ha07_p': 'B14 LVCMOS25',
    'fmc_hpc_ha07_n': 'A15 LVCMOS25',
    'fmc_hpc_ha08_p': 'E14 LVCMOS25',
    'fmc_hpc_ha08_n': 'E15 LVCMOS25',
    'fmc_hpc_ha09_p': 'F12 LVCMOS25',
    'fmc_hpc_ha09_n': 'E13 LVCMOS25',
    'fmc_hpc_ha10_p': 'A11 LVCMOS25',
    'fmc_hpc_ha10_n': 'A12 LVCMOS25',
    'fmc_hpc_ha11_p': 'B13 LVCMOS25',
    'fmc_hpc_ha11_n': 'A13 LVCMOS25',
    'fmc_hpc_ha12_p': 'C15 LVCMOS25',
    'fmc_hpc_ha12_n': 'B15 LVCMOS25',
    'fmc_hpc_ha13_p': 'L16 LVCMOS25',
    'fmc_hpc_ha13_n': 'K16 LVCMOS25',
    'fmc_hpc_ha14_p': 'J16 LVCMOS25',
    'fmc_hpc_ha14_n': 'H16 LVCMOS25',
    'fmc_hpc_ha15_p': 'H15 LVCMOS25',
    'fmc_hpc_ha15_n': 'G15 LVCMOS25',
    'fmc_hpc_ha16_p': 'L15 LVCMOS25',
    'fmc_hpc_ha16_n': 'K15 LVCMOS25',
    'fmc_hpc_ha17_p': 'G13 LVCMOS25',
    'fmc_hpc_ha17_n': 'F13 LVCMOS25',
    'fmc_hpc_ha18_p': 'K14 LVCMOS25',
    'fmc_hpc_ha18_n': 'J14 LVCMOS25',
    'fmc_hpc_ha19_p': 'H11 LVCMOS25',
    'fmc_hpc_ha19_n': 'H12 LVCMOS25',
    'fmc_hpc_ha20_p': 'K13 LVCMOS25',
    'fmc_hpc_ha20_n': 'J13 LVCMOS25',
    'fmc_hpc_ha21_p': 'J11 LVCMOS25',
    'fmc_hpc_ha21_n': 'J12 LVCMOS25',
    'fmc_hpc_ha22_p': 'L11 LVCMOS25',
    'fmc_hpc_ha22_n': 'K11 LVCMOS25',
    'fmc_hpc_ha23_p': 'L12 LVCMOS25',
    'fmc_hpc_ha23_n': 'L13 LVCMOS25',
    'fmc_hpc_la00_p': 'C25 LVCMOS25',
    'fmc_hpc_la00_n': 'B25 LVCMOS25',
    'fmc_hpc_la01_p': 'D26 LVCMOS25',
    'fmc_hpc_la01_n': 'C26 LVCMOS25',
    'fmc_hpc_la02_p': 'H24 LVCMOS25',
    'fmc_hpc_la02_n': 'H25 LVCMOS25',
    'fmc_hpc_la03_p': 'H26 LVCMOS25',
    'fmc_hpc_la03_n': 'H27 LVCMOS25',
    'fmc_hpc_la04_p': 'G28 LVCMOS25',
    'fmc_hpc_la04_n': 'F28 LVCMOS25',
    'fmc_hpc_la05_p': 'G29 LVCMOS25',
    'fmc_hpc_la05_n': 'F30 LVCMOS25',
    'fmc_hpc_la06_p': 'H30 LVCMOS25',
    'fmc_hpc_la06_n': 'G30 LVCMOS25',
    'fmc_hpc_la07_p': 'E28 LVCMOS25',
    'fmc_hpc_la07_n': 'D28 LVCMOS25',
    'fmc_hpc_la08_p': 'E29 LVCMOS25',
    'fmc_hpc_la08_n': 'E30 LVCMOS25',
    'fmc_hpc_la09_p': 'B30 LVCMOS25',
    'fmc_hpc_la09_n': 'A30 LVCMOS25',
    'fmc_hpc_la10_p': 'D29 LVCMOS25',
    'fmc_hpc_la10_n': 'C30 LVCMOS25',
    'fmc_hpc_la11_p': 'G27 LVCMOS25',
    'fmc_hpc_la11_n': 'F27 LVCMOS25',
    'fmc_hpc_la12_p': 'C29 LVCMOS25',
    'fmc_hpc_la12_n': 'B29 LVCMOS25',
    'fmc_hpc_la13_p': 'A25 LVCMOS25',
    'fmc_hpc_la13_n': 'A26 LVCMOS25',
    'fmc_hpc_la14_p': 'B28 LVCMOS25',
    'fmc_hpc_la14_n': 'A28 LVCMOS25',
    'fmc_hpc_la15_p': 'C24 LVCMOS25',
    'fmc_hpc_la15_n': 'B24 LVCMOS25',
    'fmc_hpc_la16_p': 'B27 LVCMOS25',
    'fmc_hpc_la16_n': 'A27 LVCMOS25',
    'fmc_hpc_la17_p': 'F20 LVCMOS25',
    'fmc_hpc_la17_n': 'E20 LVCMOS25',
    'fmc_hpc_la18_p': 'F21 LVCMOS25',
    'fmc_hpc_la18_n': 'E21 LVCMOS25',
    'fmc_hpc_la19_p': 'G18 LVCMOS25',
    'fmc_hpc_la19_n': 'F18 LVCMOS25',
    'fmc_hpc_la20_p': 'E19 LVCMOS25',
    'fmc_hpc_la20_n': 'D19 LVCMOS25',
    'fmc_hpc_la21_p': 'A20 LVCMOS25',
    'fmc_hpc_la21_n': 'A21 LVCMOS25',
    'fmc_hpc_la22_p': 'C20 LVCMOS25',
    'fmc_hpc_la22_n': 'B20 LVCMOS25',
    'fmc_hpc_la23_p': 'B22 LVCMOS25',
    'fmc_hpc_la23_n': 'A22 LVCMOS25',
    'fmc_hpc_la24_p': 'A16 LVCMOS25',
    'fmc_hpc_la24_n': 'A17 LVCMOS25',
    'fmc_hpc_la25_p': 'G17 LVCMOS25',
    'fmc_hpc_la25_n': 'F17 LVCMOS25',
    'fmc_hpc_la26_p': 'B18 LVCMOS25',
    'fmc_hpc_la26_n': 'A18 LVCMOS25',
    'fmc_hpc_la27_p': 'C19 LVCMOS25',
    'fmc_hpc_la27_n': 'B19 LVCMOS25',
    'fmc_hpc_la28_p': 'D16 LVCMOS25',
    'fmc_hpc_la28_n': 'C16 LVCMOS25',
    'fmc_hpc_la29_p': 'C17 LVCMOS25',
    'fmc_hpc_la29_n': 'B17 LVCMOS25',
    'fmc_hpc_la30_p': 'D22 LVCMOS25',
    'fmc_hpc_la30_n': 'C22 LVCMOS25',
    'fmc_hpc_la31_p': 'G22 LVCMOS25',
    'fmc_hpc_la31_n': 'F22 LVCMOS25',
    'fmc_hpc_la32_p': 'D21 LVCMOS25',
    'fmc_hpc_la32_n': 'C21 LVCMOS25',
    'fmc_hpc_la33_p': 'H21 LVCMOS25',
    'fmc_hpc_la33_n': 'H22 LVCMOS25',
    'fmc_hpc_pg_m2c': 'J29 LVCMOS25',
    'fmc_hpc_prsnt_m2c_b': 'M20 LVCMOS25',
    'fmc_lpc_clk0_m2c_p': 'AF22 LVCMOS25',
    'fmc_lpc_clk0_m2c_n': 'AG23 LVCMOS25',
    'fmc_lpc_clk1_m2c_p': 'AG29 LVCMOS25',
    'fmc_lpc_clk1_m2c_n': 'AH29 LVCMOS25',
    'fmc_lpc_dp0_c2m_p': 'F2 MGT',
    'fmc_lpc_dp0_c2m_n': 'F1 MGT',
    'fmc_lpc_dp0_m2c_p': 'F6 MGT',
    'fmc_lpc_dp0_m2c_n': 'F5 MGT',
    'fmc_lpc_gbtclk0_m2c_p': 'N8 MGT',
    'fmc_lpc_gbtclk0_m2c_n': 'N7 MGT',
    'fmc_lpc_la00_p': 'AD23 LVCMOS25',
    'fmc_lpc_la00_n': 'AE24 LVCMOS25',
    'fmc_lpc_la01_p': 'AE23 LVCMOS25',
    'fmc_lpc_la01_n': 'AF23 LVCMOS25',
    'fmc_lpc_la02_p': 'AF20 LVCMOS25',
    'fmc_lpc_la02_n': 'AF21 LVCMOS25',
    'fmc_lpc_la03_p': 'AG20 LVCMOS25',
    'fmc_lpc_la03_n': 'AH20 LVCMOS25',
    'fmc_lpc_la04_p': 'AH21 LVCMOS25',
    'fmc_lpc_la04_n': 'AJ21 LVCMOS25',
    'fmc_lpc_la05_p': 'AG22 LVCMOS25',
    'fmc_lpc_la05_n': 'AH22 LVCMOS25',
    'fmc_lpc_la06_p': 'AK20 LVCMOS25',
    'fmc_lpc_la06_n': 'AK21 LVCMOS25',
    'fmc_lpc_la07_p': 'AG25 LVCMOS25',
    'fmc_lpc_la07_n': 'AH25 LVCMOS25',
    'fmc_lpc_la08_p': 'AJ22 LVCMOS25',
    'fmc_lpc_la08_n': 'AJ23 LVCMOS25',
    'fmc_lpc_la09_p': 'AK23 LVCMOS25',
    'fmc_lpc_la09_n': 'AK24 LVCMOS25',
    'fmc_lpc_la10_p': 'AJ24 LVCMOS25',
    'fmc_lpc_la10_n': 'AK25 LVCMOS25',
    'fmc_lpc_la11_p': 'AE25 LVCMOS25',
    'fmc_lpc_la11_n': 'AF25 LVCMOS25',
    'fmc_lpc_la12_p': 'AA20 LVCMOS25',
    'fmc_lpc_la12_n': 'AB20 LVCMOS25',
    'fmc_lpc_la13_p': 'AB24 LVCMOS25',
    'fmc_lpc_la13_n': 'AC25 LVCMOS25',
    'fmc_lpc_la14_p': 'AD21 LVCMOS25',
    'fmc_lpc_la14_n': 'AE21 LVCMOS25',
    'fmc_lpc_la15_p': 'AC24 LVCMOS25',
    'fmc_lpc_la15_n': 'AD24 LVCMOS25',
    'fmc_lpc_la16_p': 'AC22 LVCMOS25',
    'fmc_lpc_la16_n': 'AD22 LVCMOS25',
    'fmc_lpc_la17_p': 'AB27 LVCMOS25',
    'fmc_lpc_la17_n': 'AC27 LVCMOS25',
    'fmc_lpc_la18_p': 'AD27 LVCMOS25',
    'fmc_lpc_la18_n': 'AD28 LVCMOS25',
    'fmc_lpc_la19_p': 'AJ26 LVCMOS25',
    'fmc_lpc_la19_n': 'AK26 LVCMOS25',
    'fmc_lpc_la20_p': 'AF26 LVCMOS25',
    'fmc_lpc_la20_n': 'AF27 LVCMOS25',
    'fmc_lpc_la21_p': 'AG27 LVCMOS25',
    'fmc_lpc_la21_n': 'AG28 LVCMOS25',
    'fmc_lpc_la22_p': 'AJ27 LVCMOS25',
    'fmc_lpc_la22_n': 'AK28 LVCMOS25',
    'fmc_lpc_la23_p': 'AH26 LVCMOS25',
    'fmc_lpc_la23_n': 'AH27 LVCMOS25',
    'fmc_lpc_la24_p': 'AG30 LVCMOS25',
    'fmc_lpc_la24_n': 'AH30 LVCMOS25',
    'fmc_lpc_la25_p': 'AC26 LVCMOS25',
    'fmc_lpc_la25_n': 'AD26 LVCMOS25',
    'fmc_lpc_la26_p': 'AK29 LVCMOS25',
    'fmc_lpc_la26_n': 'AK30 LVCMOS25',
    'fmc_lpc_la27_p': 'AJ28 LVCMOS25',
    'fmc_lpc_la27_n': 'AJ29 LVCMOS25',
    'fmc_lpc_la28_p': 'AE30 LVCMOS25',
    'fmc_lpc_la28_n': 'AF30 LVCMOS25',
    'fmc_lpc_la29_p': 'AE28 LVCMOS25',
    'fmc_lpc_la29_n': 'AF28 LVCMOS25',
    'fmc_lpc_la30_p': 'AB29 LVCMOS25',
    'fmc_lpc_la30_n': 'AB30 LVCMOS25',
    'fmc_lpc_la31_p': 'AD29 LVCMOS25',
    'fmc_lpc_la31_n': 'AE29 LVCMOS25',
    'fmc_lpc_la32_p': 'Y30 LVCMOS25',
    'fmc_lpc_la32_n': 'AA30 LVCMOS25',
    'fmc_lpc_la33_p': 'AC29 LVCMOS25',
    'fmc_lpc_la33_n': 'AC30 LVCMOS25',
    'fmc_lpc_prsnt_m2c_b': 'J22 LVCMOS25',
    // FMC_C2M_PG is only in the master XDC.
    'fmc_c2m_pg': 'H29 LVCMOS25',
    // DDR3 SODIMM, all LiteX. Banks 32, 33 and 34 are 1.5 V. DQ and DQS use
    // SSTL15 with IN_TERM, the same choice as the AX7203 preset, because the
    // open flow has no DCI.
    'sdram_ck[0]': 'AG10 DIFF_SSTL15',
    'sdram_ck_n[0]': 'AH10 DIFF_SSTL15',
    'sdram_cke[0]': 'AF10 SSTL15',
    'sdram_cs_n[0]': 'AC12 SSTL15',
    'sdram_ras_n': 'AD9 SSTL15',
    'sdram_cas_n': 'AC11 SSTL15',
    'sdram_we_n': 'AE9 SSTL15',
    'sdram_odt[0]': 'AD8 SSTL15',
    // Rank 1 of the SODIMM (UG810 Table 1-4).
    'sdram_ck[1]': 'AE11 DIFF_SSTL15',
    'sdram_ck_n[1]': 'AF11 DIFF_SSTL15',
    'sdram_cke[1]': 'AE10 SSTL15',
    'sdram_cs_n[1]': 'AE8 SSTL15',
    'sdram_odt[1]': 'AC10 SSTL15',
    'sdram_reset_n': 'AK3 LVCMOS15',
    'sdram_ba[0]': 'AH9 SSTL15',
    'sdram_ba[1]': 'AG9 SSTL15',
    'sdram_ba[2]': 'AK9 SSTL15',
    'sdram_addr[0]': 'AH12 SSTL15',
    'sdram_addr[1]': 'AG13 SSTL15',
    'sdram_addr[2]': 'AG12 SSTL15',
    'sdram_addr[3]': 'AF12 SSTL15',
    'sdram_addr[4]': 'AJ12 SSTL15',
    'sdram_addr[5]': 'AJ13 SSTL15',
    'sdram_addr[6]': 'AJ14 SSTL15',
    'sdram_addr[7]': 'AH14 SSTL15',
    'sdram_addr[8]': 'AK13 SSTL15',
    'sdram_addr[9]': 'AK14 SSTL15',
    'sdram_addr[10]': 'AF13 SSTL15',
    'sdram_addr[11]': 'AE13 SSTL15',
    'sdram_addr[12]': 'AJ11 SSTL15',
    'sdram_addr[13]': 'AH11 SSTL15',
    'sdram_addr[14]': 'AK10 SSTL15',
    'sdram_addr[15]': 'AK11 SSTL15',
    'sdram_dm[0]': 'Y16 SSTL15',
    'sdram_dm[1]': 'AB17 SSTL15',
    'sdram_dm[2]': 'AF17 SSTL15',
    'sdram_dm[3]': 'AE16 SSTL15',
    'sdram_dm[4]': 'AK5 SSTL15',
    'sdram_dm[5]': 'AJ3 SSTL15',
    'sdram_dm[6]': 'AF6 SSTL15',
    'sdram_dm[7]': 'AC7 SSTL15',
    'sdram_dqs[0]': 'AC16 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[1]': 'Y19 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[2]': 'AJ18 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[3]': 'AH16 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[4]': 'AH7 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[5]': 'AG2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[6]': 'AG4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[7]': 'AD2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[0]': 'AC15 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[1]': 'Y18 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[2]': 'AK18 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[3]': 'AJ16 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[4]': 'AJ7 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[5]': 'AH1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[6]': 'AG3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[7]': 'AD1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[0]': 'AA15 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[1]': 'AA16 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[2]': 'AC14 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[3]': 'AD14 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[4]': 'AA17 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[5]': 'AB15 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[6]': 'AE15 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[7]': 'Y15 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[8]': 'AB19 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[9]': 'AD16 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[10]': 'AC19 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[11]': 'AD17 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[12]': 'AA18 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[13]': 'AB18 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[14]': 'AE18 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[15]': 'AD18 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[16]': 'AG19 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[17]': 'AK19 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[18]': 'AG18 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[19]': 'AF18 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[20]': 'AH19 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[21]': 'AJ19 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[22]': 'AE19 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[23]': 'AD19 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[24]': 'AK16 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[25]': 'AJ17 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[26]': 'AG15 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[27]': 'AF15 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[28]': 'AH17 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[29]': 'AG14 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[30]': 'AH15 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[31]': 'AK15 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[32]': 'AK8 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[33]': 'AK6 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[34]': 'AG7 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[35]': 'AF7 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[36]': 'AF8 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[37]': 'AK4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[38]': 'AJ8 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[39]': 'AJ6 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[40]': 'AH5 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[41]': 'AH6 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[42]': 'AJ2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[43]': 'AH2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[44]': 'AH4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[45]': 'AJ4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[46]': 'AK1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[47]': 'AJ1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[48]': 'AF1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[49]': 'AF2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[50]': 'AE4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[51]': 'AE3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[52]': 'AF3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[53]': 'AF5 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[54]': 'AE1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[55]': 'AE5 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[56]': 'AC1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[57]': 'AD3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[58]': 'AC4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[59]': 'AC5 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[60]': 'AE6 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[61]': 'AD6 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[62]': 'AC2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[63]': 'AD4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
  },
  // SYSCLK_P (AD12), PHY_RXCLK (U27) and PHY_TXCLK (M28) are MRCC or SRCC
  // balls in the package pin file.
  clockCapableSites: {'AD12', 'U27', 'M28'},
  // The Vivado pin rules need the HP table of xc7k325tffg900.
  vivadoPins: true,
  // Eight active high LEDs, each one a plain LED on its own pixel.
  ledChannels: [
    HarborBoardLedChannel(
      HarborLedChannelConfig.pwm([
        HarborLedPin(0, HarborLedByte.b),
        HarborLedPin(1, HarborLedByte.b),
        HarborLedPin(2, HarborLedByte.b),
        HarborLedPin(3, HarborLedByte.b),
        HarborLedPin(4, HarborLedByte.b),
        HarborLedPin(5, HarborLedByte.b),
        HarborLedPin(6, HarborLedByte.b),
        HarborLedPin(7, HarborLedByte.b),
      ]),
      [
        'led[0]',
        'led[1]',
        'led[2]',
        'led[3]',
        'led[4]',
        'led[5]',
        'led[6]',
        'led[7]',
      ],
    ),
  ],
);

/// Digilent Nexys Video (Rev. A) with the Xilinx Artix-7 XC7A200T-1SBG484C,
/// 100 MHz single-ended oscillator, via the openXC7 flow.
///
/// Sites and IO standards come from the Digilent master XDC
/// (`Nexys-Video-Master.xdc`) and the Nexys Video reference manual. Pins that
/// the XDC does not give come from the litex-boards `digilent_nexys_video`
/// platform, and each one is marked "LiteX". Where they disagree, the Digilent
/// files win. The names follow the Harbor peripherals, so the XDC names
/// `uart_rx_out`, `qspi_*`, `sd_cclk`, `sd_d` and `cpu_resetn` are `uart_tx`,
/// `spi_*`, `sd_clk`, `sd_dat` and `reset_n` here.
///
/// The DDR3 is one Micron MT41K256M16HA-125 (512 MB, x16, no chip select) on
/// bank 35 at 1.5 V. Bank 13 is 2.5 V. Banks 14 and 34 are 3.3 V. Banks 15
/// and 16 are on VADJ, which is 1.2 V by default, so their pins are LVCMOS12.
/// A design that changes VADJ with `set_vadj` and `vadj_en` must also change
/// those standards.
///
/// A Vivado build reads the DDR3 DQS pairs as DIFF_SSTL15 and keeps IN_TERM on
/// DQ and DQS, since the xc7a200t has HR banks only and no DCI. The openXC7
/// pin set does not change.
///
/// `sd_reset` is the power switch of the microSD slot. The top must drive it
/// low to power the card, so it has no pull-up. `reset_n` is the active-low CPU
/// reset button.
///
/// The RTL8211E adds the RX clock delay, so the RX data is valid from 1.2 ns
/// before to 1.2 ns after each RXC edge (RTL8211E datasheet Rev. 1.6, Table
/// 65, TsetupT and TholdT). The BUFIO clock gets to the IDDRs 0.4 ns (fast
/// corner) to 2.3 ns (slow corner) after the data on an XC7A200T-1. 12 IDELAY
/// taps move the data window onto the IDDR clock with about 0.1 ns of setup
/// and hold margin in each corner.
const _nexysVideo = HarborBoard(
  name: 'nexys-video',
  vivadoPins: true,
  ethernetPhy: HarborEthPhy.rgmii,
  rgmiiDelay: HarborEthRgmiiDelay.phy,
  rgmiiRxDelayTaps: 12,
  rgmiiRxWindow: (setupNs: 1.2, holdNs: 1.2),
  sdPowerSwitch: HarborSdPowerSwitch(pin: 'sd_reset', activeLow: true),
  vendor: HarborFpgaVendor.openXc7,
  device: 'xc7a200t',
  package: 'sbg484',
  speedGrade: '1',
  oscillatorHz: 100000000,
  progCommand: 'openFPGALoader -b nexysVideo \$(TOP).bit',
  spiFlashPart: 's25fl256',
  ftdiJtag: HarborFtdiJtag(
    channel: 1,
    layoutData: 0x00e8,
    layoutDirection: 0x00eb,
  ),
  pins: {
    // Bank 34 MRCC pin.
    'clk': 'R4 LVCMOS33',
    // CPU reset button on bank 35 at 1.5 V.
    'reset_n': 'G4 LVCMOS15',
    // FT2232H USB-UART. The XDC names are from the bridge side.
    'uart_tx': 'AA19 LVCMOS33',
    'uart_rx': 'V18 LVCMOS33',
    // User LEDs, active high, bank 13 (XDC, manual).
    'led[0]': 'T14 LVCMOS25',
    'led[1]': 'T15 LVCMOS25',
    'led[2]': 'T16 LVCMOS25',
    'led[3]': 'U16 LVCMOS25',
    'led[4]': 'V15 LVCMOS25',
    'led[5]': 'W16 LVCMOS25',
    'led[6]': 'W15 LVCMOS25',
    'led[7]': 'Y13 LVCMOS25',
    // Push buttons, high when pressed. Bank 16 is VADJ (1.2 V by default). LiteX
    // says LVCMOS25, which holds only with VADJ at 2.5 V.
    'btn_c': 'B22 LVCMOS12',
    'btn_d': 'D22 LVCMOS12',
    'btn_l': 'C22 LVCMOS12',
    'btn_r': 'D14 LVCMOS12',
    'btn_u': 'F15 LVCMOS12',
    // Slide switches, bank 15 and 16, VADJ.
    'sw[0]': 'E22 LVCMOS12',
    'sw[1]': 'F21 LVCMOS12',
    'sw[2]': 'G21 LVCMOS12',
    'sw[3]': 'G22 LVCMOS12',
    'sw[4]': 'H17 LVCMOS12',
    'sw[5]': 'J16 LVCMOS12',
    'sw[6]': 'K13 LVCMOS12',
    'sw[7]': 'M17 LVCMOS12',
    // Quad SPI flash. CCLK is driven through STARTUPE2.
    'spi_cs_n': 'T19 LVCMOS33',
    'spi_io[0]': 'P22 LVCMOS33',
    'spi_io[1]': 'R22 LVCMOS33',
    'spi_io[2]': 'P21 LVCMOS33',
    'spi_io[3]': 'R21 LVCMOS33',
    // microSD slot, native 4-bit mode. The top must drive sd_reset low to
    // power the card. The PIC24 owns the bus until the FPGA is configured.
    'sd_clk': 'W19 LVCMOS33',
    'sd_cd': 'T18 LVCMOS33',
    'sd_cmd': 'W20 LVCMOS33',
    'sd_dat0': 'V19 LVCMOS33',
    'sd_dat1': 'T21 LVCMOS33',
    'sd_dat2': 'T20 LVCMOS33',
    'sd_dat3': 'U18 LVCMOS33',
    'sd_reset': 'V20 LVCMOS33',
    // 128x32 OLED, 3.3 V.
    'oled_dc': 'W22 LVCMOS33',
    'oled_res': 'U21 LVCMOS33',
    'oled_sclk': 'W21 LVCMOS33',
    'oled_sdin': 'Y22 LVCMOS33',
    'oled_vbat': 'P20 LVCMOS33',
    'oled_vdd': 'V22 LVCMOS33',
    // RTL8211E Ethernet PHY on RGMII, bank 13 at 2.5 V. RST# is on bank 34.
    'eth0_int_n': 'Y14 LVCMOS25',
    'eth0_mdc': 'AA16 LVCMOS25',
    'eth0_mdio': 'Y16 LVCMOS25',
    'eth0_pme_n': 'W14 LVCMOS25',
    'eth0_rst_n': 'U7 LVCMOS33',
    'eth0_rgmii_rxc': 'V13 LVCMOS25',
    'eth0_rgmii_rx_ctl': 'W10 LVCMOS25',
    'eth0_rgmii_rxd[0]': 'AB16 LVCMOS25',
    'eth0_rgmii_rxd[1]': 'AA15 LVCMOS25',
    'eth0_rgmii_rxd[2]': 'AB15 LVCMOS25',
    'eth0_rgmii_rxd[3]': 'AB11 LVCMOS25',
    'eth0_rgmii_txc': 'AA14 LVCMOS25',
    'eth0_rgmii_tx_ctl': 'V10 LVCMOS25',
    'eth0_rgmii_txd[0]': 'Y12 LVCMOS25',
    'eth0_rgmii_txd[1]': 'W12 LVCMOS25',
    'eth0_rgmii_txd[2]': 'W11 LVCMOS25',
    'eth0_rgmii_txd[3]': 'Y11 LVCMOS25',
    // HDMI output. Each lane is two LVCMOS33 pins that the design drives as a
    // pair. This follows the Arty S7 approach and is not yet proven on this
    // board. The XDC gives TMDS_33. Lanes 0 to 2 are blue, green and red, lane 3
    // is the clock.
    'gpdi_dn[3]': 'U1 LVCMOS33',
    'gpdi_dp[3]': 'T1 LVCMOS33',
    'gpdi_dn[0]': 'Y1 LVCMOS33',
    'gpdi_dp[0]': 'W1 LVCMOS33',
    'gpdi_dn[1]': 'AB1 LVCMOS33',
    'gpdi_dp[1]': 'AA1 LVCMOS33',
    'gpdi_dn[2]': 'AB2 LVCMOS33',
    'gpdi_dp[2]': 'AB3 LVCMOS33',
    'hdmi_tx_cec': 'AA4 LVCMOS33',
    'hdmi_tx_hpd': 'AB13 LVCMOS25',
    'hdmi_tx_rscl': 'U3 LVCMOS33',
    'hdmi_tx_rsda': 'V3 LVCMOS33',
    // HDMI input, TMDS_33 inputs. TXEN enables the sink buffer, so a design
    // drives it high.
    'hdmi_rx_cec': 'AA5 LVCMOS33',
    'hdmi_rx_clk_n': 'W4 TMDS_33',
    'hdmi_rx_clk_p': 'V4 TMDS_33',
    'hdmi_rx_hpa': 'AB12 LVCMOS25',
    'hdmi_rx_scl': 'Y4 LVCMOS33',
    'hdmi_rx_sda': 'AB5 LVCMOS33',
    'hdmi_rx_txen': 'R3 LVCMOS33',
    'hdmi_rx_n[0]': 'AA3 TMDS_33',
    'hdmi_rx_p[0]': 'Y3 TMDS_33',
    'hdmi_rx_n[1]': 'Y2 TMDS_33',
    'hdmi_rx_p[1]': 'W2 TMDS_33',
    'hdmi_rx_n[2]': 'V2 TMDS_33',
    'hdmi_rx_p[2]': 'U2 TMDS_33',
    // Mini DisplayPort source. The auxiliary channel is two shorted pairs, one
    // used as input and one as output (reference manual). The XDC gives the
    // pair A names to one pair and the pair B names to the other.
    'dp_tx_aux_a_n': 'AB10 TMDS_33',
    'dp_tx_aux_b_n': 'AA11 TMDS_33',
    'dp_tx_aux_a_p': 'AA9 TMDS_33',
    'dp_tx_aux_b_p': 'AA10 TMDS_33',
    'dp_tx_hpd': 'N15 LVCMOS33',
    // ADAU1761 audio codec.
    'ac_adc_sdata': 'T4 LVCMOS33',
    'ac_bclk': 'T5 LVCMOS33',
    'ac_dac_sdata': 'W6 LVCMOS33',
    'ac_lrclk': 'U5 LVCMOS33',
    'ac_mclk': 'U6 LVCMOS33',
    // Pmod JA, JB and JC, 3.3 V. JB and JC are routed as differential pairs.
    'ja[0]': 'AB22 LVCMOS33',
    'ja[1]': 'AB21 LVCMOS33',
    'ja[2]': 'AB20 LVCMOS33',
    'ja[3]': 'AB18 LVCMOS33',
    'ja[4]': 'Y21 LVCMOS33',
    'ja[5]': 'AA21 LVCMOS33',
    'ja[6]': 'AA20 LVCMOS33',
    'ja[7]': 'AA18 LVCMOS33',
    'jb[0]': 'V9 LVCMOS33',
    'jb[1]': 'V8 LVCMOS33',
    'jb[2]': 'V7 LVCMOS33',
    'jb[3]': 'W7 LVCMOS33',
    'jb[4]': 'W9 LVCMOS33',
    'jb[5]': 'Y9 LVCMOS33',
    'jb[6]': 'Y8 LVCMOS33',
    'jb[7]': 'Y7 LVCMOS33',
    'jc[0]': 'Y6 LVCMOS33',
    'jc[1]': 'AA6 LVCMOS33',
    'jc[2]': 'AA8 LVCMOS33',
    'jc[3]': 'AB8 LVCMOS33',
    'jc[4]': 'R6 LVCMOS33',
    'jc[5]': 'T6 LVCMOS33',
    'jc[6]': 'AB7 LVCMOS33',
    'jc[7]': 'AB6 LVCMOS33',
    // XADC Pmod, bank 15 on VADJ. The XDC says LVCMOS33, which does not match
    // the manual, so this uses the VADJ default.
    'xa_p[0]': 'J14 LVCMOS12',
    'xa_n[0]': 'H14 LVCMOS12',
    'xa_p[1]': 'H13 LVCMOS12',
    'xa_n[1]': 'G13 LVCMOS12',
    'xa_p[2]': 'G15 LVCMOS12',
    'xa_n[2]': 'G16 LVCMOS12',
    'xa_p[3]': 'J15 LVCMOS12',
    'xa_n[3]': 'H15 LVCMOS12',
    // PIC24 USB HID and programming bus. ps2 is the HID mouse and keyboard.
    'prog_clko': 'Y18 LVCMOS33',
    'prog_d[0]': 'U20 LVCMOS33',
    'prog_d[1]': 'P14 LVCMOS33',
    'prog_d[2]': 'P15 LVCMOS33',
    'prog_d[3]': 'U17 LVCMOS33',
    'prog_d[4]': 'R17 LVCMOS33',
    'prog_d[5]': 'P16 LVCMOS33',
    'prog_d[6]': 'R18 LVCMOS33',
    'prog_d[7]': 'N14 LVCMOS33',
    'prog_oen': 'V17 LVCMOS33',
    'prog_rdn': 'P19 LVCMOS33',
    'prog_rxen': 'N17 LVCMOS33',
    'prog_siwun': 'P17 LVCMOS33',
    'prog_spien': 'R14 LVCMOS33',
    'prog_txen': 'Y19 LVCMOS33',
    'prog_wrn': 'R19 LVCMOS33',
    'ps2_clk': 'W17 LVCMOS33 PULLTYPE=PULLUP',
    'ps2_data': 'N13 LVCMOS33 PULLTYPE=PULLUP',
    // Case fan (bank 13, XDC), ADAU1761 and HDMI control I2C (bank 34).
    'fan_pwm': 'U15 LVCMOS25',
    'i2c_scl': 'W5 LVCMOS33',
    'i2c_sda': 'V5 LVCMOS33',
    // VADJ regulator control, bank 13.
    'set_vadj[0]': 'AA13 LVCMOS25',
    'set_vadj[1]': 'AB17 LVCMOS25',
    'vadj_en': 'V14 LVCMOS25',
    // FMC LPC low pin count pairs, bank 15 and 16 on VADJ. fmc_la_p[n] and
    // fmc_la_n[n] are LA<n>. The clock-capable pairs keep their XDC names.
    'fmc_clk0_m2c_n': 'H19 LVCMOS12',
    'fmc_clk0_m2c_p': 'J19 LVCMOS12',
    'fmc_clk1_m2c_n': 'C19 LVCMOS12',
    'fmc_clk1_m2c_p': 'C18 LVCMOS12',
    'fmc_la00_cc_n': 'K19 LVCMOS12',
    'fmc_la00_cc_p': 'K18 LVCMOS12',
    'fmc_la01_cc_n': 'J21 LVCMOS12',
    'fmc_la01_cc_p': 'J20 LVCMOS12',
    'fmc_la_n[2]': 'L18 LVCMOS12',
    'fmc_la_p[2]': 'M18 LVCMOS12',
    'fmc_la_n[3]': 'N19 LVCMOS12',
    'fmc_la_p[3]': 'N18 LVCMOS12',
    'fmc_la_n[4]': 'M20 LVCMOS12',
    'fmc_la_p[4]': 'N20 LVCMOS12',
    'fmc_la_n[5]': 'L21 LVCMOS12',
    'fmc_la_p[5]': 'M21 LVCMOS12',
    'fmc_la_n[6]': 'M22 LVCMOS12',
    'fmc_la_p[6]': 'N22 LVCMOS12',
    'fmc_la_n[7]': 'L13 LVCMOS12',
    'fmc_la_p[7]': 'M13 LVCMOS12',
    'fmc_la_n[8]': 'M16 LVCMOS12',
    'fmc_la_p[8]': 'M15 LVCMOS12',
    'fmc_la_n[9]': 'G20 LVCMOS12',
    'fmc_la_p[9]': 'H20 LVCMOS12',
    'fmc_la_n[10]': 'K22 LVCMOS12',
    'fmc_la_p[10]': 'K21 LVCMOS12',
    'fmc_la_n[11]': 'L15 LVCMOS12',
    'fmc_la_p[11]': 'L14 LVCMOS12',
    'fmc_la_n[12]': 'L20 LVCMOS12',
    'fmc_la_p[12]': 'L19 LVCMOS12',
    'fmc_la_n[13]': 'J17 LVCMOS12',
    'fmc_la_p[13]': 'K17 LVCMOS12',
    'fmc_la_n[14]': 'H22 LVCMOS12',
    'fmc_la_p[14]': 'J22 LVCMOS12',
    'fmc_la_n[15]': 'K16 LVCMOS12',
    'fmc_la_p[15]': 'L16 LVCMOS12',
    'fmc_la_n[16]': 'G18 LVCMOS12',
    'fmc_la_p[16]': 'G17 LVCMOS12',
    'fmc_la17_cc_n': 'B18 LVCMOS12',
    'fmc_la17_cc_p': 'B17 LVCMOS12',
    'fmc_la18_cc_n': 'C17 LVCMOS12',
    'fmc_la18_cc_p': 'D17 LVCMOS12',
    'fmc_la_n[19]': 'A19 LVCMOS12',
    'fmc_la_p[19]': 'A18 LVCMOS12',
    'fmc_la_n[20]': 'F20 LVCMOS12',
    'fmc_la_p[20]': 'F19 LVCMOS12',
    'fmc_la_n[21]': 'D19 LVCMOS12',
    'fmc_la_p[21]': 'E19 LVCMOS12',
    'fmc_la_n[22]': 'D21 LVCMOS12',
    'fmc_la_p[22]': 'E21 LVCMOS12',
    'fmc_la_n[23]': 'A21 LVCMOS12',
    'fmc_la_p[23]': 'B21 LVCMOS12',
    'fmc_la_n[24]': 'B16 LVCMOS12',
    'fmc_la_p[24]': 'B15 LVCMOS12',
    'fmc_la_n[25]': 'E17 LVCMOS12',
    'fmc_la_p[25]': 'F16 LVCMOS12',
    'fmc_la_n[26]': 'E18 LVCMOS12',
    'fmc_la_p[26]': 'F18 LVCMOS12',
    'fmc_la_n[27]': 'A20 LVCMOS12',
    'fmc_la_p[27]': 'B20 LVCMOS12',
    'fmc_la_n[28]': 'B13 LVCMOS12',
    'fmc_la_p[28]': 'C13 LVCMOS12',
    'fmc_la_n[29]': 'C15 LVCMOS12',
    'fmc_la_p[29]': 'C14 LVCMOS12',
    'fmc_la_n[30]': 'A14 LVCMOS12',
    'fmc_la_p[30]': 'A13 LVCMOS12',
    'fmc_la_n[31]': 'E14 LVCMOS12',
    'fmc_la_p[31]': 'E13 LVCMOS12',
    'fmc_la_n[32]': 'A16 LVCMOS12',
    'fmc_la_p[32]': 'A15 LVCMOS12',
    'fmc_la_n[33]': 'F14 LVCMOS12',
    'fmc_la_p[33]': 'F13 LVCMOS12',
    // Transceiver reference clocks and the FMC lane in bank 216, from the XDC
    // and LiteX. The XDC gives no sites for the DisplayPort lanes, so they are
    // not listed.
    'gtp_refclk_p': 'F6 MGT', // XDC GTP_CLK_P, the 135 MHz DisplayPort clock
    'gtp_refclk_n': 'E6 MGT',
    'fmc_mgt_clk_p': 'F10 MGT',
    'fmc_mgt_clk_n': 'E10 MGT',
    'fmc_dp0_c2m_p': 'D7 MGT', // LiteX
    'fmc_dp0_c2m_n': 'C7 MGT',
    'fmc_dp0_m2c_p': 'D9 MGT',
    'fmc_dp0_m2c_n': 'C9 MGT',
    // DDR3, all LiteX. Bank 35 is 1.5 V. DQ and DQS use SSTL15 with IN_TERM,
    // the same choice as the AX7203 preset, because the open flow has no DCI.
    // The reference manual lists no chip select pin.
    'sdram_ck': 'P5 DIFF_SSTL15',
    'sdram_ck_n': 'P4 DIFF_SSTL15',
    'sdram_cke': 'J6 SSTL15',
    'sdram_ras_n': 'J4 SSTL15',
    'sdram_cas_n': 'K3 SSTL15',
    'sdram_we_n': 'L1 SSTL15',
    'sdram_odt': 'K4 SSTL15',
    'sdram_reset_n': 'G1 LVCMOS15',
    'sdram_ba[0]': 'L3 SSTL15',
    'sdram_ba[1]': 'K6 SSTL15',
    'sdram_ba[2]': 'L4 SSTL15',
    'sdram_addr[0]': 'M2 SSTL15',
    'sdram_addr[1]': 'M5 SSTL15',
    'sdram_addr[2]': 'M3 SSTL15',
    'sdram_addr[3]': 'M1 SSTL15',
    'sdram_addr[4]': 'L6 SSTL15',
    'sdram_addr[5]': 'P1 SSTL15',
    'sdram_addr[6]': 'N3 SSTL15',
    'sdram_addr[7]': 'N2 SSTL15',
    'sdram_addr[8]': 'M6 SSTL15',
    'sdram_addr[9]': 'R1 SSTL15',
    'sdram_addr[10]': 'L5 SSTL15',
    'sdram_addr[11]': 'N5 SSTL15',
    'sdram_addr[12]': 'N4 SSTL15',
    'sdram_addr[13]': 'P2 SSTL15',
    'sdram_addr[14]': 'P6 SSTL15',
    'sdram_dm[0]': 'G3 SSTL15',
    'sdram_dm[1]': 'F1 SSTL15',
    'sdram_dq[0]': 'G2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[1]': 'H4 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[2]': 'H5 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[3]': 'J1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[4]': 'K1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[5]': 'H3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[6]': 'H2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[7]': 'J5 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[8]': 'E3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[9]': 'B2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[10]': 'F3 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[11]': 'D2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[12]': 'C2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[13]': 'A1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[14]': 'E2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dq[15]': 'B1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[0]': 'K2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs[1]': 'E1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[0]': 'J2 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
    'sdram_dqs_n[1]': 'D1 SSTL15 IN_TERM=UNTUNED_SPLIT_50',
  },
  // R4 and V13 are MRCC balls (XDC pin names). V4 and W4 are the HDMI input
  // clock pair, Y18 and Y19 are the USB bus clock pair.
  clockCapableSites: {'R4', 'V13', 'V4', 'W4', 'Y18', 'Y19'},
  // Eight active high LEDs, each one a plain LED on its own pixel.
  ledChannels: [
    HarborBoardLedChannel(
      HarborLedChannelConfig.pwm([
        HarborLedPin(0, HarborLedByte.b),
        HarborLedPin(1, HarborLedByte.b),
        HarborLedPin(2, HarborLedByte.b),
        HarborLedPin(3, HarborLedByte.b),
        HarborLedPin(4, HarborLedByte.b),
        HarborLedPin(5, HarborLedByte.b),
        HarborLedPin(6, HarborLedByte.b),
        HarborLedPin(7, HarborLedByte.b),
      ]),
      [
        'led[0]',
        'led[1]',
        'led[2]',
        'led[3]',
        'led[4]',
        'led[5]',
        'led[6]',
        'led[7]',
      ],
    ),
  ],
);

/// The Nuand bladeRF x40. Harbor `led[0]` to `led[2]` are Nuand `led[1]` to
/// `led[3]`. Bus pins keep the Nuand index. Radio and FX3 pins have no driver.
const _bladerfX40 = HarborBoard(
  name: 'bladerf-x40',
  vendor: HarborFpgaVendor.cyclone4,
  device: 'ep4ce40',
  package: 'f23',
  speedGrade: '8',
  oscillatorHz: 38400000,
  progCommand: 'bladeRF-cli -l \$(TOP).rbf',
  pins: {
    'clk': 'A11 "1.8 V"', // c4_clock, 38.4 MHz VCTCXO
    'c4_tx_clock': 'G22 "1.8 V"', // 80 MHz
    'lms_pll_out': 'T21 "1.8 V"',
    'lms_rx_clock_out': 'T22 "1.8 V"', // 32 MHz
    'fx3_pclk': 'G1 "1.8 V"', // 100 MHz
    'exp_clock_in': 'A12 "1.8 V"',
    'ref_sma_clock': 'AB12 "1.8 V"', // 10 MHz
    'ref_vctcxo_tune': 'AB11 "1.8 V"',
    // Nuand led[1] to led[3].
    'led[0]': 'AA7 "1.8 V"',
    'led[1]': 'AB7 "1.8 V"',
    'led[2]': 'AB10 "1.8 V"',
    // FX3 UART bridge. Names are from the FPGA side.
    'uart_tx': 'AA5 "1.8 V"', // Nuand fx3_uart_rxd, FPGA to FX3
    'uart_rx': 'AA3 "1.8 V"', // Nuand fx3_uart_txd, FX3 to FPGA
    'uart_cts': 'AA4 "1.8 V"', // Nuand fx3_uart_cts, FPGA output
    'si_scl': 'A6 "1.8 V"',
    'si_sda': 'A7 "1.8 V"',
    'dac_csx': 'B10 "1.8 V"',
    'dac_sclk': 'B9 "1.8 V"',
    'dac_sdi': 'A10 "1.8 V"',
    'dac_sdo': 'A9 "1.8 V"',
    'mini_exp1': 'AB8 "1.8 V"',
    'mini_exp2': 'AB9 "1.8 V"',
    'lms_reset': 'AA13 "1.8 V"',
    'lms_rx_enable': 'AA14 "1.8 V"',
    'lms_tx_enable': 'AB15 "1.8 V"',
    'lms_sclk': 'AA15 "1.8 V"',
    'lms_sen': 'AB16 "1.8 V"',
    'lms_sdio': 'AB13 "1.8 V"',
    'lms_sdo': 'AB14 "1.8 V"',
    'lms_rx_iq_select': 'H22 "1.8 V"',
    'lms_tx_iq_select': 'J22 "1.8 V"',
    'lms_rx_v[1]': 'AB20 "1.8 V"',
    'lms_rx_v[2]': 'AB19 "1.8 V"',
    'lms_tx_v[1]': 'AA21 "1.8 V"',
    'lms_tx_v[2]': 'AA20 "1.8 V"',
    'lms_rx_data[11]': 'B22 "1.8 V"',
    'lms_rx_data[10]': 'B21 "1.8 V"',
    'lms_rx_data[9]': 'C22 "1.8 V"',
    'lms_rx_data[8]': 'C21 "1.8 V"',
    'lms_rx_data[7]': 'D22 "1.8 V"',
    'lms_rx_data[6]': 'E21 "1.8 V"',
    'lms_rx_data[5]': 'D21 "1.8 V"',
    'lms_rx_data[4]': 'F21 "1.8 V"',
    'lms_rx_data[3]': 'E22 "1.8 V"',
    'lms_rx_data[2]': 'H21 "1.8 V"',
    'lms_rx_data[1]': 'F22 "1.8 V"',
    'lms_rx_data[0]': 'J21 "1.8 V"',
    'lms_tx_data[11]': 'U21 "1.8 V"',
    'lms_tx_data[10]': 'P22 "1.8 V"',
    'lms_tx_data[9]': 'U22 "1.8 V"',
    'lms_tx_data[8]': 'R21 "1.8 V"',
    'lms_tx_data[7]': 'N22 "1.8 V"',
    'lms_tx_data[6]': 'R22 "1.8 V"',
    'lms_tx_data[5]': 'M22 "1.8 V"',
    'lms_tx_data[4]': 'P21 "1.8 V"',
    'lms_tx_data[3]': 'L22 "1.8 V"',
    'lms_tx_data[2]': 'N21 "1.8 V"',
    'lms_tx_data[1]': 'K22 "1.8 V"',
    'lms_tx_data[0]': 'M21 "1.8 V"',
    'fx3_gpif[31]': 'AA1 "1.8 V"',
    'fx3_gpif[30]': 'Y1 "1.8 V"',
    'fx3_gpif[29]': 'AB3 "1.8 V"',
    'fx3_gpif[28]': 'P1 "1.8 V"',
    'fx3_gpif[27]': 'W7 "1.8 V"',
    'fx3_gpif[26]': 'R2 "1.8 V"',
    'fx3_gpif[25]': 'W6 "1.8 V"',
    'fx3_gpif[24]': 'W1 "1.8 V"',
    'fx3_gpif[23]': 'R1 "1.8 V"',
    'fx3_gpif[22]': 'V5 "1.8 V"',
    'fx3_gpif[21]': 'T4 "1.8 V"',
    'fx3_gpif[20]': 'M4 "1.8 V"',
    'fx3_gpif[19]': 'T5 "1.8 V"',
    'fx3_gpif[18]': 'P4 "1.8 V"',
    'fx3_gpif[17]': 'M6 "1.8 V"',
    'fx3_gpif[16]': 'N6 "1.8 V"',
    'fx3_gpif[15]': 'D1 "1.8 V"',
    'fx3_gpif[14]': 'C8 "1.8 V"',
    'fx3_gpif[13]': 'C7 "1.8 V"',
    'fx3_gpif[12]': 'C4 "1.8 V"',
    'fx3_gpif[11]': 'C6 "1.8 V"',
    'fx3_gpif[10]': 'B3 "1.8 V"',
    'fx3_gpif[9]': 'F10 "1.8 V"',
    'fx3_gpif[8]': 'B4 "1.8 V"',
    'fx3_gpif[7]': 'K1 "1.8 V"',
    'fx3_gpif[6]': 'A8 "1.8 V"',
    'fx3_gpif[5]': 'A3 "1.8 V"',
    'fx3_gpif[4]': 'F8 "1.8 V"',
    'fx3_gpif[3]': 'A5 "1.8 V"',
    'fx3_gpif[2]': 'B8 "1.8 V"',
    'fx3_gpif[1]': 'B7 "1.8 V"',
    'fx3_gpif[0]': 'B6 "1.8 V"',
    'fx3_ctl[0]': 'F1 "1.8 V"',
    'fx3_ctl[1]': 'F2 "1.8 V"',
    'fx3_ctl[2]': 'H6 "1.8 V"',
    'fx3_ctl[3]': 'H1 "1.8 V"',
    'fx3_ctl[4]': 'C1 "1.8 V"',
    'fx3_ctl[5]': 'B1 "1.8 V"',
    'fx3_ctl[6]': 'F7 "1.8 V"',
    'fx3_ctl[7]': 'G3 "1.8 V"',
    'fx3_ctl[8]': 'N1 "1.8 V"',
    'fx3_ctl[9]': 'J3 "1.8 V"',
    'fx3_ctl[10]': 'J6 "1.8 V"',
    'fx3_ctl[11]': 'J4 "1.8 V"',
    'fx3_ctl[12]': 'M1 "1.8 V"',
    'exp_present': 'C13 "1.8 V"',
    'exp_spi_clock': 'E11 "1.8 V"',
    'exp_spi_mosi': 'F11 "1.8 V"',
    'exp_spi_miso': 'B13 "1.8 V"',
    'exp_gpio[2]': 'D13 "1.8 V"',
    'exp_gpio[3]': 'E13 "1.8 V"',
    'exp_gpio[4]': 'E14 "1.8 V"',
    'exp_gpio[5]': 'E15 "1.8 V"',
    'exp_gpio[6]': 'E16 "1.8 V"',
    'exp_gpio[7]': 'D17 "1.8 V"',
    'exp_gpio[8]': 'D19 "1.8 V"',
    // C19 has no route in the current database.
    'exp_gpio[9]': 'C19 "1.8 V"',
    'exp_gpio[10]': 'D20 "1.8 V"',
    // C20 is not readable over boundary scan and its output is unproven.
    'exp_gpio[11]': 'C20 "1.8 V"',
    'exp_gpio[12]': 'F13 "1.8 V"',
    'exp_gpio[13]': 'F14 "1.8 V"',
    'exp_gpio[14]': 'F15 "1.8 V"',
    'exp_gpio[15]': 'D15 "1.8 V"',
    'exp_gpio[16]': 'A13 "1.8 V"',
    'exp_gpio[17]': 'B14 "1.8 V"',
    'exp_gpio[18]': 'B15 "1.8 V"',
    'exp_gpio[19]': 'C15 "1.8 V"',
    'exp_gpio[20]': 'B16 "1.8 V"',
    'exp_gpio[21]': 'B17 "1.8 V"',
    'exp_gpio[22]': 'C17 "1.8 V"',
    'exp_gpio[23]': 'B18 "1.8 V"',
    'exp_gpio[24]': 'B19 "1.8 V"',
    'exp_gpio[25]': 'A14 "1.8 V"',
    'exp_gpio[26]': 'A15 "1.8 V"',
    'exp_gpio[27]': 'A16 "1.8 V"',
    'exp_gpio[28]': 'A17 "1.8 V"',
    'exp_gpio[29]': 'B20 "1.8 V"',
    'exp_gpio[30]': 'A20 "1.8 V"',
    'exp_gpio[31]': 'A19 "1.8 V"',
    'exp_gpio[32]': 'A18 "1.8 V"',
  },
  // The LEDs are active low, as checked on the board.
  ledChannels: [
    HarborBoardLedChannel(
      HarborLedChannelConfig.pwm([
        HarborLedPin(0, HarborLedByte.b),
        HarborLedPin(1, HarborLedByte.b),
        HarborLedPin(2, HarborLedByte.b),
      ], activeLow: true),
      ['led[0]', 'led[1]', 'led[2]'],
    ),
  ],
);
