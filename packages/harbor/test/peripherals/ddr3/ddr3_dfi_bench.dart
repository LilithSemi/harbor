/// Binds [Ddr3DeviceCore] to a [Ddr3Dfi] in simulation, and a script driver
/// that plays the controller side of a [Ddr3Dfi] from Dart.
library;

import 'dart:async';

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:rohd/rohd.dart';

import 'ddr3_device_core.dart';

/// Pin levels of one command slot.
class Ddr3Pins {
  final bool rasN;
  final bool casN;
  final bool weN;
  final int bank;
  final int address;

  const Ddr3Pins(this.rasN, this.casN, this.weN, this.bank, this.address);

  /// Pins for [c]. Column bit 10 goes on A11, A10 is auto precharge and A12
  /// is high unless BC4.
  factory Ddr3Pins.of(Ddr3Cmd c) {
    int colAddr(int col) =>
        (col & 0x3FF) | ((col >> 10) & 1) << 11 | (c.bc4 ? 0 : 1 << 12);
    return switch (c.op) {
      Ddr3Op.act => Ddr3Pins(false, true, true, c.bank, c.row),
      Ddr3Op.rd => Ddr3Pins(true, false, true, c.bank, colAddr(c.col)),
      Ddr3Op.rda => Ddr3Pins(
        true,
        false,
        true,
        c.bank,
        colAddr(c.col) | 1 << 10,
      ),
      Ddr3Op.wr => Ddr3Pins(true, false, false, c.bank, colAddr(c.col)),
      Ddr3Op.wra => Ddr3Pins(
        true,
        false,
        false,
        c.bank,
        colAddr(c.col) | 1 << 10,
      ),
      Ddr3Op.pre => Ddr3Pins(false, true, false, c.bank, 0),
      Ddr3Op.prea => const Ddr3Pins(false, true, false, 0, 1 << 10),
      Ddr3Op.ref || Ddr3Op.sre => const Ddr3Pins(false, false, true, 0, 0),
      Ddr3Op.mrs => Ddr3Pins(false, false, false, c.bank, c.row),
      Ddr3Op.zqcl => const Ddr3Pins(true, true, false, 0, 1 << 10),
      Ddr3Op.zqcs => const Ddr3Pins(true, true, false, 0, 0),
      _ => const Ddr3Pins(true, true, true, 0, 0),
    };
  }

  /// The command these pins carry to [rank] (JESD79-3F Table 82).
  Ddr3Cmd decode(int rank) {
    final a10 = (address >> 10) & 1 == 1;
    final col = (address & 0x3FF) | ((address >> 11) & 1) << 10;
    final bc4 = (address >> 12) & 1 == 0;
    return switch ((rasN, casN, weN)) {
      (false, true, true) => Ddr3Cmd.act(bank, address, rank: rank),
      (true, false, true) => Ddr3Cmd.rd(
        bank,
        col,
        rank: rank,
        bc4: bc4,
        ap: a10,
      ),
      (true, false, false) => Ddr3Cmd.wr(
        bank,
        col,
        rank: rank,
        bc4: bc4,
        ap: a10,
      ),
      (false, true, false) =>
        a10 ? Ddr3Cmd.prea(rank: rank) : Ddr3Cmd.pre(bank, rank: rank),
      (false, false, true) => Ddr3Cmd.ref(rank: rank),
      (false, false, false) => Ddr3Cmd.mrs(bank, address, rank: rank),
      (true, true, false) =>
        a10 ? Ddr3Cmd.zqcl(rank: rank) : Ddr3Cmd.zqcs(rank: rank),
      (true, true, true) => Ddr3Cmd.nop(rank: rank),
    };
  }
}

/// Samples the controller side of [dfi] on each falling edge of [clk] and
/// plays it into [device]. Slot `n * ratio + p` of controller cycle `n` is
/// tCK cycle `n * ratio + p` of the device. Cycle 0 is the first cycle with a
/// known `dfi_reset_n`. The PHY side ([Ddr3Dfi.rddata], valid, init complete
/// and the write leveling response) is driven on the same edge, so the
/// controller sees it at the next rising edge.
///
/// The first rule break stops the bench and is kept in [violation].
class Ddr3DfiDeviceBench {
  final Ddr3Dfi dfi;
  final Ddr3DeviceCore device;

  /// Controller cycles from the first `dfi_init_start` to `dfi_init_complete`.
  final int phyInitCycles;

  Ddr3RuleViolation? violation;

  /// Commands with their slot, in order. NOP and DES are left out.
  final List<(int, Ddr3Cmd)> commands = [];

  int? resetReleaseSlot;
  int? ckeSlot;

  int _cycle = -1;
  bool _resetN = false;
  late final List<bool> _cke;
  late final List<bool> _selfRefresh;
  bool _ckeStarted = false;
  int? _initStartAt;

  final List<int> _wrBeats = [];
  final List<int> _wrMasks = [];
  int _wrStart = 0;

  /// Slots where `dfi_rddata_en` must be high.
  final Set<int> _rdEn = {};

  /// Read data to return, two beats per slot.
  final Map<int, (int, int)> _rdData = {};

  Ddr3DfiDeviceBench(
    Logic clk,
    this.dfi,
    this.device, {
    this.phyInitCycles = 4,
  }) {
    final r = dfi.config.ranks;
    _cke = List.filled(r, false);
    _selfRefresh = List.filled(r, false);
    _drive();
    clk.glitch.listen((g) {
      if (g.previousValue == LogicValue.one && g.newValue == LogicValue.zero) {
        _onCycle();
      }
    });
  }

  Ddr3DfiConfig get _cfg => dfi.config;

  /// Controller cycles sampled so far.
  int get cycle => _cycle;

  /// First slot of the next cycle.
  int get slot => (_cycle + 1) * _cfg.ratio;

  void _onCycle() {
    if (violation != null) return;
    if (_cycle < 0 && !dfi.resetN.value.isValid) return;
    _cycle++;
    try {
      _sample();
    } on Ddr3RuleViolation catch (v) {
      violation ??= v;
    }
    _drive();
  }

  int _bits(Logic l, int p, int w) {
    final v = l.value.getRange(p * w, (p + 1) * w);
    if (!v.isValid) {
      throw Ddr3RuleViolation('DFI', _cycle * _cfg.ratio + p, '${l.name} X');
    }
    return v.toInt();
  }

  BigInt _wide(Logic l, int p, int w) {
    final v = l.value.getRange(p * w, (p + 1) * w);
    if (!v.isValid) {
      throw Ddr3RuleViolation('DFI', _cycle * _cfg.ratio + p, '${l.name} X');
    }
    return v.toBigInt();
  }

  void _sample() {
    final c = _cfg;
    final base = _cycle * c.ratio;
    final rn = _bits(dfi.resetN, 0, 1) == 1;
    if (rn != _resetN) {
      if (rn) {
        device.resetRelease(base);
        resetReleaseSlot = base;
      } else {
        device.resetAssert(base);
        _ckeStarted = false;
        _cke.fillRange(0, _cke.length, false);
      }
      _resetN = rn;
    }
    if (_initStartAt == null && _bits(dfi.initStart, 0, 1) == 1) {
      _initStartAt = _cycle;
    }
    for (var p = 0; p < c.ratio; p++) {
      _slot(base + p, p);
    }
  }

  void _slot(int s, int p) {
    final c = _cfg;
    final cs = _bits(dfi.csN, p, c.ranks);
    final cke = _bits(dfi.cke, p, c.ranks);
    final odt = _bits(dfi.odt, p, c.ranks);
    final pins = Ddr3Pins(
      _bits(dfi.rasN, p, 1) == 1,
      _bits(dfi.casN, p, 1) == 1,
      _bits(dfi.weN, p, 1) == 1,
      _bits(dfi.bank, p, c.bankWidth),
      _bits(dfi.address, p, c.addressWidth),
    );
    for (var r = 0; r < c.ranks; r++) {
      device.odt(s, (odt >> r) & 1 == 1, rank: r);
    }
    for (var r = 0; r < c.ranks; r++) {
      final high = (cke >> r) & 1 == 1;
      final selected = (cs >> r) & 1 == 0;
      final cmd = selected ? pins.decode(r) : Ddr3Cmd.nop(rank: r);
      if (!_ckeStarted) {
        if (high) {
          if (r == 0) {
            device.ckeHigh(s);
            ckeSlot = s;
          }
          _cke[r] = true;
          if (r == c.ranks - 1) _ckeStarted = true;
        }
        if (selected && _resetN) _command(s, cmd);
        continue;
      }
      if (high == _cke[r]) {
        if (high) _command(s, cmd);
        continue;
      }
      _cke[r] = high;
      if (!high) {
        final sr = cmd.op == Ddr3Op.ref;
        _selfRefresh[r] = sr;
        _command(s, sr ? Ddr3Cmd.sre(rank: r) : Ddr3Cmd.pde(rank: r));
      } else {
        final sr = _selfRefresh[r];
        _selfRefresh[r] = false;
        _command(s, sr ? Ddr3Cmd.srx(rank: r) : Ddr3Cmd.pdx(rank: r));
      }
    }
    _writeSlot(s, p);
    final en = _bits(dfi.rddataEn, p, 1) == 1;
    if (en != _rdEn.remove(s)) {
      throw Ddr3RuleViolation(
        'DFI',
        s,
        'dfi_rddata_en ${en ? 'high' : 'low'} at $s',
      );
    }
  }

  void _command(int s, Ddr3Cmd cmd) {
    device.command(s, cmd);
    if (cmd.op != Ddr3Op.nop && cmd.op != Ddr3Op.des) commands.add((s, cmd));
    while (device.readData.isNotEmpty) {
      final b = device.readData.removeFirst();
      for (var k = 0; k < b.beats.length ~/ 2; k++) {
        _rdEn.add(b.cycle + k);
        _rdData[b.cycle + _cfg.tphyRdlat + k] = (
          b.beats[2 * k],
          b.beats[2 * k + 1],
        );
      }
    }
  }

  void _writeSlot(int s, int p) {
    final c = _cfg;
    final en = _bits(dfi.wrdataEn, p, 1) == 1;
    if (en) {
      if (_wrBeats.isEmpty) _wrStart = s;
      final d = _wide(dfi.wrdata, p, 2 * c.dataWidth);
      final m = _bits(dfi.wrdataMask, p, 2 * c.lanes);
      final mask = (BigInt.one << c.dataWidth) - BigInt.one;
      _wrBeats
        ..add((d & mask).toInt())
        ..add((d >> c.dataWidth & mask).toInt());
      _wrMasks
        ..add(m & ((1 << c.lanes) - 1))
        ..add(m >> c.lanes);
      if (_wrBeats.length == 8) _flushWrite(s);
    } else if (_wrBeats.isNotEmpty) {
      _flushWrite(s);
    }
  }

  void _flushWrite(int s) {
    if (_wrBeats.length != 8 && _wrBeats.length != 4) {
      throw Ddr3RuleViolation(
        'DFI',
        s,
        'dfi_wrdata_en run of ${_wrBeats.length ~/ 2} slots',
      );
    }
    device.writeData(
      _wrStart - _cfg.tphyWrlat,
      List.of(_wrBeats),
      List.of(_wrMasks),
    );
    _wrBeats.clear();
    _wrMasks.clear();
  }

  void _drive() {
    final c = _cfg;
    final ready =
        _initStartAt != null && _cycle - _initStartAt! >= phyInitCycles;
    dfi.initComplete.put(ready ? 1 : 0);
    dfi.wrlvlResp.put(0);
    var data = BigInt.zero;
    var valid = 0;
    final next = _cycle + 1;
    for (var p = 0; p < c.ratio; p++) {
      final beat = _rdData.remove(next * c.ratio + p);
      if (beat == null) continue;
      valid |= 1 << p;
      final pair = BigInt.from(beat.$1) | BigInt.from(beat.$2) << c.dataWidth;
      data |= pair << (2 * c.dataWidth * p);
    }
    dfi.rddata.put(LogicValue.ofBigInt(data, dfi.rddata.width));
    dfi.rddataValid.put(valid);
  }

  /// Ends the run: checks the model at the current slot and that no read
  /// enable or read data is still owed.
  void finish() {
    if (violation != null) return;
    try {
      device.finish(slot);
      if (_wrBeats.isNotEmpty) {
        throw Ddr3RuleViolation('DFI', slot, 'write data run open');
      }
      if (_rdEn.isNotEmpty || _rdData.isNotEmpty) {
        throw Ddr3RuleViolation('DFI', slot, 'read data owed at finish');
      }
    } on Ddr3RuleViolation catch (v) {
      violation ??= v;
    }
  }
}

/// Plays the controller side of a [Ddr3Dfi] from a script of slots. Values
/// for cycle `n` go on the DFI right after its rising edge. Read data the
/// PHY returns is kept in [readBeats] in arrival order.
class Ddr3DfiScript {
  final Ddr3Dfi dfi;

  /// Slot where RESET# goes high.
  int resetHighAt = 1 << 40;

  /// Slot where CKE goes high on all ranks.
  int ckeHighAt = 1 << 40;

  final Map<int, (Ddr3Cmd, int)> _cmds = {};
  final Map<int, (int, int, int, int)> _wr = {};
  final Set<int> _rdEn = {};
  final List<(int, bool, int)> _odt = [];

  final List<int> readBeats = [];

  int _cycle = -1;

  Ddr3DfiScript(Logic clk, this.dfi) {
    _apply();
    clk.posedge.listen((_) {
      _collect();
      _cycle++;
      _apply();
    });
  }

  Ddr3DfiConfig get _cfg => dfi.config;

  /// Sends [cmd] at slot [s] to the ranks in [rankMask].
  void command(int s, Ddr3Cmd cmd, {int rankMask = 1}) =>
      _cmds[s] = (cmd, rankMask);

  /// ODT of [rank] is [high] from slot [s].
  void odt(int s, bool high, {int rank = 0}) => _odt.add((s, high, rank));

  /// WR at slot [s] with [beats] and DM [masks], at write latency [wl].
  void write(int s, Ddr3Cmd cmd, int wl, List<int> beats, List<int> masks) {
    command(s, cmd);
    final first = s + wl + _cfg.tphyWrlat;
    for (var k = 0; k < beats.length ~/ 2; k++) {
      _wr[first + k] = (
        beats[2 * k],
        beats[2 * k + 1],
        masks[2 * k],
        masks[2 * k + 1],
      );
    }
  }

  /// RD at slot [s], read latency [rl].
  void read(int s, Ddr3Cmd cmd, int rl) {
    command(s, cmd);
    final n = cmd.bc4 ? 2 : 4;
    for (var k = 0; k < n; k++) {
      _rdEn.add(s + rl + k);
    }
  }

  bool _odtAt(int s, int rank) {
    var v = false;
    var at = -1;
    for (final (t, h, r) in _odt) {
      if (r == rank && t <= s && t >= at) {
        v = h;
        at = t;
      }
    }
    return v;
  }

  void _collect() {
    if (_cycle < 0) return;
    final c = _cfg;
    final valid = dfi.rddataValid.value;
    if (!valid.isValid) return;
    for (var p = 0; p < c.ratio; p++) {
      if (valid[p] != LogicValue.one) continue;
      final w = 2 * c.dataWidth;
      final d = dfi.rddata.value.getRange(p * w, (p + 1) * w).toBigInt();
      final mask = (BigInt.one << c.dataWidth) - BigInt.one;
      readBeats
        ..add((d & mask).toInt())
        ..add((d >> c.dataWidth & mask).toInt());
    }
  }

  void _apply() {
    final c = _cfg;
    final n = _cycle < 0 ? 0 : _cycle;
    final base = n * c.ratio;
    var csN = 0, cke = 0, odt = 0, ras = 0, cas = 0, we = 0;
    var bank = BigInt.zero, addr = BigInt.zero, wd = BigInt.zero;
    var wm = BigInt.zero;
    var wen = 0, ren = 0;
    final allRanks = (1 << c.ranks) - 1;
    for (var p = 0; p < c.ratio; p++) {
      final s = base + p;
      final entry = _cmds[s];
      final pins = Ddr3Pins.of(entry?.$1 ?? const Ddr3Cmd.nop());
      final sel = entry == null ? 0 : entry.$2;
      csN |= (allRanks & ~sel) << (p * c.ranks);
      if (s >= ckeHighAt) cke |= allRanks << (p * c.ranks);
      for (var r = 0; r < c.ranks; r++) {
        if (_odtAt(s, r)) odt |= 1 << (p * c.ranks + r);
      }
      if (pins.rasN) ras |= 1 << p;
      if (pins.casN) cas |= 1 << p;
      if (pins.weN) we |= 1 << p;
      bank |= BigInt.from(pins.bank) << (p * c.bankWidth);
      addr |= BigInt.from(pins.address) << (p * c.addressWidth);
      final w = _wr[s];
      if (w != null) {
        wen |= 1 << p;
        final pair = BigInt.from(w.$1) | BigInt.from(w.$2) << c.dataWidth;
        wd |= pair << (2 * c.dataWidth * p);
        wm |= BigInt.from(w.$3 | w.$4 << c.lanes) << (2 * c.lanes * p);
      }
      if (_rdEn.contains(s)) ren |= 1 << p;
    }
    dfi.resetN.inject(base >= resetHighAt ? 1 : 0);
    dfi.csN.inject(csN);
    dfi.cke.inject(cke);
    dfi.odt.inject(odt);
    dfi.rasN.inject(ras);
    dfi.casN.inject(cas);
    dfi.weN.inject(we);
    dfi.bank.inject(LogicValue.ofBigInt(bank, dfi.bank.width));
    dfi.address.inject(LogicValue.ofBigInt(addr, dfi.address.width));
    dfi.wrdataEn.inject(wen);
    dfi.wrdata.inject(LogicValue.ofBigInt(wd, dfi.wrdata.width));
    dfi.wrdataMask.inject(LogicValue.ofBigInt(wm, dfi.wrdataMask.width));
    dfi.rddataEn.inject(ren);
    dfi.initStart.inject(1);
  }
}

/// Runs the simulation until [done] or [maxCycles] rising edges of [clk].
/// The clock period must be 10.
Future<void> runUntil(
  Logic clk,
  bool Function() done, {
  required int maxCycles,
}) async {
  Simulator.setMaxSimTime(10 * maxCycles + 20);
  final run = Simulator.run();
  try {
    for (var i = 0; i < maxCycles && !done(); i++) {
      await clk.nextPosedge;
    }
  } finally {
    Simulator.endSimulation();
    await run;
  }
}
