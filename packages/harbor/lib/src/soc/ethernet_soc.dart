import '../bus/port/fabric_kind.dart';
import '../peripherals/ethernet.dart';
import '../peripherals/ethernet/eth_config.dart';
import 'harbor_soc.dart';
import 'target.dart';

extension HarborSoCEthernet on HarborSoC {
  /// Adds a [HarborEthernetMac] at [baseAddress], with its register port as
  /// a peripheral and its `dma` port as a memory master on [channel].
  ///
  /// A null [dmaAddressWidth] or [dmaDataWidth] takes the width of the fabric
  /// of [channel]. A fabric has the widths of its first master (see
  /// [HarborSoC.channelWidths]), so add the CPU before the MAC, or give both
  /// widths. It throws when a width is null and the channel has no master.
  /// A width that is given always wins. The DMA
  /// has `config.outstanding` requests in flight, or 1 on Wishbone, where a
  /// fabric port takes one request at a time.
  ///
  /// The MAC gets the clock rate of [clockDomainName] for the PHY reset hold
  /// and the device tree. The other arguments go to [HarborEthernetMac].
  /// The MAC builds no IDELAYCTRL and takes the one of the SoC.
  /// Call it before `buildFabric`.
  HarborEthernetMac addEthernetMac({
    required int baseAddress,
    required HarborEthernetConfig config,
    int? dmaAddressWidth,
    int? dmaDataWidth,
    int busAddressWidth = 12,
    int phyResetHoldMs = 20,
    bool mdioPad = false,
    String channel = 'primary',
    String? clockDomainName,
    String name = 'ethernet',
  }) {
    final t = target ?? const HarborSimTarget();
    final widths = channelWidths(channel);
    if (widths == null && (dmaAddressWidth == null || dmaDataWidth == null)) {
      throw StateError(
        'addEthernetMac $name: channel "$channel" has no master yet, so its '
        'fabric widths are not known. Add the CPU master first, or pass '
        'dmaAddressWidth and dmaDataWidth.',
      );
    }
    final mac = HarborEthernetMac(
      baseAddress: baseAddress,
      config: config,
      fabricKind: fabricKind,
      target: t,
      busAddressWidth: busAddressWidth,
      dmaAddressWidth: dmaAddressWidth ?? widths!.addressWidth,
      dmaDataWidth: dmaDataWidth ?? widths!.dataWidth,
      phyResetHoldMs: phyResetHoldMs,
      mdioPad: mdioPad,
      idelayCtrl: false,
      name: name,
    );
    addPeripheral(mac, clockDomainName: clockDomainName);
    addMaster(
      mac,
      busInterfaceName: 'dma',
      clockDomainName: clockDomainName,
      channel: channel,
      memory: true,
      outstanding: fabricKind == HarborFabricKind.wishbone
          ? 1
          : config.outstanding,
    );
    return mac;
  }
}
