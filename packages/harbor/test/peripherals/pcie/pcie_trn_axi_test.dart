import 'dart:math';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

class _Bench {
  final clk = Logic()..inject(0);
  final reset = Logic()..inject(1);
  final rxReady = Logic()..inject(0);
  final txData = Logic(width: 64)..inject(0);
  final txKeep = Logic(width: 8)..inject(0xff);
  final txLast = Logic()..inject(0);
  final txValid = Logic()..inject(0);
  final txUser = Logic(width: 4)..inject(0);
  final rd = Logic(width: 128)..inject(0);
  final rRem = Logic(width: 2)..inject(0);
  final rSof = Logic()..inject(0);
  final rEof = Logic()..inject(0);
  final rSrc = Logic()..inject(0);
  final rBarHit = Logic(width: 8)..inject(0);
  final tDst = Logic(width: 4)..inject(0);
  late final HarborPcieTrnAxi dut = HarborPcieTrnAxi(
    clk: clk,
    reset: reset,
    linkUp: Const(1),
    rxReady: rxReady,
    txData: txData,
    txKeep: txKeep,
    txLast: txLast,
    txValid: txValid,
    txUser: txUser,
    trnRxData: rd,
    trnRxRem: rRem,
    trnRxSof: rSof,
    trnRxEof: rEof,
    trnRxSrcReady: rSrc,
    trnRxSrcDsc: Const(0),
    trnRxErrFwd: Const(0),
    trnRxBarHit: rBarHit,
    trnRxEcrcErr: Const(0),
    trnTxDstReady: tDst,
    trnTxCfgReq: Const(0),
  );

  Future<void> start() async {
    await dut.build();
    await Simulator.tick();
    await edge();
    await edge();
    reset.inject(0);
  }

  /// Inputs set before the call settle before the rising edge.
  Future<void> edge() async {
    await Simulator.tick();
    clk.inject(1);
    await Simulator.tick();
    clk.inject(0);
    await Simulator.tick();
  }
}

/// True when [l] comes only from FDRE outputs and constants, through wires
/// and concatenations.
bool _fromFlops(Logic l) {
  final m = l.parentModule;
  if (l.isOutput && m is XilinxFdre) return true;
  final src = l.srcConnection;
  if (src != null) return _fromFlops(src);
  if (l is Const) return true;
  if (l.isOutput && m is Concat) return m.inputs.values.every(_fromFlops);
  return false;
}

/// True when [l] goes only to FDRE D inputs, through wires and slices.
bool _toFlops(Logic l) {
  for (final d in l.dstConnections) {
    final m = d.parentModule;
    if (d.isInput && m is XilinxFdre) {
      if (!identical(d, m.input('D'))) return false;
    } else if (d.isInput && m is BusSubset) {
      if (!_toFlops(m.subset)) return false;
    } else if (!d.isPort) {
      if (!_toFlops(d)) return false;
    } else {
      return false;
    }
  }
  return true;
}

/// True when [l] comes from a flop output or an input port of the module,
/// through wires and slices only. No LUT is then in front of a flop D input.
bool _fromFlopOrPort(Logic l) {
  final m = l.parentModule;
  if (l.isOutput && (m is XilinxFdre || m is Sequential)) return true;
  if (l.isInput && m is HarborPcieTrnAxi) return true;
  final src = l.srcConnection;
  if (src != null) return _fromFlopOrPort(src);
  if (l.isOutput && m is BusSubset) return _fromFlopOrPort(m.original);
  return false;
}

void main() {
  tearDown(Simulator.reset);

  test('each TRN pin connects directly to an FDRE fed by a flop', () async {
    final b = _Bench();
    await b.dut.build();
    for (final name in [
      'trn_tx_data',
      'trn_tx_rem',
      'trn_tx_sof',
      'trn_tx_eof',
      'trn_tx_src_ready',
      'trn_tx_src_dsc',
      'trn_tx_err_fwd',
      'trn_tx_str',
      'trn_tx_ecrc_gen',
      'trn_tx_cfg_grant',
      'trn_rx_ready',
    ]) {
      expect(_fromFlops(b.dut.output(name)), isTrue, reason: name);
    }
    for (final name in [
      'trn_rx_data',
      'trn_rx_rem',
      'trn_rx_sof',
      'trn_rx_eof',
      'trn_rx_src_ready',
      'trn_rx_src_dsc',
      'trn_rx_err_fwd',
      'trn_rx_bar_hit',
      'trn_rx_ecrc_err',
      'trn_tx_cfg_req',
      'link_up',
    ]) {
      expect(_toFlops(b.dut.input(name)), isTrue, reason: name);
    }

    final flops = b.dut.placedFlops;
    expect(flops, hasLength(154));
    expect(flops['TRNTD31'], 'trntd31_ff');
    expect(flops['TRNRD0'], 'trnrd0_ff');
    final fdres = b.dut.subModules.whereType<XilinxFdre>().toList();
    expect(fdres.map((f) => f.name).toSet(), flops.values.toSet());
    for (final f in fdres) {
      expect(_fromFlopOrPort(f.input('D')), isTrue, reason: f.name);
    }
    final sv = b.dut.dumpSystemVerilog();
    for (final instance in flops.values) {
      expect(
        sv,
        matches(
          RegExp('FDRE #\\(\\.INIT\\(1\'b0\\)\\) $instance\\(\\.C\\(clk\\),'),
        ),
        reason: instance,
      );
    }
    expect(sv, contains('.Q(trn_tx_src_ready)'));
    expect(sv, contains('.Q(trn_rx_ready)'));
  });

  test('RX beat reaches rx_valid two cycles after it moves', () async {
    final b = _Bench();
    b.rxReady.inject(1);
    await b.start();
    while (!b.dut.trnRxReady.value.toBool()) {
      await b.edge();
    }
    b.rd.inject(BigInt.parse('1122334455667788', radix: 16));
    b.rSof.inject(1);
    b.rEof.inject(1);
    b.rSrc.inject(1);
    b.rBarHit.inject(1);
    await b.edge();
    b.rSrc.inject(0);
    expect(b.dut.rxValid.value.toBool(), isFalse);
    await b.edge();
    expect(b.dut.rxValid.value.toBool(), isTrue);
    expect(b.dut.rxData.value.toInt(), 0x5566778811223344);
    expect(b.dut.rxKeep.value.toInt(), 0x0f);
    expect(b.dut.rxLast.value.toBool(), isTrue);
    expect(b.dut.rxUser.value.toInt() >> 2 & 0x7f, 1);
  });

  test('TX beat reaches the pins three cycles after tx_ready', () async {
    final b = _Bench();
    await b.start();
    while (!b.dut.txReady.value.toBool()) {
      await b.edge();
    }
    b.txData.inject(BigInt.parse('1122334455667788', radix: 16));
    b.txValid.inject(1);
    b.txLast.inject(1);
    await b.edge();
    b.txValid.inject(0);
    for (var i = 0; i < 2; i++) {
      expect(b.dut.trnTxSrcReady.value.toBool(), isFalse);
      expect(b.dut.txIdle.value.toBool(), isFalse);
      await b.edge();
    }
    expect(b.dut.trnTxSrcReady.value.toBool(), isTrue);
    expect(b.dut.trnTxSof.value.toBool(), isTrue);
    expect(b.dut.trnTxEof.value.toBool(), isTrue);
    expect(b.dut.trnTxRem.value.toInt(), 1);
    expect(b.dut.trnTxData.value.toInt(), 0x5566778811223344);
    for (var i = 0; i < 3; i++) {
      await b.edge();
      expect(b.dut.trnTxSrcReady.value.toBool(), isTrue);
    }
    b.tDst.inject(1);
    await b.edge();
    expect(b.dut.trnTxSrcReady.value.toBool(), isFalse);
    expect(b.dut.txIdle.value.toBool(), isTrue);
  });

  for (final seed in [3, 17, 52]) {
    test('RX and TX keep every beat in order with random stalls '
        'seed=$seed', () async {
      final random = Random(seed);
      final b = _Bench();
      await b.start();
      const beats = 600;
      // RX: the hard block sends beat i when its previous beat moved.
      var rxSent = 0;
      var rxGot = 0;
      var rxSrc = false;
      var rxPacketBeat = 0;
      final rxLens = [for (var i = 0; i < 200; i++) 1 + random.nextInt(9)];
      final rxLast = <bool>[];
      for (final n in rxLens) {
        for (var i = 0; i < n; i++) {
          rxLast.add(i == n - 1);
        }
      }
      // TX: the source offers beat i, the hard block takes it on random edges.
      var txSent = 0;
      var txGot = 0;
      var txHeld = false;
      var txOpen = false;
      var stallRun = 0;
      for (
        var cycle = 0;
        cycle < 20000 && (rxGot < beats || txGot < beats);
        cycle++
      ) {
        if (!rxSrc && rxSent < beats && random.nextInt(3) != 0) {
          rxSrc = true;
        }
        b.rSrc.inject(rxSrc ? 1 : 0);
        b.rd.inject(BigInt.from(rxSent + 1) << 32 | BigInt.from(rxSent));
        b.rSof.inject(rxPacketBeat == 0 ? 1 : 0);
        b.rEof.inject(rxLast[rxSent] ? 1 : 0);
        // Long stalls on the RX side fill the FIFO.
        if (stallRun == 0 && random.nextInt(20) == 0) {
          stallRun = random.nextInt(12);
        }
        final rxSink = stallRun > 0 ? false : random.nextBool();
        if (stallRun > 0) stallRun--;
        b.rxReady.inject(rxSink ? 1 : 0);

        if (!txHeld && txSent < beats) txHeld = random.nextInt(4) != 0;
        b.txValid.inject(txHeld ? 1 : 0);
        b.txData.inject(txSent + 1);
        b.txLast.inject(txSent % 5 == 4 ? 1 : 0);
        final txSink = random.nextBool();
        b.tDst.inject(txSink ? 1 : 0);
        await Simulator.tick();

        final rxMoved = rxSrc && b.dut.trnRxReady.value.toBool();
        if (b.dut.rxValid.value.toBool() && rxSink) {
          expect(rxGot, lessThan(rxSent));
          expect(
            b.dut.rxData.value.toBigInt(),
            BigInt.from(rxGot) << 32 | BigInt.from(rxGot + 1),
          );
          expect(b.dut.rxLast.value.toBool(), rxLast[rxGot]);
          rxGot++;
        }
        final txAccepted = txHeld && b.dut.txReady.value.toBool();
        if (b.dut.trnTxSrcReady.value.toBool() && txSink) {
          expect(txGot, lessThan(txSent));
          expect(
            b.dut.trnTxData.value.toBigInt(),
            BigInt.from(txGot + 1) << 32,
          );
          expect(b.dut.trnTxSof.value.toBool(), !txOpen);
          expect(b.dut.trnTxEof.value.toBool(), txGot % 5 == 4);
          txOpen = txGot % 5 != 4;
          txGot++;
        }
        await b.edge();
        if (rxMoved) {
          rxPacketBeat = rxLast[rxSent] ? 0 : rxPacketBeat + 1;
          rxSent++;
          rxSrc = false;
        }
        if (txAccepted) {
          txSent++;
          txHeld = false;
        }
      }
      expect(rxGot, beats);
      expect(txGot, beats);
    });
  }

  test('RX and TX move one beat per cycle with no stalls', () async {
    final b = _Bench();
    b.rxReady.inject(1);
    b.tDst.inject(1);
    await b.start();
    for (var i = 0; i < 4; i++) {
      await b.edge();
    }
    b.rSrc.inject(1);
    b.rSof.inject(1);
    b.rEof.inject(1);
    b.txValid.inject(1);
    var rxMoves = 0;
    var txMoves = 0;
    var rxOut = 0;
    for (var i = 0; i < 100; i++) {
      await Simulator.tick();
      if (b.dut.trnRxReady.value.toBool()) rxMoves++;
      if (b.dut.trnTxSrcReady.value.toBool()) txMoves++;
      if (b.dut.rxValid.value.toBool()) rxOut++;
      await b.edge();
    }
    expect(rxMoves, greaterThanOrEqualTo(99));
    expect(rxOut, greaterThanOrEqualTo(97));
    expect(txMoves, greaterThanOrEqualTo(97));
  });
}
