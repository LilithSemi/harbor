import 'analog_block.dart';
import 'pad_library.dart';
import 'pdk_provider.dart';
import 'standard_cell_library.dart';

/// GlobalFoundries 180nm MCU PDK provider.
///
/// ```dart
/// final pdk = Gf180mcuProvider(pdkRoot: '$PDK_ROOT/gf180mcuD')
/// ```
class Gf180mcuProvider extends PdkProvider {
  /// Root path to the GF180MCU PDK installation.
  final String pdkRoot;

  /// Voltage variant.
  final Gf180mcuVoltage voltage;

  Gf180mcuProvider({
    required this.pdkRoot,
    this.voltage = Gf180mcuVoltage.v3_3,
  });

  @override
  String get name => 'GlobalFoundries GF180MCU';

  @override
  String get node => '180nm';

  @override
  int get metalLayers => 5;

  @override
  double get supplyVoltage => switch (voltage) {
    Gf180mcuVoltage.v3_3 => 3.3,
    Gf180mcuVoltage.v5_0 => 5.0,
  };

  @override
  HarborPadLibrary get padLibrary => const HarborPadLibrary(
    libName: 'gf180mcu_fd_io',
    master: {
      HarborPadKind.input: 'in_c',
      HarborPadKind.clockInput: 'in_s',
      HarborPadKind.output: 'bi_24t',
      HarborPadKind.bidir: 'bi_24t',
      HarborPadKind.analog: 'asig_5p0',
      HarborPadKind.ioPower: 'dvdd',
      HarborPadKind.ioGround: 'dvss',
      HarborPadKind.corePower: 'dvdd',
      HarborPadKind.coreGround: 'dvss',
      HarborPadKind.spare: 'bi_24t',
    },
    tieOffs: {
      HarborPadKind.input: {'PU': "1'b0", 'PD': "1'b0"},
      HarborPadKind.clockInput: {'PU': "1'b0", 'PD': "1'b0"},
      HarborPadKind.output: {
        'OE': "1'b1",
        'IE': "1'b0",
        'CS': "1'b0",
        'SL': "1'b0",
        'PU': "1'b0",
        'PD': "1'b0",
      },
      HarborPadKind.bidir: {
        'IE': "1'b1",
        'CS': "1'b0",
        'SL': "1'b0",
        'PU': "1'b0",
        'PD': "1'b0",
      },
      HarborPadKind.spare: {
        'A': "1'b0",
        'OE': "1'b0",
        'IE': "1'b0",
        'CS': "1'b0",
        'SL': "1'b0",
        'PU': "1'b0",
        'PD': "1'b0",
      },
    },
    // The bi_24t model pulls PAD with PU and PD only while OE is low. The
    // CDL turns on the receiver feedback when CS is high, and in_s ties that
    // input high where in_c ties it low.
    pullTieOffs: {
      HarborPadKind.input: _gfPulls,
      HarborPadKind.clockInput: _gfPulls,
      HarborPadKind.bidir: _gfPulls,
    },
    schmittMaster: {
      HarborPadKind.input: 'in_s',
      HarborPadKind.clockInput: 'in_s',
    },
    schmittTieOffs: {
      HarborPadKind.bidir: {'CS': "1'b1"},
    },
    padPin: 'PAD',
    inPin: 'Y',
    outPin: 'A',
    oePin: 'OE',
    analogPin: 'ASIG5V',
    openingOffsetUm: 37.5,
    openingEdgeUm: 2,
  );

  @override
  HarborCoreRing get coreRing => const HarborCoreRing(
    offsetUm: 6,
    widthUm: 25,
    spaceUm: 1.7,
    padClearanceUm: 30,
    layers: ['Metal4', 'Metal3'],
    padLayer: 'Metal2',
    padPowerPins: ['DVDD'],
    padGroundPins: ['DVSS'],
  );

  String get _libName => switch (voltage) {
    Gf180mcuVoltage.v3_3 => 'gf180mcu_fd_sc_mcu7t5v0',
    Gf180mcuVoltage.v5_0 => 'gf180mcu_fd_sc_mcu9t5v0',
  };

  String get _corner => switch (voltage) {
    Gf180mcuVoltage.v3_3 => 'tt_025C_3v30',
    Gf180mcuVoltage.v5_0 => 'tt_025C_5v00',
  };

  @override
  StandardCellLibrary get standardCellLibrary => StandardCellLibrary(
    name: _libName,
    libertyPath: '$pdkRoot/libs.ref/$_libName/lib/${_libName}__$_corner.lib',
    lefPath: '$pdkRoot/libs.ref/$_libName/lef/$_libName.lef',
    techLefPath: '$pdkRoot/libs.ref/$_libName/techlef/${_libName}__nom.tlef',
    verilogPath: '$pdkRoot/libs.ref/$_libName/verilog/$_libName.v',
    cellPrefix: '${_libName}__',
    siteName: switch (voltage) {
      Gf180mcuVoltage.v3_3 => 'GF018hv5v_mcu_sc7',
      Gf180mcuVoltage.v5_0 => 'GF018hv5v_green_sc9',
    },
    tieHighCell: '${_libName}__tieh',
    tieLowCell: '${_libName}__tiel',
    tieHighPin: 'Z',
    tieLowPin: 'ZN',
    clockBufferCells: [
      '${_libName}__clkbuf_2',
      '${_libName}__clkbuf_4',
      '${_libName}__clkbuf_8',
      '${_libName}__clkbuf_16',
    ],
    fillCells: [
      '${_libName}__fill_1',
      '${_libName}__fill_2',
      '${_libName}__fill_4',
    ],
    decapCells: ['${_libName}__fillcap_*'],
    antennaCell: '${_libName}__antenna',
    pinHorizontalLayer: 'Metal3',
    pinVerticalLayer: 'Metal2',
    wireRcLayer: 'Metal2',
    // RT_MIN_LAYER and RT_MAX_LAYER of the LibreLane config in the PDK.
    signalRoutingLayers: 'Metal2-Metal5',
    clockRoutingLayers: 'Metal2-Metal5',
    // synth_exclude.cells and pnr_exclude.cells of the LibreLane config in
    // the PDK.
    synthDontUseCells: [
      for (final flop in ['sdffq', 'sdffrnq', 'sdffrsnq', 'sdffsnq'])
        for (final drive in [1, 2, 4]) '${_libName}__${flop}_$drive',
    ],
    pnrDontUseCells: switch (voltage) {
      Gf180mcuVoltage.v3_3 => ['${_libName}__mux2_1', '${_libName}__oai33_2'],
      Gf180mcuVoltage.v5_0 => const [],
    },
    powerPins: const ['VDD', 'VNW'],
    groundPins: const ['VSS', 'VPW'],
    tapCell: '${_libName}__filltie',
    endcapCell: '${_libName}__endcap',
    tapDistanceUm: 20,
    pdn: const HarborPdnGrid(
      railLayer: 'Metal1',
      railWidthUm: 0.6,
      stripes: [
        HarborPdnStripe(
          layer: 'Metal4',
          widthUm: 1.6,
          pitchUm: 40,
          offsetUm: 10,
          spacingUm: 1.7,
        ),
        HarborPdnStripe(
          layer: 'Metal5',
          widthUm: 1.6,
          pitchUm: 153.18,
          offsetUm: 16.65,
          spacingUm: 1.7,
        ),
      ],
    ),
  );

  /// The bidir pad cell of [padLibrary], with its tie-offs.
  @override
  AnalogBlock ioCell({required int index}) {
    final pads = padLibrary;
    final cell = pads.cellName(HarborPadKind.bidir);
    return AnalogBlock(
      symbolPath: '$pdkRoot/libs.ref/${pads.libName}/lef/$cell.lef',
      cell: cell,
      pinMapping: {
        'padIn': pads.padPin,
        'padOut': pads.padPin,
        'padOutputEnable': pads.oePin,
        'fabricIn': pads.inPin,
        'fabricOut': pads.outPin,
      },
      tieOffs: pads.tieOffs[HarborPadKind.bidir]!,
      properties: {'name': 'io_$index'},
    );
  }

  /// The core supply pad cell of [padLibrary] for [net], `VDD` or `VSS`. The
  /// pad connects to the pad supply pin of the same cell.
  @override
  AnalogBlock powerPad({required String net}) {
    final pads = padLibrary;
    final (kind, pin) = switch (net) {
      'VDD' => (HarborPadKind.corePower, coreRing.padPowerPins.single),
      'VSS' => (HarborPadKind.coreGround, coreRing.padGroundPins.single),
      _ => throw ArgumentError.value(net, 'net', 'must be VDD or VSS'),
    };
    final cell = pads.cellName(kind);
    return AnalogBlock(
      symbolPath: '$pdkRoot/libs.ref/${pads.libName}/lef/$cell.lef',
      cell: cell,
      pinMapping: {'pad': pin},
      properties: {'name': '${net.toLowerCase()}_pad', 'net': net},
    );
  }

  @override
  bool get hasSramMacro => true;

  /// Q changes only on a read, see sram512x8m8wm1.v of the PDK.
  @override
  bool sramHoldsOutput({required int words, required int width}) => true;

  @override
  String get sramLibName => 'gf180mcu_fd_ip_sram';

  @override
  List<String> get sramPowerPins => const ['VDD'];

  @override
  List<String> get sramGroundPins => const ['VSS'];

  @override
  List<String> get sramPdnLayers => const ['Metal3', 'Metal4'];

  /// The macros in `libs.ref/gf180mcu_fd_ip_sram` of the gf180mcuD PDK. All
  /// have one port.
  @override
  List<HarborSramMacroShape> get sramMacroShapes => const [
    HarborSramMacroShape(words: 64, width: 8),
    HarborSramMacroShape(words: 128, width: 8),
    HarborSramMacroShape(words: 256, width: 8),
    HarborSramMacroShape(words: 512, width: 8),
  ];

  @override
  AnalogBlock sramMacro({required int words, required int width}) {
    shippedSramMacroShape(words, width);
    final macroName = '${sramLibName}__sram${words}x${width}m8wm1';
    return AnalogBlock(
      symbolPath: '$pdkRoot/libs.ref/$sramLibName/lef/$macroName.lef',
      cell: macroName,
      pinMapping: {
        'clk': 'CLK',
        'addr': 'A',
        'dataIn': 'D',
        'dataOut': 'Q',
        'writeEnable': 'GWEN',
        'chipSelect': 'CEN',
        'writeMask': 'WEN',
      },
      // CEN, GWEN and the per bit WEN are all active low.
      activeLow: const {'writeEnable', 'chipSelect', 'writeMask'},
      params: const {'writeMaskBits': 1},
      properties: {'name': macroName, 'words': '$words', 'width': '$width'},
    );
  }
}

/// GF180MCU voltage variants.
enum Gf180mcuVoltage {
  /// 3.3V (default).
  v3_3,

  /// 5.0V.
  v5_0,
}

const _gfPulls = {
  HarborPadPull.up: {'PU': "1'b1", 'PD': "1'b0"},
  HarborPadPull.down: {'PU': "1'b0", 'PD': "1'b1"},
};
