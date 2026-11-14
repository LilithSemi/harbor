/// A DDR3 device model on the DFI seam for fast simulation.
library;

import 'dart:async';
import 'dart:collection';

import 'package:rohd/rohd.dart';

import 'ddr3_dfi.dart';
import 'ddr3_front.dart';

class _Burst {
  final int rank;
  final int bank;
  final int row;
  final int col;
  final int pairs;
  var done = 0;

  _Burst(this.rank, this.bank, this.row, this.col, this.pairs);

  /// Column of beat [j]: the burst wraps inside its 8 or 4 beats.
  int beatCol(int j) {
    final mask = pairs * 2 - 1;
    return (col & ~mask) | ((col + j) & mask);
  }
}

/// A DFI device for simulation. It keeps one word per beat, ignores every
/// timing rule and returns read data one controller cycle after
/// `dfi_rddata_en`. It takes write data in command order. The module is the
/// PHY and the DRAM in one, so a SoC test needs no pad model. It starts
/// with all words 0 and does not model training.
///
/// The ROHD simulator runs the behavior. The SystemVerilog body stops a
/// simulation at time 0.
class Ddr3SimDevice extends Module with SystemVerilog {
  final Ddr3DfiConfig config;

  /// One entry per beat, keyed by rank, bank, row and column.
  final Map<int, BigInt> _words = {};
  final List<List<int?>> _open;
  final Queue<_Burst> _reads = Queue();
  final Queue<_Burst> _writes = Queue();
  final BigInt _beatMask;

  Ddr3SimDevice(
    Logic clk,
    Logic reset, {
    required Ddr3Dfi dfi,
    super.name = 'ddr3_sim_device',
  }) : config = dfi.config,
       _open = [
         for (var r = 0; r < dfi.config.ranks; r++)
           List<int?>.filled(dfi.config.banks, null),
       ],
       _beatMask = (BigInt.one << dfi.config.dataWidth) - BigInt.one,
       super(
         definitionName: ddr3DefinitionName('Ddr3SimDevice', dfi.config.tag),
       ) {
    final c = config;
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    final d = Ddr3Dfi(c)
      ..connectIO(
        this,
        dfi,
        inputTags: {PairDirection.fromConsumer},
        outputTags: {PairDirection.fromProvider},
      );

    final rddata = Logic(name: 'rddata_q', width: d.rddata.width);
    final rddataValid = Logic(name: 'rddata_valid_q', width: c.ratio);
    final initComplete = Logic(name: 'init_complete_q');
    final dlyAck = Logic(name: 'dly_ack_q');
    d.rddata <= rddata;
    d.rddataValid <= rddataValid;
    d.initComplete <= initComplete;
    d.dlyAck <= dlyAck;
    d.ctrlupdAck <= Const(0);
    d.phyupdReq <= Const(0);
    d.wrlvlResp <= Const(0, width: c.lanes);
    d.wrlvlRespValid <= Const(0);
    d.rdlvlResp <= Const(0, width: c.lanes);
    rddata.put(0);
    rddataValid.put(0);
    initComplete.put(0);
    dlyAck.put(0);

    var initSeen = 0;
    clk.glitch.listen((event) {
      if (event.previousValue != LogicValue.zero ||
          event.newValue != LogicValue.one) {
        return;
      }
      if (reset.value != LogicValue.zero) {
        _words.clear();
        _reads.clear();
        _writes.clear();
        for (final r in _open) {
          r.fillRange(0, r.length, null);
        }
        initSeen = 0;
        unawaited(
          Simulator.clkStable.first.then((_) {
            rddataValid.put(0);
            initComplete.put(0);
            dlyAck.put(0);
          }),
        );
        return;
      }
      final startOk = d.initStart.value == LogicValue.one;
      initSeen = startOk ? initSeen + 1 : 0;
      final outValid = _data(d);
      final outData = _readPhases(d, outValid);
      final ack =
          d.dlyReq.value == LogicValue.one && dlyAck.value != LogicValue.one;
      _commands(d);
      unawaited(
        Simulator.clkStable.first.then((_) {
          rddata.put(outData);
          rddataValid.put(outValid);
          initComplete.put(initSeen >= 2 ? 1 : 0);
          dlyAck.put(ack ? 1 : 0);
        }),
      );
    });
  }

  /// Takes the write data of this cycle and returns the read valid bits.
  int _data(Ddr3Dfi d) {
    final c = config;
    final en = d.wrdataEn.value;
    final data = d.wrdata.value;
    final mask = d.wrdataMask.value;
    if (en.isValid && en.toInt() != 0) {
      for (var p = 0; p < c.ratio && _writes.isNotEmpty; p++) {
        if (!en[p].toBool()) continue;
        final b = _writes.first;
        for (var half = 0; half < 2; half++) {
          final j = 2 * b.done + half;
          final beatBits = data.getRange(
            (2 * p + half) * c.dataWidth,
            (2 * p + half + 1) * c.dataWidth,
          );
          final beat = beatBits.isValid ? beatBits.toBigInt() : BigInt.zero;
          final m = mask.isValid
              ? mask.getRange(
                  (2 * p + half) * c.lanes,
                  (2 * p + half + 1) * c.lanes,
                )
              : LogicValue.ofInt(0, c.lanes);
          final key = _key(b.rank, b.bank, b.row, b.beatCol(j));
          var v = _words[key] ?? BigInt.zero;
          for (var l = 0; l < c.lanes; l++) {
            if (m[l].toBool()) continue;
            final sh = 8 * l;
            final lane = BigInt.from(0xff) << sh;
            v = (v & ~lane) | (beat & lane);
          }
          _words[key] = v & _beatMask;
        }
        if (++b.done == b.pairs) _writes.removeFirst();
      }
    }
    final rdEn = d.rddataEn.value;
    var valid = 0;
    if (rdEn.isValid) {
      for (var p = 0; p < c.ratio; p++) {
        if (rdEn[p].toBool() && _reads.isNotEmpty) valid |= 1 << p;
      }
    }
    return valid;
  }

  /// Read data for the phases in [valid], in order.
  LogicValue _readPhases(Ddr3Dfi d, int valid) {
    final c = config;
    var word = BigInt.zero;
    for (var p = 0; p < c.ratio; p++) {
      if (valid >> p & 1 == 0) continue;
      final b = _reads.first;
      for (var half = 0; half < 2; half++) {
        final j = 2 * b.done + half;
        final v = _words[_key(b.rank, b.bank, b.row, b.beatCol(j))];
        word |= (v ?? BigInt.zero) << ((2 * p + half) * c.dataWidth);
      }
      if (++b.done == b.pairs) _reads.removeFirst();
    }
    return LogicValue.ofBigInt(word, d.rddata.width);
  }

  /// Decodes the command of each phase.
  void _commands(Ddr3Dfi d) {
    final c = config;
    final cs = d.csN.value;
    final ras = d.rasN.value;
    final cas = d.casN.value;
    final we = d.weN.value;
    final ba = d.bank.value;
    final ad = d.address.value;
    if (!cs.isValid || !ras.isValid || !cas.isValid || !we.isValid) return;
    for (var p = 0; p < c.ratio; p++) {
      final bank = ba.getRange(p * c.bankWidth, (p + 1) * c.bankWidth);
      final addr = ad.getRange(p * c.addressWidth, (p + 1) * c.addressWidth);
      if (!bank.isValid || !addr.isValid) continue;
      final a = addr.toInt();
      final b = bank.toInt();
      for (var r = 0; r < c.ranks; r++) {
        if (cs[p * c.ranks + r].toBool()) continue;
        final r_ = ras[p].toBool(), c_ = cas[p].toBool(), w_ = we[p].toBool();
        if (!r_ && c_ && w_) {
          _open[r][b] = a;
        } else if (r_ && !c_) {
          final row = _open[r][b];
          if (row == null) continue;
          final col = (a & 0x3ff) | ((a >> 11) & 1) << 10;
          final bc4 = (a >> 12) & 1 == 0;
          final burst = _Burst(r, b, row, col, bc4 ? 2 : 4);
          (w_ ? _reads : _writes).add(burst);
        }
      }
    }
  }

  int _key(int rank, int bank, int row, int col) =>
      (((rank * config.banks + bank) << config.rowWidth | row) <<
          config.colWidth) |
      col;

  /// [bytes] bytes at byte address [addr] of the device, little endian.
  int read(int addr, int bytes) {
    var out = 0;
    for (var i = 0; i < bytes; i++) {
      final (key, shift) = _byteKey(addr + i);
      final b = ((_words[key] ?? BigInt.zero) >> shift) & BigInt.from(0xff);
      out |= b.toInt() << (8 * i);
    }
    return out;
  }

  /// Writes [bytes] bytes of [value] at byte address [addr].
  void write(int addr, int value, int bytes) {
    for (var i = 0; i < bytes; i++) {
      final (key, shift) = _byteKey(addr + i);
      final m = BigInt.from(0xff) << shift;
      final v = _words[key] ?? BigInt.zero;
      final b = BigInt.from((value >> (8 * i)) & 0xff) << shift;
      _words[key] = (v & ~m) | b;
    }
  }

  (int, int) _byteKey(int addr) {
    final map = Ddr3AddressMap(config);
    final (rank, bank, row, burst) = map.decode(addr);
    final beatBytes = config.dataWidth ~/ 8;
    final beat = (addr % map.burstBytes) ~/ beatBytes;
    return (_key(rank, bank, row, burst << 3 | beat), 8 * (addr % beatBytes));
  }

  @override
  String? definitionVerilog(String definitionType) {
    final ports = <String>[
      for (final i in inputs.values)
        '  input logic [${i.width - 1}:0] ${i.name}',
      for (final o in outputs.values)
        '  output logic [${o.width - 1}:0] ${o.name}',
    ];
    return '''
module $definitionType (
${ports.join(',\n')}
);
  initial \$fatal(1, "Ddr3SimDevice has no SystemVerilog model");
endmodule''';
  }
}
