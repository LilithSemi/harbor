import 'package:rohd_bridge/rohd_bridge.dart';

import '../../peripherals/ethernet.dart';
import '../../peripherals/ethernet/eth_config.dart';
import '../../peripherals/i2c.dart';
import '../../peripherals/ps2.dart';
import '../../peripherals/sdio.dart';
import '../../peripherals/spi.dart';
import '../board.dart' show HarborSdCardDetect;
import '../harbor_soc.dart';
import '../target.dart';
import 'device.dart';
import 'device_context.dart';

/// The rate of [domain], or null when the context has no such domain.
int? _clockHz(HarborDeviceContext ctx, String? domain) {
  try {
    return ctx.clockHz(domain);
  } on ArgumentError {
    return null;
  }
}

int _defaultOutstanding(HarborDeviceContext ctx) => ctx.dmaOutstanding;

const _outstandingParam = HarborDeviceParam.integer(
  'outstanding',
  doc: 'Requests that the DMA master keeps in flight.',
  min: 1,
  max: 8,
  defaultFrom: _defaultOutstanding,
);

const _dmaParam = HarborDeviceParam.flag(
  'dma',
  doc: 'Adds a DMA master to the device.',
);

const _dmaSharedParam = HarborDeviceParam.flag(
  'dmashared',
  doc: 'Puts the DMA master on the primary fabric channel.',
);

HarborDeviceMaster _dmaMaster(
  BridgeModule module,
  HarborDeviceSpec spec,
  HarborDeviceContext ctx, {
  required bool memory,
  required int? outstanding,
}) => HarborDeviceMaster(
  module,
  busInterfaceName: 'dma',
  pipeline: true,
  channel: spec.get<bool>('dmashared') ? 'primary' : 'dma',
  memory: memory ? true : null,
  outstanding: outstanding,
  targetRanges: ctx.dmaTargetRanges,
);

const _spiRoles = {
  'cs': 'spi_cs_n',
  'mosi': 'spi_mosi',
  'miso': 'spi_miso',
  'sck': 'spi_clk',
};

class HarborSpiDevice extends HarborDevice {
  @override
  String get type => 'spi';
  @override
  int? get defaultSize => 0x1000;
  @override
  int interrupts(HarborDeviceSpec spec) => 1;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.flag('sdcard', doc: 'Adds the SD card mode.'),
    _dmaParam,
    _dmaSharedParam,
    HarborDeviceParam.string(
      'iface',
      doc: 'Board interface that gives the sites of the four SPI pins.',
      validate: _checkIface,
    ),
  ];

  static String? _checkIface(Object value, HarborDeviceContext ctx) {
    final board = ctx.board;
    if (board == null) return 'iface needs a board to find the interface';
    final conn = board.interfaces[value];
    if (conn == null) {
      return 'board ${board.name} has no interface $value, known: '
          '${board.interfaces.keys.join(', ')}';
    }
    final missing = _spiRoles.keys.where((r) => !conn.containsKey(r));
    if (missing.isNotEmpty) {
      return 'interface $value of board ${board.name} has no '
          '${missing.join(', ')}';
    }
    return null;
  }

  // Some FPGA flows do not refuse a port with no pin and put it on any free
  // pin, so an FPGA spi with no iface needs all four pads in the pin map.
  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final target = ctx.target;
    if (target is! HarborFpgaTarget || spec.get<String?>('iface') != null) {
      return const [];
    }
    final missing = target.missingPins({
      for (final role in _spiRoles.keys) '${spec.name}_$role': 1,
    });
    return [
      if (missing.isNotEmpty)
        spec.issue(
          'the pin map has no pin for ${missing.join(', ')}. Add the pins or '
          'set iface',
        ),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final dma = spec.get<bool>('dma');
    final spi = HarborSpiController(
      fabricKind: ctx.fabric,
      baseAddress: spec.address!,
      busAddressWidth: ctx.busAddressWidth ?? 12,
      busDataWidth: ctx.busDataWidth ?? 32,
      sdCard: spec.get<bool>('sdcard'),
      dma: dma,
      dmaAddressWidth: ctx.busAddressWidth ?? 32,
      name: spec.name,
    );
    return HarborDeviceParts(
      peripheral: spi,
      masters: [
        if (dma) _dmaMaster(spi, spec, ctx, memory: false, outstanding: null),
      ],
      pins: [
        for (final MapEntry(key: role, value: port) in _spiRoles.entries)
          HarborDevicePin(port, '${spec.name}_$role'),
      ],
    );
  }
}

class HarborI2cDevice extends HarborDevice {
  @override
  String get type => 'i2c';
  @override
  int? get defaultSize => 0x1000;
  @override
  int interrupts(HarborDeviceSpec spec) => 1;
  @override
  List<HarborDeviceParam> get params => const [harborDeviceClockParam];

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    // An FPGA gets open-drain inout pads. An ASIC pad ring makes a bidir pad
    // from each _in, _out and _oe group.
    final pads = ctx.target is HarborFpgaTarget;
    final i2c = HarborI2cController(
      baseAddress: spec.address!,
      clockFrequency: ctx.clockHz(spec.clock),
      busAddressWidth: ctx.busAddressWidth ?? 12,
      busDataWidth: ctx.busDataWidth ?? 32,
      pads: pads,
      fabricKind: ctx.fabric,
      crossFabricClock: spec.clock != null,
      name: spec.name,
    );
    return HarborDeviceParts(
      peripheral: i2c,
      clockDomain: spec.clock,
      pins: HarborDevicePin.all(
        i2c,
        pads
            ? const ['scl', 'sda']
            : const [
                'scl_in',
                'scl_out',
                'scl_oe',
                'sda_in',
                'sda_out',
                'sda_oe',
              ],
        device: spec.name,
      ),
    );
  }
}

class HarborSdioDevice extends HarborDevice {
  @override
  String get type => 'sdio';
  @override
  int? get defaultSize => 0x1000;
  @override
  int interrupts(HarborDeviceSpec spec) => 1;
  @override
  List<HarborDeviceParam> get params => const [
    _dmaParam,
    _dmaSharedParam,
    HarborDeviceParam.flag(
      'samplefall',
      doc: 'Fixes the read sample on the falling edge of the SD clock.',
    ),
    HarborDeviceParam.enumeration(
      'cd',
      doc:
          'How the card detect input reads. high is high with a card in, '
          'low is low with a card in.',
      allowed: ['high', 'low'],
      defaultFrom: _cd,
    ),
    HarborDeviceParam.flag(
      'cdbroken',
      doc: 'Marks the card detect as broken, so the OS polls for the card.',
      defaultFrom: _cdBroken,
    ),
    HarborDeviceParam.enumeration(
      'power',
      doc:
          'Card power switch. none has no switch, low is low with the card '
          'powered, high is high with the card powered.',
      allowed: ['none', 'low', 'high'],
      defaultFrom: _power,
    ),
    _outstandingParam,
    harborDeviceClockParam,
  ];

  static Object? _cd(HarborDeviceContext ctx) =>
      (ctx.board?.sdCardDetect ?? HarborSdCardDetect.high).name;

  static Object? _cdBroken(HarborDeviceContext ctx) =>
      ctx.board?.sdCardDetectBroken ?? false;

  static Object? _power(HarborDeviceContext ctx) {
    final s = ctx.board?.sdPowerSwitch;
    return s == null ? 'none' : (s.activeLow ? 'low' : 'high');
  }

  HarborSdioConfig _config(HarborDeviceSpec spec) {
    final cd = spec.get<String>('cd');
    return HarborSdioConfig(
      maxBusWidth: HarborSdioBusWidth.four,
      sampleReadOnFall: spec.get<bool>('samplefall'),
      cardDetectActiveLow: cd == 'low',
      cardDetectBroken: spec.get<bool>('cdbroken'),
      cardPowerSwitch: spec.get<String>('power') != 'none',
      cardPowerActiveLow: spec.get<String>('power') == 'low',
    );
  }

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final fact = ctx.board?.sdCardDetect;
    final brokenFact = ctx.board?.sdCardDetectBroken;
    final powerFact = ctx.board?.sdPowerSwitch;
    final hz = _clockHz(ctx, spec.clock);
    final refusal = hz == null
        ? null
        : HarborSdioController.sampleEdgeRefusal(_config(spec), hz);
    return [
      if (fact != null && fact.name != spec.get<String>('cd'))
        spec.issue(
          'the board ${ctx.board!.name} has the card detect ${fact.name}',
          key: 'cd',
        ),
      if (brokenFact != null && brokenFact != spec.get<bool>('cdbroken'))
        spec.issue(
          'the board ${ctx.board!.name} has the card detect '
          '${brokenFact ? "broken" : "working"}',
          key: 'cdbroken',
        ),
      if (powerFact != null && _power(ctx) != spec.get<String>('power'))
        spec.issue(
          'the board ${ctx.board!.name} has the power switch ${_power(ctx)}',
          key: 'power',
        ),
      if (refusal != null) spec.issue(refusal, key: 'samplefall'),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final dma = spec.get<bool>('dma');
    final outstanding = spec.get<int>('outstanding');
    final ownPads = ctx.target is! HarborSimTarget;
    final sdio = HarborSdioController(
      baseAddress: spec.address!,
      target: ctx.target,
      config: _config(spec),
      ownPads: ownPads,
      fabricKind: ctx.fabric,
      crossFabricClock: spec.clock != null,
      clockFrequency: ctx.clockHz(spec.clock),
      dmaOutstanding: outstanding,
      dmaBurstBeats: dma ? ctx.dmaBurstBeats : 16,
      dmaAddressWidth: ctx.busAddressWidth ?? 32,
      dmaDataWidth: ctx.busDataWidth ?? 32,
      busAddressWidth: ctx.busAddressWidth ?? 12,
      busDataWidth: ctx.busDataWidth ?? 32,
      name: spec.name,
    );
    return HarborDeviceParts(
      peripheral: sdio,
      clockDomain: spec.clock,
      masters: [
        if (dma)
          _dmaMaster(sdio, spec, ctx, memory: true, outstanding: outstanding),
      ],
      pins: [
        ...HarborDevicePin.all(
          sdio,
          ownPads
              ? const [
                  'sd_clk',
                  'sd_cmd',
                  'sd_cd',
                  'sd_dat0',
                  'sd_dat1',
                  'sd_dat2',
                  'sd_dat3',
                ]
              : const [
                  'sd_clk',
                  'sd_cd',
                  'sd_cmd_out',
                  'sd_cmd_oe',
                  'sd_cmd_in',
                  'sd_dat_out',
                  'sd_dat_oe',
                  'sd_dat_in',
                ],
          device: spec.name,
        ),
        if (spec.get<String>('power') != 'none')
          HarborDevicePin(
            'sd_power',
            ctx.board?.sdPowerSwitch?.pin ?? '${spec.name}_sd_power',
          ),
      ],
    );
  }
}

class HarborEthernetDevice extends HarborDevice {
  @override
  String get type => 'ethernet';
  @override
  int? get defaultSize => HarborEthernetMac.windowBytes;
  @override
  int interrupts(HarborDeviceSpec spec) => 1;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.enumeration(
      'phy',
      doc: 'PHY interface of the MAC.',
      allowed: ['gmii', 'rgmii', 'mii', 'rmii'],
      defaultFrom: _boardPhy,
    ),
    HarborDeviceParam.enumeration(
      'rgmii-delay',
      doc:
          'RGMII only. mac: the MAC shifts the TX clock and needs tx90-clock. '
          'phy: the PHY adds both delays and the device tree says rgmii-id. '
          'The PHY sets the delays from phy-mode over MDIO (Linux realtek '
          'does this for the RTL8211E). A boot stage that uses the net '
          'without Linux must set them itself. Default from the board, else mac.',
      allowed: ['mac', 'phy'],
      defaultFrom: _boardDelay,
    ),
    _dmaSharedParam,
    _outstandingParam,
    HarborDeviceParam.clock(
      'tx-clock',
      doc: 'Clock domain of the 125 MHz transmit clock, input clk125.',
    ),
    HarborDeviceParam.clock(
      'tx90-clock',
      doc:
          'Clock domain of the transmit clock shifted by 90 degrees, input clk125_90.',
    ),
  ];

  static Object? _boardPhy(HarborDeviceContext ctx) =>
      ctx.board?.ethernetPhy?.name;

  static Object? _boardDelay(HarborDeviceContext ctx) =>
      ctx.board?.ethernetPhy == HarborEthPhy.rgmii
      ? ctx.board!.rgmiiDelay.name
      : null;

  bool _phyDelay(HarborDeviceSpec spec) =>
      spec.get<String?>('rgmii-delay') == 'phy';

  static const _phyPins = {
    HarborEthPhy.gmii: [
      'gmii_gtx_clk',
      'gmii_tx_clk',
      'gmii_txd',
      'gmii_tx_en',
      'gmii_tx_er',
      'gmii_rx_clk',
      'gmii_rxd',
      'gmii_rx_dv',
      'gmii_rx_er',
      'gmii_crs',
      'gmii_col',
    ],
    HarborEthPhy.rgmii: [
      'rgmii_txc',
      'rgmii_txd',
      'rgmii_tx_ctl',
      'rgmii_rxc',
      'rgmii_rxd',
      'rgmii_rx_ctl',
    ],
    HarborEthPhy.mii: [
      'mii_tx_clk',
      'mii_txd',
      'mii_tx_en',
      'mii_tx_er',
      'mii_rx_clk',
      'mii_rxd',
      'mii_rx_dv',
      'mii_rx_er',
      'mii_crs',
      'mii_col',
    ],
    HarborEthPhy.rmii: [
      'rmii_ref_clk',
      'rmii_txd',
      'rmii_tx_en',
      'rmii_rxd',
      'rmii_crs_dv',
      'rmii_rx_er',
    ],
  };

  HarborEthPhy? _phy(HarborDeviceSpec spec) {
    final name = spec.get<String?>('phy');
    return name == null ? null : HarborEthPhy.values.byName(name);
  }

  static bool _isKc705Gmii(HarborDeviceContext ctx) =>
      ctx.board?.preset == 'kc705' &&
      ctx.board?.ethernetPhy == HarborEthPhy.gmii;

  HarborEthernetConfig _config(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final phy = _phy(spec)!;
    if (phy == HarborEthPhy.gmii && _isKc705Gmii(ctx)) {
      return HarborEthernetConfig.kc705();
    }
    // The RX window and taps are facts of the board PHY in both delay modes,
    // because the PHY adds the RX delay in both. A simulation has no taps.
    final board = ctx.board;
    final rx = phy == HarborEthPhy.rgmii && board?.ethernetPhy == phy
        ? board
        : null;
    return HarborEthernetConfig.full(
      phy: phy,
      txClockShift: !_phyDelay(spec),
      rgmiiRxDelayTaps: ctx.target is HarborFpgaTarget
          ? rx?.rgmiiRxDelayTaps ?? 0
          : 0,
      rgmiiRxSetupNs: rx?.rgmiiRxWindow?.setupNs,
      rgmiiRxHoldNs: rx?.rgmiiRxWindow?.holdNs,
    );
  }

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final phy = _phy(spec);
    final fact = ctx.board?.ethernetPhy;
    final explicitDelay = spec.get<String?>('rgmii-delay') != null;
    return [
      if (phy == null)
        spec.issue('needs a phy, the board gives none', key: 'phy')
      else if (fact != null && fact != phy)
        spec.issue(
          'the board ${ctx.board!.name} has a ${fact.name} PHY',
          key: 'phy',
        ),
      if (ctx.target == null) spec.issue('the MAC needs a target'),
      if (phy == HarborEthPhy.gmii && ctx.board != null && !_isKc705Gmii(ctx))
        spec.issue(
          'no gmii delay taps are known for the board ${ctx.board!.name}',
          key: 'phy',
        ),
      if (phy != null && phy != HarborEthPhy.rgmii && explicitDelay)
        spec.issue(
          'the  MAC has no RGMII delays for rgmii-delay',
          key: 'rgmii-delay',
        ),
      if (phy != null)
        for (final (key, port, needed) in [
          ('tx-clock', 'clk125', phy.gigabit),
          (
            'tx90-clock',
            'clk125_90',
            phy == HarborEthPhy.rgmii && !_phyDelay(spec),
          ),
        ])
          if (needed && spec.get<String?>(key) == null)
            spec.issue('the ${phy.name} PHY needs the $key key', key: key)
          else if (!needed && spec.get<String?>(key) != null)
            spec.issue(
              'the ${phy.name} MAC has no $port input for $key',
              key: key,
            ),
    ];
  }

  static void _wireClocks(
    HarborSoC soc,
    HarborEthernetMac mac,
    HarborDeviceSpec spec,
  ) {
    for (final (key, port) in [
      ('tx-clock', 'clk125'),
      ('tx90-clock', 'clk125_90'),
    ]) {
      final name = spec.get<String?>(key);
      if (name == null) continue;
      final domain = soc.clockDomain(name);
      if (domain == null || !mac.inputs.containsKey(port)) {
        throw StateError(
          '${spec.name}: no clock domain or no $port input for $key',
        );
      }
      mac.input(port).srcConnection! <= domain.clk;
    }
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final config = _config(spec, ctx);
    final mac = HarborEthernetMac(
      baseAddress: spec.address!,
      config: config,
      fabricKind: ctx.fabric,
      target: ctx.target!,
      dmaAddressWidth: ctx.busAddressWidth ?? 32,
      dmaDataWidth: ctx.busDataWidth ?? 32,
      mdioPad: true,
      clockFrequency: ctx.clockHz(null),
      idelayCtrl: false,
      name: spec.name,
    );
    return HarborDeviceParts(
      peripheral: mac,
      masters: [
        _dmaMaster(
          mac,
          spec,
          ctx,
          memory: true,
          outstanding: spec.get<int>('outstanding'),
        ),
      ],
      extra: (soc) => _wireClocks(soc, mac, spec),
      pins: [
        ...HarborDevicePin.all(mac, [
          ..._phyPins[config.phy]!,
          'mdc',
          'mdio',
        ], device: spec.name),
        HarborDevicePin('phy_rst_n', '${spec.name}_rst_n'),
      ],
    );
  }
}

/// A PS/2 host. With the name `ps2`, the pads are the board pins `ps2_clk`
/// and `ps2_data`. The error counts become status ports.
class HarborPs2Device extends HarborDevice {
  @override
  String get type => 'ps2';
  @override
  int? get defaultSize => 0x1000;
  @override
  int interrupts(HarborDeviceSpec spec) => 1;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.integer(
      'depth',
      doc: 'Bytes in the RX FIFO, a power of two from 2 to 256.',
      defaultValue: 16,
      min: 2,
      max: 256,
      validate: _checkDepth,
    ),
    HarborDeviceParam.integer(
      'filter-ns',
      doc: 'Glitch filter on CLK and DATA in ns, 5000 or less.',
      defaultValue: 1000,
      min: 0,
      max: HarborPs2.maxFilterNs,
    ),
    harborDeviceClockParam,
  ];

  static String? _checkDepth(Object value, HarborDeviceContext ctx) {
    final d = value as int;
    return d & (d - 1) == 0 ? null : 'must be a power of two';
  }

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final hz = _clockHz(ctx, spec.clock);
    if (hz == null) {
      return [
        spec.issue(
          'the rate of clock domain ${spec.clock} is not known',
          key: 'clock',
        ),
      ];
    }
    return [
      for (final m in HarborPs2.issues(
        clockHz: hz,
        fifoDepth: spec.get<int>('depth'),
        filterNs: spec.get<int>('filter-ns'),
        busDataWidth: ctx.busDataWidth ?? 32,
      ))
        spec.issue(m),
    ];
  }

  static const _lines = ['clk', 'data'];

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final pads = ctx.target is HarborFpgaTarget;
    final ps2 = HarborPs2(
      baseAddress: spec.address!,
      clockFrequency: ctx.clockHz(spec.clock),
      fifoDepth: spec.get<int>('depth'),
      filterNs: spec.get<int>('filter-ns'),
      pads: pads,
      busAddressWidth: ctx.busAddressWidth ?? 12,
      busDataWidth: ctx.busDataWidth ?? 32,
      fabricKind: ctx.fabric,
      crossFabricClock: spec.clock != null,
      name: spec.name,
    );
    return HarborDeviceParts(
      peripheral: ps2,
      clockDomain: spec.clock,
      pins: [
        for (final l in _lines)
          if (pads)
            HarborDevicePin('ps2_$l', '${spec.name}_$l')
          else
            for (final s in ['in', 'out', 'oe'])
              HarborDevicePin('ps2_${l}_$s', '${spec.name}_${l}_$s'),
      ],
      extra: (soc) {
        for (final p in HarborPs2.countPorts) {
          soc.exposeStatus(ps2, p);
        }
      },
      extraPorts: [for (final p in HarborPs2.countPorts) '${spec.name}_$p'],
    );
  }
}

/// Registers the IO devices through [register].
void registerIoDevices(void Function(HarborDevice) register) {
  register(HarborSpiDevice());
  register(HarborI2cDevice());
  register(HarborSdioDevice());
  register(HarborEthernetDevice());
  register(HarborPs2Device());
}
