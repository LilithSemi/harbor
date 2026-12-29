import 'dart:async';
import 'dart:math';

import 'package:harbor/src/peripherals/ethernet/eth_byte_stream.dart';
import 'package:harbor/src/peripherals/ethernet/eth_config.dart';
import 'package:harbor/src/peripherals/ethernet/eth_mac_rx.dart';
import 'package:harbor/src/peripherals/ethernet/eth_mac_tx.dart';
import 'package:harbor/src/peripherals/ethernet/eth_phy_gmii.dart';
import 'package:harbor/src/soc/idelay_ctrl.dart';
import 'package:harbor/src/soc/target.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/eth_frames.dart';
import '../../util/eth_phy_model.dart';

const _kintex = HarborFpgaTarget.kintex7(
  device: 'xc7k325t',
  package: 'ffg900',
  speedGrade: '2',
);

class _Top extends Module {
  _Top(
    EthGmiiModel m,
    HarborDeviceTarget target, {
    required Logic reset,
    required Logic speed,
    required Logic clk125,
    required Logic clk200,
    required Logic rxEn,
    required Logic inValid,
    required Logic inData,
    required Logic inLast,
    required Logic inErr,
  }) {
    final config = HarborEthernetConfig(
      phy: HarborEthPhy.gmii,
      maxSpeed: HarborEthSpeed.mbps1000,
    );
    reset = addInput('reset', reset);
    final stream = HarborEthByteStream();
    final phy = HarborEthPhyGmii(
      stream,
      config: config,
      target: target,
      reset: reset,
      speed: addInput('speed', speed, width: 2),
      clk125: addInput('clk125', clk125),
      gmiiTxClk: addInput('gmii_tx_clk', m.txClk),
      gmiiRxClk: addInput('gmii_rx_clk', m.rxClk),
      gmiiRxd: addInput('gmii_rxd', m.rxd, width: 8),
      gmiiRxDv: addInput('gmii_rx_dv', m.rxDv),
      gmiiRxEr: addInput('gmii_rx_er', m.rxEr),
      gmiiCrs: addInput('gmii_crs', m.crs),
      gmiiCol: addInput('gmii_col', m.col),
      clk200: addInput('clk200', clk200),
    );
    final tx = HarborEthMacTx(
      stream.txClk,
      stream.txReset,
      config: config,
      txStrobe: stream.txStrobe,
      inValid: addInput('in_valid', inValid),
      inData: addInput('in_data', inData, width: 8),
      inLast: addInput('in_last', inLast),
      inErr: addInput('in_err', inErr),
    );
    stream.txData <= tx.txData;
    stream.txEn <= tx.txEn;
    stream.txEr <= tx.txEr;
    final rx = HarborEthMacRx(
      stream.rxClk,
      stream.rxReset,
      config: config,
      rxStrobe: stream.rxStrobe,
      rxData: stream.rxData,
      rxDv: stream.rxDv,
      rxEr: stream.rxEr,
      rxEn: addInput('rx_en', rxEn),
      macAddr: Const(0x554433221102, width: 48),
    );
    addOutput('in_ready') <= tx.inReady;
    addOutput('out_valid') <= rx.outValid;
    addOutput('out_data', width: 8) <= rx.outData;
    addOutput('out_last') <= rx.outLast;
    addOutput('out_status', width: 8) <= rx.outStatus;
    addOutput('tx_clk') <= stream.txClk;
    addOutput('tx_sel') <= phy.txSel;
    addOutput('tx_speed', width: 2) <= phy.txSpeed;
    addOutput('tx_stall') <= phy.txStall;
    addOutput('gmii_gtx_clk') <= phy.gtxClk;
    addOutput('gmii_txd', width: 8) <= phy.txd;
    addOutput('gmii_tx_en') <= phy.txEn;
    addOutput('gmii_tx_er') <= phy.txEr;
  }
}

class _Bench {
  final EthGmiiModel model;
  final EthCoreProbe probe;
  final _Top top;
  final Logic clk125;
  final Logic speed;
  final Logic inErr;

  _Bench(this.model, this.probe, this.top, this.clk125, this.speed, this.inErr);

  Logic get txClk => top.output('tx_clk');

  static Future<_Bench> start({
    int mbps = 1000,
    HarborDeviceTarget target = _kintex,
    int? txClkStop,
  }) async {
    final model = EthGmiiModel(mbps: mbps, txClkStopLevel: txClkStop);
    final clk125 = SimpleClockGenerator(8).clk;
    final reset = Logic();
    final speed = Logic(width: 2);
    final rxEn = Logic();
    final inValid = Logic();
    final inData = Logic(width: 8);
    final inLast = Logic();
    final inErr = Logic();
    final top = _Top(
      model,
      target,
      reset: reset,
      speed: speed,
      clk125: clk125,
      clk200: SimpleClockGenerator(4).clk,
      rxEn: rxEn,
      inValid: inValid,
      inData: inData,
      inLast: inLast,
      inErr: inErr,
    );
    await top.build();
    model.attach(
      top.output('gmii_gtx_clk'),
      top.output('gmii_txd'),
      top.output('gmii_tx_en'),
      top.output('gmii_tx_er'),
    );
    final probe = EthCoreProbe(
      inValid: inValid,
      inData: inData,
      inLast: inLast,
      inErr: inErr,
      inReady: top.output('in_ready'),
      outValid: top.output('out_valid'),
      outData: top.output('out_data'),
      outLast: top.output('out_last'),
      outStatus: top.output('out_status'),
    );
    reset.inject(1);
    speed.inject(_speedCode(mbps));
    rxEn.inject(1);
    Simulator.setMaxSimTime(200000000);
    unawaited(Simulator.run());
    model.start();
    // The 10 Mbps clocks are slow. Each domain needs edges in reset.
    await ethSimDelay(2000);
    reset.inject(0);
    for (var i = 0; i < 8; i++) {
      await model.rxClk.nextPosedge;
    }
    // The TX side takes the speed after the reset.
    await ethSimDelay(4000);
    probe.collect(model.rxClk);
    return _Bench(model, probe, top, clk125, speed, inErr);
  }

  Future<void> finish() async {
    model.stop();
    probe.stop();
    await Simulator.endSimulation();
  }

  /// Gives [frames] to the TX core and waits for them on the RX side.
  Future<void> loop(List<List<int>> frames) async {
    final want = probe.rxFrames.length + frames.length;
    probe.feed(txClk, frames);
    await probe.waitFor(
      txClk,
      () => probe.rxFrames.length == want,
      frames.length * 160 * _nibbleClocks(model.mbps) + 4000,
    );
  }

  /// Writes the speed between clock edges. A change on an edge is a race in
  /// the simulator, which makes the flops X.
  Future<void> setSpeed(int mbps) async {
    await ethSimDelay((5 - Simulator.time % 4) % 4);
    speed.inject(_speedCode(mbps));
  }

  /// Changes the speed while the link is idle.
  Future<void> switchTo(int mbps) async {
    await setSpeed(mbps);
    model.mbps = mbps;
    await ethSimDelay(20 * model.period + 2000);
  }
}

int _speedCode(int mbps) => switch (mbps) {
  1000 => 2,
  100 => 1,
  _ => 0,
};

/// clk125 cycles for each byte. The MAC TX runs on clk125 at all speeds.
int _nibbleClocks(int mbps) => 1000 ~/ mbps;

List<int> _frame(Random rand, int len) => [
  ...List.filled(6, 0xFF),
  0x02,
  0x00,
  0x00,
  0x00,
  0x00,
  0x01,
  for (var i = 12; i < len; i++) rand.nextInt(256),
];

const _bcastEr = HarborEthMacRx.statusBcast | HarborEthMacRx.statusRxEr;

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  for (final mbps in [1000, 100, 10]) {
    group('HarborEthPhyGmii $mbps Mbps', () {
      test('transmit frames have the preamble, the SFD and the FCS', () async {
        final b = await _Bench.start(mbps: mbps);
        final rand = Random(1);
        final frames = [_frame(rand, 60), _frame(rand, 77)];
        b.probe.feed(b.txClk, frames);
        await b.probe.waitFor(
          b.txClk,
          () => b.model.txFrames.length == frames.length,
          300 * _nibbleClocks(mbps) + 2000,
        );
        await b.finish();
        expect(b.model.txFrames, hasLength(frames.length));
        for (var i = 0; i < frames.length; i++) {
          final f = b.model.txFrames[i];
          expect(f.bytes, equals(ethWireFrame(frames[i])), reason: 'frame $i');
          expect(f.bytes.sublist(0, 8), [...List.filled(7, 0x55), 0xD5]);
          expect(f.malformed, isFalse);
          expect(f.er, isFalse);
        }
      });

      test('receive frames reach the core', () async {
        final b = await _Bench.start(mbps: mbps);
        final rand = Random(2);
        final frames = [_frame(rand, 60), _frame(rand, 90)];
        for (var i = 0; i < frames.length; i++) {
          await b.model.sendFrame(ethWireFrame(frames[i]), idleClocks: 1 + i);
        }
        await b.finish();
        expect(b.probe.rxFrames, equals(frames));
        expect(b.probe.rxStatus, everyElement(HarborEthMacRx.statusBcast));
      });

      test('loopback returns the frames', () async {
        final b = await _Bench.start(mbps: mbps);
        b.model.loopback = true;
        final rand = Random(3);
        final frames = [_frame(rand, 60), _frame(rand, 100)];
        await b.loop(frames);
        await b.finish();
        expect(b.probe.rxFrames, equals(frames));
        expect(b.probe.rxStatus, everyElement(HarborEthMacRx.statusBcast));
      });

      test('rx_er in a frame reaches the status', () async {
        final b = await _Bench.start(mbps: mbps);
        final frame = _frame(Random(5), 70);
        await b.model.sendFrame(ethWireFrame(frame), erAtByte: 30);
        await b.finish();
        expect(b.probe.rxFrames, equals([frame]));
        expect(b.probe.rxStatus, [_bcastEr]);
      });

      if (mbps == 10) return;

      test('tx_er marks the last byte and the FCS is inverted', () async {
        final b = await _Bench.start(mbps: mbps);
        final frame = _frame(Random(4), 60);
        b.inErr.inject(1);
        b.probe.feed(b.txClk, [frame]);
        await b.probe.waitFor(
          b.txClk,
          () => b.model.txFrames.isNotEmpty,
          200 * _nibbleClocks(mbps) + 2000,
        );
        await b.finish();
        final f = b.model.txFrames.single;
        final wire = ethWireFrame(frame);
        expect(f.malformed, isFalse);
        expect(f.er, isTrue);
        expect(f.erBytes, [wire.length - 1]);
        expect(
          f.bytes.sublist(0, wire.length - 4),
          wire.sublist(0, wire.length - 4),
        );
        expect(f.bytes.sublist(wire.length - 4), [
          for (final x in ethFcsBytes(frame)) x ^ 0xFF,
        ]);
      });
    });
  }

  group('HarborEthPhyGmii 100 Mbps nibbles', () {
    test('preamble short by 1 or 2 nibbles', () async {
      final b = await _Bench.start(mbps: 100);
      final frames = [_frame(Random(7), 64), _frame(Random(8), 64)];
      await b.model.sendFrame(ethWireFrame(frames[0]), skipNibbles: 1);
      await b.model.sendFrame(ethWireFrame(frames[1]), skipNibbles: 2);
      await b.finish();
      expect(b.probe.rxFrames, equals(frames));
    });

    test('a half byte at the end sets rx_er', () async {
      final b = await _Bench.start(mbps: 100);
      final frames = [_frame(Random(9), 60), _frame(Random(10), 60)];
      await b.model.sendFrame(ethWireFrame(frames[0]), dribble: true);
      await b.model.sendFrame(ethWireFrame(frames[1]));
      await b.finish();
      expect(b.probe.rxFrames, equals(frames));
      expect(b.probe.rxStatus, [_bcastEr, HarborEthMacRx.statusBcast]);
    });

    test('TXD[7:4] stays 0 and gtx_clk stays low', () async {
      final b = await _Bench.start(mbps: 100);
      var high = 0;
      var gtxEdges = 0;
      b.model.txd.changed.listen((e) {
        if (e.newValue.isValid && e.newValue.toInt() > 0xF) high++;
      });
      b.model.gtxClk.posedge.listen((_) => gtxEdges++);
      b.probe.feed(b.txClk, [_frame(Random(11), 64)]);
      await b.probe.waitFor(b.txClk, () => b.model.txFrames.isNotEmpty, 2000);
      await b.finish();
      expect(b.model.txFrames, hasLength(1));
      expect(high, 0);
      expect(gtxEdges, 0);
    });
  });

  test('sim target loopback at 1000 and 100 Mbps', () async {
    for (final mbps in [1000, 100]) {
      final b = await _Bench.start(mbps: mbps, target: const HarborSimTarget());
      b.model.loopback = true;
      final frames = [_frame(Random(12), 64)];
      await b.loop(frames);
      await b.finish();
      expect(b.probe.rxFrames, equals(frames), reason: '$mbps Mbps');
      await Simulator.reset();
    }
  });

  test('gtx_clk is the inverse of the TX clock at 1000 Mbps', () async {
    final b = await _Bench.start();
    final seen = <(int, int)>[];
    void at(int t) => Simulator.registerAction(
      Simulator.time + t,
      () => seen.add((b.model.gtxClk.value.toInt(), b.clk125.value.toInt())),
    );
    b.txClk.posedge.listen((_) {
      at(1);
      at(5);
    });
    await ethSimDelay(400);
    await b.finish();
    expect(seen, hasLength(greaterThan(40)));
    expect(seen.toSet(), {(0, 1), (1, 0)});
  });

  test('a live speed switch keeps frames before and after it', () async {
    final b = await _Bench.start();
    b.model.loopback = true;
    final rand = Random(13);
    final frames = <List<int>>[];
    final sel = <int>[];
    final used = <int>[];
    for (final mbps in [1000, 100, 10, 100, 1000]) {
      await b.switchTo(mbps);
      sel.add(b.top.output('tx_sel').value.toInt());
      used.add(b.top.output('tx_speed').value.toInt());
      final f = [_frame(rand, 64)];
      frames.addAll(f);
      await b.loop(f);
      expect(b.probe.rxFrames, equals(frames), reason: 'after $mbps Mbps');
    }
    await b.finish();
    expect(b.model.txFrames.map((f) => f.bytes), [
      for (final f in frames) ethWireFrame(f),
    ]);
    expect(sel, [1, 0, 0, 0, 1]);
    expect(used, [2, 1, 0, 1, 2]);
  });

  for (final level in [0, 1]) {
    test('1000 Mbps works with tx_clk stopped at $level', () async {
      final b = await _Bench.start(txClkStop: level);
      b.model.loopback = true;
      final rand = Random(20 + level);
      final frames = <List<int>>[];
      final used = <int>[];
      var edges = 0;
      for (final mbps in [1000, 100, 1000]) {
        await b.switchTo(mbps);
        used.add(b.top.output('tx_speed').value.toInt());
        final sub = b.model.txClk.posedge.listen((_) => edges++);
        final f = [_frame(rand, 64), _frame(rand, 90)];
        frames.addAll(f);
        await b.loop(f);
        await sub.cancel();
        if (mbps == 1000) expect(edges, 0, reason: 'tx_clk runs');
        edges = 0;
        expect(b.probe.rxFrames, equals(frames), reason: 'after $mbps Mbps');
      }
      await b.finish();
      expect(b.model.txFrames.map((f) => f.bytes), [
        for (final f in frames) ethWireFrame(f),
      ]);
      expect(used, [2, 1, 2]);
    });
  }

  test('tx_clk stopped at 100 Mbps while idle, a change to 1000 Mbps '
      'goes through the stall escape', () async {
    final b = await _Bench.start(mbps: 100);
    b.model.loopback = true;
    final rand = Random(40);
    final first = [_frame(rand, 64)];
    await b.loop(first);
    expect(b.top.output('tx_stall').value.toInt(), 0);
    b.model.txClkStopSlow = true;
    await ethSimDelay(6000);
    expect(b.top.output('tx_stall').value.toInt(), 1, reason: 'stalled');
    expect(b.top.output('tx_speed').value.toInt(), 1);
    await b.setSpeed(1000);
    b.model.mbps = 1000;
    await ethSimDelay(4000);
    expect(b.top.output('tx_speed').value.toInt(), 2);
    expect(b.top.output('tx_stall').value.toInt(), 0);
    final after = [_frame(rand, 64), _frame(rand, 90)];
    await b.loop(after);
    await b.finish();
    expect(b.model.txFrames.map((f) => f.bytes), [
      for (final f in [...first, ...after]) ethWireFrame(f),
    ]);
    expect(b.probe.rxFrames, equals([...first, ...after]));
  });

  for (final (from, to) in [(1000, 100), (100, 1000)]) {
    test('a speed write in a frame at $from Mbps breaks one frame at most, '
        'then the link recovers at $to Mbps', () async {
      final b = await _Bench.start(mbps: from);
      b.model.loopback = true;
      final rand = Random(30 + from);
      // 600 bytes take 4.8 us at 1000 Mbps and 48 us at 100 Mbps.
      b.probe.feed(b.txClk, [_frame(rand, 600)]);
      await ethSimDelay(from == 1000 ? 2000 : 20000);
      expect(b.model.txFrames, isEmpty);
      await b.setSpeed(to);
      b.model.mbps = to;
      await ethSimDelay(from == 1000 ? 10000 : 60000);
      expect(b.top.output('tx_speed').value.toInt(), _speedCode(to));
      final txBefore = b.model.txFrames.length;
      final rxBefore = b.probe.rxFrames.length;
      final after = [_frame(rand, 64), _frame(rand, 80)];
      await b.loop(after);
      await b.finish();
      expect(txBefore, lessThanOrEqualTo(1));
      expect(b.model.txFrames.sublist(txBefore).map((f) => f.bytes), [
        for (final f in after) ethWireFrame(f),
      ]);
      expect(b.probe.rxFrames.sublist(rxBefore), equals(after));
    });
  }

  group('HarborEthPhyGmii build', () {
    HarborEthPhyGmii make(
      HarborDeviceTarget target, {
      int taps = HarborEthernetConfig.gmiiRxDelayTapsDefault,
      bool idelayCtrl = true,
    }) => HarborEthPhyGmii(
      HarborEthByteStream(),
      config: HarborEthernetConfig(
        phy: HarborEthPhy.gmii,
        maxSpeed: HarborEthSpeed.mbps1000,
        gmiiRxDelayTaps: taps,
      ),
      target: target,
      reset: Logic(),
      speed: Logic(width: 2),
      clk125: Logic(),
      gmiiTxClk: Logic(),
      gmiiRxClk: Logic(),
      gmiiRxd: Logic(width: 8),
      gmiiRxDv: Logic(),
      gmiiRxEr: Logic(),
      gmiiCrs: Logic(),
      gmiiCol: Logic(),
      clk200: Logic(),
      idelayCtrlRdy: idelayCtrl ? null : Logic(),
      idelayCtrl: idelayCtrl,
    );

    test('XDC lines', () {
      final xdc = make(_kintex)
          .constraints(topPort: (n) => 'eth0_$n', instance: 'eth0')
          .expand((c) => c.toXdc())
          .toList();
      expect(xdc, [
        'create_clock -name eth0_gmii_rx_clk -period 8.000 '
            '[get_ports eth0_gmii_rx_clk]',
        'create_generated_clock -name eth0_gmii_rx_clk_bufr '
            '-source [get_ports eth0_gmii_rx_clk] -divide_by 1 '
            '[get_pins -hierarchical -filter {NAME =~ *eth0/*/rx_bufr/O}]',
        'create_clock -name eth0_gmii_tx_clk -period 40.000 '
            '[get_ports eth0_gmii_tx_clk]',
        'create_generated_clock -name eth0_gmii_gtx_clk '
            '-source [get_pins -hierarchical -filter '
            '{NAME =~ *eth0/*/gtx_clk_oddr/C}] -multiply_by 1 -invert '
            '[get_ports eth0_gmii_gtx_clk]',
        'set_input_delay -clock eth0_gmii_rx_clk -max 5.500 '
            '[get_ports {eth0_gmii_rxd[*] eth0_gmii_rx_dv eth0_gmii_rx_er}]',
        'set_input_delay -clock eth0_gmii_rx_clk -min 0.500 '
            '[get_ports {eth0_gmii_rxd[*] eth0_gmii_rx_dv eth0_gmii_rx_er}]',
        'set_false_path -setup -rise_from [get_clocks eth0_gmii_rx_clk] '
            '-fall_to [get_clocks eth0_gmii_rx_clk]',
        'set_false_path -hold -fall_from [get_clocks eth0_gmii_rx_clk] '
            '-rise_to [get_clocks eth0_gmii_rx_clk]',
        'set_output_delay -clock eth0_gmii_gtx_clk -max 2.000 '
            '[get_ports {eth0_gmii_txd[*] eth0_gmii_tx_en eth0_gmii_tx_er}]',
        'set_output_delay -clock eth0_gmii_gtx_clk -min 0.000 '
            '[get_ports {eth0_gmii_txd[*] eth0_gmii_tx_en eth0_gmii_tx_er}]',
        'set_false_path -hold -fall_from [get_pins -hierarchical -filter '
            '{NAME =~ *eth0/*/txd_oddr_*/C || NAME =~ *eth0/*/tx_en_oddr/C '
            '|| NAME =~ *eth0/*/tx_er_oddr/C}] -to '
            '[get_ports {eth0_gmii_txd[*] eth0_gmii_tx_en eth0_gmii_tx_er}]',
        'create_waiver -type CDC -id {CDC-13} -user harbor -description '
            '{The nibble register and the output register run at the same '
            'rate from one source clock, and the path is bound.} '
            '-from [get_pins -hierarchical -filter {NAME =~ '
            '*eth0/*/txs_d*/C || NAME =~ *eth0/*/txs_en*/C || NAME =~ '
            '*eth0/*/txs_er*/C}] -to [get_pins -hierarchical -filter '
            '{NAME =~ *eth0/*/txd_oddr_*/D1 || NAME =~ '
            '*eth0/*/txd_oddr_*/D2 || NAME =~ *eth0/*/tx_en_oddr*/D1 || '
            'NAME =~ *eth0/*/tx_en_oddr*/D2 || NAME =~ '
            '*eth0/*/tx_er_oddr*/D1 || NAME =~ *eth0/*/tx_er_oddr*/D2}]',
        'create_waiver -type CDC -id {CDC-1} -user harbor -description '
            '{The FIFO entry is read after its write pointer crossed, and '
            'the path is bound.} -from [get_pins -hierarchical -filter '
            '{NAME =~ *eth0/*/tx_slow_fifo/mem_*/C}] -to [get_pins '
            '-hierarchical -filter {NAME =~ *eth0/*/txs_d*/D || NAME =~ '
            '*eth0/*/txs_en*/D || NAME =~ *eth0/*/txs_er*/D}]',
      ]);
      final sim = make(const HarborSimTarget()).constraints();
      expect(sim.map((c) => c.clock), isNot(contains(endsWith('_bufr'))));
    });

    test('Xilinx SystemVerilog has I/O registers on every pin', () async {
      final phy = make(_kintex);
      await phy.build();
      final sv = phy.dumpSystemVerilog();
      int count(String cell) =>
          RegExp('^\\s*$cell\\s', multiLine: true).allMatches(sv).length;
      expect(count('BUFGCTRL'), 0);
      expect(count('BUFG'), 1);
      expect(count('BUFR'), 1);
      expect(count('BUFIO'), 1);
      expect(count('IDELAYCTRL'), 1);
      // 8 RXD, RX_DV and RX_ER.
      expect(count('IDELAYE2'), 10);
      // 8 TXD, TX_EN, TX_ER and GTX_CLK.
      expect(count('ODDR'), 11);
      expect(count('IDDR'), 10);
      for (final m in RegExp(r'IDDR\s[^;]*;').allMatches(sv)) {
        expect(m.group(0), contains('.C(rx_io_clk)'));
      }
      for (final m in RegExp(r'ODDR\s[^;]*;').allMatches(sv)) {
        expect(m.group(0), contains('.C(clk125)'));
      }
      for (final m in RegExp(r'IDELAYE2\s[^;]*;').allMatches(sv)) {
        expect(m.group(0), contains('.IDELAY_VALUE(25)'));
      }
      expect(
        RegExp(r'BUFIO\s[^;]*;').firstMatch(sv)!.group(0),
        contains('.I(gmii_rx_clk)'),
      );
      expect(
        RegExp(r'BUFR\s[^;]*;').firstMatch(sv)!.group(0),
        contains('.I(gmii_rx_clk)'),
      );
      expect(
        RegExp(r'BUFG\s[^;]*;').firstMatch(sv)!.group(0),
        contains('.I(gmii_tx_clk)'),
      );
      expect(sv, contains('HarborCdcFifo_10w8d'));
      expect(sv, isNot(contains('_sim_')));
      expect(phy.definitionName, 'HarborEthPhyGmii_xilinx_d25_c');
    });

    test('0 taps builds no delay line and no clk200 port', () async {
      final phy = make(_kintex, taps: 0);
      await phy.build();
      final sv = phy.dumpSystemVerilog();
      expect(sv, isNot(contains('IDELAYE2')));
      expect(sv, isNot(contains('IDELAYCTRL')));
      expect(phy.inputs.keys, isNot(contains('clk200')));
      expect(phy.definitionName, 'HarborEthPhyGmii_xilinx_d0');
    });

    test('idelayCtrl false builds the taps without an IDELAYCTRL', () async {
      final phy = make(_kintex, idelayCtrl: false);
      await phy.build();
      final sv = phy.dumpSystemVerilog();
      expect(sv, contains('IDELAYE2'));
      expect(sv, isNot(contains('IDELAYCTRL')));
      expect(sv, contains('IODELAY_GROUP = "harbor_iodelay"'));
      expect(phy.inputs.keys, isNot(contains('clk200')));
      expect(
        phy.output(HarborIdelayCtrlUser.rstPort).srcConnection,
        same(phy.input('reset')),
      );
      expect(
        phy.idelayRdy.srcConnection,
        same(phy.input(HarborIdelayCtrlUser.rdyPort)),
      );
      expect(phy.definitionName, 'HarborEthPhyGmii_xilinx_d25_s');
    });

    test('gmiiRxDelayTaps out of 0 to 31 throws', () {
      for (final t in [-1, 32]) {
        expect(
          () =>
              HarborEthernetConfig(phy: HarborEthPhy.gmii, gmiiRxDelayTaps: t),
          throwsArgumentError,
          reason: '$t',
        );
      }
      expect(
        HarborEthernetConfig.kc705().gmiiRxDelayTaps,
        HarborEthernetConfig.gmiiRxDelayTapsDefault,
      );
      expect(HarborEthernetConfig.gmiiRxDelayTapsDefault, 25);
    });

    test('other vendors throw', () {
      for (final t in [
        const HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
        const HarborFpgaTarget.ecp5(device: 'lfe5u-45f', package: 'CABGA381'),
      ]) {
        expect(() => make(t), throwsUnsupportedError, reason: t.name);
      }
    });
  });
}
