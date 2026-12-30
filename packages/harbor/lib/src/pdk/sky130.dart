import 'analog_block.dart';
import 'pad_library.dart';
import 'pdk_provider.dart';
import 'standard_cell_library.dart';

/// SkyWater 130nm PDK provider.
///
/// Provides standard cell library paths, IO pad cells and SRAM macro
/// descriptors for the Sky130 process.
///
/// ```dart
/// final pdk = Sky130Provider(pdkRoot: '$PDK_ROOT/sky130A');
/// ```
class Sky130Provider extends PdkProvider {
  /// Root path to the Sky130 PDK installation.
  final String pdkRoot;

  /// Which standard cell library variant to use.
  final Sky130Variant variant;

  Sky130Provider({required this.pdkRoot, this.variant = Sky130Variant.hd});

  @override
  String get name => 'SkyWater SKY130';

  @override
  String get node => '130nm';

  @override
  int get metalLayers => 5;

  @override
  double get supplyVoltage => 1.8;

  String get _libName => switch (variant) {
    Sky130Variant.hd => 'sky130_fd_sc_hd',
    Sky130Variant.hs => 'sky130_fd_sc_hs',
    Sky130Variant.ms => 'sky130_fd_sc_ms',
    Sky130Variant.ls => 'sky130_fd_sc_ls',
    Sky130Variant.lp => 'sky130_fd_sc_lp',
    Sky130Variant.hdll => 'sky130_fd_sc_hdll',
  };

  @override
  StandardCellLibrary get standardCellLibrary => StandardCellLibrary(
    name: _libName,
    libertyPath:
        '$pdkRoot/libs.ref/$_libName/lib/${_libName}__tt_025C_1v80.lib',
    lefPath: '$pdkRoot/libs.ref/$_libName/lef/$_libName.lef',
    techLefPath: '$pdkRoot/libs.ref/$_libName/techlef/${_libName}__nom.tlef',
    verilogPath: '$pdkRoot/libs.ref/$_libName/verilog/$_libName.v',
    cellPrefix: '${_libName}__',
    siteName: 'unithd',
    tieHighCell: '${_libName}__conb_1',
    tieLowCell: '${_libName}__conb_1',
    tieHighPin: 'HI',
    tieLowPin: 'LO',
    clockBufferCells: [
      '${_libName}__clkbuf_1',
      '${_libName}__clkbuf_2',
      '${_libName}__clkbuf_4',
      '${_libName}__clkbuf_8',
      '${_libName}__clkbuf_16',
    ],
    fillCells: [
      '${_libName}__fill_1',
      '${_libName}__fill_2',
      '${_libName}__fill_4',
      '${_libName}__fill_8',
    ],
    decapCells: ['${_libName}__decap_*'],
    antennaCell: '${_libName}__diode_2',
    pinHorizontalLayer: 'met3',
    pinVerticalLayer: 'met2',
    wireRcLayer: 'met2',
    // RT_MIN_LAYER, RT_MAX_LAYER and RT_CLOCK_MIN_LAYER of the LibreLane
    // config in the PDK.
    signalRoutingLayers: _isHd ? 'met1-met5' : null,
    clockRoutingLayers: _isHd ? 'met3-met5' : null,
    // synth_excluded.cells and pnr_excluded.cells of the LibreLane config in
    // the PDK.
    synthDontUseCells: _isHd
        ? [
            for (final c in [
              'clkbuf*',
              'clkinv*',
              'clkinvlp*',
              'clkdlybuf*',
              'dlygate*',
              'dlymetal*',
              'tap*',
              'decap*',
              'fill*',
              'diode*',
              'lpflow_*',
              'macro_sparecell',
              'probe*',
              's*',
            ])
              '${_libName}__$c',
          ]
        : const [],
    pnrDontUseCells: _isHd
        ? ['${_libName}__lpflow_*', '${_libName}__probe*']
        : const [],
    // Only the hd library is checked against the PDK. The other variants
    // keep the default pins and get no tap cells or PDN.
    powerPins: _isHd ? const ['VPWR', 'VPB'] : const ['VDD'],
    groundPins: _isHd ? const ['VGND', 'VNB'] : const ['VSS'],
    tapCell: _isHd ? '${_libName}__tapvpwrvgnd_1' : null,
    endcapCell: _isHd ? '${_libName}__decap_3' : null,
    tapDistanceUm: 13,
    pdn: _isHd
        ? const HarborPdnGrid(
            railLayer: 'met1',
            railWidthUm: 0.48,
            stripes: [
              HarborPdnStripe(
                layer: 'met4',
                widthUm: 1.6,
                pitchUm: 153.6,
                offsetUm: 16.32,
                spacingUm: 1.7,
              ),
              HarborPdnStripe(
                layer: 'met5',
                widthUm: 1.6,
                pitchUm: 153.18,
                offsetUm: 16.65,
                spacingUm: 1.7,
              ),
            ],
          )
        : null,
  );

  bool get _isHd => variant == Sky130Variant.hd;

  @override
  AnalogBlock ioCell({required int index}) => AnalogBlock(
    symbolPath: '$pdkRoot/libs.ref/sky130_fd_io/lef/sky130_fd_io.lef',
    cell: 'sky130_fd_io__top_gpiov2',
    pinMapping: {
      'padIn': 'PAD',
      'padOut': 'PAD',
      'padOutputEnable': 'OE_N',
      'fabricIn': 'IN',
      'fabricOut': 'OUT',
    },
    tieOffs: gpioTieOffs[HarborPadKind.bidir]!,
    selfTies: gpioSelfTies,
    properties: {'name': 'io_$index'},
    activeLow: const {'padOutputEnable'},
  );

  /// Constant ties of the `sky130_fd_io__top_gpiov2` core domain inputs for
  /// each pad kind. DM `3'b110` is the strong push-pull drive, `3'b001` is
  /// input only and `3'b000` turns off the input and the output.
  static const Map<HarborPadKind, Map<String, String>> gpioTieOffs = {
    HarborPadKind.input: {..._gpioCommonTies, ..._gpioInputTies},
    HarborPadKind.clockInput: {..._gpioCommonTies, ..._gpioInputTies},
    HarborPadKind.output: {
      ..._gpioCommonTies,
      'DM': "3'b110",
      'INP_DIS': "1'b1",
      'OE_N': "1'b0",
    },
    HarborPadKind.bidir: {
      ..._gpioCommonTies,
      'DM': "3'b110",
      'INP_DIS': "1'b0",
    },
    HarborPadKind.spare: {
      ..._gpioCommonTies,
      'DM': "3'b000",
      'INP_DIS': "1'b1",
      'OE_N': "1'b1",
      'OUT': "1'b0",
    },
  };

  static const _gpioCommonTies = {
    'ANALOG_EN': "1'b0",
    'ANALOG_POL': "1'b0",
    'ANALOG_SEL': "1'b0",
    'ENABLE_VDDIO': "1'b1",
    'HLD_OVR': "1'b0",
    'IB_MODE_SEL': "1'b0",
    'SLOW': "1'b0",
    'VTRIP_SEL': "1'b0",
  };

  static const _gpioInputTies = {
    'DM': "3'b001",
    'INP_DIS': "1'b0",
    'OE_N': "1'b1",
    'OUT': "1'b0",
  };

  /// The VDDIO, VDDA and VSWITCH domain inputs of `sky130_fd_io__top_gpiov2`.
  /// A core tie cell cannot drive them, so the TIE_HI_ESD and TIE_LO_ESD
  /// outputs of the same pad drive them.
  static const Map<String, String> gpioSelfTies = {
    'ENABLE_H': 'TIE_HI_ESD',
    'HLD_H_N': 'TIE_HI_ESD',
    'ENABLE_INP_H': 'TIE_LO_ESD',
    'ENABLE_VDDA_H': 'TIE_LO_ESD',
    'ENABLE_VSWITCH_H': 'TIE_LO_ESD',
  };

  @override
  bool get hasSramMacro => true;

  /// The OpenRAM model sets dout0 to X after each clock edge.
  @override
  bool sramHoldsOutput({required int words, required int width}) => false;

  /// The 1rw1r macros in `libs.ref/sky130_sram_macros` of the sky130A PDK.
  @override
  List<HarborSramMacroShape> get sramMacroShapes => const [
    HarborSramMacroShape(words: 1024, width: 8, readPort: true),
    HarborSramMacroShape(words: 256, width: 32, readPort: true),
    HarborSramMacroShape(words: 512, width: 32, readPort: true),
  ];

  /// The supply pins are rings on met3 and met4. met4 is an obstruction over
  /// the macro, so the met5 straps of the core grid connect to the ring.
  @override
  List<String> get sramPowerPins => const ['vccd1'];

  @override
  List<String> get sramGroundPins => const ['vssd1'];

  @override
  List<String> get sramPdnLayers => const ['met4', 'met5'];

  /// The PDK has the macro liberty files at TT 1.8 V 25 C only.
  @override
  Map<String, String> get sramLibCorners => const {
    'tt_025C_1v80': 'TT_1p8V_25C',
  };

  @override
  String sramLibertyFile(String cell, String corner) => '${cell}_$corner.lib';

  @override
  AnalogBlock sramMacro({required int words, required int width}) {
    // OpenRAM-generated Sky130 SRAM macros with the name of the PDK file.
    // Every macro has the read port 1. csb0, web0 and csb1 are active low,
    // and wmask0 has one active high bit per byte.
    shippedSramMacroShape(words, width);
    final macroName =
        'sky130_sram_${words * width ~/ 8192}kbyte_1rw1r_${width}x${words}_8';
    return AnalogBlock(
      symbolPath: '$pdkRoot/libs.ref/sky130_sram_macros/lef/$macroName.lef',
      cell: macroName,
      pinMapping: {
        'clk': 'clk0',
        'addr': 'addr0',
        'dataIn': 'din0',
        'dataOut': 'dout0',
        'writeEnable': 'web0',
        'chipSelect': 'csb0',
        'writeMask': 'wmask0',
        'clk1': 'clk1',
        'addr1': 'addr1',
        'dataOut1': 'dout1',
        'chipSelect1': 'csb1',
      },
      activeLow: const {'writeEnable', 'chipSelect', 'chipSelect1'},
      params: const {'writeMaskBits': 8},
      properties: {'name': macroName, 'words': '$words', 'width': '$width'},
    );
  }
}

/// Sky130 standard cell library variants.
enum Sky130Variant {
  /// High density (default).
  hd,

  /// High speed.
  hs,

  /// Medium speed.
  ms,

  /// Low speed.
  ls,

  /// Low power.
  lp,

  /// High density, low leakage.
  hdll,
}
