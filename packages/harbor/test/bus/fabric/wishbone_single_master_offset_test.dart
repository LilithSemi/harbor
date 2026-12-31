import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _cfg = WishboneConfig(addressWidth: 32, dataWidth: 32, useErr: true);

// One master and an offset slave at an aligned base. The slave takes the
// master fields unmasked and the low address bits as its offset, so an
// address outside the region must still miss the decode.
void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  for (final topology in HarborFabricTopology.values) {
    test('${topology.name}: an alias of the offset region misses', () async {
      final m = WishboneInterface(_cfg);
      final s = WishboneInterface(_cfg);
      final other = WishboneInterface(_cfg);
      final fabric = HarborFabric.build(
        kind: HarborFabricKind.wishbone,
        topology: topology,
        clk: Logic(),
        reset: Logic(),
        masters: [HarborFabricMaster(name: 'm0', interface: m, memory: false)],
        slaves: [
          HarborFabricSlave(
            name: 's0',
            range: const BusAddressRange(0x80004000, 0x1000),
            interface: s,
            memory: false,
            offset: true,
          ),
          HarborFabricSlave(
            name: 's1',
            range: const BusAddressRange(0x10000, 0x100),
            interface: other,
            memory: false,
          ),
        ],
      );
      await fabric.build();
      for (final x in [s, other]) {
        x.ack.put(1);
        x.err!.put(0);
        x.datMiso.put(0x5a5a5a5a);
      }
      m
        ..cyc.put(1)
        ..stb.put(1)
        ..we.put(0)
        ..datMosi.put(0)
        ..sel.put(0xf);

      void at(int addr, {required bool hit}) {
        m.adr.put(addr);
        final where = addr.toRadixString(16);
        expect(s.cyc.value.toBool(), hit, reason: 'CYC at $where');
        expect(s.stb.value.toBool(), hit, reason: 'STB at $where');
        expect(m.ack.value.toBool(), hit, reason: 'ACK at $where');
        expect(m.err!.value.toBool(), !hit, reason: 'ERR at $where');
        if (hit) expect(s.adr.value.toInt(), addr - 0x80004000);
      }

      at(0x80004000, hit: true);
      at(0x80004ffc, hit: true);
      // Same low 12 bits, other high bits.
      at(0x00004010, hit: false);
      at(0x80014010, hit: false);
      at(0x80005010, hit: false);
      at(0x80003ff0, hit: false);
      at(0x80004010, hit: true);
    });
  }
}
