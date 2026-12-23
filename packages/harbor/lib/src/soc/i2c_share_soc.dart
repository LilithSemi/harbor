import 'package:rohd/rohd.dart';

import '../peripherals/i2c.dart';
import '../peripherals/i2c_arbiter.dart';
import '../peripherals/scanout_display.dart';
import 'device_tree.dart';
import 'harbor_soc.dart';

/// One I2C bus of a [HarborSoC] that a [HarborI2cArbiter] shares between
/// hardware masters and a [HarborI2cController].
class HarborSharedI2c {
  final HarborSoC soc;
  final HarborI2cArbiter arbiter;
  final HarborI2cController controller;

  /// Master index of the ADV7511 initializer, or null.
  final int? displayMaster;

  /// Master indices that are open for more hardware masters, in priority
  /// order. An open master that nothing joins never requests.
  final List<int> spareMasters;

  /// Master index of [controller]. It has the lowest priority.
  final int controllerMaster;

  HarborSharedI2c._(
    this.soc,
    this.arbiter,
    this.controller, {
    required this.displayMaster,
    required this.spareMasters,
    required this.controllerMaster,
  });

  /// Joins a hardware master to the open master [index].
  ///
  /// The master sets [request] before its first START and clears it after
  /// its last STOP, and it must not drive [sclOe] or [sdaOe] before the
  /// grant. [sclOe] and [sdaOe] high pull the line low. A master that
  /// changes the PCA9548 sets it to 0 before it clears [request]. The
  /// returned lines are not synchronized to the clock of the master.
  ({Logic grant, Logic sclIn, Logic sdaIn}) connectMaster(
    int index, {
    required Logic request,
    required Logic sclOe,
    required Logic sdaOe,
  }) {
    if (!spareMasters.contains(index)) {
      throw ArgumentError.value(index, 'index', 'is not an open master');
    }
    arbiter.input('m${index}_request').srcConnection! <= request;
    arbiter.input('m${index}_scl_oe').srcConnection! <= sclOe;
    arbiter.input('m${index}_sda_oe').srcConnection! <= sdaOe;
    return (
      grant: arbiter.grantOf(index),
      sclIn: arbiter.sclIn,
      sdaIn: arbiter.sdaIn,
    );
  }
}

/// The shared I2C helper of a [HarborSoC].
extension HarborSocSharedI2c on HarborSoC {
  /// Adds an I2C bus with a [HarborI2cArbiter] on the pads [sclPin] and
  /// [sdaPin], and an arbitrated [HarborI2cController] at [baseAddress].
  ///
  /// The masters in priority order are the ADV7511 initializer of
  /// [display], [spareMasters] open masters, and the controller last.
  /// [display] must be built with `sharedI2c` and run on the clock of the
  /// controller. [muxResetPin] gets the PCA9548 reset of the arbiter.
  /// [devices] are the device tree nodes on the bus, under the controller
  /// node. [statusPin] pulls up the arbiter status, which also reads in
  /// the ARB_STATUS register of the controller.
  HarborSharedI2c addSharedI2c({
    required int baseAddress,
    HarborScanoutDisplay? display,
    int spareMasters = 0,
    List<HarborDeviceTreeChild> devices = const [],
    String sclPin = 'i2c_scl',
    String sdaPin = 'i2c_sda',
    String? muxResetPin = 'i2c_mux_reset_n',
    String? statusPin,
    String? clockDomainName,
    int busAddressWidth = 32,
    int busDataWidth = 32,
    String name = 'i2c',
  }) {
    if (display != null &&
        (display.initializer == null || !display.sharedI2c)) {
      throw ArgumentError.value(
        display.name,
        'display',
        'needs an adv7511 output built with sharedI2c',
      );
    }
    if (spareMasters < 0) {
      throw ArgumentError.value(spareMasters, 'spareMasters');
    }
    final controller = addPeripheral(
      HarborI2cController(
        baseAddress: baseAddress,
        arbitrated: true,
        children: devices,
        fabricKind: fabricKind,
        busAddressWidth: busAddressWidth,
        busDataWidth: busDataWidth,
        name: name,
      ),
      clockDomainName: clockDomainName,
    );
    if (controller.clockFrequency <= 0) {
      throw StateError('$name needs a clock domain with a known rate');
    }
    final clk = controller.input('clk').srcConnection!;
    final reset = controller.input('reset').srcConnection!;
    if (display != null &&
        !identical(
          display.input('clk').srcConnection!.srcConnection,
          clk.srcConnection,
        )) {
      throw StateError('${display.name} and $name must use one clock');
    }

    final first = display == null ? 0 : 1;
    final spares = [for (var i = 0; i < spareMasters; i++) first + i];
    final ctrlIndex = first + spareMasters;
    final arbiter = HarborI2cArbiter(
      masterCount: ctrlIndex + 1,
      clockFrequency: controller.clockFrequency,
      name: '${name}_arbiter',
    );
    addSubModule(arbiter);
    arbiter.input('clk').srcConnection! <= clk;
    arbiter.input('reset').srcConnection! <= reset;

    void join(int i, Logic request, Logic sclOe, Logic sdaOe) {
      arbiter.input('m${i}_request').srcConnection! <= request;
      arbiter.input('m${i}_scl_oe').srcConnection! <= sclOe;
      arbiter.input('m${i}_sda_oe').srcConnection! <= sdaOe;
    }

    if (display != null) {
      join(
        0,
        display.output('adv_i2c_request'),
        display.output('adv_scl_oe'),
        display.output('adv_sda_oe'),
      );
      display.input('adv_i2c_grant').srcConnection! <= arbiter.grantOf(0);
      display.input('adv_scl_in').srcConnection! <= arbiter.sclIn;
      display.input('adv_sda_in').srcConnection! <= arbiter.sdaIn;
    }
    for (final i in spares) {
      for (final port in ['request', 'scl_oe', 'sda_oe']) {
        tieWhenUndriven(arbiter.input('m${i}_$port').srcConnection!, 0);
      }
    }
    join(
      ctrlIndex,
      controller.output('i2c_request'),
      controller.output('scl_oe'),
      controller.output('sda_oe'),
    );
    controller.input('i2c_grant').srcConnection! <= arbiter.grantOf(ctrlIndex);
    controller.input('arb_status').srcConnection! <= arbiter.status;
    controller.input('scl_in').srcConnection! <= arbiter.sclIn;
    controller.input('sda_in').srcConnection! <= arbiter.sdaIn;

    exposePin(arbiter, 'scl', externalName: sclPin);
    exposePin(arbiter, 'sda', externalName: sdaPin);
    if (muxResetPin != null) {
      exposePin(arbiter, 'mux_reset_n', externalName: muxResetPin);
    }
    if (statusPin != null) {
      exposePin(arbiter, 'status', externalName: statusPin);
    }
    return HarborSharedI2c._(
      this,
      arbiter,
      controller,
      displayMaster: display == null ? null : 0,
      spareMasters: spares,
      controllerMaster: ctrlIndex,
    );
  }

  /// Adds the shared KC705 I2C bus behind the PCA9548 with [kc705I2cDevices],
  /// and one open master for the DDR3 SPD reader.
  HarborSharedI2c addKc705I2c({
    required int baseAddress,
    HarborScanoutDisplay? display,
    int spareMasters = 1,
    String? statusPin,
    int busAddressWidth = 32,
    int busDataWidth = 32,
    String name = 'i2c',
  }) => addSharedI2c(
    baseAddress: baseAddress,
    display: display,
    spareMasters: spareMasters,
    devices: kc705I2cDevices,
    statusPin: statusPin,
    busAddressWidth: busAddressWidth,
    busDataWidth: busDataWidth,
    name: name,
  );

  /// Adds the KC705 PMBus as one more controller on its own pads, with
  /// [kc705PmbusDevices].
  HarborSharedI2c addKc705Pmbus({
    required int baseAddress,
    int busAddressWidth = 32,
    int busDataWidth = 32,
    String name = 'pmbus',
  }) => addSharedI2c(
    baseAddress: baseAddress,
    busAddressWidth: busAddressWidth,
    busDataWidth: busDataWidth,
    devices: kc705PmbusDevices,
    sclPin: 'pmbus_clk',
    sdaPin: 'pmbus_data',
    muxResetPin: null,
    name: name,
  );
}

HarborDeviceTreeChild _channel(
  int ch,
  String label, [
  List<HarborDeviceTreeChild> devices = const [],
]) => HarborDeviceTreeChild(
  name: 'i2c@$ch',
  label: 'kc705_i2c_$label',
  properties: {
    'reg': [ch],
    '#address-cells': 1,
    '#size-cells': 0,
  },
  children: devices,
);

HarborDeviceTreeChild _device(
  String node,
  int address,
  List<String> compatible, [
  Map<String, Object> properties = const {},
]) => HarborDeviceTreeChild(
  name: '$node@${address.toRadixString(16)}',
  properties: {
    'compatible': compatible,
    'reg': [address],
    ...properties,
  },
);

/// The KC705 I2C bus from UG810 Table 1-24: a PCA9548 at 0x74 with its
/// eight channels. The ADV7511 on channel 5 has no node, because the
/// initializer owns it. The FMC and SFP channels have no fixed device.
final kc705I2cDevices = [
  HarborDeviceTreeChild(
    name: 'i2c-mux@74',
    properties: {
      'compatible': 'nxp,pca9548',
      'reg': [0x74],
      '#address-cells': 1,
      '#size-cells': 0,
      'i2c-mux-idle-disconnect': true,
    },
    children: [
      _channel(0, 'si570', [
        _device(
          'clock-generator',
          0x5d,
          ['silabs,si570'],
          {
            '#clock-cells': 0,
            'factory-fout': 156250000,
            'clock-output-names': 'si570',
          },
        ),
      ]),
      _channel(1, 'fmc_hpc'),
      _channel(2, 'fmc_lpc'),
      _channel(3, 'eeprom', [
        _device('eeprom', 0x54, ['st,24c08', 'atmel,24c08']),
      ]),
      _channel(4, 'sfp'),
      _channel(5, 'hdmi'),
      _channel(6, 'ddr3', [
        _device('eeprom', 0x50, ['atmel,spd']),
        _device('temperature-sensor', 0x18, ['jedec,jc-42.4-temp']),
      ]),
      _channel(7, 'si5324', [
        _device('clock-generator', 0x68, ['silabs,si5324']),
      ]),
    ],
  ),
];

/// The three UCD9248 power controllers of the KC705 PMBus, at the PMBus
/// addresses 52, 53 and 54.
final kc705PmbusDevices = [
  for (final a in [0x34, 0x35, 0x36])
    _device('power-controller', a, ['ti,ucd9248']),
];
