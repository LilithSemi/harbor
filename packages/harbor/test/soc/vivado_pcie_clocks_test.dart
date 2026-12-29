import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

const _bar2 = HarborPcieEndpointConfig(bar2Bytes: 1 << 16, msiVectors: 2);

/// A master with idle outputs, so that the fabric has a master to build.
class _StubMaster extends BridgeModule {
  _StubMaster(HarborFabricKind kind)
    : super('Kc705StubMaster_${kind.name}', name: 'cpu') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final PairInterface intf = switch (kind) {
      HarborFabricKind.wishbone => WishboneInterface(
        const WishboneConfig(addressWidth: 32, dataWidth: 64, useErr: true),
      ),
      HarborFabricKind.tilelink => TileLinkInterface(
        const TileLinkConfig(addressWidth: 32, dataWidth: 64),
      ),
      _ => Axi4LiteInterface(addressWidth: 32, dataWidth: 64),
    };
    final i = addInterface(
      intf,
      name: 'dataBus',
      role: PairRole.provider,
    ).internalInterface!;
    for (final p in i.getPorts([PairDirection.fromProvider]).values) {
      p <= Const(0, width: p.width);
    }
  }
}

HarborFpgaTarget _target(HarborBoard board) => board.fpgaTarget(
  pins: [
    'clk',
    'clk_n',
    'uart_tx',
    'uart_rx',
    'pcie_refclk_p',
    for (final g in board.gpioGroups.values) ...g.pins,
  ],
  extraPins: {
    'pcie_refclk_n': board.pins['pcie_refclk_n']!,
    'pcie_perst_n': board.pins['pcie_perst_n']!,
    ...board.pcieLane0Pins,
  },
);

HarborSoC _soc(
  HarborFpgaTarget target,
  HarborFabricKind kind, {
  int dmaChannels = 1,
  int? bar2Memory = 0x80000000,
  HarborPcieEndpointConfig config = _bar2,
  bool gen2 = true,
  HarborPcieHostBridgeOptions? hostBridge,
  List<HarborPcieBlock>? blocks,
  bool withMaster = false,
}) {
  final soc = HarborSoC(
    name: 'PcieHelperSoc',
    compatible: 'test,pcie-helper',
    target: target,
    fabricKind: kind,
    clocks: const [
      HarborClockConfig(
        name: 'sys',
        rate: HarborFixedClockRate(100000000),
        sourceFrequency: 200000000,
      ),
    ],
  );
  if (withMaster) soc.addMaster(_StubMaster(kind));
  final uart = soc.addPeripheral(
    withMaster
        ? HarborUart(
            baseAddress: 0x10000000,
            busAddressWidth: 32,
            busDataWidth: 64,
            regShift: 2,
            fabricKind: kind,
          )
        : HarborUart(baseAddress: 0x10000000, fabricKind: kind),
  );
  soc.exposePin(uart, 'tx', externalName: 'uart_tx');
  soc.exposePin(uart, 'rx', externalName: 'uart_rx');
  soc.addPeripheral(
    HarborSram(
      baseAddress: 0x80000000,
      size: 1 << 16,
      target: target,
      dataWidth: 64,
      busAddressWidth: 32,
      protocol: kind,
    ),
  );
  if (hostBridge != null) {
    // The bridge needs AIA routing. The SoC has no core, so the CSR port of
    // the hart is idle.
    final hookup = soc.addImsic(
      harts: 1,
      sBase: 0x28000000,
      mBase: 0x24000000,
      levels: HarborImsicLevels.supervisorAndMachine,
      ports: HarborImsicPorts.internal,
      sameClock: true,
      fabricAddressWidth: 32,
    );
    for (final h in hookup.harts) {
      h.tieOff();
    }
    soc.addPeripheral(
      HarborAplic(
        baseAddress: 0x0C000000,
        delivery: HarborAplicDelivery.msi,
        msi: HarborAplicMsiConfig.forImsic(hookup.imsic, dataWidth: 64),
        fabricKind: kind,
      ),
    );
    HarborInterruptRouting.forSoC(soc)!.addMsiMaster(soc);
  }
  final block = soc.addPcieEndpoint(
    baseAddress: 0x20000000,
    config: config,
    gen2: gen2,
    dmaChannels: dmaChannels,
    bar2Memory: bar2Memory,
    memoryRanges: const [BusAddressRange(0x80000000, 1 << 16)],
    hostBridge: hostBridge,
  );
  blocks?.add(block);
  final gpio = soc.addPeripheral(
    HarborGpio(
      baseAddress: 0x10001000,
      busAddressWidth: withMaster ? 32 : 12,
      busDataWidth: withMaster ? 64 : 32,
      fabricKind: kind,
    ),
  );
  soc.bindBoardGpio(gpio, HarborBoard.get('kc705'));
  return soc;
}

void main() {
  tearDown(() async => Simulator.reset());

  test('the PCIe clocks on Vivado have a create_clock on the GT pin', () async {
    final board = HarborBoard.get('kc705:toolchain=vivado');
    final soc = _soc(_target(board), HarborFabricKind.axi4);
    final dir = Directory.systemTemp.createTempSync('harbor_vivado_pcie_');
    try {
      await soc.generateAll(dir, docs: false);
      final xdc =
          File('${dir.path}/PcieHelperSoc.xdc').readAsStringSync() +
          File('${dir.path}/PcieHelperSoc_timing.xdc').readAsStringSync();
      expect(
        xdc,
        contains(
          RegExp(
            r'create_clock -period 10\.000 \[get_pins [^\]]*gtx[^\]]*/TXOUTCLK\]',
          ),
        ),
      );
      final delays = [
        for (final l in xdc.split('\n'))
          if (l.startsWith('set_max_delay')) l,
      ].join('\n');
      expect(delays, isNot(contains('lock_reset_sync_0_reg')));
      expect(delays, isNot(contains('perst_free_sync/sync_stage_0_reg')));
      expect(
        xdc,
        contains(
          RegExp(
            r'set_clock_groups -physically_exclusive -group \[get_clocks '
            r'-of_objects \[get_pins [^\]]*pclk_bufgctrl/I0\]\] -group '
            r'\[get_clocks -of_objects \[get_pins [^\]]*pclk_bufgctrl/I1\]\]',
          ),
        ),
      );
      expect(xdc, isNot(contains('-id {CDC-12}')));
      final nets = RegExp(
        r'^create_clock[^\n]*\[get_nets ([^\]]*)\]',
        multiLine: true,
      ).allMatches(xdc).map((m) => m.group(1)!);
      expect(
        nets.where(
          (n) =>
              n.endsWith('txoutclk_buf') ||
              n.endsWith('userclk1') ||
              n.endsWith('/pclk'),
        ),
        isEmpty,
      );
    } finally {
      dir.deleteSync(recursive: true);
    }
  });
}
