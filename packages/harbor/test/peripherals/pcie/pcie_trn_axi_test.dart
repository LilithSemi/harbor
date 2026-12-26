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
  final cfgReq = Logic()..inject(0);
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
    trnTxCfgReq: cfgReq,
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

/// PCIE_2_1 inputs that the adapter drives, with the output bit of each.
List<(String, Logic)> _blockInputs(HarborPcieTrnAxi dut) => [
  for (var i = 0; i < 64; i++) ('TRNTD$i', dut.trnTxData[i]),
  ('TRNTREM0', dut.trnTxRem[0]),
  ('TRNTSOF', dut.trnTxSof),
  ('TRNTEOF', dut.trnTxEof),
  ('TRNTSRCRDY', dut.trnTxSrcReady),
  ('TRNTSRCDSC', dut.trnTxSrcDsc),
  ('TRNTERRFWD', dut.trnTxErrFwd),
  ('TRNTSTR', dut.trnTxStr),
  ('TRNTECRCGEN', dut.trnTxEcrcGen),
  ('TRNTCFGGNT', dut.trnTxCfgGrant),
  ('TRNRDSTRDY', dut.trnRxReady),
];

XilinxFdre _fdre(HarborPcieTrnAxi dut, String name) =>
    dut.subModules.whereType<XilinxFdre>().singleWhere((f) => f.name == name);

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
    expect(flops['TRNTD31'], 'trntd31_nff');
    expect(flops['TRNRD0'], 'trnrd0_ff');
    final fdres = b.dut.subModules.whereType<XilinxFdre>().toList();
    final driven = _blockInputs(b.dut).map((e) => e.$1).toList();
    expect(fdres.map((f) => f.name).toSet(), {
      ...flops.values,
      for (final pin in driven) '${pin.toLowerCase()}_ff',
    });
    for (final f in fdres) {
      expect(_fromFlopOrPort(f.input('D')), isTrue, reason: f.name);
    }
    final sv = b.dut.dumpSystemVerilog();
    for (final instance in flops.values) {
      expect(
        sv,
        matches(
          RegExp(
            "FDRE #\\(\\.INIT\\(1'b0\\)(,\\.IS_C_INVERTED\\(1'b1\\))?\\) "
            '$instance\\(\\.C\\(clk\\),',
          ),
        ),
        reason: instance,
      );
    }
    expect(sv, contains('.Q(trn_tx_src_ready)'));
    expect(sv, contains('.Q(trn_rx_ready)'));
  });

  test('a falling-edge FDRE after each pin flop drives each hard block '
      'input', () async {
    final b = _Bench();
    await b.dut.build();
    final sv = b.dut.dumpSystemVerilog();
    final inputs = _blockInputs(b.dut);
    expect(inputs, hasLength(74));
    for (final (pin, _) in inputs) {
      final name = pin.toLowerCase();
      final pinFlop = _fdre(b.dut, '${name}_nff');
      final loadFlop = _fdre(b.dut, '${name}_ff');
      expect(b.dut.placedFlops[pin], pinFlop.name);
      expect(pinFlop.invertClock, isTrue, reason: pin);
      expect(loadFlop.invertClock, isFalse, reason: pin);
      expect(pinFlop.input('D').srcConnection, same(loadFlop.q), reason: pin);
      expect(
        sv,
        matches(
          RegExp(
            "FDRE #\\(\\.INIT\\(1'b0\\),\\.IS_C_INVERTED\\(1'b1\\)\\) "
            '${pinFlop.name}\\(\\.C\\(clk\\),\\.CE\\(1\'h1\\),'
            '\\.D\\(\\w+\\),\\.R\\(1\'h0\\),',
          ),
        ),
        reason: pin,
      );
      expect(
        sv,
        matches(RegExp("FDRE #\\(\\.INIT\\(1'b0\\)\\) ${loadFlop.name}\\(")),
        reason: pin,
      );
    }
    expect(sv, contains('trntsrcrdy_nff(.C(clk),.CE(1\'h1),.D('));
    expect(RegExp('IS_C_INVERTED').allMatches(sv), hasLength(inputs.length));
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

  test('the hard block sees the old pin flop values on each rising edge, '
      '1, 2 and 16 DW packets and a stall', () async {
    final b = _Bench();
    b.rxReady.inject(1);
    b.tDst.inject(1);
    await b.start();
    final inputs = _blockInputs(b.dut);
    final loadFlops = [
      for (final (pin, _) in inputs) _fdre(b.dut, '${pin.toLowerCase()}_ff').q,
    ];
    LogicValue pins() => [for (final (_, p) in inputs) p.value].rconcat();
    LogicValue loads() => [for (final q in loadFlops) q.value].rconcat();

    // DWs alternate 0xaaaaaaaa and 0x55555555 in each lane from beat to beat,
    // so each data pin changes on each beat.
    const a = 0xaaaaaaaa;
    const c = 0x55555555;
    final beats = <(BigInt, int, bool)>[];
    for (final payload in [1, 2, 16]) {
      final dws = 3 + payload;
      for (var k = 0; 2 * k < dws; k++) {
        final lo = k.isEven ? a : c;
        final hi = 2 * k + 1 < dws ? (k.isEven ? c : a) : 0;
        final last = 2 * k + 2 >= dws;
        beats.add((
          BigInt.from(hi) << 32 | BigInt.from(lo),
          2 * k + 1 < dws ? 0xff : 0x0f,
          last,
        ));
      }
    }
    expect(beats, hasLength(2 + 3 + 10));
    // Stall the hard block for 6 cycles after 4 beats of the 16 DW packet.
    const stallAt = 2 + 3 + 4;

    var sent = 0;
    var got = 0;
    var stall = 0;
    var stalled = false;
    var open = false;
    var cycles = 0;
    var stallCycles = 0;
    Future<void> step() async {
      final pushing = sent < beats.length;
      if (pushing) {
        final (data, keep, last) = beats[sent];
        b.txData.inject(data);
        b.txKeep.inject(keep);
        b.txLast.inject(last ? 1 : 0);
      }
      b.txValid.inject(pushing ? 1 : 0);
      if (!stalled && got == stallAt) {
        stalled = true;
        stall = 6;
      }
      b.tDst.inject(stall > 0 ? 0 : 1);
      await Simulator.tick();

      final before = pins();
      expect(before, loads(), reason: 'cycle $cycles');
      final src = b.dut.trnTxSrcReady.value.toBool();
      if (stall > 0) {
        if (src) stallCycles++;
        stall--;
      } else if (src) {
        final (data, keep, last) = beats[got];
        expect(
          b.dut.trnTxData.value.toBigInt(),
          (data & BigInt.from(0xffffffff)) << 32 | data >> 32,
          reason: 'beat $got',
        );
        expect(b.dut.trnTxRem.value.toInt(), keep == 0xff ? 1 : 0);
        expect(b.dut.trnTxSof.value.toBool(), !open, reason: 'beat $got');
        expect(b.dut.trnTxEof.value.toBool(), last, reason: 'beat $got');
        open = !last;
        got++;
      }
      final pushed = pushing && b.dut.txReady.value.toBool();

      b.clk.inject(1);
      await Simulator.tick();
      // The pins keep the value through the rising edge.
      expect(pins(), before, reason: 'cycle $cycles');
      b.clk.inject(0);
      await Simulator.tick();
      expect(pins(), loads(), reason: 'cycle $cycles');
      if (pushed) sent++;
      cycles++;
    }

    while (got < beats.length) {
      await step();
      expect(cycles, lessThan(200));
    }
    expect(stallCycles, 6);
    for (var i = 0; i < 4; i++) {
      await step();
    }
    expect(b.dut.trnTxSrcReady.value.toBool(), isFalse);

    b.cfgReq.inject(1);
    while (!b.dut.trnTxCfgGrant.value.toBool()) {
      await step();
      expect(cycles, lessThan(220));
    }
    b.cfgReq.inject(0);
    for (var i = 0; i < 4; i++) {
      await step();
    }
    expect(b.dut.trnTxCfgGrant.value.toBool(), isFalse);
    expect(b.dut.trnRxReady.value.toBool(), isTrue);
  });
}
