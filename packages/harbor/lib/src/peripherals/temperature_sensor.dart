import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../blackbox/ecp5/ecp5.dart';
import '../blackbox/xilinx/xilinx.dart';
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../clock/cdc.dart' show harborInterruptFlop;
import '../pdk/pdk_provider.dart';
import '../soc/acpi.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import '../soc/target.dart';
import 'pcie/device_table.dart';

/// Temperature sensor source backend.
///
/// Automatically determined from the [HarborDeviceTarget] when not
/// specified explicitly.
enum HarborTemperatureSource {
  /// ASIC bandgap reference (PDK-provided analog block).
  bandgap,

  /// Xilinx 7-series XADC (channel 0).
  xilinxXadc,

  /// Lattice ECP5 DTR primitive.
  ecp5Dtr,

  /// External: user provides raw input signals directly.
  external_,
}

/// Junction temperature in degrees C for each ECP5 DTR code DTROUT[5:0],
/// from Table 4.3 of Lattice FPGA-TN-02210-1.4.
const List<int> harborEcp5DtrCelsius = [
  -58, -56, -54, -52, -45, -44, -43, -42, -41, -40, -39, -38, -37, -36, -30, //
  -20, -10, -4, 0, 4, 10, 21, 22, 23, 24, 25, 26, 27, 28, 29, 40, 50, 60, //
  70, 76, 80, 81, 82, 83, 84, 85, 86, 87, 88, 89, 95, 96, 97, 98, 99, 100, //
  101, 102, 103, 104, 105, 106, 107, 108, 116, 120, 124, 128, 132, //
];

/// Changes the 12-bit TEMP_RAW value of a [HarborTemperatureSource] to
/// millidegrees C (signed 32-bit). The output is combinational.
///
/// - [HarborTemperatureSource.xilinxXadc]: UG480,
///   T = code * 503.975 / 4096 - 273.15, rounded to the nearest mC (half up).
/// - [HarborTemperatureSource.ecp5Dtr]: [harborEcp5DtrCelsius] for bits 5:0.
/// - [HarborTemperatureSource.bandgap] and
///   [HarborTemperatureSource.external_]: signed 12-bit, 0.0625 C per LSB
///   (the TMP102 format), rounded half up.
class HarborTemperatureConverter extends Module {
  /// Millidegrees C.
  Logic get milli => output('milli');

  HarborTemperatureConverter(
    Logic raw, {
    required HarborTemperatureSource source,
    super.name = 'temp_conv',
  }) : super(definitionName: 'HarborTemperatureConverter_${source.name}') {
    raw = addInput('raw', raw, width: 12);
    addOutput('milli', width: 32);

    switch (source) {
      case HarborTemperatureSource.xilinxXadc:
        // code * 503975 as shift-adds: 2^19 - 2^14 - 2^12 + 2^7 + 2^5 + 2^3 - 1.
        // The constant adds the rounding half and removes 273150 * 4096.
        const w = 34;
        final r = raw.zeroExtend(w);
        Logic sh(int n) => r << Const(n, width: w);
        const offset = 2048 - 273150 * 4096;
        final sum =
            ((sh(19) - sh(14)) - (sh(12) + r)) +
            ((sh(7) + sh(5)) +
                (sh(3) + Const(offset & ((1 << w) - 1), width: w)));
        milli <= sum.getRange(12, w).signExtend(32);
      case HarborTemperatureSource.ecp5Dtr:
        milli <=
            cases(raw.getRange(0, 6), {
              for (var i = 0; i < 64; i++)
                Const(i, width: 6): Const(
                  (harborEcp5DtrCelsius[i] * 1000) & 0xffffffff,
                  width: 32,
                ),
            }, defaultValue: Const(0, width: 32));
      case HarborTemperatureSource.bandgap:
      case HarborTemperatureSource.external_:
        // raw * 62.5 = (raw * 125 + 1) / 2, and raw * 125 = raw * 128 - raw * 4
        // + raw.
        final s = raw.signExtend(32);
        final x =
            (s << Const(7, width: 32)) -
            (s << Const(2, width: 32)) +
            s +
            Const(1, width: 32);
        milli <= x.getRange(1, 32).signExtend(32);
    }
  }
}

/// On-die temperature sensor peripheral.
///
/// Automatically instantiates the correct backend based on the build target:
/// - **Xilinx 7-series**: instantiates [XilinxXadc], reads the temperature
///   register over the DRP after each end of conversion
/// - **ECP5**: instantiates [Ecp5Dtr], latches DTROUT when DTROUT7 shows valid
/// - **ASIC**: exposes the raw ports when [PdkProvider.hasTemperatureSensor]
///   is true. Sky130 and GF180 ship no sensor cell with pins, so they throw.
/// - **iCE40**: not supported (no on-die sensor)
///
/// If no target is given, the sensor exposes raw `temp_raw_in` / `temp_valid_in`
/// ports for manual wiring.
///
/// Register map (each register in its own 64-bit-aligned slot, so a 32-bit
/// access lands in the low word on both a 32-bit and a 64-bit fabric, and the
/// byte-address decode needs no high/low-half selection):
/// - 0x00: CTRL      (bit 0: enable, bit 1: continuous mode)
/// - 0x08: STATUS    (bit 0: data valid, bit 1: over-temperature. Bit 1 is
///   1 while TEMP_C is above ALARM_HI.)
/// - 0x10: TEMP_RAW  (read-only, raw sensor value, 12 bits)
/// - 0x18: TEMP_C    (read-only, temperature in millidegrees C, signed 32-bit,
///   from TEMP_RAW by [HarborTemperatureConverter]. It changes one cycle
///   after TEMP_RAW, in the same cycle that data valid sets.)
/// - 0x20: ALARM_HI  (read/write, high temperature alarm threshold, millidegrees C)
/// - 0x28: ALARM_LO  (read/write, low temperature alarm threshold, millidegrees C)
/// - 0x30: INT_STATUS (read/write-1-to-clear. Bit 0: new sample. Bit 1:
///   TEMP_C above ALARM_HI. Bit 2: TEMP_C below ALARM_LO. The thresholds
///   are signed. Bits 1 and 2 set again while the condition stays.)
/// - 0x38: INT_ENABLE (read/write, interrupt enable mask)
class HarborTemperatureSensor extends BridgeModule
    with
        HarborDeviceTreeNodeProvider,
        HarborAcpiDeviceProvider,
        HarborSvdPeripheralProvider,
        HarborNarrowSlaveOk,
        HarborInputClockConsumer,
        HarborDeviceTableProvider {
  /// XADC continuous sequence of the calibration channel and the temperature
  /// channel (41h SEQ 0010, 48h). A conversion on channel 8 updates the
  /// calibration coefficients (UG480 page 40). The temperature result is the
  /// average of 256 samples (40h AVG, 4Ah). Calibration on, alarms other
  /// than OT off (41h), the same alarm set as default mode.
  static const int xadcInit40 = 0x3000;
  static const int xadcInit41 = 0x2ffe;
  static const int xadcInit48 = 0x0101;
  static const int xadcInit4a = 0x0100;

  /// Base address in the SoC memory map.
  final int baseAddress;

  /// Input clock in Hz, also the XADC DCLK. 0 when not known. The XADC clock
  /// divider comes from it, see [XilinxXadc.clockDivider]. An XADC sensor
  /// must know the rate before the build.
  int clockFrequency;

  /// Temperature source backend (auto-detected from target if not given).
  final HarborTemperatureSource source;

  /// Bus slave port.
  late final BusSlavePort bus;

  /// Interrupt output.
  Logic get interrupt => output('interrupt');

  /// The XADC instance (only when targeting Xilinx).
  XilinxXadc? xadc;

  /// The DTR instance (only when targeting ECP5).
  Ecp5Dtr? dtr;

  /// The PDK analog block reference (only when targeting ASIC).
  final PdkProvider? pdk;

  /// Creates a temperature sensor, auto-wiring the backend from [target].
  ///
  /// If [target] is null, the sensor exposes raw `temp_raw_in` and
  /// `temp_valid_in` input ports for manual connection.
  factory HarborTemperatureSensor.fromTarget({
    required int baseAddress,
    required HarborDeviceTarget target,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    int clockFrequency = 0,
    String? name,
  }) {
    final source = switch (target) {
      HarborFpgaTarget(vendor: HarborFpgaVendor.vivado) =>
        HarborTemperatureSource.xilinxXadc,
      HarborFpgaTarget(vendor: HarborFpgaVendor.openXc7) =>
        HarborTemperatureSource.xilinxXadc,
      HarborFpgaTarget(vendor: HarborFpgaVendor.ecp5) =>
        HarborTemperatureSource.ecp5Dtr,
      HarborFpgaTarget(vendor: HarborFpgaVendor.ice40) => throw ArgumentError(
        'iCE40 has no on-die temperature sensor',
      ),
      HarborFpgaTarget(vendor: HarborFpgaVendor.cyclone4) =>
        throw ArgumentError('Cyclone IV has no on-die temperature sensor'),
      // Verilator has no die and no vendor sensor primitive. Expose the raw
      // input ports so the harness can drive whatever reading a test wants.
      HarborSimTarget() => HarborTemperatureSource.external_,
      HarborAsicTarget(provider: final pdk) when pdk.hasTemperatureSensor =>
        HarborTemperatureSource.bandgap,
      HarborAsicTarget(provider: final pdk) => throw UnsupportedError(
        'The ${pdk.name} PDK has no temperature sensor cell with pins.',
      ),
    };

    final pdk = target is HarborAsicTarget ? target.provider : null;

    return HarborTemperatureSensor(
      baseAddress: baseAddress,
      source: source,
      pdk: pdk,
      fabricKind: fabricKind,
      crossFabricClock: crossFabricClock,
      clockFrequency: clockFrequency,
      name: name,
    );
  }

  HarborTemperatureSensor({
    required this.baseAddress,
    this.source = HarborTemperatureSource.external_,
    this.pdk,
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    this.clockFrequency = 0,
    String? name,
  }) : super(
         harborStableDefinitionName('HarborTemperatureSensor', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: 12,
             dataWidth: 32,
             cross: crossFabricClock,
           ),
           source.name,
         ]),
         name: name ?? 'temp_sensor',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);

    addOutput('interrupt');

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: 12,
      dataWidth: 32,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );

    final clk = input('clk');
    final reset = bus.reset;

    // Backend instantiation
    Logic tempRawIn;
    Logic tempValidIn;

    switch (source) {
      case HarborTemperatureSource.xilinxXadc:
        xadc = XilinxXadc(
          init40: xadcInit40,
          init41: xadcInit41,
          init42: clockFrequency == 0
              ? 0
              : XilinxXadc.clockDivider(clockFrequency) << 8,
          init48: xadcInit48,
          init4a: xadcInit4a,
          name: 'xadc_temp',
        );
        xadc!.input('DCLK').srcConnection! <= clk;
        xadc!.input('RESET').srcConnection! <= reset;
        // UG480 DRP read: a one-cycle DEN per access, the next DEN only
        // after DRDY. EOS on channel 0 comes when a new temperature average
        // is in the status register at DRP address 0x00.
        final den = Logic(name: 'xadc_den');
        final drpBusy = Logic(name: 'xadc_drp_busy');
        final drdy = xadc!.output('DRDY');
        Sequential(clk, [
          If(
            reset,
            then: [den < 0, drpBusy < 0],
            orElse: [
              den <
                  xadc!.output('EOS') &
                      xadc!.output('CHANNEL').eq(0) &
                      ~den &
                      ~drpBusy,
              drpBusy < (drpBusy | den) & ~drdy,
            ],
          ),
        ]);
        xadc!.input('DEN').srcConnection! <= den;
        xadc!.input('DWE').srcConnection! <= Const(0);
        xadc!.input('DADDR').srcConnection! <= Const(0, width: 7);
        xadc!.input('DI').srcConnection! <= Const(0, width: 16);
        xadc!.input('CONVST').srcConnection! <= Const(0);
        xadc!.input('CONVSTCLK').srcConnection! <= Const(0);
        xadc!.input('VP').srcConnection! <= Const(0);
        xadc!.input('VN').srcConnection! <= Const(0);
        // XADC DO[15:4] is the 12-bit result
        tempRawIn = xadc!.output('DO').getRange(4, 16);
        tempValidIn = drdy & drpBusy;

      case HarborTemperatureSource.ecp5Dtr:
        dtr = Ecp5Dtr(name: 'dtr_temp');
        // STARTPULSE is high for 4 cycles every 2^20 cycles. The pulse must
        // be wider than 5 ns, and a conversion takes about 70 us.
        final dtrCounter = Logic(name: 'dtr_counter', width: 20);
        final startPulse = Logic(name: 'dtr_start');
        final dtrStarted = Logic(name: 'dtr_started');
        final dtrConverting = Logic(name: 'dtr_converting');
        final dtrValidSync = Logic(name: 'dtr_valid_sync', width: 2);
        final dtrOut = [
          for (var i = 7; i >= 0; i--) dtr!.output('DTROUT$i'),
        ].concat();
        // DTROUT7 is asynchronous to clk and is low while a conversion runs.
        // The code bits are stable before it rises, so the first high
        // DTROUT7 after a low one latches the code.
        final dtrValid = dtrConverting & dtrValidSync[1];
        Sequential(clk, [
          If(
            reset,
            then: [
              dtrCounter < 0,
              startPulse < 0,
              dtrStarted < 0,
              dtrConverting < 0,
              dtrValidSync < 0,
            ],
            orElse: [
              dtrCounter < dtrCounter + 1,
              startPulse < dtrCounter.getRange(2).eq(0),
              dtrValidSync < [dtrValidSync[0], dtrOut[7]].concat(),
              If(
                startPulse,
                then: [dtrStarted < 1, dtrConverting < 0],
                orElse: [
                  If(
                    dtrStarted & ~dtrValidSync[1],
                    then: [dtrStarted < 0, dtrConverting < 1],
                  ),
                  If(dtrValid, then: [dtrConverting < 0]),
                ],
              ),
            ],
          ),
        ]);
        dtr!.input('STARTPULSE').srcConnection! <= startPulse;
        tempRawIn = dtrOut.zeroExtend(12);
        tempValidIn = dtrValid;

      case HarborTemperatureSource.bandgap:
      case HarborTemperatureSource.external_:
        // Expose raw ports for external wiring
        createPort('temp_raw_in', PortDirection.input, width: 12);
        tempRawIn = input('temp_raw_in');
        createPort('temp_valid_in', PortDirection.input);
        tempValidIn = input('temp_valid_in');
    }

    // Register logic
    final ctrl = Logic(name: 'ctrl', width: 2);
    final tempRaw = Logic(name: 'temp_raw', width: 12);
    final tempC = Logic(name: 'temp_c', width: 32);
    final dataValid = Logic(name: 'data_valid');
    final overTemp = Logic(name: 'over_temp');
    final alarmHi = Logic(name: 'alarm_hi', width: 32);
    final alarmLo = Logic(name: 'alarm_lo', width: 32);
    final intStatus = Logic(name: 'int_status', width: 3);
    final intEnable = Logic(name: 'int_enable', width: 3);
    final convPending = Logic(name: 'conv_pending');
    final conv = HarborTemperatureConverter(tempRaw, source: source);

    // Signed compares: flip the sign bits, then compare unsigned.
    final sign = Const(1 << 31, width: 32);
    final aboveHi = (tempC ^ sign).gt(alarmHi ^ sign);
    final belowLo = (tempC ^ sign).lt(alarmLo ^ sign);

    interrupt <=
        harborInterruptFlop(
          clk,
          reset,
          (intStatus & intEnable).or(),
          cross: crossFabricClock,
        );

    Sequential(clk, [
      If(
        reset,
        then: [
          ctrl < Const(0, width: 2),
          tempRaw < Const(0, width: 12),
          tempC < Const(0, width: 32),
          dataValid < Const(0),
          overTemp < Const(0),
          alarmHi < Const(85000, width: 32),
          alarmLo < Const(0, width: 32),
          intStatus < Const(0, width: 3),
          intEnable < Const(0, width: 3),
          convPending < Const(0),
          bus.ack < Const(0),
          bus.dataOut < Const(0, width: 32),
        ],
        orElse: [
          // Latch the raw value when valid and enabled. TEMP_C follows one
          // cycle later.
          convPending < Const(0),
          If(
            ctrl[0] & tempValidIn,
            then: [tempRaw < tempRawIn, convPending < Const(1)],
          ),
          If(
            convPending,
            then: [
              tempC < conv.milli,
              dataValid < Const(1),
              intStatus < (intStatus | Const(1, width: 3)),
            ],
          ),

          overTemp < (dataValid & aboveHi),
          If(
            dataValid & aboveHi,
            then: [intStatus < (intStatus | Const(2, width: 3))],
          ),
          If(
            dataValid & belowLo,
            then: [intStatus < (intStatus | Const(4, width: 3))],
          ),

          bus.ack < Const(0),
          bus.dataOut < Const(0, width: 32),

          If(
            bus.stb & ~bus.ack,
            then: [
              bus.ack < Const(1),

              // Decode every address bit of the 0x1000 window and ignore the
              // bits above it, so absolute and relative addresses both work. An
              // unused offset reads 0 and ignores writes.
              Case(bus.windowAddr(0x1000), [
                // 0x00: CTRL
                CaseItem(Const(0x00, width: 12), [
                  If(
                    bus.we,
                    then: [ctrl < bus.selMerge(ctrl, 0x00)],
                    orElse: [bus.dataOut < ctrl.zeroExtend(32)],
                  ),
                ]),
                // 0x08: STATUS
                CaseItem(Const(0x08, width: 12), [
                  bus.dataOut <
                      [Const(0, width: 30), overTemp, dataValid].concat(),
                ]),
                // 0x10: TEMP_RAW
                CaseItem(Const(0x10, width: 12), [
                  bus.dataOut < tempRaw.zeroExtend(32),
                ]),
                // 0x18: TEMP_C
                CaseItem(Const(0x18, width: 12), [bus.dataOut < tempC]),
                // 0x20: ALARM_HI
                CaseItem(Const(0x20, width: 12), [
                  If(
                    bus.we,
                    then: [alarmHi < bus.selMerge(alarmHi, 0x20)],
                    orElse: [bus.dataOut < alarmHi],
                  ),
                ]),
                // 0x28: ALARM_LO
                CaseItem(Const(0x28, width: 12), [
                  If(
                    bus.we,
                    then: [alarmLo < bus.selMerge(alarmLo, 0x28)],
                    orElse: [bus.dataOut < alarmLo],
                  ),
                ]),
                // 0x30: INT_STATUS (write-1-to-clear)
                CaseItem(Const(0x30, width: 12), [
                  If(
                    bus.we,
                    then: [intStatus < (intStatus & ~bus.selMasked(0x30, 3))],
                    orElse: [bus.dataOut < intStatus.zeroExtend(32)],
                  ),
                ]),
                // 0x38: INT_ENABLE
                CaseItem(Const(0x38, width: 12), [
                  If(
                    bus.we,
                    then: [intEnable < bus.selMerge(intEnable, 0x38)],
                    orElse: [bus.dataOut < intEnable.zeroExtend(32)],
                  ),
                ]),
              ]),
            ],
          ),
        ],
      ),
    ]);
  }

  @override
  int get inputClockHz => clockFrequency;

  @override
  void provideInputClockHz(int hz) {
    if (clockFrequency != 0) {
      if (hz != clockFrequency) {
        throw ArgumentError.value(
          hz,
          'hz',
          'the clock domain rate differs from clockFrequency $clockFrequency',
        );
      }
      return;
    }
    clockFrequency = hz;
    xadc?.setInit42(XilinxXadc.clockDivider(hz) << 8);
  }

  @override
  Future<void> build() async {
    if (xadc != null && clockFrequency == 0) {
      throw StateError(
        '$name: the XADC clock divider needs the input clock rate. Give '
        'clockFrequency or add the sensor to a SoC clock domain with a rate.',
      );
    }
    await super.build();
  }

  @override
  int get deviceTableType => HarborDeviceTable.fourccTemp;

  @override
  int get deviceTableParam => 0;

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['harbor,temp-sensor'],
    reg: BusAddressRange(baseAddress, 0x1000),
    properties: {'#thermal-sensor-cells': 0, 'harbor,source': source.name},
  );

  @override
  HarborAcpiDevice get acpiDevice => HarborAcpiDevice(
    hid: 'PRP0001',
    uid: 0,
    memory: [BusAddressRange(baseAddress, 0x1000)],
    properties: {
      'compatible': ['harbor,temp-sensor'],
      '#thermal-sensor-cells': 0,
      'harbor,source': source.name,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'TEMP',
    groupName: 'TEMP',
    description: 'On-die temperature sensor',
    baseAddress: baseAddress,
    size: 0x1000,
  );
}
