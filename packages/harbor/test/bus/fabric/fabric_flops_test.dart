// Counts the flop bits of the AXI4 fabrics of a shape like River's on the
// Arty S7: a CPU, a debug master and a DMA channel on the primary fabric, the
// DMA fabric and the converge fabric in front of DRAM. The count is an upper
// bound of the ROHD flop bits. Synthesis removes the flops that drive
// nothing, so it keeps fewer bits.

import 'package:harbor/harbor.dart';
import 'package:harbor/src/bus/port/reg_fifo.dart' show HarborFifoRam;
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _addrW = 32;
const _dataW = 64;

/// A master or slave: name, ID width (null for AXI4-Lite) and outstanding.
typedef _Port = (String name, int? idWidth, int outstanding);

PairInterface _intf(int? idWidth) => idWidth == null
    ? Axi4LiteInterface(addressWidth: _addrW, dataWidth: _dataW)
    : Axi4Interface(addressWidth: _addrW, dataWidth: _dataW, idWidth: idWidth);

class _Shell extends Module {
  late final HarborAxi4Fabric fabric;

  _Shell(
    List<_Port> masters,
    List<(_Port, BusAddressRange)> slaves,
    HarborFabricPipeline pipeline, {
    bool registered = false,
  }) : super(name: 'shell') {
    PairInterface expose(int? id, String name, PairDirection drive) {
      final intf = _intf(id);
      final driven = intf.getPorts([drive]);
      for (final MapEntry(key: n, value: s) in intf.getPorts().entries) {
        if (driven.containsKey(n)) {
          s <= addInput('${name}_$n', Logic(width: s.width), width: s.width);
        } else {
          addOutput('${name}_$n', width: s.width) <= s;
        }
      }
      return intf;
    }

    fabric =
        HarborFabric.build(
              kind: HarborFabricKind.axi4,
              topology: HarborFabricTopology.shared,
              clk: addInput('clk', Logic()),
              reset: addInput('reset', Logic()),
              masters: [
                for (final (name, id, out) in masters)
                  HarborFabricMaster(
                    name: name,
                    interface: expose(id, name, PairDirection.fromProvider),
                    outstanding: out,
                    memory: id != null,
                  ),
              ],
              slaves: [
                for (final ((name, id, out), range) in slaves)
                  HarborFabricSlave(
                    name: name,
                    range: range,
                    interface: expose(id, name, PairDirection.fromConsumer),
                    outstanding: out,
                    memory: id != null,
                  ),
              ],
              pipeline: pipeline,
              registerResponses: registered,
            )
            as HarborAxi4Fabric;
    addOutput('bus_error') <= fabric.busError;
  }
}

/// Flop bits of [m] by the name of the signal each flop drives. A FIFO RAM
/// has no flops.
Map<String, int> harborFlopBits(Module m) {
  final out = <String, int>{};
  void walk(Module m) {
    if (m is HarborFifoRam) return;
    if (m.subModules.isNotEmpty) {
      m.subModules.forEach(walk);
      return;
    }
    if (m is! Sequential && m is! FlipFlop) return;
    for (final o in m.outputs.values) {
      final key = o.dstConnections.firstOrNull?.name ?? o.name;
      out[key] = (out[key] ?? 0) + o.width;
    }
  }

  walk(m);
  return out;
}

// A 5-bit register, an 8-bit flop and a FIFO RAM.
class _Unit extends Module {
  _Unit() : super(name: 'unit') {
    final clk = addInput('clk', Logic());
    final d = addInput('d', Logic(width: 8), width: 8);
    final q = Logic(name: 'q', width: 5);
    Sequential(clk, [q < d.getRange(0, 5)]);
    final f = flop(clk, d).named('f');
    final ram = HarborFifoRam(
      name: 'ram',
      clk: clk,
      wrEn: Const(1),
      wrAddr: Const(0, width: 2),
      wrData: d,
      rdAddr: Const(0, width: 2),
      depth: 4,
      zeroInit: false,
    );
    addOutput('o', width: 21) <= [q, f, ram.rdData].concat();
  }
}

final _dram = (('dram_2', 1, 2), BusAddressRange(0x80000000, 0x10000000));

List<(_Port, BusAddressRange)> _primarySlaves() => [
  (('maskrom', null, 1), BusAddressRange(0x10000, 0x800)),
  (('flash_0', null, 1), BusAddressRange(0x20000000, 0x1000000)),
  (('sram_1', 1, 2), BusAddressRange(0x8000000, 0x10000)),
  _dram,
  (('clint', null, 1), BusAddressRange(0x2000000, 0x10000)),
  (('plic', null, 1), BusAddressRange(0x4000000, 0x4000000)),
  (('uart', null, 1), BusAddressRange(0x10000000, 0x1000)),
  (('sdio', null, 1), BusAddressRange(0x10001000, 0x1000)),
];

/// The fabrics, with [debugOutstanding] for the debug master.
Map<String, (List<_Port>, List<(_Port, BusAddressRange)>)> _fabrics(
  int debugOutstanding,
) => {
  'fabric_primary': (
    [('river_core', 1, 4), ('debug_jtag', null, debugOutstanding)],
    _primarySlaves(),
  ),
  'fabric_dma': ([('dma_snoop', 1, 4)], [_dram]),
  'converge_dram_2': ([('primary', 1, 2), ('dma', 1, 2)], [_dram]),
};

Future<Map<String, int>> _totals(
  HarborFabricPipeline p, {
  int debugOutstanding = 4,
  Set<String> registered = const {},
}) async {
  final out = <String, int>{};
  for (final MapEntry(key: name, value: (ms, ss)) in _fabrics(
    debugOutstanding,
  ).entries) {
    final shell = _Shell(ms, ss, p, registered: registered.contains(name));
    await shell.build();
    out[name] = harborFlopBits(shell.fabric).values.reduce((a, b) => a + b);
    Simulator.reset();
  }
  return out;
}

// The flop bits per level. A change in the fabric must update them. With
// the same count, the compact fabric of commit 026aba2f, before the grant
// register, has 2821, 605 and 793.
const _bits = {
  HarborFabricPipeline.compact: {
    'fabric_primary': 2829,
    'fabric_dma': 609,
    'converge_dram_2': 801,
  },
  HarborFabricPipeline.balanced: {
    'fabric_primary': 4829,
    'fabric_dma': 911,
    'converge_dram_2': 1357,
  },
  HarborFabricPipeline.fast: {
    'fabric_primary': 6058,
    'fabric_dma': 1252,
    'converge_dram_2': 1726,
  },
};

void main() {
  tearDown(Simulator.reset);

  test('a flop and a register count their bits, a FIFO RAM none', () async {
    final m = _Unit();
    await m.build();
    final bits = harborFlopBits(m);
    expect(bits['q'], 5);
    expect(bits.values.reduce((a, b) => a + b), 13);
  });

  for (final p in HarborFabricPipeline.values) {
    test('${p.name}: flop bits of each fabric', () async {
      expect(await _totals(p), _bits[p]);
    });
  }

  test('balanced with registered responses in each fabric', () async {
    expect(
      await _totals(
        HarborFabricPipeline.balanced,
        registered: _fabrics(4).keys.toSet(),
      ),
      {'fabric_primary': 5965, 'fabric_dma': 1081, 'converge_dram_2': 1401},
    );
  });

  test('compact: a debug master with one request in flight', () async {
    final bits = await _totals(
      HarborFabricPipeline.compact,
      debugOutstanding: 1,
    );
    expect(bits, {
      'fabric_primary': 2539,
      'fabric_dma': _bits[HarborFabricPipeline.compact]!['fabric_dma'],
      'converge_dram_2':
          _bits[HarborFabricPipeline.compact]!['converge_dram_2'],
    });
  });
}
