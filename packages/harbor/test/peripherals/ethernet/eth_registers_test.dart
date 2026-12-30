import 'dart:async';
import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../../util/eth_mac_bench.dart';
import '../../util/reg_bus.dart';
import '../../util/register_walk.dart';
import 'eth_regs_reference.dart';

typedef R = HarborEthReg;

HarborEthernetConfig _rich() => HarborEthernetConfig(
  phy: HarborEthPhy.gmii,
  maxSpeed: HarborEthSpeed.mbps1000,
  multicastHash: true,
  promiscuous: true,
  rxChecksum: true,
  mdioC45: true,
  rxHeadPad: true,
);

final _cases = <(String, HarborEthernetConfig, EthLink, int)>[
  (
    'basic mii',
    HarborEthernetConfig.basic(phy: HarborEthPhy.mii),
    EthLink.mii100,
    32,
  ),
  ('rich gmii', _rich(), EthLink.gmii1000, 64),
];

// The live fields with the value that the map gives after reset.
Map<String, int> _liveReset(HarborRegisterMap map) => {
  for (final r in map.registers)
    for (final f in r.fields)
      if (f.source == HarborFieldSource.live && f.access.readable)
        '${r.name}.${f.name}': f.reset,
};

void main() {
  tearDown(() async => Simulator.reset());

  for (final (label, config, link, aw) in _cases) {
    test('the mac matches its map, $label, dma $aw bits', () async {
      final map = harborEthernetRegisters(
        config: config,
        dmaAddressWidth: aw,
        phyResetHold: false,
        idelayCalibrates: false,
      );
      final b = await EthMacBench.start(
        config: config,
        link: link,
        dmaAddressWidth: aw,
        loopback: false,
      );
      final walk = RegisterWalk(
        map,
        b.bus,
        clk: b.clk,
        liveReset: _liveReset(map),
        holeLimit: 64,
      );
      await b.clk.nextPosedge;
      await walk.run();
      final keys = {for (final r in map.registers) r.name, 'hole'};
      for (final (what, m) in [
        ('read', walk.readLatencies),
        ('write', walk.writeLatencies),
      ]) {
        expect(m.keys.toSet(), keys, reason: '$what keys');
        m.forEach((k, v) => expect(v, {3}, reason: '$what latency of $k'));
      }
      for (final (what, m) in [
        ('read', walk.readErrors),
        ('write', walk.writeErrors),
      ]) {
        m.forEach((k, v) => expect(v, {false}, reason: '$what err of $k'));
      }
      await b.finish();
    });
  }

  for (final (label, config, aw) in [
    ('basic mii', HarborEthernetConfig.basic(phy: HarborEthPhy.mii), 32),
    ('rich gmii', _rich(), 40),
    ('full rgmii', HarborEthernetConfig.full(phy: HarborEthPhy.rgmii), 24),
  ]) {
    test('the new decode equals the old one on each edge, $label, '
        'dma $aw bits', () async {
      final map = harborEthernetRegisters(
        config: config,
        dmaAddressWidth: aw,
        phyResetHold: false,
        idelayCalibrates: false,
      );
      final lanes = _ringLanes(map);
      final offsets = [for (var o = 0; o <= R.rxPause + 4; o += 4) o];
      final b = await _PairBench.start(config, aw, aw);
      final rng = Random(aw + 1);
      for (var i = 0; i < 1500; i++) {
        final addr = rng.nextInt(8) == 0
            ? rng.nextInt(0x400) * 4
            : offsets[rng.nextInt(offsets.length)];
        var sel = rng.nextBool() ? 0xF : rng.nextInt(16);
        final write = rng.nextBool();
        // The old decode resets a ring on a write that selects no field
        // byte. The direct test below covers that case.
        final m = lanes[addr];
        if (write && m != null && sel & m == 0) sel |= m & -m;
        final data = rng.nextInt(1 << 32);
        if (write) {
          await b.write(addr, data, sel: sel);
        } else {
          await b.read(addr, sel: sel);
        }
        if (rng.nextInt(4) == 0) await b.cycles(rng.nextInt(4));
      }
      expect(b.mismatches.take(20), isEmpty);
      await Simulator.endSimulation();
    });
  }

  test('a ring write that selects no field byte leaves the ring', () async {
    final config = HarborEthernetConfig.basic(phy: HarborEthPhy.mii);
    final b = await _PairBench.start(config, 24, 7);
    // Hold the inputs still, so only the bus moves the outputs.
    b.stir = false;
    final resets = {'o': 0, 'n': 0};
    b.clk.posedge.listen((_) {
      for (final k in resets.keys) {
        if (b.dut.output('${k}_tx_ring_reset').value.toInt() == 1) {
          resets[k] = resets[k]! + 1;
        }
      }
    });
    await b.write(R.txRingSize, 4);
    await b.write(R.txTail, 5);
    await b.cycles(4);
    final before = Map.of(resets);
    // TX_RING_SIZE has its field in byte 0, TX_RING_LO has no field bit in
    // byte 3 with a 24-bit DMA address.
    await b.write(R.txRingSize, 0x0F00, sel: 0x2);
    await b.write(R.txRingLo, 0xFFFFFFFF, sel: 0x8);
    await b.write(R.txRingLo, 0xFFFFFFFF, sel: 0);
    await b.cycles(4);
    expect(resets['o']! - before['o']!, 3, reason: 'old pulses');
    expect(resets['n']! - before['n']!, 0, reason: 'new pulses');
    expect(await b.read(R.txTail), 5, reason: 'TX_TAIL keeps its value');
    expect(await b.read(R.txRingSize), 4);
    await Simulator.endSimulation();
  });
}

// The inputs of the register file besides the bus, with their widths.
Map<String, int> _inputs(HarborEthernetConfig config) => {
  'tx_head': HarborEthDmaTx.indexWidth,
  'rx_head': HarborEthDmaTx.indexWidth,
  'tx_busy': 1,
  'rx_busy': 1,
  'bus_idle': 1,
  'tx_ring_err': 1,
  'rx_ring_err': 1,
  'tx_done': 1,
  'tx_err': 1,
  'rx_done': 1,
  'rx_err': 1,
  'rx_missed': 1,
  'tx_clk_lost': 1,
  'rx_clk_lost': 1,
  'rx_overflow': 1,
  'bus_bad_id': 1,
  'bus_w_last': 1,
  'ev_tx_frame': 1,
  'ev_rx_frame': 1,
  'ev_rx_fcs': 1,
  'ev_rx_runt': 1,
  'ev_rx_oversize': 1,
  'mdio_busy': 1,
  'mdio_rdone': 1,
  'mdio_rdata': 16,
  'tx_path_busy': 1,
  'rx_path_busy': 1,
  'phy_hold': 1,
  if (config.phy == HarborEthPhy.gmii) ...{
    'tx_speed_ack': 2,
    'tx_stall': 1,
    'idelay_rdy': 1,
  },
};

const _events = {
  'tx_done',
  'tx_err',
  'rx_done',
  'rx_err',
  'rx_missed',
  'rx_overflow',
  'ev_tx_frame',
  'ev_rx_frame',
  'ev_rx_fcs',
  'ev_rx_runt',
  'ev_rx_oversize',
  'mdio_rdone',
};

/// The register file before its decode came from the map and the one after
/// it, on one bus and one set of inputs. The bus gets the ack and read data
/// of the new one. Output `o_<name>` is the old one, `n_<name>` the new one.
class _Pair extends BridgeModule {
  final List<String> compared = [];

  _Pair(HarborEthernetConfig config, int aw) : super('EthRegsPair') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final clk = input('clk');
    final reset = input('reset');
    final bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: HarborFabricKind.wishbone,
      addressWidth: 12,
      dataWidth: 32,
      clk: clk,
      reset: reset,
    );
    final ins = <String, Logic>{};
    for (final MapEntry(key: n, value: w) in _inputs(config).entries) {
      createPort('in_$n', PortDirection.input, width: w);
      ins[n] = input('in_$n');
    }
    final gmii = config.phy == HarborEthPhy.gmii;
    final old = EthRegsReference(
      clk,
      reset,
      config: config,
      dmaAddressWidth: aw,
      stb: bus.stb,
      addr: bus.windowAddr(0x1000),
      we: bus.we,
      wdata: bus.dataIn,
      sel: bus.sel,
      txHead: ins['tx_head']!,
      rxHead: ins['rx_head']!,
      txBusy: ins['tx_busy']!,
      rxBusy: ins['rx_busy']!,
      busIdle: ins['bus_idle']!,
      txRingErr: ins['tx_ring_err']!,
      rxRingErr: ins['rx_ring_err']!,
      txDone: ins['tx_done']!,
      txErr: ins['tx_err']!,
      rxDone: ins['rx_done']!,
      rxErr: ins['rx_err']!,
      rxMissed: ins['rx_missed']!,
      txClkLost: ins['tx_clk_lost']!,
      rxClkLost: ins['rx_clk_lost']!,
      rxOverflow: ins['rx_overflow']!,
      busBadId: ins['bus_bad_id']!,
      busWLast: ins['bus_w_last']!,
      evTxFrame: ins['ev_tx_frame']!,
      evRxFrame: ins['ev_rx_frame']!,
      evRxFcs: ins['ev_rx_fcs']!,
      evRxRunt: ins['ev_rx_runt']!,
      evRxOversize: ins['ev_rx_oversize']!,
      mdioBusy: ins['mdio_busy']!,
      mdioRdone: ins['mdio_rdone']!,
      mdioRdata: ins['mdio_rdata']!,
      txPathBusy: ins['tx_path_busy']!,
      rxPathBusy: ins['rx_path_busy']!,
      phyHold: ins['phy_hold']!,
      txSpeedAck: gmii ? ins['tx_speed_ack'] : null,
      txStall: gmii ? ins['tx_stall'] : null,
      idelayRdy: gmii ? ins['idelay_rdy'] : null,
    );
    final now = HarborEthRegs(
      clk,
      reset,
      config: config,
      dmaAddressWidth: aw,
      bus: bus,
      txHead: ins['tx_head']!,
      rxHead: ins['rx_head']!,
      txBusy: ins['tx_busy']!,
      rxBusy: ins['rx_busy']!,
      busIdle: ins['bus_idle']!,
      txRingErr: ins['tx_ring_err']!,
      rxRingErr: ins['rx_ring_err']!,
      txDone: ins['tx_done']!,
      txErr: ins['tx_err']!,
      rxDone: ins['rx_done']!,
      rxErr: ins['rx_err']!,
      rxMissed: ins['rx_missed']!,
      txClkLost: ins['tx_clk_lost']!,
      rxClkLost: ins['rx_clk_lost']!,
      rxOverflow: ins['rx_overflow']!,
      busBadId: ins['bus_bad_id']!,
      busWLast: ins['bus_w_last']!,
      evTxFrame: ins['ev_tx_frame']!,
      evRxFrame: ins['ev_rx_frame']!,
      evRxFcs: ins['ev_rx_fcs']!,
      evRxRunt: ins['ev_rx_runt']!,
      evRxOversize: ins['ev_rx_oversize']!,
      mdioBusy: ins['mdio_busy']!,
      mdioRdone: ins['mdio_rdone']!,
      mdioRdata: ins['mdio_rdata']!,
      txPathBusy: ins['tx_path_busy']!,
      rxPathBusy: ins['rx_path_busy']!,
      phyHold: ins['phy_hold']!,
      txSpeedAck: gmii ? ins['tx_speed_ack'] : null,
      txStall: gmii ? ins['tx_stall'] : null,
      idelayRdy: gmii ? ins['idelay_rdy'] : null,
      phyResetHold: false,
      idelayCalibrates: false,
    );
    bus.ack <= now.ack;
    bus.dataOut <= now.rdata;
    for (final MapEntry(key: n, value: o) in old.outputs.entries) {
      addOutput('o_$n', width: o.width) <= o;
      addOutput('n_$n', width: o.width) <= now.output(n);
      compared.add(n);
    }
  }
}

// The bytes of the field bits of each ring LO, HI and SIZE register. A
// write that selects none of them resets the ring in the old decode only.
Map<int, int> _ringLanes(HarborRegisterMap map) => {
  for (final r in map.registers)
    if (RegExp(r'_RING_(LO|HI|SIZE)$').hasMatch(r.name))
      r.offset: [
        for (final f in r.fields)
          for (var k = f.bit ~/ 8; k <= f.msb ~/ 8; k++) 1 << k,
      ].fold(0, (a, b) => a | b),
};

class _PairBench {
  final _Pair dut;
  final Logic clk;
  final RegBus bus;
  final Random rng;
  final Map<String, Logic> ins;
  final List<String> mismatches = [];
  bool reading = false;
  bool stir = true;
  int cycle = 0;

  _PairBench(this.dut, this.clk, this.bus, this.rng, this.ins);

  int _out(String n) {
    final v = dut.output(n).value;
    return v.isValid ? v.toInt() : -1;
  }

  void _compare() {
    for (final n in dut.compared) {
      if (n == 'rdata') continue;
      final a = _out('o_$n');
      final b = _out('n_$n');
      if (a != b) mismatches.add('cycle $cycle $n old $a new $b');
    }
    if (reading && _out('n_ack') == 1) {
      final a = _out('o_rdata');
      final b = _out('n_rdata');
      if (a != b) mismatches.add('cycle $cycle rdata old $a new $b');
    }
  }

  void _stir() {
    for (final MapEntry(key: n, value: l) in ins.entries) {
      final cur = l.value.isValid ? l.value.toInt() : 0;
      final int v;
      if (_events.contains(n)) {
        v = rng.nextInt(20) == 0 ? 1 : 0;
      } else if (l.width == 1) {
        v = rng.nextInt(20) == 0 ? 1 - cur : cur;
      } else if (n == 'mdio_rdata') {
        v = rng.nextInt(1 << 16);
      } else {
        v = rng.nextInt(20) == 0 ? rng.nextInt(1 << l.width) : cur;
      }
      l.inject(v);
    }
  }

  static Future<_PairBench> start(
    HarborEthernetConfig config,
    int aw,
    int seed,
  ) async {
    final dut = _Pair(config, aw);
    final clk = SimpleClockGenerator(10).clk;
    final reset = Logic(name: 'reset');
    dut.input('clk').srcConnection! <= clk;
    dut.input('reset').srcConnection! <= reset;
    final ins = <String, Logic>{};
    for (final MapEntry(key: n, value: w) in _inputs(config).entries) {
      final l = Logic(name: 'drv_$n', width: w);
      dut.input('in_$n').srcConnection! <= l;
      ins[n] = l;
    }
    final bus = RegBus.attach(dut, clk);
    await dut.build();
    final b = _PairBench(dut, clk, bus, Random(seed), ins);
    for (final l in ins.values) {
      l.inject(0);
    }
    ins['bus_idle']!.inject(1);
    bus.idle();
    reset.inject(1);
    Simulator.setMaxSimTime(1 << 40);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    await clk.nextPosedge;
    reset.inject(0);
    await clk.nextPosedge;
    clk.negedge.listen((_) {
      b.cycle++;
      b._compare();
      if (b.stir) b._stir();
    });
    return b;
  }

  Future<void> write(int addr, int data, {int sel = 0xF}) =>
      bus.write(addr, data, sel: sel);

  Future<int> read(int addr, {int sel = 0xF}) async {
    reading = true;
    final v = await bus.read(addr, sel: sel);
    reading = false;
    return v;
  }

  Future<void> cycles(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }
}
